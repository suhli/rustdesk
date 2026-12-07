use base::message_proto::{RemoteAppWindow, RemoteWindowSnapshot};
use std::{
    collections::{HashMap, HashSet},
    mem,
    path::Path,
    ptr,
    sync::{
        atomic::{AtomicU32, Ordering},
        Mutex, Once,
    },
    time::{Duration, Instant},
};
use winapi::{
    shared::{
        basetsd::DWORD_PTR,
        minwindef::{BOOL, DWORD, FALSE, LPARAM, LRESULT, TRUE, UINT, WPARAM},
        ntdef::HRESULT,
        windef::{HDC, HICON, HWND, RECT},
    },
    um::{
        handleapi::CloseHandle,
        libloaderapi::GetModuleHandleW,
        processthreadsapi::{GetCurrentThreadId, OpenProcess},
        shellapi::ExtractIconExW,
        winbase::QueryFullProcessImageNameW,
        wingdi::{
            CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, SelectObject,
            BITMAPINFO, BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS,
        },
        winnt::PROCESS_QUERY_LIMITED_INFORMATION,
        winuser,
    },
};

#[link(name = "user32")]
extern "system" {
    fn RegisterShellHookWindow(hwnd: HWND) -> BOOL;
    fn DeregisterShellHookWindow(hwnd: HWND) -> BOOL;
    fn AttachThreadInput(id_attach: DWORD, id_attach_to: DWORD, attach: BOOL) -> BOOL;
    fn AllowSetForegroundWindow(process_id: DWORD) -> BOOL;
    fn BringWindowToTop(hwnd: HWND) -> BOOL;
    fn SwitchToThisWindow(hwnd: HWND, alt_tab: BOOL);
}

#[link(name = "dwmapi")]
extern "system" {
    fn DwmGetWindowAttribute(
        window: HWND,
        attribute: DWORD,
        output: *mut std::ffi::c_void,
        size: DWORD,
    ) -> HRESULT;
}

const MAX_WINDOWS: usize = 100;
const EXTENDED_FRAME_BOUNDS: DWORD = 9;
const CLOAKED: DWORD = 14;
const ICON_SIZE: u32 = 48;
const MAX_ICON_PNG_BYTES: usize = 32 * 1024;
const ICON_QUERY_TIMEOUT_MS: UINT = 50;
const ICON_SMALL_KIND: usize = 0;
const ICON_BIG_KIND: usize = 1;
const ICON_SMALL2_KIND: usize = 2;
const GCL_ICON_BIG: i32 = -14;
const GCL_ICON_SMALL: i32 = -34;
const DI_MASK: UINT = 0x0001;
const DI_NORMAL: UINT = 0x0003;
const HSHELL_WINDOWACTIVATED: usize = 4;
const HSHELL_REDRAW: usize = 6;
const HSHELL_HIGHBIT: usize = 0x8000;
const HSHELL_RUDEAPPACTIVATED: usize = HSHELL_WINDOWACTIVATED | HSHELL_HIGHBIT;
const HSHELL_FLASH: usize = HSHELL_REDRAW | HSHELL_HIGHBIT;
const WS_EX_NOACTIVATE: DWORD = 0x0800_0000;
const WS_EX_TOPMOST: i32 = 0x0000_0008;
const ASFW_ANY: DWORD = 0xFFFF_FFFF;
const HWND_TOPMOST: HWND = -1isize as HWND;
const HWND_NOTOPMOST: HWND = -2isize as HWND;

#[derive(Default)]
struct FlashTracker {
    next_seq: u32,
    flashing: HashMap<usize, u32>,
}

impl FlashTracker {
    fn on_shell_event(&mut self, event: usize, hwnd: usize) {
        if hwnd == 0 {
            return;
        }
        match event {
            HSHELL_FLASH => {
                self.next_seq = self.next_seq.wrapping_add(1);
                if self.next_seq == 0 {
                    self.next_seq = 1;
                }
                if self.flashing.len() >= MAX_WINDOWS * 2 && !self.flashing.contains_key(&hwnd) {
                    self.flashing.clear();
                }
                self.flashing.insert(hwnd, self.next_seq);
            }
            HSHELL_WINDOWACTIVATED | HSHELL_RUDEAPPACTIVATED | HSHELL_REDRAW => {
                self.flashing.remove(&hwnd);
            }
            _ => {}
        }
    }

    fn clear_hwnd(&mut self, hwnd: usize) {
        if hwnd != 0 {
            self.flashing.remove(&hwnd);
        }
    }

    fn flash_seq(&self, hwnd: usize) -> u32 {
        self.flashing.get(&hwnd).copied().unwrap_or(0)
    }

    fn prune(&mut self, active_hwnds: &HashSet<usize>) {
        self.flashing.retain(|hwnd, _| active_hwnds.contains(hwnd));
    }
}

lazy_static::lazy_static! {
    static ref FLASH_TRACKER: Mutex<FlashTracker> = Mutex::new(FlashTracker::default());
}
static SHELLHOOK_MSG: AtomicU32 = AtomicU32::new(0);
static FLASH_LISTENER_START: Once = Once::new();

unsafe extern "system" fn shell_hook_wnd_proc(
    hwnd: HWND,
    msg: UINT,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    let shell_msg = SHELLHOOK_MSG.load(Ordering::Relaxed);
    if shell_msg != 0 && msg == shell_msg {
        if let Ok(mut tracker) = FLASH_TRACKER.lock() {
            tracker.on_shell_event(wparam, lparam as usize);
        }
        return 0;
    }
    winuser::DefWindowProcW(hwnd, msg, wparam, lparam)
}

fn ensure_flash_listener_started() {
    FLASH_LISTENER_START.call_once(|| {
        let _ = std::thread::Builder::new()
            .name("win-focus-flash".to_owned())
            .spawn(|| unsafe {
                let shellhook_name: Vec<u16> =
                    "SHELLHOOK".encode_utf16().chain(std::iter::once(0)).collect();
                let msg_id = winuser::RegisterWindowMessageW(shellhook_name.as_ptr());
                if msg_id == 0 {
                    return;
                }
                SHELLHOOK_MSG.store(msg_id, Ordering::Relaxed);

                let class_name: Vec<u16> = "RustDeskFocusShellHook"
                    .encode_utf16()
                    .chain(std::iter::once(0))
                    .collect();
                let hinstance = GetModuleHandleW(ptr::null());
                let wc = winuser::WNDCLASSW {
                    lpfnWndProc: Some(shell_hook_wnd_proc),
                    hInstance: hinstance,
                    lpszClassName: class_name.as_ptr(),
                    ..mem::zeroed()
                };
                winuser::RegisterClassW(&wc);

                let hwnd = winuser::CreateWindowExW(
                    winuser::WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
                    class_name.as_ptr(),
                    ptr::null(),
                    winuser::WS_OVERLAPPED,
                    0,
                    0,
                    0,
                    0,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    hinstance,
                    ptr::null_mut(),
                );
                if hwnd.is_null() {
                    return;
                }
                if RegisterShellHookWindow(hwnd) == FALSE {
                    winuser::DestroyWindow(hwnd);
                    return;
                }
                let mut msg: winuser::MSG = mem::zeroed();
                while winuser::GetMessageW(&mut msg, ptr::null_mut(), 0, 0) > 0 {
                    winuser::DispatchMessageW(&msg);
                }
                DeregisterShellHookWindow(hwnd);
                winuser::DestroyWindow(hwnd);
            });
    });
}

#[derive(Default)]
pub(crate) struct WindowSnapshots {
    last_snapshot: Option<Instant>,
    last_activation: Option<Instant>,
    last_tile: Option<Instant>,
    sent_icons: HashSet<String>,
}

impl WindowSnapshots {
    pub(crate) fn accept_request(&mut self) -> bool {
        if self
            .last_snapshot
            .is_some_and(|last| last.elapsed() < Duration::from_millis(750))
        {
            return false;
        }
        self.last_snapshot = Some(Instant::now());
        true
    }

    pub(crate) fn accept_activation(&mut self) -> bool {
        if self
            .last_activation
            .is_some_and(|last| last.elapsed() < Duration::from_millis(250))
        {
            return false;
        }
        self.last_activation = Some(Instant::now());
        true
    }

    pub(crate) fn accept_tile(&mut self) -> bool {
        if self
            .last_tile
            .is_some_and(|last| last.elapsed() < Duration::from_millis(250))
        {
            return false;
        }
        self.last_tile = Some(Instant::now());
        true
    }

    pub(crate) fn sent_icon_ids(&self) -> HashSet<String> {
        self.sent_icons.clone()
    }

    pub(crate) fn update_sent_icons(&mut self, snapshot: &RemoteWindowSnapshot) {
        let mut active = HashSet::with_capacity(snapshot.windows.len());
        for window in &snapshot.windows {
            if !window.icon_png.is_empty() || self.sent_icons.contains(&window.id) {
                active.insert(window.id.clone());
            }
        }
        self.sent_icons = active;
    }
}

struct SnapshotCollector<'a> {
    windows: Vec<RemoteAppWindow>,
    skip_icons: &'a HashSet<String>,
}

pub(crate) fn snapshot_for_connection(skip_icons: &HashSet<String>) -> RemoteWindowSnapshot {
    let mut collector = SnapshotCollector {
        windows: Vec::new(),
        skip_icons,
    };
    if super::windows_touch::on_default_input_desktop() {
        ensure_flash_listener_started();
        let fg = unsafe { winuser::GetForegroundWindow() } as usize;
        if let Ok(mut tracker) = FLASH_TRACKER.lock() {
            tracker.clear_hwnd(fg);
        }
        let result = unsafe {
            winuser::EnumWindows(
                Some(collect_window),
                (&mut collector as *mut SnapshotCollector<'_>) as LPARAM,
            )
        };
        if result == FALSE && collector.windows.len() < MAX_WINDOWS {
            hbb_common::throttled_log!(
                Duration::from_secs(5),
                warn,
                "Could not enumerate windows: {}",
                std::io::Error::last_os_error()
            );
        }
        let active_hwnds: HashSet<usize> = collector
            .windows
            .iter()
            .filter_map(|w| w.id.split_once(':')?.0.parse::<usize>().ok())
            .collect();
        if let Ok(mut tracker) = FLASH_TRACKER.lock() {
            tracker.prune(&active_hwnds);
            for window in &mut collector.windows {
                if let Some(hwnd) = window
                    .id
                    .split_once(':')
                    .and_then(|(h, _)| h.parse::<usize>().ok())
                {
                    window.flash_seq = tracker.flash_seq(hwnd);
                }
            }
        }
    }
    RemoteWindowSnapshot {
        windows: collector.windows,
        ..Default::default()
    }
}

struct Activation<'a> {
    handle: usize,
    id: &'a str,
}

pub(crate) fn activate(id: &str) {
    if id.len() > 31 {
        return;
    }
    let Some((handle, _)) = id.split_once(':') else {
        return;
    };
    let Ok(handle) = handle.parse::<usize>() else {
        return;
    };
    if !super::windows_touch::on_default_input_desktop() {
        return;
    }
    let mut request = Activation { handle, id };
    unsafe {
        // Only operate on top-level windows enumerated on this desktop.
        winuser::EnumWindows(
            Some(activate_window),
            (&mut request as *mut Activation<'_>) as LPARAM,
        );
    }
}

struct ThreadInputAttachment {
    from: DWORD,
    to: DWORD,
    attached: bool,
}

impl ThreadInputAttachment {
    unsafe fn attach(from: DWORD, to: DWORD) -> Self {
        let attached =
            from != 0 && to != 0 && from != to && AttachThreadInput(from, to, TRUE) != FALSE;
        Self { from, to, attached }
    }
}

impl Drop for ThreadInputAttachment {
    fn drop(&mut self) {
        if self.attached {
            unsafe {
                AttachThreadInput(self.from, self.to, FALSE);
            }
        }
    }
}

unsafe fn bring_window_to_foreground(window: HWND) {
    if winuser::IsIconic(window) != FALSE {
        winuser::ShowWindowAsync(window, winuser::SW_RESTORE);
    }
    if winuser::SetForegroundWindow(window) != FALSE && winuser::GetForegroundWindow() == window {
        return;
    }

    let cur_tid = GetCurrentThreadId();
    let fg = winuser::GetForegroundWindow();
    let fg_tid = if !fg.is_null() {
        winuser::GetWindowThreadProcessId(fg, ptr::null_mut())
    } else {
        0
    };
    let target_tid = winuser::GetWindowThreadProcessId(window, ptr::null_mut());
    {
        let _fg_guard = ThreadInputAttachment::attach(cur_tid, fg_tid);
        let _target_guard = if target_tid != fg_tid {
            ThreadInputAttachment::attach(cur_tid, target_tid)
        } else {
            ThreadInputAttachment {
                from: 0,
                to: 0,
                attached: false,
            }
        };
        AllowSetForegroundWindow(ASFW_ANY);
        BringWindowToTop(window);
        winuser::SetForegroundWindow(window);
    }

    if winuser::GetForegroundWindow() != window {
        SwitchToThisWindow(window, TRUE);
    }

    if winuser::GetForegroundWindow() != window {
        let flags = winuser::SWP_NOMOVE
            | winuser::SWP_NOSIZE
            | winuser::SWP_NOACTIVATE
            | winuser::SWP_ASYNCWINDOWPOS;
        let already_topmost =
            winuser::GetWindowLongW(window, winuser::GWL_EXSTYLE) & WS_EX_TOPMOST != 0;
        if already_topmost {
            winuser::SetWindowPos(window, winuser::HWND_TOP, 0, 0, 0, 0, flags);
        } else {
            winuser::SetWindowPos(window, HWND_TOPMOST, 0, 0, 0, 0, flags);
            winuser::SetWindowPos(window, HWND_NOTOPMOST, 0, 0, 0, 0, flags);
        }
    }
}

unsafe extern "system" fn activate_window(window: HWND, data: LPARAM) -> BOOL {
    let request = &*(data as *const Activation<'_>);
    if window as usize != request.handle {
        return TRUE;
    }
    if !window_info(window, None).is_some_and(|info| info.id == request.id) {
        return FALSE;
    }
    bring_window_to_foreground(window);
    if let Ok(mut tracker) = FLASH_TRACKER.lock() {
        tracker.clear_hwnd(window as usize);
    }
    FALSE
}

unsafe extern "system" fn collect_window(window: HWND, data: LPARAM) -> BOOL {
    let collector = &mut *(data as *mut SnapshotCollector<'_>);
    if let Some(info) = window_info(window, Some(collector.skip_icons)) {
        collector.windows.push(info);
    }
    if collector.windows.len() < MAX_WINDOWS {
        TRUE
    } else {
        FALSE
    }
}

unsafe fn window_info(
    window: HWND,
    skip_icons: Option<&HashSet<String>>,
) -> Option<RemoteAppWindow> {
    let minimized = winuser::IsIconic(window) != FALSE;
    if winuser::IsWindowVisible(window) == FALSE
        || window == winuser::GetShellWindow()
        || winuser::GetWindowLongW(window, winuser::GWL_EXSTYLE) & winuser::WS_EX_TOOLWINDOW as i32
            != 0
        || (!minimized
            && winuser::MonitorFromWindow(window, winuser::MONITOR_DEFAULTTONULL).is_null())
    {
        return None;
    }
    let mut cloaked = 0u32;
    if DwmGetWindowAttribute(
        window,
        CLOAKED,
        (&mut cloaked as *mut u32).cast(),
        mem::size_of_val(&cloaked) as DWORD,
    ) >= 0
        && cloaked != 0
    {
        return None;
    }
    let mut title = [0u16; 256];
    let length = winuser::GetWindowTextW(window, title.as_mut_ptr(), title.len() as i32);
    if length <= 0 {
        return None;
    }

    let (x, y, width, height) = if minimized {
        (0, 0, 0, 0)
    } else {
        let mut bounds: RECT = mem::zeroed();
        if DwmGetWindowAttribute(
            window,
            EXTENDED_FRAME_BOUNDS,
            (&mut bounds as *mut RECT).cast(),
            mem::size_of_val(&bounds) as DWORD,
        ) < 0
            && winuser::GetWindowRect(window, &mut bounds) == FALSE
        {
            return None;
        }
        let width = u32::try_from(i64::from(bounds.right) - i64::from(bounds.left)).ok()?;
        let height = u32::try_from(i64::from(bounds.bottom) - i64::from(bounds.top)).ok()?;
        if width == 0 || height == 0 {
            return None;
        }
        (bounds.left, bounds.top, width, height)
    };
    let mut pid = 0;
    if winuser::GetWindowThreadProcessId(window, &mut pid) == 0 {
        return None;
    }
    let id = format!("{}:{pid}", window as usize);
    let (app, exe_path) = process_info(pid);
    let icon_png = match skip_icons {
        Some(skip) if !skip.contains(&id) => {
            extract_window_icon_png(window, exe_path.as_deref()).into()
        }
        _ => Default::default(),
    };
    Some(RemoteAppWindow {
        id,
        title: String::from_utf16_lossy(&title[..length as usize]),
        app,
        x,
        y,
        width,
        height,
        minimized,
        icon_png,
        ..Default::default()
    })
}

unsafe fn process_info(pid: DWORD) -> (String, Option<Vec<u16>>) {
    let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if process.is_null() {
        return (String::new(), None);
    }
    let mut path = [0u16; 1024];
    let mut length = path.len() as DWORD;
    let found = QueryFullProcessImageNameW(process, 0, path.as_mut_ptr(), &mut length);
    CloseHandle(process);
    if found == FALSE || length == 0 {
        return (String::new(), None);
    }
    let slice = &path[..length as usize];
    let path_str = String::from_utf16_lossy(slice);
    let name = Path::new(&path_str)
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or_default()
        .to_owned();
    let mut wide = Vec::with_capacity(slice.len() + 1);
    wide.extend_from_slice(slice);
    wide.push(0);
    (name, Some(wide))
}

struct WindowIcon {
    handle: HICON,
    owned: bool,
}

impl Drop for WindowIcon {
    fn drop(&mut self) {
        if self.owned && !self.handle.is_null() {
            unsafe {
                winuser::DestroyIcon(self.handle);
            }
        }
    }
}

unsafe fn get_class_icon(window: HWND, index: i32) -> HICON {
    #[cfg(target_pointer_width = "64")]
    let raw = winuser::GetClassLongPtrW(window, index) as usize;
    #[cfg(target_pointer_width = "32")]
    let raw = winuser::GetClassLongW(window, index) as usize;
    raw as HICON
}

unsafe fn resolve_window_icon(window: HWND, exe_path: Option<&[u16]>) -> Option<WindowIcon> {
    for icon_kind in [ICON_BIG_KIND, ICON_SMALL2_KIND, ICON_SMALL_KIND] {
        let mut result: DWORD_PTR = 0;
        let ok = winuser::SendMessageTimeoutW(
            window,
            winuser::WM_GETICON,
            icon_kind,
            0,
            winuser::SMTO_ABORTIFHUNG | winuser::SMTO_BLOCK,
            ICON_QUERY_TIMEOUT_MS,
            &mut result,
        );
        if ok != 0 && result != 0 {
            return Some(WindowIcon {
                handle: result as HICON,
                owned: false,
            });
        }
    }
    for index in [GCL_ICON_BIG, GCL_ICON_SMALL] {
        let handle = get_class_icon(window, index);
        if !handle.is_null() {
            return Some(WindowIcon {
                handle,
                owned: false,
            });
        }
    }
    if let Some(path) = exe_path {
        let mut large: HICON = ptr::null_mut();
        let count = ExtractIconExW(path.as_ptr(), 0, &mut large, ptr::null_mut(), 1);
        if count > 0 && !large.is_null() {
            return Some(WindowIcon {
                handle: large,
                owned: true,
            });
        }
    }
    None
}

unsafe fn draw_icon_dib(
    mem_dc: HDC,
    icon: HICON,
    size: u32,
    fill_byte: u8,
    flags: UINT,
) -> Option<Vec<u8>> {
    let mut bmi: BITMAPINFO = mem::zeroed();
    bmi.bmiHeader = BITMAPINFOHEADER {
        biSize: mem::size_of::<BITMAPINFOHEADER>() as DWORD,
        biWidth: size as i32,
        biHeight: -(size as i32),
        biPlanes: 1,
        biBitCount: 32,
        biCompression: BI_RGB,
        ..mem::zeroed()
    };
    let mut bits = ptr::null_mut();
    let bmp = CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &mut bits, ptr::null_mut(), 0);
    if bmp.is_null() || bits.is_null() {
        if !bmp.is_null() {
            DeleteObject(bmp as _);
        }
        return None;
    }
    let byte_len = (size as usize).checked_mul(size as usize)?.checked_mul(4)?;
    ptr::write_bytes(bits as *mut u8, fill_byte, byte_len);
    let prev = SelectObject(mem_dc, bmp as _);
    let ok = winuser::DrawIconEx(
        mem_dc,
        0,
        0,
        icon,
        size as i32,
        size as i32,
        0,
        ptr::null_mut(),
        flags,
    );
    let pixels = if ok != FALSE {
        Some(std::slice::from_raw_parts(bits as *const u8, byte_len).to_vec())
    } else {
        None
    };
    SelectObject(mem_dc, prev);
    DeleteObject(bmp as _);
    pixels
}

fn bgra_icon_to_rgba(color_bgra: &[u8], mask_bgra: Option<&[u8]>) -> Option<Vec<u8>> {
    if color_bgra.is_empty() || color_bgra.len() % 4 != 0 {
        return None;
    }
    if let Some(mask) = mask_bgra {
        if mask.len() != color_bgra.len() {
            return None;
        }
    }
    let mut rgba = vec![0u8; color_bgra.len()];
    let mut any_visible = false;
    match mask_bgra {
        Some(mask) => {
            for (i, px) in color_bgra.chunks_exact(4).enumerate() {
                let m = &mask[i * 4..i * 4 + 4];
                if m[0] == 0 && m[1] == 0 && m[2] == 0 {
                    rgba[i * 4] = px[2];
                    rgba[i * 4 + 1] = px[1];
                    rgba[i * 4 + 2] = px[0];
                    rgba[i * 4 + 3] = 255;
                    any_visible = true;
                }
            }
        }
        None => {
            for (i, px) in color_bgra.chunks_exact(4).enumerate() {
                let a = px[3];
                if a == 0 {
                    continue;
                }
                any_visible = true;
                let (r, g, b) = if a == 255 {
                    (px[2], px[1], px[0])
                } else {
                    let a16 = u16::from(a);
                    let unpremul = |c: u8| -> u8 {
                        ((u16::from(c) * 255 + a16 / 2) / a16).min(255) as u8
                    };
                    (unpremul(px[2]), unpremul(px[1]), unpremul(px[0]))
                };
                rgba[i * 4] = r;
                rgba[i * 4 + 1] = g;
                rgba[i * 4 + 2] = b;
                rgba[i * 4 + 3] = a;
            }
        }
    }
    any_visible.then_some(rgba)
}

unsafe fn extract_window_icon_png(window: HWND, exe_path: Option<&[u16]>) -> Vec<u8> {
    let Some(icon) = resolve_window_icon(window, exe_path) else {
        return Vec::new();
    };
    let screen_dc = winuser::GetDC(ptr::null_mut());
    let mem_dc = CreateCompatibleDC(screen_dc);
    if !screen_dc.is_null() {
        winuser::ReleaseDC(ptr::null_mut(), screen_dc);
    }
    if mem_dc.is_null() {
        return Vec::new();
    }
    let color_bgra = draw_icon_dib(mem_dc, icon.handle, ICON_SIZE, 0x00, DI_NORMAL);
    let rgba = match color_bgra {
        Some(color) => {
            if color.chunks_exact(4).all(|px| px[3] == 0) {
                let mask = draw_icon_dib(mem_dc, icon.handle, ICON_SIZE, 0xFF, DI_MASK);
                mask.and_then(|m| bgra_icon_to_rgba(&color, Some(&m)))
            } else {
                bgra_icon_to_rgba(&color, None)
            }
        }
        None => None,
    };
    DeleteDC(mem_dc);
    let Some(rgba) = rgba else {
        return Vec::new();
    };
    let mut png = Vec::new();
    if repng::encode(&mut png, ICON_SIZE, ICON_SIZE, &rgba).is_ok()
        && png.len() <= MAX_ICON_PNG_BYTES
    {
        png
    } else {
        Vec::new()
    }
}

const MAX_TILE_WINDOWS: usize = 16;

struct TileTarget {
    id: String,
    handle: usize,
    hwnd: Option<HWND>,
    visible: RECT,
    frame: RECT,
}

fn pack_rows(
    work_area: (i32, i32, u32, u32),
    order: &[usize],
    sizes: &[(u32, u32)],
) -> Option<Vec<(i32, i32)>> {
    let (work_x, work_y, work_w, work_h) = work_area;
    if work_w == 0 || work_h == 0 || order.len() != sizes.len() {
        return None;
    }
    let work_right = i64::from(work_x) + i64::from(work_w);
    let work_bottom = i64::from(work_y) + i64::from(work_h);
    let mut positions = vec![(0i32, 0i32); sizes.len()];
    let mut cursor_x = i64::from(work_x);
    let mut cursor_y = i64::from(work_y);
    let mut row_h: i64 = 0;

    for &idx in order {
        let (w, h) = sizes[idx];
        if w == 0 || h == 0 || w > work_w || h > work_h {
            return None;
        }
        let w64 = i64::from(w);
        let h64 = i64::from(h);
        if cursor_x > i64::from(work_x) && cursor_x + w64 > work_right {
            cursor_x = i64::from(work_x);
            cursor_y += row_h;
            row_h = 0;
        }
        if cursor_x + w64 > work_right || cursor_y + h64 > work_bottom {
            return None;
        }
        positions[idx] = (i32::try_from(cursor_x).ok()?, i32::try_from(cursor_y).ok()?);
        cursor_x += w64;
        if h64 > row_h {
            row_h = h64;
        }
    }
    Some(positions)
}

pub(crate) fn compute_tile_positions(
    work_area: (i32, i32, u32, u32),
    sizes: &[(u32, u32)],
) -> Option<Vec<(i32, i32)>> {
    if sizes.len() < 2 {
        return None;
    }
    let natural: Vec<usize> = (0..sizes.len()).collect();
    if let Some(pos) = pack_rows(work_area, &natural, sizes) {
        return Some(pos);
    }
    let mut by_height = natural;
    by_height.sort_by(|&a, &b| sizes[b].1.cmp(&sizes[a].1).then(sizes[b].0.cmp(&sizes[a].0)));
    pack_rows(work_area, &by_height, sizes)
}

unsafe extern "system" fn collect_tile_targets(window: HWND, data: LPARAM) -> BOOL {
    let targets = &mut *(data as *mut Vec<TileTarget>);
    let handle = window as usize;
    for target in targets.iter_mut() {
        if target.hwnd.is_some() || target.handle != handle {
            continue;
        }
        let Some(info) = window_info(window, None) else {
            continue;
        };
        if info.id != target.id || info.minimized {
            continue;
        }
        let mut frame: RECT = mem::zeroed();
        if winuser::GetWindowRect(window, &mut frame) == FALSE {
            continue;
        }
        target.hwnd = Some(window);
        target.visible = RECT {
            left: info.x,
            top: info.y,
            right: info.x.saturating_add(info.width as i32),
            bottom: info.y.saturating_add(info.height as i32),
        };
        target.frame = frame;
    }
    if targets.iter().all(|t| t.hwnd.is_some()) {
        FALSE
    } else {
        TRUE
    }
}

unsafe fn monitor_work_area(display_rect: (i32, i32, u32, u32)) -> (i32, i32, u32, u32) {
    let (dx, dy, dw, dh) = display_rect;
    let rect = RECT {
        left: dx,
        top: dy,
        right: dx.saturating_add(dw as i32),
        bottom: dy.saturating_add(dh as i32),
    };
    let monitor = winuser::MonitorFromRect(&rect, winuser::MONITOR_DEFAULTTONEAREST);
    if !monitor.is_null() {
        let mut info: winuser::MONITORINFO = mem::zeroed();
        info.cbSize = mem::size_of::<winuser::MONITORINFO>() as DWORD;
        if winuser::GetMonitorInfoW(monitor, &mut info) != FALSE {
            let work = info.rcWork;
            if let (Ok(w), Ok(h)) = (
                u32::try_from(i64::from(work.right) - i64::from(work.left)),
                u32::try_from(i64::from(work.bottom) - i64::from(work.top)),
            ) {
                if w > 0 && h > 0 {
                    return (work.left, work.top, w, h);
                }
            }
        }
    }
    display_rect
}

pub(crate) fn tile(ids: &[String], display_rect: (i32, i32, u32, u32)) -> bool {
    if !super::windows_touch::on_default_input_desktop() {
        return false;
    }
    let mut seen = HashSet::new();
    let mut targets = Vec::new();
    for id in ids.iter().take(MAX_TILE_WINDOWS) {
        if id.len() > 31 || !seen.insert(id.as_str()) {
            continue;
        }
        let Some((handle, _)) = id.split_once(':') else {
            continue;
        };
        let Ok(handle) = handle.parse::<usize>() else {
            continue;
        };
        targets.push(TileTarget {
            id: id.clone(),
            handle,
            hwnd: None,
            visible: unsafe { mem::zeroed() },
            frame: unsafe { mem::zeroed() },
        });
    }
    if targets.len() < 2 {
        return false;
    }
    unsafe {
        winuser::EnumWindows(
            Some(collect_tile_targets),
            (&mut targets as *mut Vec<TileTarget>) as LPARAM,
        );
    }
    let active: Vec<TileTarget> = targets.into_iter().filter(|t| t.hwnd.is_some()).collect();
    if active.len() < 2 {
        return false;
    }
    let sizes: Vec<(u32, u32)> = active
        .iter()
        .filter_map(|t| {
            let w = u32::try_from(i64::from(t.visible.right) - i64::from(t.visible.left)).ok()?;
            let h = u32::try_from(i64::from(t.visible.bottom) - i64::from(t.visible.top)).ok()?;
            Some((w, h))
        })
        .collect();
    if sizes.len() != active.len() {
        return false;
    }
    let work_area = unsafe { monitor_work_area(display_rect) };
    let Some(positions) = compute_tile_positions(work_area, &sizes) else {
        return false;
    };
    let mut moved = false;
    for (target, (target_x, target_y)) in active.iter().zip(positions.into_iter()) {
        if (target.visible.left - target_x).abs() <= 2
            && (target.visible.top - target_y).abs() <= 2
        {
            continue;
        }
        let Some(hwnd) = target.hwnd else {
            continue;
        };
        let margin_left = target.visible.left.saturating_sub(target.frame.left);
        let margin_top = target.visible.top.saturating_sub(target.frame.top);
        let win_x = target_x.saturating_sub(margin_left);
        let win_y = target_y.saturating_sub(margin_top);
        let ok = unsafe {
            winuser::SetWindowPos(
                hwnd,
                ptr::null_mut(),
                win_x,
                win_y,
                0,
                0,
                winuser::SWP_NOSIZE
                    | winuser::SWP_NOZORDER
                    | winuser::SWP_NOACTIVATE
                    | winuser::SWP_ASYNCWINDOWPOS,
            )
        };
        if ok != FALSE {
            moved = true;
        }
    }
    moved
}

#[cfg(test)]
mod tests {
    use super::{
        bgra_icon_to_rgba, compute_tile_positions, FlashTracker, WindowSnapshots, HSHELL_FLASH,
        HSHELL_REDRAW, HSHELL_RUDEAPPACTIVATED, HSHELL_WINDOWACTIVATED,
    };
    use base::message_proto::{RemoteAppWindow, RemoteWindowSnapshot};
    use std::collections::HashSet;

    #[test]
    fn tiles_side_by_side_and_wraps_rows() {
        let positions =
            compute_tile_positions((0, 0, 1920, 1040), &[(900, 600), (900, 600)]).unwrap();
        assert_eq!(positions, vec![(0, 0), (900, 0)]);

        let wrapped = compute_tile_positions(
            (0, 0, 1920, 1040),
            &[(1000, 500), (1000, 500)],
        )
        .unwrap();
        assert_eq!(wrapped, vec![(0, 0), (0, 500)]);
    }

    #[test]
    fn skips_tiling_when_windows_overflow_work_area() {
        assert_eq!(
            compute_tile_positions((0, 0, 1920, 1040), &[(1200, 800), (1200, 800)]),
            None
        );
        assert_eq!(
            compute_tile_positions((0, 0, 1920, 1040), &[(2000, 500), (400, 400)]),
            None
        );
    }

    #[test]
    fn converts_premultiplied_and_masked_bgra_icons() {
        // 32-bit premultiplied pixel (B=20, G=40, R=100, A=128) + transparent pixel
        let alpha_rgba = bgra_icon_to_rgba(&[20, 40, 100, 128, 0, 0, 0, 0], None).unwrap();
        assert_eq!(&alpha_rgba[0..4], &[199, 80, 40, 128]);
        assert_eq!(&alpha_rgba[4..8], &[0, 0, 0, 0]);

        // Legacy masked icon: first pixel opaque (black mask), second transparent (white mask)
        let masked_rgba = bgra_icon_to_rgba(
            &[10, 20, 30, 0, 99, 99, 99, 0],
            Some(&[0, 0, 0, 255, 255, 255, 255, 255]),
        )
        .unwrap();
        assert_eq!(&masked_rgba[0..4], &[30, 20, 10, 255]);
        assert_eq!(&masked_rgba[4..8], &[0, 0, 0, 0]);

        // Fully transparent icon returns None
        assert_eq!(bgra_icon_to_rgba(&[0, 0, 0, 0], None), None);
    }

    #[test]
    fn tracks_and_prunes_sent_window_icons() {
        let mut tracker = WindowSnapshots::default();
        let snap1 = RemoteWindowSnapshot {
            windows: vec![
                RemoteAppWindow {
                    id: "1:10".into(),
                    icon_png: vec![1, 2, 3].into(),
                    ..Default::default()
                },
                RemoteAppWindow {
                    id: "2:20".into(),
                    ..Default::default()
                },
            ],
            ..Default::default()
        };
        tracker.update_sent_icons(&snap1);
        assert!(tracker.sent_icon_ids().contains("1:10"));
        assert!(!tracker.sent_icon_ids().contains("2:20"));

        let snap2 = RemoteWindowSnapshot {
            windows: vec![RemoteAppWindow {
                id: "1:10".into(),
                ..Default::default()
            }],
            ..Default::default()
        };
        tracker.update_sent_icons(&snap2);
        assert!(tracker.sent_icon_ids().contains("1:10"));

        let snap3 = RemoteWindowSnapshot::default();
        tracker.update_sent_icons(&snap3);
        assert!(tracker.sent_icon_ids().is_empty());
    }

    #[test]
    fn tracks_and_clears_shell_flash_events() {
        let mut tracker = FlashTracker::default();
        assert_eq!(tracker.flash_seq(100), 0);

        tracker.on_shell_event(HSHELL_FLASH, 100);
        let first = tracker.flash_seq(100);
        assert!(first > 0);

        tracker.on_shell_event(HSHELL_FLASH, 100);
        assert!(tracker.flash_seq(100) > first);

        tracker.on_shell_event(HSHELL_WINDOWACTIVATED, 100);
        assert_eq!(tracker.flash_seq(100), 0);

        tracker.on_shell_event(HSHELL_FLASH, 200);
        assert!(tracker.flash_seq(200) > 0);
        tracker.on_shell_event(HSHELL_RUDEAPPACTIVATED, 200);
        assert_eq!(tracker.flash_seq(200), 0);

        tracker.on_shell_event(HSHELL_FLASH, 300);
        tracker.on_shell_event(HSHELL_REDRAW, 300);
        assert_eq!(tracker.flash_seq(300), 0);

        tracker.on_shell_event(HSHELL_FLASH, 400);
        tracker.prune(&HashSet::from([500usize]));
        assert_eq!(tracker.flash_seq(400), 0);
    }
}

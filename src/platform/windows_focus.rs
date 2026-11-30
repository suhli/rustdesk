use base::message_proto::{RemoteAppWindow, RemoteWindowSnapshot};
use std::{
    collections::HashSet,
    mem,
    path::Path,
    ptr,
    time::{Duration, Instant},
};
use winapi::{
    shared::{
        minwindef::{BOOL, DWORD, FALSE, LPARAM, TRUE},
        ntdef::HRESULT,
        windef::{HWND, RECT},
    },
    um::{
        handleapi::CloseHandle, processthreadsapi::OpenProcess,
        winbase::QueryFullProcessImageNameW, winnt::PROCESS_QUERY_LIMITED_INFORMATION, winuser,
    },
};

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

#[derive(Default)]
pub(crate) struct WindowSnapshots {
    last_snapshot: Option<Instant>,
    last_activation: Option<Instant>,
    last_tile: Option<Instant>,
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
}

pub(crate) fn snapshot() -> RemoteWindowSnapshot {
    let mut windows = Vec::new();
    if super::windows_touch::on_default_input_desktop() {
        let result = unsafe {
            winuser::EnumWindows(
                Some(collect_window),
                (&mut windows as *mut Vec<RemoteAppWindow>) as LPARAM,
            )
        };
        if result == FALSE && windows.len() < MAX_WINDOWS {
            hbb_common::throttled_log!(
                Duration::from_secs(5),
                warn,
                "Could not enumerate windows: {}",
                std::io::Error::last_os_error()
            );
        }
    }
    RemoteWindowSnapshot {
        windows,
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

unsafe extern "system" fn activate_window(window: HWND, data: LPARAM) -> BOOL {
    let request = &*(data as *const Activation<'_>);
    if window as usize != request.handle {
        return TRUE;
    }
    if !window_info(window).is_some_and(|info| info.id == request.id) {
        return FALSE;
    }
    if winuser::IsIconic(window) != FALSE
        && winuser::ShowWindowAsync(window, winuser::SW_RESTORE) == FALSE
    {
        hbb_common::log::trace!("Could not restore the selected remote window");
        return FALSE;
    }
    if winuser::SetForegroundWindow(window) == FALSE {
        let raised = winuser::SetWindowPos(
            window,
            winuser::HWND_TOP,
            0,
            0,
            0,
            0,
            winuser::SWP_NOMOVE
                | winuser::SWP_NOSIZE
                | winuser::SWP_NOACTIVATE
                | winuser::SWP_ASYNCWINDOWPOS,
        );
        hbb_common::log::trace!(
            "Windows did not grant foreground focus to the selected window (raise requested: {})",
            raised != FALSE
        );
    }
    FALSE
}

unsafe extern "system" fn collect_window(window: HWND, data: LPARAM) -> BOOL {
    let windows = &mut *(data as *mut Vec<RemoteAppWindow>);
    if let Some(info) = window_info(window) {
        windows.push(info);
    }
    if windows.len() < MAX_WINDOWS {
        TRUE
    } else {
        FALSE
    }
}

unsafe fn window_info(window: HWND) -> Option<RemoteAppWindow> {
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
    Some(RemoteAppWindow {
        id: format!("{}:{pid}", window as usize),
        title: String::from_utf16_lossy(&title[..length as usize]),
        app: process_name(pid),
        x,
        y,
        width,
        height,
        minimized,
        ..Default::default()
    })
}

unsafe fn process_name(pid: DWORD) -> String {
    let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if process.is_null() {
        return String::new();
    }
    let mut path = [0u16; 1024];
    let mut length = path.len() as DWORD;
    let found = QueryFullProcessImageNameW(process, 0, path.as_mut_ptr(), &mut length);
    CloseHandle(process);
    if found == FALSE {
        return String::new();
    }
    let path = String::from_utf16_lossy(&path[..length as usize]);
    Path::new(&path)
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or_default()
        .to_owned()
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
        let Some(info) = window_info(window) else {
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
    use super::compute_tile_positions;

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
}

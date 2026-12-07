#include "win32_taskbar.h"

#include <windows.h>
#include <shobjidl.h>
#include <propsys.h>
#include <objbase.h>

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <cstdint>
#include <cstring>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

namespace {

// PKEY_AppUserModel_ID: {9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3}, 5
constexpr PROPERTYKEY kPkeyAppUserModelId = {
    {0x9F4C2855,
     0x9F79,
     0x4B39,
     {0xA8, 0xD0, 0xE1, 0xD4, 0x2D, 0xE1, 0xD5, 0xF3}},
    5};

struct CustomWindowIcons {
  HICON custom_icon = nullptr;
  HICON orig_big_icon = nullptr;
  HICON orig_small_icon = nullptr;
};

std::unordered_map<HWND, CustomWindowIcons>& WindowIconRegistry() {
  static auto* registry = new std::unordered_map<HWND, CustomWindowIcons>();
  return *registry;
}

void PruneDeadWindows() {
  auto& registry = WindowIconRegistry();
  for (auto it = registry.begin(); it != registry.end();) {
    if (!IsWindow(it->first)) {
      if (it->second.custom_icon) {
        DestroyIcon(it->second.custom_icon);
      }
      it = registry.erase(it);
    } else {
      ++it;
    }
  }
}

HWND ResolveTopLevelHwnd(HWND view_hwnd) {
  if (!view_hwnd || !IsWindow(view_hwnd)) {
    return nullptr;
  }
  HWND root = GetAncestor(view_hwnd, GA_ROOT);
  return (root && IsWindow(root)) ? root : view_hwnd;
}

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) {
    return {};
  }
  const int len = MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (len <= 0) {
    return {};
  }
  std::wstring wide(static_cast<size_t>(len), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                      wide.data(), len);
  return wide;
}

bool SetWindowAppUserModelId(HWND hwnd, const std::string& app_id_utf8) {
  IPropertyStore* store = nullptr;
  HRESULT hr = SHGetPropertyStoreForWindow(hwnd, IID_PPV_ARGS(&store));
  if (FAILED(hr) || !store) {
    return false;
  }

  PROPVARIANT pv;
  PropVariantInit(&pv);
  if (!app_id_utf8.empty()) {
    std::wstring wide = Utf8ToWide(app_id_utf8);
    if (wide.size() > 128) {
      wide.resize(128);
    }
    if (!wide.empty()) {
      const size_t bytes = (wide.size() + 1) * sizeof(wchar_t);
      wchar_t* buffer = static_cast<wchar_t*>(CoTaskMemAlloc(bytes));
      if (!buffer) {
        store->Release();
        return false;
      }
      std::memcpy(buffer, wide.c_str(), bytes);
      pv.vt = VT_LPWSTR;
      pv.pwszVal = buffer;
    }
  }

  hr = store->SetValue(kPkeyAppUserModelId, pv);
  PropVariantClear(&pv);
  if (SUCCEEDED(hr)) {
    hr = store->Commit();
  }
  store->Release();
  return SUCCEEDED(hr);
}

HICON CreateIconFromRgba(const std::vector<uint8_t>& rgba, int width,
                         int height) {
  if (width <= 0 || height <= 0 || width > 256 || height > 256) {
    return nullptr;
  }
  const size_t expected =
      static_cast<size_t>(width) * static_cast<size_t>(height) * 4;
  if (rgba.size() != expected) {
    return nullptr;
  }

  BITMAPV5HEADER bi = {};
  bi.bV5Size = sizeof(BITMAPV5HEADER);
  bi.bV5Width = width;
  bi.bV5Height = -height;
  bi.bV5Planes = 1;
  bi.bV5BitCount = 32;
  bi.bV5Compression = BI_BITFIELDS;
  bi.bV5RedMask = 0x00FF0000;
  bi.bV5GreenMask = 0x0000FF00;
  bi.bV5BlueMask = 0x000000FF;
  bi.bV5AlphaMask = 0xFF000000;

  HDC screen_dc = GetDC(nullptr);
  void* bits = nullptr;
  HBITMAP color_bmp = CreateDIBSection(
      screen_dc, reinterpret_cast<BITMAPINFO*>(&bi), DIB_RGB_COLORS, &bits,
      nullptr, 0);
  if (screen_dc) {
    ReleaseDC(nullptr, screen_dc);
  }
  if (!color_bmp || !bits) {
    if (color_bmp) {
      DeleteObject(color_bmp);
    }
    return nullptr;
  }

  uint8_t* dst = static_cast<uint8_t*>(bits);
  const size_t pixel_count =
      static_cast<size_t>(width) * static_cast<size_t>(height);
  for (size_t i = 0; i < pixel_count; ++i) {
    dst[i * 4 + 0] = rgba[i * 4 + 2];
    dst[i * 4 + 1] = rgba[i * 4 + 1];
    dst[i * 4 + 2] = rgba[i * 4 + 0];
    dst[i * 4 + 3] = rgba[i * 4 + 3];
  }

  HBITMAP mask_bmp = CreateBitmap(width, height, 1, 1, nullptr);
  if (!mask_bmp) {
    DeleteObject(color_bmp);
    return nullptr;
  }

  ICONINFO ii = {};
  ii.fIcon = TRUE;
  ii.hbmMask = mask_bmp;
  ii.hbmColor = color_bmp;
  HICON icon = CreateIconIndirect(&ii);
  DeleteObject(color_bmp);
  DeleteObject(mask_bmp);
  return icon;
}

void SetWindowFlash(HWND hwnd, bool active) {
  if (active && GetForegroundWindow() == hwnd) {
    return;
  }
  FLASHWINFO fw = {};
  fw.cbSize = sizeof(FLASHWINFO);
  fw.hwnd = hwnd;
  fw.dwFlags = active ? (FLASHW_TRAY | FLASHW_TIMERNOFG) : FLASHW_STOP;
  fw.uCount = active ? 3 : 0;
  fw.dwTimeout = 0;
  FlashWindowEx(&fw);
}

void RestoreWindowIcon(HWND hwnd) {
  auto& registry = WindowIconRegistry();
  auto it = registry.find(hwnd);
  if (it == registry.end()) {
    return;
  }
  HICON old_custom = it->second.custom_icon;
  HICON orig_big = it->second.orig_big_icon;
  HICON orig_small = it->second.orig_small_icon;
  registry.erase(it);

  SendMessageW(hwnd, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(orig_big));
  SendMessageW(hwnd, WM_SETICON, ICON_SMALL,
               reinterpret_cast<LPARAM>(orig_small));
  if (old_custom) {
    DestroyIcon(old_custom);
  }
}

void ApplyWindowIcon(HWND hwnd, HICON new_icon) {
  auto& registry = WindowIconRegistry();
  auto it = registry.find(hwnd);
  HICON old_custom = nullptr;
  if (it == registry.end()) {
    CustomWindowIcons entry;
    entry.orig_big_icon =
        reinterpret_cast<HICON>(SendMessageW(hwnd, WM_GETICON, ICON_BIG, 0));
    entry.orig_small_icon =
        reinterpret_cast<HICON>(SendMessageW(hwnd, WM_GETICON, ICON_SMALL, 0));
    entry.custom_icon = new_icon;
    registry.emplace(hwnd, entry);
  } else {
    old_custom = it->second.custom_icon;
    it->second.custom_icon = new_icon;
  }

  SendMessageW(hwnd, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(new_icon));
  SendMessageW(hwnd, WM_SETICON, ICON_SMALL,
               reinterpret_cast<LPARAM>(new_icon));
  if (old_custom) {
    DestroyIcon(old_custom);
  }
}

}  // namespace

void Win32Taskbar::RegisterMethodChannel(
    flutter::FlutterViewController* controller) {
  if (!controller || !controller->engine() || !controller->view()) {
    return;
  }
  HWND view_hwnd = controller->view()->GetNativeWindow();
  flutter::MethodChannel<> channel(
      controller->engine()->messenger(),
      "org.rustdesk.rustdesk/window_taskbar",
      &flutter::StandardMethodCodec::GetInstance());

  channel.SetMethodCallHandler(
      [view_hwnd](const flutter::MethodCall<>& call,
                  std::unique_ptr<flutter::MethodResult<>> result) {
        PruneDeadWindows();
        HWND hwnd = ResolveTopLevelHwnd(view_hwnd);
        if (!hwnd) {
          result->Success(false);
          return;
        }

        if (call.method_name() == "setFocusPresentation") {
          std::string app_id;
          int width = 0;
          int height = 0;
          const std::vector<uint8_t>* rgba = nullptr;

          if (call.arguments()) {
            if (const auto* map =
                    std::get_if<flutter::EncodableMap>(call.arguments())) {
              auto app_it = map->find(flutter::EncodableValue("appId"));
              if (app_it != map->end()) {
                if (const auto* s = std::get_if<std::string>(&app_it->second)) {
                  app_id = *s;
                }
              }
              auto w_it = map->find(flutter::EncodableValue("width"));
              if (w_it != map->end()) {
                if (const auto* v32 = std::get_if<int32_t>(&w_it->second)) {
                  width = *v32;
                } else if (const auto* v64 =
                               std::get_if<int64_t>(&w_it->second)) {
                  width = static_cast<int>(*v64);
                }
              }
              auto h_it = map->find(flutter::EncodableValue("height"));
              if (h_it != map->end()) {
                if (const auto* v32 = std::get_if<int32_t>(&h_it->second)) {
                  height = *v32;
                } else if (const auto* v64 =
                               std::get_if<int64_t>(&h_it->second)) {
                  height = static_cast<int>(*v64);
                }
              }
              auto rgba_it = map->find(flutter::EncodableValue("rgba"));
              if (rgba_it != map->end()) {
                rgba = std::get_if<std::vector<uint8_t>>(&rgba_it->second);
              }
            }
          }

          if (rgba && !rgba->empty()) {
            HICON icon = CreateIconFromRgba(*rgba, width, height);
            if (icon) {
              ApplyWindowIcon(hwnd, icon);
            } else {
              RestoreWindowIcon(hwnd);
            }
          } else {
            RestoreWindowIcon(hwnd);
          }

          SetWindowAppUserModelId(hwnd, app_id);
          result->Success(true);
          return;
        }

        if (call.method_name() == "flashFocusWindow") {
          bool active = false;
          if (call.arguments()) {
            if (const auto* map =
                    std::get_if<flutter::EncodableMap>(call.arguments())) {
              auto it = map->find(flutter::EncodableValue("active"));
              if (it != map->end()) {
                if (const auto* b = std::get_if<bool>(&it->second)) {
                  active = *b;
                }
              }
            }
          }
          SetWindowFlash(hwnd, active);
          result->Success(true);
          return;
        }

        if (call.method_name() == "clearFocusPresentation") {
          SetWindowFlash(hwnd, false);
          RestoreWindowIcon(hwnd);
          SetWindowAppUserModelId(hwnd, "");
          result->Success(true);
          return;
        }

        result->NotImplemented();
      });
}

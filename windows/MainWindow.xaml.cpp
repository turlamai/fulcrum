#include "pch.h"
#include "MainWindow.xaml.h"
#include "Autostart.h"
#if __has_include("MainWindow.g.cpp")
#include "MainWindow.g.cpp"
#endif
#include "GeneratedBackend.hpp"
#include "GeneratedI18n.hpp"
#include "FsWatchHost.h"
#include "SettingsWindow.xaml.h"
#include "WindowCommands.h"
#include "WindowsInstance.h"

#include <shellapi.h>
#include <filesystem>

#include <cstdio>
#include <commctrl.h>
#include <shellscalingapi.h>
#include <cstring>
#include <map>
#include <winrt/Microsoft.UI.Xaml.Media.Imaging.h>
// Documents::Run — the highlight inlines (WinUI 3 puts Run in Documents).
#include <winrt/Microsoft.UI.Xaml.Documents.h>
#pragma comment(lib, "comctl32.lib")
// The IME composition guard reads the thread's IMM32 context.
#pragma comment(lib, "imm32.lib")
// DrawIconEx/CreateDIBSection/CreateCompatibleDC live in GDI32.
#pragma comment(lib, "Gdi32.lib")
#pragma comment(lib, "Shcore.lib")

#include <fstream>
#include <iterator>
#include <map>
#include <optional>

namespace winrt::RivetHost::implementation {
namespace {

constexpr UINT kTrayCallbackMessage = WM_APP + 1;
constexpr UINT kTrayIconId = 0xF11D;
constexpr int kTrayMenuOpen = 1;
constexpr int kTrayMenuAbout = 2;
constexpr int kTrayMenuQuit = 3;
constexpr int kTrayMenuSettings = 4;
constexpr int kTrayMenuUpdates = 5;

constexpr int kHotkeyIdPrimary = 0xF11C;  // Alt+Space
constexpr int kHotkeyIdFallback = 0xF11D; // Ctrl+Alt+Space
constexpr int kWindowWidth = 680;  // WinUI device-independent pixels (96 DPI)
// Stable launcher geometry: results must not resize the visible window.
// position_launcher fits the panel to the active monitor's work area.
constexpr int kWindowHeight = 640;
// The design size is a ceiling, not a fixed frame. Clamping alone left a
// 680x640 panel covering 85% of a 1280x800 work area. The panel therefore
// keeps margins: at most 55% of the work-area width and 65% of its height
// (design/DESIGN.md "启动窗几何与多显示器"). Desktops with room keep the
// design size; the results list scrolls in the shorter panel.
constexpr int kWorkWidthPercent = 55;
constexpr int kWorkHeightPercent = 65;

struct LauncherSize {
  int width;
  int height;
};

LauncherSize fit_launcher_size(int workWidth, int workHeight, UINT dpiX,
                               UINT dpiY) {
  int const designWidth = ::MulDiv(kWindowWidth, dpiX, 96);
  int const designHeight = ::MulDiv(kWindowHeight, dpiY, 96);
  return {std::min(designWidth, workWidth * kWorkWidthPercent / 100),
          std::min(designHeight, workHeight * kWorkHeightPercent / 100)};
}

// WinUI lays out in DIPs, but SetWindowPos receives physical pixels. Use
// the target monitor's effective DPI, not the DPI of the monitor where the
// window was last parked. Also pick the pointer's work area on every summon:
// SPI_GETWORKAREA only describes the primary display on multi-monitor desks.
void position_launcher(HWND hwnd) {
  if (hwnd == nullptr) return;
  POINT cursor{};
  HMONITOR monitor = ::GetCursorPos(&cursor)
      ? ::MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST)
      : ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (!::GetMonitorInfoW(monitor, &info)) return;
  RECT const& work = info.rcWork;
  int const workWidth = work.right - work.left;
  int const workHeight = work.bottom - work.top;
  if (workWidth <= 0 || workHeight <= 0) return;

  UINT dpiX = 96;
  UINT dpiY = 96;
  if (FAILED(::GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &dpiX, &dpiY))) {
    dpiX = ::GetDpiForWindow(hwnd);
    dpiY = dpiX;
  }
  LauncherSize const size = fit_launcher_size(workWidth, workHeight, dpiX, dpiY);
  int const x = work.left + (workWidth - size.width) / 2;
  int const y = work.top + (workHeight - size.height) / 4;
  ::SetWindowPos(hwnd, HWND_TOPMOST, x, y, size.width, size.height,
                 SWP_NOACTIVATE);
}

UINT tray_menu_alignment(POINT anchor) {
  HMONITOR const monitor =
      ::MonitorFromPoint(anchor, MONITOR_DEFAULTTONEAREST);
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (!::GetMonitorInfoW(monitor, &info)) {
    return TPM_LEFTALIGN | TPM_TOPALIGN;
  }

  // rcWork excludes the taskbar.  Grow the menu away from that edge so it is
  // adjacent to the icon whether the bar is bottom/top/left/right, including
  // on a secondary monitor.
  if (info.rcWork.bottom < info.rcMonitor.bottom) {
    return TPM_LEFTALIGN | TPM_BOTTOMALIGN;
  }
  if (info.rcWork.top > info.rcMonitor.top) {
    return TPM_LEFTALIGN | TPM_TOPALIGN;
  }
  if (info.rcWork.right < info.rcMonitor.right) {
    return TPM_RIGHTALIGN | TPM_TOPALIGN;
  }
  return TPM_LEFTALIGN | TPM_TOPALIGN;
}

bool is_acceptance_run() {
  wchar_t value[8]{};
  auto const length =
      ::GetEnvironmentVariableW(L"FULCRUM_ACCEPTANCE", value, 8);
  return length == 1 && value[0] == L'1';
}

std::filesystem::path executable_path() {
  std::wstring buffer(32768, L'\0');
  auto const length = ::GetModuleFileNameW(nullptr, buffer.data(),
                                          static_cast<DWORD>(buffer.size()));
  if (length == 0 || length == buffer.size()) {
    throw std::runtime_error("GetModuleFileNameW failed");
  }
  buffer.resize(length);
  return std::filesystem::path(buffer);
}

std::string utf8(std::filesystem::path const& path) {
  auto const wide = path.wstring();
  if (wide.empty()) {
    return {};
  }
  auto const size = ::WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS,
                                          wide.data(),
                                          static_cast<int>(wide.size()),
                                          nullptr, 0, nullptr, nullptr);
  if (size <= 0) {
    throw std::runtime_error("WideCharToMultiByte failed");
  }
  std::string result(static_cast<std::size_t>(size), '\0');
  if (::WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS,
                            wide.data(), static_cast<int>(wide.size()),
                            result.data(), size, nullptr, nullptr) != size) {
    throw std::runtime_error("WideCharToMultiByte failed");
  }
  return result;
}

std::string to_utf8(std::wstring const& wide) {
  if (wide.empty()) return {};
  auto const size = ::WideCharToMultiByte(CP_UTF8, 0, wide.data(),
                                          static_cast<int>(wide.size()),
                                          nullptr, 0, nullptr, nullptr);
  std::string result(static_cast<std::size_t>(size > 0 ? size : 0), '\0');
  if (size > 0) {
    ::WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                          result.data(), size, nullptr, nullptr);
  }
  return result;
}

std::wstring to_wide(std::string const& utf8_text) {
  if (utf8_text.empty()) return {};
  auto const size = ::MultiByteToWideChar(CP_UTF8, 0, utf8_text.data(),
                                          static_cast<int>(utf8_text.size()),
                                          nullptr, 0);
  std::wstring result(static_cast<std::size_t>(size > 0 ? size : 0), L'\0');
  if (size > 0) {
    ::MultiByteToWideChar(CP_UTF8, 0, utf8_text.data(),
                          static_cast<int>(utf8_text.size()),
                          result.data(), size);
  }
  return result;
}

// file:///C:/Users/a%20b → C:\Users\a b. The backend hands out file://
// URIs so every host can shell-open them; the "open" verb wants the path.
std::wstring uri_path_to_windows_path(std::wstring const& uri) {
  std::wstring path = uri.substr(8);  // past "file:///"
  auto const query = path.find(L'?');
  if (query != std::wstring::npos) path = path.substr(0, query);
  auto const fragment = path.find(L'#');
  if (fragment != std::wstring::npos) path = path.substr(0, fragment);
  std::wstring out;
  out.reserve(path.size());
  for (std::size_t i = 0; i < path.size(); ++i) {
    if (path[i] == L'%' && i + 2 < path.size()) {
      auto const hex = [](wchar_t c) -> int {
        if (c >= L'0' && c <= L'9') return c - L'0';
        if (c >= L'a' && c <= L'f') return c - L'a' + 10;
        if (c >= L'A' && c <= L'F') return c - L'A' + 10;
        return -1;
      };
      int const hi = hex(path[i + 1]);
      int const lo = hex(path[i + 2]);
      if (hi >= 0 && lo >= 0) {
        out.push_back(static_cast<wchar_t>((hi << 4) | lo));
        i += 2;
        continue;
      }
    }
    out.push_back(path[i] == L'/' ? L'\\' : path[i]);
  }
  return out;
}

rivet::windows::RacketRuntimeConfig runtime_config() {
  auto const exe = executable_path();
  auto const root = exe.parent_path();
  auto const runtime = root / L"runtime";

  rivet::windows::RacketRuntimeConfig config;
  config.executable_path = utf8(exe);
  config.petite_boot = utf8(runtime / L"petite.boot");
  config.scheme_boot = utf8(runtime / L"scheme.boot");
  config.racket_boot = utf8(runtime / L"racket.boot");
  config.backend_bundle = utf8(root / L"res" / L"core.zo");
  config.module_name = rivet_app::kModuleName;
  config.entry_symbol = rivet_app::kEntryName;
  config.dll_dir = runtime.wstring();
  return config;
}

// ---- result row visuals -----------------------------------------------------
//
// Rows are built in code rather than a XAML data template: the row contract
// carries icon/badge/hint fields a plain string item cannot express, and a
// code-built visual tree needs no IDL-registered row type. Visual grammar
// matches the macOS host: amber (#D97706) icon tiles and chips, an inset
// rounded selection (App.xaml theme overrides paint it), and the ↵ chip
// only on the selected row.

constexpr BYTE kAmberRed = 0xD9;
constexpr BYTE kAmberGreen = 0x77;
constexpr BYTE kAmberBlue = 0x06;

winrt::Windows::UI::Color amber_color(BYTE alpha) {
  return winrt::Windows::UI::Color{alpha, kAmberRed, kAmberGreen, kAmberBlue};
}

// Readable amber for text and glyphs: raw #D97706 fails 4.5:1 on light
// surfaces. #9A4B06 (light) / #F0A64B (dark) both clear it —
// docs/design-system.md "Accent text/icons". Rows rebuild on every
// keystroke, so reading ActualTheme at build time tracks theme switches
// without extra plumbing.
winrt::Windows::UI::Color accent_text_color(
    winrt::Microsoft::UI::Xaml::ElementTheme theme) {
  if (theme == winrt::Microsoft::UI::Xaml::ElementTheme::Dark) {
    return winrt::Windows::UI::Color{0xFF, 0xF0, 0xA6, 0x4B};
  }
  return winrt::Windows::UI::Color{0xFF, 0x9A, 0x4B, 0x06};
}

// Neutral hover fill (docs/design-system.md "Hover row"): an amber hover
// competed with the amber selection.
winrt::Windows::UI::Color hover_color(
    winrt::Microsoft::UI::Xaml::ElementTheme theme) {
  if (theme == winrt::Microsoft::UI::Xaml::ElementTheme::Dark) {
    return winrt::Windows::UI::Color{0x12, 0xFF, 0xFF, 0xFF};
  }
  return winrt::Windows::UI::Color{0x0D, 0x00, 0x00, 0x00};
}

// IME composition guard (docs/cross-platform-interaction.md): WinUI 3
// raises KeyDown for keys the IME is still composing — confirming a
// composition with Enter fires VirtualKey.Enter — and the standard
// TextBox does not expose its text-edit context. The guard asks the
// thread's IMM32 context whether a composition string is open; TSF IMEs
// service that query through the documented compatibility layer.
// Conservative by construction: it only ever suppresses launcher
// actions, and when the shim cannot see the composition the behavior is
// exactly the pre-guard one. GCS_COMPSTR returns >= 0 bytes while a
// (possibly empty) composition string is open, -1 otherwise.
bool ime_composition_open(HWND hwnd) {
  if (hwnd == nullptr) {
    return false;
  }
  if (HIMC context = ::ImmGetContext(hwnd)) {
    wchar_t buffer[256];
    const LONG size = ::ImmGetCompositionStringW(
        context, GCS_COMPSTR, buffer, sizeof(buffer) - sizeof(wchar_t));
    ::ImmReleaseContext(hwnd, context);
    // Negative: no open composition (the documented error return). Zero:
    // an open preedit that carries no text yet — it owns no navigation
    // keys either, so the guard stays off; the packaged acceptance (en-US
    // runner, no IME session) proved >= 0 swallows Enter forever.
    return size > 0;
  }
  return false;
}

// Segoe Fluent Icons codepoints (the FontIcon default font family).
wchar_t const* row_glyph(rivet_app::ResultRow const& row) {
  if (row.kind == "Calculator") return L"\uE8EF";  // Calculator
  if (row.kind == "Clipboard") return L"\uE77F";   // Paste
  if (row.kind == "Snippet") return L"\uE70F";     // Edit
  if (row.kind == "Quicklink") return L"\uE71B";   // Link
  if (row.kind == "Web Search") return L"\uE774";  // World
  if (row.kind == "Plugin") return L"\uE71D";      // AllApps
  if (row.kind == "System") {
    return row.id == "sys.lock" ? L"\uE72E" : L"\uE713";  // Lock / Settings
  }
  if (row.kind == "Setting") return L"\uE713";         // Settings
  if (row.kind == "Window") return L"\uE739";          // BackToWindow
  if (row.kind == "Update") return L"\uE74E";          // Download
  if (row.kind == "AI") return L"\uE945";              // LightningBolt
  if (row.kind == "File") return L"\uE8A5";            // Document
  return L"\uE721";                                    // Search
}

winrt::Microsoft::UI::Xaml::Controls::Border make_chip(
    std::wstring const& text, float font_size,
    winrt::Microsoft::UI::Xaml::ElementTheme theme) {
  namespace mx = winrt::Microsoft::UI::Xaml;
  namespace mxc = winrt::Microsoft::UI::Xaml::Controls;
  namespace wum = winrt::Microsoft::UI::Xaml::Media;

  mxc::TextBlock label;
  label.Text(text);
  label.FontSize(font_size);
  // Chip glyphs are text: the readable amber pair, not the raw accent.
  label.Foreground(wum::SolidColorBrush{accent_text_color(theme)});
  label.VerticalAlignment(mx::VerticalAlignment::Center);

  mxc::Border chip;
  chip.Background(wum::SolidColorBrush{amber_color(0x24)});
  chip.CornerRadius({10, 10, 10, 10});
  chip.Padding({7, 1, 7, 2});
  chip.VerticalAlignment(mx::VerticalAlignment::Center);
  chip.Child(label);
  return chip;
}

// IBufferByteAccess is a Windows Runtime ABI interop interface for the
// contiguous pixels of an IBuffer. Some current Windows SDKs do not expose
// its definition through robuffer.h; declare the documented ABI locally.
struct __declspec(uuid("905A0FEF-BC53-11DF-8C49-001E4FC686DA"))
    IBufferByteAccess : ::IUnknown {
  virtual HRESULT STDMETHODCALLTYPE Buffer(BYTE** value) = 0;
};

// A Start Menu .lnk may specify its own target/embedded icon; .url and
// .exe files also have shell-provided icons. The search backend already
// sends their on-disk path as the Application row subtitle. Ask Shell for
// the real large icon rather than painting the same Fluent glyph for every
// app. WinUI images consume BGRA premultiplied pixels in a WriteableBitmap.
//
// Cache per path: search rebuilds rows on each keystroke, but extracting
// shortcuts on every render would block the UI thread repeatedly.
winrt::Microsoft::UI::Xaml::Media::Imaging::WriteableBitmap shell_app_icon(
    std::wstring const& path) {
  namespace imaging = winrt::Microsoft::UI::Xaml::Media::Imaging;
  static std::map<std::wstring, imaging::WriteableBitmap> cache;
  if (path.empty()) return nullptr;
  if (auto it = cache.find(path); it != cache.end()) return it->second;

  imaging::WriteableBitmap bitmap{nullptr};
  SHFILEINFOW shell{};
  if (::SHGetFileInfoW(path.c_str(), 0, &shell, sizeof(shell),
                       SHGFI_ICON | SHGFI_LARGEICON) && shell.hIcon) {
    constexpr int iconSize = 32;
    BITMAPINFO dib{};
    dib.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    dib.bmiHeader.biWidth = iconSize;
    dib.bmiHeader.biHeight = -iconSize;  // top-down, BGRA
    dib.bmiHeader.biPlanes = 1;
    dib.bmiHeader.biBitCount = 32;
    dib.bmiHeader.biCompression = BI_RGB;
    void* pixels = nullptr;
    HBITMAP surface = ::CreateDIBSection(nullptr, &dib, DIB_RGB_COLORS,
                                        &pixels, nullptr, 0);
    if (surface != nullptr && pixels != nullptr) {
      if (HDC dc = ::CreateCompatibleDC(nullptr)) {
        HGDIOBJ previous = ::SelectObject(dc, surface);
        if (previous && previous != HGDI_ERROR) {
          std::memset(pixels, 0, iconSize * iconSize * 4);
          if (::DrawIconEx(dc, 0, 0, shell.hIcon, iconSize, iconSize, 0,
                           nullptr, DI_NORMAL)) {
            bitmap = imaging::WriteableBitmap(iconSize, iconSize);
            auto access = bitmap.PixelBuffer().as<IBufferByteAccess>();
            BYTE* destination = nullptr;
            if (SUCCEEDED(access->Buffer(&destination)) && destination) {
              std::memcpy(destination, pixels, iconSize * iconSize * 4);
              bitmap.Invalidate();
            } else {
              bitmap = nullptr;
            }
          }
          ::SelectObject(dc, previous);
        }
        ::DeleteDC(dc);
      }
      ::DeleteObject(surface);
    }
    ::DestroyIcon(shell.hIcon);
  }
  if (cache.size() >= 256) cache.clear();
  cache.emplace(path, bitmap);
  return bitmap;
}

struct RowContent {
  winrt::Microsoft::UI::Xaml::Controls::Grid root{nullptr};
  winrt::Microsoft::UI::Xaml::Controls::Border enter_chip{nullptr};
  // Selection/focus ring: 1.5px inset in the actions layer, 2px focus
  // ring while the list owns keyboard focus (design v2).
  winrt::Microsoft::UI::Xaml::Controls::Border selection_ring{nullptr};
};

// Hit ranges from the meta column: `t:` (title) or `s:` (subtitle),
// comma-separated start-len runs in Unicode code points. std::wstring
// indexes UTF-16 units — identical for BMP text, which CJK queries are.
std::vector<std::pair<std::size_t, std::size_t>> meta_ranges(
    std::string const& meta, char field) {
  std::vector<std::pair<std::size_t, std::size_t>> out;
  std::string const key = std::string(1, field) + ":";
  std::size_t cursor = 0;
  while (cursor < meta.size()) {
    auto semicolon = meta.find(';', cursor);
    auto part = meta.substr(cursor, semicolon == std::string::npos
                                         ? std::string::npos
                                         : semicolon - cursor);
    if (part.rfind(key, 0) == 0) {
      std::size_t pc = key.size();  // skip the "t:"/"s:" key prefix
      while (pc < part.size()) {
        auto comma = part.find(',', pc);
        auto piece = part.substr(pc, comma == std::string::npos
                                         ? std::string::npos
                                         : comma - pc);
        auto dash = piece.find('-');
        if (dash != std::string::npos) {
          out.emplace_back(static_cast<std::size_t>(std::stoul(piece.substr(0, dash))),
                           static_cast<std::size_t>(std::stoul(piece.substr(dash + 1))));
        }
        if (comma == std::string::npos) break;
        pc = comma + 1;
      }
    }
    if (semicolon == std::string::npos) break;
    cursor = semicolon + 1;
  }
  std::sort(out.begin(), out.end());
  return out;
}

bool meta_sensitive(std::string const& meta) {
  return meta.find("x:sensitive") != std::string::npos;
}

// Renders a field with the matched runs in the readable amber at semibold
// — color + weight double cue, never a background fill (design v2). A
// field without ranges keeps the plain text path.
void fill_highlighted(
    winrt::Microsoft::UI::Xaml::Controls::TextBlock& block,
    std::wstring const& text,
    std::vector<std::pair<std::size_t, std::size_t>> const& ranges,
    winrt::Microsoft::UI::Xaml::ElementTheme theme) {
  namespace mx = winrt::Microsoft::UI::Xaml;
  namespace mxc = winrt::Microsoft::UI::Xaml::Controls;
  // Run lives in Documents, not Controls, in WinUI 3.
  namespace mxd = winrt::Microsoft::UI::Xaml::Documents;
  namespace wum = winrt::Microsoft::UI::Xaml::Media;
  if (ranges.empty()) {
    block.Text(text);
    return;
  }
  std::size_t cursor = 0;
  for (auto const& [start, length] : ranges) {
    if (start < cursor || start >= text.size()) continue;
    auto const begin = start;
    auto const end = std::min(start + length, text.size());
    if (begin > cursor) {
      mxd::Run plain;
      plain.Text(text.substr(cursor, begin - cursor));
      block.Inlines().Append(plain);
    }
    mxd::Run hit;
    hit.Text(text.substr(begin, end - begin));
    hit.FontWeight({600});
    hit.Foreground(wum::SolidColorBrush{accent_text_color(theme)});
    block.Inlines().Append(hit);
    cursor = end;
  }
  if (cursor < text.size()) {
    mxd::Run plain;
    plain.Text(text.substr(cursor));
    block.Inlines().Append(plain);
  }
}

RowContent build_row_content(
    rivet_app::ResultRow const& row,
    winrt::Microsoft::UI::Xaml::ElementTheme theme,
    std::wstring const& sensitive_label) {
  namespace mx = winrt::Microsoft::UI::Xaml;
  namespace mxc = winrt::Microsoft::UI::Xaml::Controls;
  namespace wum = winrt::Microsoft::UI::Xaml::Media;

  mxc::Grid root;
  root.Margin({12, 7, 12, 7});

  std::array<mx::GridLength, 5> const widths = {
      mx::GridLengthHelper::Auto(),
      mx::GridLengthHelper::FromValueAndType(1, mx::GridUnitType::Star),
      mx::GridLengthHelper::Auto(),
      mx::GridLengthHelper::Auto(),
      mx::GridLengthHelper::Auto()};
  for (auto const& width : widths) {
    mxc::ColumnDefinition column;
    column.Width(width);
    root.ColumnDefinitions().Append(column);
  }

  // Application rows use the icon Windows associates with the shortcut
  // or executable. A broken/missing icon falls back to a semantic glyph,
  // without preventing that app from appearing in results.
  auto native_icon = row.kind == "Application"
      ? shell_app_icon(to_wide(row.subtitle)) : nullptr;
  if (native_icon) {
    mxc::Image image;
    image.Source(native_icon);
    image.Width(28);
    image.Height(28);
    image.Stretch(wum::Stretch::Uniform);
    image.VerticalAlignment(mx::VerticalAlignment::Center);
    mx::Controls::Grid::SetColumn(image, 0);
    root.Children().Append(image);
  } else {
    mxc::FontIcon icon;
    icon.Glyph(row_glyph(row));
    icon.FontSize(14);
    // Tile glyphs are icons: readable amber pair on the amber 12% tile.
    icon.Foreground(wum::SolidColorBrush{accent_text_color(theme)});
    mxc::Border icon_tile;
    icon_tile.Width(28);
    icon_tile.Height(28);
    icon_tile.CornerRadius({6, 6, 6, 6});
    icon_tile.Background(wum::SolidColorBrush{amber_color(0x1F)});
    icon_tile.Padding({6, 6, 6, 6});
    icon_tile.Child(icon);
    icon_tile.VerticalAlignment(mx::VerticalAlignment::Center);
    mx::Controls::Grid::SetColumn(icon_tile, 0);
    root.Children().Append(icon_tile);
  }

  // Title + muted subtitle stacked.
  auto const& subtitle = row.subtitle.empty() ? row.kind : row.subtitle;
  mxc::TextBlock title;
  title.FontSize(13);
  title.FontWeight({500});
  title.TextTrimming(mx::TextTrimming::CharacterEllipsis);
  title.MaxLines(1);
  fill_highlighted(title, to_wide(row.title), meta_ranges(row.meta, 't'),
                   theme);
  mxc::TextBlock subtitle_label;
  subtitle_label.FontSize(11.5);
  subtitle_label.Opacity(0.66);
  subtitle_label.TextTrimming(mx::TextTrimming::CharacterEllipsis);
  subtitle_label.MaxLines(1);
  fill_highlighted(subtitle_label, to_wide(subtitle),
                   meta_ranges(row.meta, 's'), theme);
  subtitle_label.TextTrimming(mx::TextTrimming::CharacterEllipsis);
  subtitle_label.MaxLines(1);
  mxc::StackPanel texts;
  texts.Spacing(2);
  texts.VerticalAlignment(mx::VerticalAlignment::Center);
  texts.Margin({10, 0, 8, 0});
  texts.Children().Append(title);
  texts.Children().Append(subtitle_label);
  mx::Controls::Grid::SetColumn(texts, 1);
  root.Children().Append(texts);

  if (meta_sensitive(row.meta)) {
    // Masked credential row (design v2 invariant 9): the raw text never
    // reached the wire; the badge names the mask.
    auto sensitive = make_chip(sensitive_label, 10, theme);
    sensitive.Margin({0, 0, 8, 0});
    mx::Controls::Grid::SetColumn(sensitive, 2);
    root.Children().Append(sensitive);
  }

  if (!row.badge.empty()) {
    auto badge = make_chip(to_wide(row.badge), 10, theme);
    badge.Margin({0, 0, 8, 0});
    mx::Controls::Grid::SetColumn(badge, 3);
    root.Children().Append(badge);
  }

  // ↵ affordance: only the selected row shows it (UpdateEnterChips).
  auto enter_chip = make_chip(L"\u21B5", 11, theme);
  enter_chip.Visibility(mx::Visibility::Collapsed);
  mx::Controls::Grid::SetColumn(enter_chip, 4);
  root.Children().Append(enter_chip);

  // Selection/focus ring, laid over the whole row. Hidden by default;
  // UpdateEnterChips reveals it on the selected row in the actions layer
  // (1.5px inset) and while the list owns keyboard focus (2px).
  mxc::Border selection_ring;
  selection_ring.CornerRadius({8, 8, 8, 8});
  selection_ring.BorderBrush(wum::SolidColorBrush{accent_text_color(theme)});
  selection_ring.BorderThickness({2, 2, 2, 2});
  selection_ring.IsHitTestVisible(false);
  selection_ring.Visibility(mx::Visibility::Collapsed);
  mx::Controls::Grid::SetColumnSpan(selection_ring, 5);
  root.Children().Append(selection_ring);

  return {root, enter_chip, selection_ring};
}

// ---- hotkey grammar -------------------------------------------------------
//
// One spec shared with the backend (settings.rkt) and the other hosts:
// modifiers alt/ctrl/shift/cmd/win/super, then space | a-z | 0-9 |
// f1-f12 | comma | period | minus | equal | tab.

struct HotkeyBinding {
  UINT mods{0};
  UINT vk{0};
};

bool parse_hotkey(std::string const& spec, HotkeyBinding& out) {
  UINT mods = 0;
  bool has_key = false;
  std::string key;
  std::string lowered = spec;
  std::transform(lowered.begin(), lowered.end(), lowered.begin(),
                 [](unsigned char c) { return static_cast<char>(::tolower(c)); });
  std::size_t start = 0;
  while (start <= lowered.size()) {
    std::size_t plus = lowered.find('+', start);
    std::string token = lowered.substr(
        start, plus == std::string::npos ? std::string::npos : plus - start);
    if (token.empty()) {
      return false;
    }
    if (token == "alt" || token == "option") {
      mods |= MOD_ALT;
    } else if (token == "ctrl" || token == "control") {
      mods |= MOD_CONTROL;
    } else if (token == "shift") {
      mods |= MOD_SHIFT;
    } else if (token == "cmd" || token == "win" || token == "super") {
      mods |= MOD_WIN;
    } else if (!has_key) {
      has_key = true;
      key = token;
    } else {
      return false;
    }
    if (plus == std::string::npos) {
      break;
    }
    start = plus + 1;
  }
  if (!has_key || mods == 0) {
    return false;
  }
  UINT vk = 0;
  if (key == "space") {
    vk = VK_SPACE;
  } else if (key == "tab") {
    vk = VK_TAB;
  } else if (key == "comma") {
    vk = VK_OEM_COMMA;
  } else if (key == "period") {
    vk = VK_OEM_PERIOD;
  } else if (key == "minus") {
    vk = VK_OEM_MINUS;
  } else if (key == "equal") {
    vk = VK_OEM_PLUS;
  } else if (key.size() == 1 && key[0] >= 'a' && key[0] <= 'z') {
    vk = 'A' + static_cast<UINT>(key[0] - 'a');
  } else if (key.size() == 1 && key[0] >= '0' && key[0] <= '9') {
    vk = '0' + static_cast<UINT>(key[0] - '0');
  } else if (key.size() >= 2 && key[0] == 'f' &&
             key.find_first_not_of("0123456789", 1) == std::string::npos) {
    int n = std::atoi(key.c_str() + 1);
    if (n < 1 || n > 12) {
      return false;
    }
    vk = VK_F1 + static_cast<UINT>(n - 1);
  } else {
    return false;
  }
  out.mods = mods;
  out.vk = vk;
  return true;
}

// ---- i18n (about + update surface) -----------------------------------------
//
// Host-wide UI strings for the about dialog and the update flow, keyed
// exactly like shared/i18n/*.json — the single source of truth shared with
// the macOS host (I18nService) and the Linux host. The files are flat
// one-key-per-line JSON objects, so a line-based parser is enough.
// rivet.rktd declares shared/i18n under `resources`, so packages carry it at
// <dir>/app/shared/i18n; the embedded fallback table below keeps the same
// keys for runs where nothing is staged. Lookup: active language → the
// other language → the key itself. The active language follows the
// backend's `language` setting, read once in PullHostSettings — a change
// applies on the next launch, matching this host's one-shot settings pull.
using I18nTable = std::map<std::string, std::wstring>;

struct I18nEntry {
  char const* key;
  char const* zh;
  char const* en;
};

// Only the keys this host renders. The staged JSON (or the mac host's copy
// of the same table) carries the rest of the about/update surface.
constexpr I18nEntry kI18nFallback[] = {
    {"updateAvailableStatus", "发现新版本：Fulcrum v{0} — 输入 “update” 下载",
     "Update available: Fulcrum v{0} — type \"update\" to download"},
    {"updateDownloadedStatusWin",
     "更新已下载 — 输入 “update” 安装并自动重启到新版本",
     "Update downloaded — type \"update\" to install and relaunch"},
    {"updateDownloadFailed", "更新下载失败：{0}",
     "Update download failed: {0}"},
    {"updateUnknownError", "未知错误", "unknown error"},
    {"updateUpToDate", "已是最新版本", "Fulcrum is up to date"},
    {"updateDownloadPercent", "正在下载更新… {0}%",
     "Downloading update… {0}%"},
    {"updateClose", "关闭", "Close"},
    {"aboutContent",
     "一键即达 — 应用、剪贴板、片段、窗口管理与 BYOK AI，尽在一个面板",
     "One keystroke, everything within reach — apps, clipboard, snippets, "
     "window management and BYOK AI in one panel"},
    {"aboutLicense", "以 Business Source License 1.1 授权发布",
     "Released under the Business Source License 1.1"},
    {"aboutWebsite", "访问官网", "Website"},
    {"aboutReportIssue", "问题反馈", "Report an Issue"},
};

I18nTable g_i18n[2];    // 0 = zh, 1 = en
int g_i18n_active = 1;  // "en" until PullHostSettings reports the choice

// Index of the closing quote for the JSON string starting at `start`
// (which points at '"'), honoring backslash escapes.
std::size_t i18n_string_end(std::wstring const& line, std::size_t start) {
  for (std::size_t i = start + 1; i < line.size(); ++i) {
    if (line[i] == L'\\') {
      ++i;
      continue;
    }
    if (line[i] == L'"') {
      return i;
    }
  }
  return std::wstring::npos;
}

std::wstring i18n_unescape(std::wstring const& raw) {
  std::wstring out;
  out.reserve(raw.size());
  for (std::size_t i = 0; i < raw.size(); ++i) {
    if (raw[i] != L'\\') {
      out.push_back(raw[i]);
      continue;
    }
    if (++i >= raw.size()) {
      break;
    }
    switch (raw[i]) {
      case L'"': out.push_back(L'"'); break;
      case L'\\': out.push_back(L'\\'); break;
      case L'/': out.push_back(L'/'); break;
      case L'n': out.push_back(L'\n'); break;
      case L't': out.push_back(L'\t'); break;
      case L'r': out.push_back(L'\r'); break;
      case L'b': out.push_back(L'\b'); break;
      case L'f': out.push_back(L'\f'); break;
      case L'u': {
        if (i + 4 >= raw.size()) {
          i = raw.size();
          break;
        }
        unsigned int code = 0;
        bool valid = true;
        for (int digit = 1; digit <= 4; ++digit) {
          wchar_t const h = raw[i + digit];
          code <<= 4;
          if (h >= L'0' && h <= L'9') {
            code += static_cast<unsigned int>(h - L'0');
          } else if (h >= L'a' && h <= L'f') {
            code += static_cast<unsigned int>(h - L'a') + 10;
          } else if (h >= L'A' && h <= L'F') {
            code += static_cast<unsigned int>(h - L'A') + 10;
          } else {
            valid = false;
            break;
          }
        }
        if (!valid) {
          i = raw.size();
          break;
        }
        i += 4;
        // Consecutive \uXXXX escapes concatenate into (surrogate) pairs.
        out.push_back(static_cast<wchar_t>(code));
        break;
      }
      default:
        out.push_back(raw[i]);
        break;
    }
  }
  return out;
}

// Tolerant loader for the flat "key": "value" table. Returns true when at
// least one entry was read; a malformed line is skipped, never fatal.
bool load_i18n_file(std::filesystem::path const& path, int lang) {
  std::ifstream file(path, std::ios::binary);
  if (!file) {
    return false;
  }
  std::string bytes((std::istreambuf_iterator<char>(file)),
                    std::istreambuf_iterator<char>());
  if (bytes.size() >= 3 && bytes[0] == '\xEF' && bytes[1] == '\xBB' &&
      bytes[2] == '\xBF') {
    bytes.erase(0, 3);  // tolerate a BOM; the generator does not emit one
  }
  if (bytes.empty()) {
    return false;
  }
  auto const size = ::MultiByteToWideChar(CP_UTF8, 0, bytes.data(),
                                          static_cast<int>(bytes.size()),
                                          nullptr, 0);
  if (size <= 0) {
    return false;
  }
  std::wstring text(static_cast<std::size_t>(size), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, bytes.data(), static_cast<int>(bytes.size()),
                        text.data(), size);

  auto& table = g_i18n[lang];
  bool loaded_any = false;
  std::size_t begin = 0;
  while (begin < text.size()) {
    auto end = text.find(L'\n', begin);
    if (end == std::wstring::npos) {
      end = text.size();
    }
    auto line = text.substr(begin, end - begin);
    begin = end + 1;
    if (!line.empty() && line.back() == L'\r') {
      line.pop_back();
    }

    auto const key_start = line.find(L'"');
    if (key_start == std::wstring::npos) {
      continue;
    }
    auto const key_end = i18n_string_end(line, key_start);
    if (key_end == std::wstring::npos) {
      continue;
    }
    auto const colon = line.find(L':', key_end);
    if (colon == std::wstring::npos) {
      continue;
    }
    auto const value_start = line.find(L'"', colon + 1);
    if (value_start == std::wstring::npos) {
      continue;
    }
    auto const value_end = i18n_string_end(line, value_start);
    if (value_end == std::wstring::npos) {
      continue;
    }
    table[to_utf8(line.substr(key_start + 1, key_end - key_start - 1))] =
        i18n_unescape(line.substr(value_start + 1,
                                  value_end - value_start - 1));
    loaded_any = true;
  }
  return loaded_any;
}

void load_i18n(std::filesystem::path const& exe_dir) {
  char const* names[] = {"zh.json", "en.json"};
  for (int lang = 0; lang < 2; ++lang) {
    auto& table = g_i18n[lang];
    table.clear();
    for (auto const& entry : rivet_app::kI18nTable) {
      table.emplace(std::string(entry.key),
                    to_wide(std::string(lang == 0 ? entry.zh : entry.en)));
    }
    // Keep the older minimal literals as a bootstrap safety net; generated
    // entries win because emplace never overwrites an existing key.
    for (auto const& entry : kI18nFallback) {
      table.emplace(entry.key, to_wide(lang == 0 ? entry.zh : entry.en));
    }
    // Staged product resources: rivet.rktd declares shared/i18n under
    // `resources`, so packages carry it at <dir>/app/shared/i18n; the dev
    // tree wins for `raco rivet dev` runs where nothing is packaged yet
    // (.rivet/stage holds the host binary one level below the repo root).
    std::filesystem::path const candidates[] = {
        exe_dir / L"app" / L"shared" / L"i18n",
        exe_dir / L".." / L"shared" / L"i18n",  // dev tree
    };
    for (auto const& dir : candidates) {
      auto const path = dir / names[lang];
      std::error_code ec;
      if (!std::filesystem::exists(path, ec)) {
        continue;
      }
      if (load_i18n_file(path, lang)) {
        break;
      }
    }
  }
}

void set_i18n_language(std::string const& lang) {
  // "system" follows the OS UI language (GetUserDefaultUILanguage's
  // primary language id: 0x04 is Chinese, everything else falls back to
  // English) instead of guessing a default for every new user.
  std::string effective = lang;
  if (effective == "system") {
    effective =
        ((::GetUserDefaultUILanguage() & 0x3FF) == 0x0004) ? "zh" : "en";
  }
  g_i18n_active = (effective == "en") ? 1 : 0;
}

std::wstring t(char const* key) {
  std::string const needle(key);
  for (int attempt = 0; attempt < 2; ++attempt) {
    auto const& table = g_i18n[(g_i18n_active + attempt) % 2];
    auto const it = table.find(needle);
    if (it != table.end()) {
      return it->second;
    }
  }
  return to_wide(key);
}

// Positional formatting: first argument replaces {0}, and so on.
std::wstring t_format(char const* key, std::vector<std::wstring> const& args) {
  std::wstring out = t(key);
  for (std::size_t i = 0; i < args.size(); ++i) {
    std::wstring const token = L"{" + std::to_wstring(i) + L"}";
    auto const pos = out.find(token);
    if (pos != std::wstring::npos) {
      out.replace(pos, token.size(), args[i]);
    }
  }
  return out;
}

}  // namespace

MainWindow::MainWindow() {
  InitializeComponent();
  Title(L"Fulcrum");
  // One UI-thread timer coalescing search-revision pushes (see
  // RefreshForRevision).
  revision_timer_ = DispatcherQueue().CreateTimer();
  revision_timer_.IsRepeating(false);
  revision_timer_.Tick({this, &MainWindow::OnRevisionTimerTick});
  // Windows previously launched one backend file search and PowerShell
  // process per typed character. Coalesce edits before dispatching RPCs.
  query_timer_ = DispatcherQueue().CreateTimer();
  query_timer_.IsRepeating(false);
  query_timer_.Interval(std::chrono::milliseconds{150});
  query_timer_.Tick({this, &MainWindow::OnQueryTimerTick});
  // i18n tables before any UI string is composed: the staged shared/i18n
  // JSON when packaged, the embedded fallback otherwise.
  load_i18n(executable_path().parent_path());
  ApplyLanguage();
  InitializeBackendAsync();
}

winrt::fire_and_forget MainWindow::InitializeBackendAsync() {
  auto const dispatcher = DispatcherQueue();
  auto const weak = get_weak();
  auto backend = std::make_shared<rivet::windows::Backend>(runtime_config());

  try {
    // Booting the embedded runtime can block on file I/O, so only startup is
    // moved off the UI thread. RPC traffic below is completion-driven.
    co_await winrt::resume_background();
    backend->start();

    // Backend Events arrive on the reader thread; dispatch before touching
    // UI objects or OS clipboard state.
    backend->set_event_handler([dispatcher, weak](std::string const& name,
                                                  rivet::Value const& value) {
      // Shared-state pushes arrive as reserved "$state" events carrying
      // [state-name, wire-value]; decode on the reader thread, dispatch
      // the effect.
      if (name == "$state") {
        auto const* fields = std::get_if<rivet::Value::List>(&value.data);
        if (fields == nullptr || fields->size() != 2) {
          return;
        }
        auto const* state_name =
            std::get_if<std::string>(&(fields->at(0).data));
        if (state_name == nullptr) {
          return;
        }
        if (*state_name == "ai-stream") {
          rivet_app::AiStream stream;
          try {
            stream = rivet_app::detail::decode_AiStream(fields->at(1));
          } catch (...) {
            return;
          }
          dispatcher.TryEnqueue([weak, stream]() mutable {
            if (auto window = weak.get()) {
              window->ApplyAiStream(stream);
            }
          });
        } else if (*state_name == "theme") {
          if (auto const* theme = std::get_if<std::string>(&(fields->at(1).data))) {
            std::string value_copy = *theme;
            dispatcher.TryEnqueue([weak, value_copy]() mutable {
              if (auto window = weak.get()) {
                window->ApplyTheme(value_copy);
              }
            });
          }
        } else if (*state_name == "hotkey") {
          if (auto const* spec = std::get_if<std::string>(&(fields->at(1).data))) {
            std::string spec_copy = *spec;
            dispatcher.TryEnqueue([weak, spec_copy]() mutable {
              if (auto window = weak.get()) {
                // Rebinding needs the HWND; the subclass route reads it the
                // same way FinishNativeSetup does.
                if (HWND hwnd = window->WindowHandle()) {
                  window->ApplyHotkey(spec_copy);
                }
              }
            });
          }
        } else if (*state_name == "language") {
          if (auto const* language =
                  std::get_if<std::string>(&(fields->at(1).data))) {
            std::string value_copy = *language;
            dispatcher.TryEnqueue([weak, value_copy]() mutable {
              if (auto window = weak.get()) {
                set_i18n_language(value_copy);
                window->ApplyLanguage();
                // An open Settings window and update window follow the
                // same push (macOS syncSettingsLanguage parity).
                if (window->settings_window_) {
                  winrt::get_self<SettingsWindow>(window->settings_window_)
                      ->RefreshLanguage(value_copy);
                }
                if (window->update_window_) {
                  window->update_window_->RefreshLanguage(value_copy);
                }
              }
            });
          }
        } else if (*state_name == "search-revision") {
          dispatcher.TryEnqueue([weak]() mutable {
            if (auto window = weak.get()) {
              window->RefreshForRevision();
            }
          });
        }
        return;
      }

      // Event values are bare strings per the backend contract: RVT1 event
      // frames arrive as [name, value] and the runtime hands us value.
      std::string payload;
      if (auto const text = std::get_if<std::string>(&value.data)) {
        payload = *text;
      }
      dispatcher.TryEnqueue([weak, name, payload]() mutable {
        if (auto window = weak.get()) {
          if (name == "copy-to-clipboard") {
            window->WriteClipboardText(to_wide(payload));
            window->HideLauncher();
          } else if (name == "paste-to-frontmost") {
            window->PasteToFrontmost(to_wide(payload));
          } else if (name == "ai-finished") {
            // The answer lands on the clipboard, but the panel stays: the
            // user is reading the streamed text right now.
            window->WriteClipboardText(to_wide(payload));
            window->SetStatusOk(L"Answer copied to the clipboard");
          } else if (name == "open-url") {
            std::wstring target = to_wide(payload);
            // The backend hands out file:// URIs so every host can shell-open
            // them; Explorer's shell verb wants the plain path back.
            if (target.rfind(L"file:///", 0) == 0) {
              target = uri_path_to_windows_path(target);
            }
            ::ShellExecuteW(nullptr, L"open", target.c_str(), nullptr, nullptr,
                            SW_SHOWNORMAL);
            window->HideLauncher();
          } else if (name == "update-available") {
            // Legacy backend offer: surface it in the dedicated update
            // window (macOS offered() parity), not the transient footer.
            window->ShowUpdateWindow(true);
          } else if (name == "notify") {
            // Action feedback rides the notify event (update check results,
            // settings toggles, plugin installs). Without this branch the
            // status line kept the host's "Running…" placeholder forever.
            window->SetStatusOk(to_wide(payload));
          }
        }
      });
    });

    dispatcher.TryEnqueue([weak, backend = std::move(backend)]() mutable {
      if (auto window = weak.get()) {
        window->backend_ = std::move(backend);
        // A detached RPC may outlive its source window. Capturing the API
        // handle keeps both the API and its referenced backend alive until
        // the final worker exits; Shutdown can still reject a late RPC.
        window->api_ = std::shared_ptr<rivet_app::API>(
            new rivet_app::API(*window->backend_),
            [backend = window->backend_](rivet_app::API* api) {
              delete api;
              (void)backend;  // hold the backend through API destruction
            });
        window->SetStatusOk(t("readyStatus"));
        window->FinishNativeSetup();
        // Updater housekeeping must never prevent the launcher from starting,
        // and one failing step must not swallow the other: CleanupStaleAttempts
        // and ConsumeFailure each get their own try (a throw in the stale
        // sweep, e.g. a hostile LOCALAPPDATA, once left a stale failure marker
        // unconsumed and re-reported on every launch).
        try {
          rivet::update::MsiHandoff::CleanupStaleAttempts(L"site.jrtx.fulcrum");
        } catch (...) {
        }
        try {
          if (auto failure =
                  rivet::update::MsiHandoff::ConsumeFailure(L"site.jrtx.fulcrum")) {
            window->SetStatusError(
                t_format("update.install-failed", {failure->message}));
          }
        } catch (...) {
        }
        try {
          // When the language setting is "system" (the fresh-install
          // default), publish the RESOLVED UI language into the backend
          // state: the launcher's update rows are backend-rendered and
          // must match this window's own strings even where the region
          // format disagrees with the display language. The settings
          // store keeps "system" — only the state mirror is refined.
          auto api = window->api_;
          auto const setting_rows = api->settings_list().get();
          for (auto const& row : setting_rows) {
            if (row.size() >= 2 && row[0] == "language" &&
                row[1] == "system") {
              (void)api->set_language(
                  ((::GetUserDefaultUILanguage() & 0x3FF) == 0x0004) ? "zh"
                                                                     : "en")
                  .get();
              break;
            }
          }
        } catch (...) {
        }
        window->SearchAsync(L"");
        window->StartSilentUpdateCheck();
        window->PullHostSettings();
        window->RefreshExpansionData();
        window->StartFsWatch();
      } else {
        // Never destroy the last Backend reference on its own reader thread.
        std::thread([backend = std::move(backend)]() mutable {
          backend->stop();
        }).detach();
      }
    });
  } catch (std::exception const& e) {
    auto message = std::string(e.what());
    dispatcher.TryEnqueue([weak, message = std::move(message)] {
      if (auto window = weak.get()) {
        window->SetStatusError(to_wide(message));
        // Surface boot failures rather than staying permanently invisible.
        window->FinishNativeSetup();
        window->startup_presented_ = true;
        window->ShowLauncher(false);
      }
    });
  }
}

// ---- snippet auto-expansion (WH_KEYBOARD_LL) ------------------------------
//
// The hook observes keystrokes system-wide; when a snippet keyword lands
// against a word boundary, the keyword is erased with backspaces and the
// snippet text typed in its place via unicode key input. The repair runs
// from a posted message (never inside the hook — LL hooks must return
// fast, and SendInput inside a hook would re-enter it). Injections pass
// through expansion_ignore_ so the hook never processes its own keys.

constexpr UINT kExpansionRepairMessage = WM_APP + 4;

MainWindow* g_expansion_window = nullptr;  // set once at install

LRESULT CALLBACK expansion_hook_proc(int code, WPARAM wParam, LPARAM lParam) {
  if (code >= 0 && wParam == WM_KEYDOWN && g_expansion_window != nullptr &&
      !g_expansion_window->expansion_ignore_.load(std::memory_order_relaxed)) {
    auto const* info = reinterpret_cast<KBDLLHOOKSTRUCT*>(lParam);
    g_expansion_window->OnExpansionKey(info->vkCode);
  }
  return ::CallNextHookEx(nullptr, code, wParam, lParam);
}

// Starts the native filesystem watchers over the catalog roots (profile +
// fixed local volumes — the same roots the catalog scans). Events flow to
// the backend's fs-reconcile RPC; the backend stays the catalog's owner.
void MainWindow::StartFsWatch() {
  std::vector<std::wstring> roots;
  // GetEnvironmentVariableW, not _wgetenv: under /sdl the CRT deprecation
  // is an error. First call returns the size including the null terminator.
  DWORD const profile_len = ::GetEnvironmentVariableW(L"USERPROFILE", nullptr, 0);
  if (profile_len > 0) {
    std::wstring profile(profile_len, L'\0');
    profile.resize(::GetEnvironmentVariableW(L"USERPROFILE", profile.data(),
                                             profile_len));
    roots.push_back(std::move(profile));
  }
  DWORD const drives = ::GetLogicalDrives();
  for (int i = 0; i < 26; ++i) {
    if (!(drives & (1u << i))) continue;
    std::wstring const letter(1, static_cast<wchar_t>(L'A' + i));
    std::wstring const root = letter + L":\\";
    if (::GetDriveTypeW(root.c_str()) == DRIVE_FIXED) {
      roots.push_back(root);
    }
  }
  fs_watch_.Start(api_, roots);
}

void MainWindow::FinishNativeSetup() {
  // Rivet's pinned WinUI interop resolves our own HWND even when another
  // isolated Fulcrum installation is running with the same window title.
  auto const hwnd = WindowHandle();
  fulcrum::windows::MarkResidentWindow(hwnd);

  // Frosted glass: the system Desktop Acrylic backdrop is the window's
  // surface (the root grid paints nothing). The macOS host's vibrancy is
  // the same design intent on its native stack. Chromeless: no title bar,
  // the panel content IS the window.
  try {
    SystemBackdrop(winrt::Microsoft::UI::Xaml::Media::DesktopAcrylicBackdrop());
    ExtendsContentIntoTitleBar(true);
    SetTitleBar(nullptr);
  } catch (...) {
    // A system backdrop or titlebar surface that fails to attach must not
    // take the launcher down; the window just stays opaque.
  }

  // The ↵ chip follows the list selection.
  ResultsList().SelectionChanged(
      [this](auto&&, auto&&) { UpdateEnterChips(); });
  // The results list is one tab stop as a whole; while it owns keyboard
  // focus the selected row carries the 2px accent-text focus ring.
  ResultsList().GotFocus([this](auto&&, auto&&) {
    list_has_focus_ = true;
    UpdateEnterChips();
  });
  ResultsList().LostFocus([this](auto&&, auto&&) {
    list_has_focus_ = false;
    UpdateEnterChips();
  });

  // Overlay chrome: resizable off, not shown in taskbar/alt-tab, topmost,
  // positioned at the top quarter of the work area — all plain Win32 so we
  // do not depend on newer WindowsAppSDK windowing surfaces.
  if (auto appWindow = this->AppWindow()) {
    appWindow.IsShownInSwitchers(false);
    if (auto presenter = appWindow.Presenter().try_as<
            Microsoft::UI::Windowing::OverlappedPresenter>()) {
      presenter.IsResizable(false);
      presenter.IsMaximizable(false);
      presenter.IsMinimizable(false);
      // The macOS launcher panel ships with no close affordance at all
      // (.titled without .closable); dropping the border and titlebar is
      // the Windows equivalent — the caption X would otherwise sit in the
      // corner and end the whole process: tray, hotkey and all.
      presenter.SetBorderAndTitleBar(false, false);
    }
    // Alt+F4 and system close requests hide the panel instead of ending
    // the process — the Linux host made the same call for its WM close
    // button. Explicit Quit bypasses hide-on-close via the quitting_ guard.
    appWindow.Closing([this](auto&&, auto&& args) {
      std::fprintf(stderr, "window: main Closing (quitting=%d)\n",
                   quitting_ ? 1 : 0);
      std::fflush(stderr);
      if (quitting_) return;  // An explicit Application.Exit is not a hide.
      args.Cancel(true);
      this->HideLauncher();
    });
  }
  position_launcher(hwnd);

  // Bootstrap hotkey (Alt+Space, honest fallback) after runtime startup;
  // PullHostSettings re-binds from the persisted setting.
  ApplyHotkey("alt+space");

  // Window subclass for WM_HOTKEY and clipboard updates. Runs for the
  // window's lifetime; the OS reclaims the subclass with the window.
  SetWindowSubclass(hwnd,
                    [](HWND hWnd, UINT msg, WPARAM wParam, LPARAM lParam,
                       UINT_PTR, DWORD_PTR dwRefData) -> LRESULT {
                      auto* self = reinterpret_cast<MainWindow*>(dwRefData);
                      // MSI's Restart Manager uses ENDSESSION_CLOSEAPP to
                      // request a clean shutdown before replacing in-use
                      // files. A normal Alt+F4 stays hide-on-close; an
                      // installer-driven end-session must actually release
                      // the backend, hotkeys, tray and instance lease.
                      // Do not exit on QUERY: another app may still veto.
                      if (msg == WM_QUERYENDSESSION &&
                          (lParam & ENDSESSION_CLOSEAPP) != 0) {
                        return TRUE;
                      }
                      if (msg == WM_ENDSESSION && wParam != 0 &&
                          (lParam & ENDSESSION_CLOSEAPP) != 0 &&
                          self != nullptr) {
                        self->QuitApplication();
                        return 0;
                      }
                      if (msg == WM_HOTKEY && self != nullptr &&
                          self->HandleHotkeyMessage(msg, wParam, lParam)) {
                        return 0;
                      }
                      if (msg == WM_DPICHANGED && self != nullptr) {
                        // Crossing monitors fires WM_DPICHANGED *during*
                        // position_launcher's SetWindowPos. WinUI then applies
                        // the system suggested rect — the freshly set physical
                        // size scaled by the DPI ratio a second time — so the
                        // first summon on a differently-scaled display came up
                        // tiny (or huge) and only the second summon, with no
                        // monitor change left, looked right. Let WinUI update
                        // its rasterization scale, then re-assert the
                        // monitor-aware geometry (issue: mixed-DPI desks).
                        LRESULT const result =
                            DefSubclassProc(hWnd, msg, wParam, lParam);
                        position_launcher(hWnd);
                        return result;
                      }
                      if (msg == WM_CLIPBOARDUPDATE && self != nullptr) {
                        self->OnClipboardUpdate();
                      }
                      if (msg == kTrayCallbackMessage && self != nullptr) {
                        self->HandleTrayMessage(msg, static_cast<std::int64_t>(lParam),
                                                hWnd);
                      }
                      if (msg == kExpansionRepairMessage && self != nullptr) {
                        self->RepairExpansion(static_cast<std::size_t>(wParam));
                      }
                      // Second launch asks the existing process to reopen.
                      if (msg == fulcrum::windows::kSummonResidentMessage && self != nullptr) {
                        // Summoning preserves the query and results: hide/show
                        // cycles are navigation, not a new search. Esc clears.
                        self->ShowLauncher(false);
                        return 0;
                      }
                      // Acceptance-only path through the same tray Quit logic.
                      if (msg == fulcrum::windows::kAcceptanceQuitMessage && self != nullptr &&
                          is_acceptance_run()) {
                        self->QuitApplication();
                        return 0;
                      }
                      // Acceptance-only About invocation uses the same
                      // code path as the tray while the launcher is hidden.
                      if (msg == fulcrum::windows::kAcceptanceAboutMessage && self != nullptr &&
                          is_acceptance_run()) {
                        self->ShowAbout();
                        return 0;
                      }
                      // Acceptance-only path exercises real native Settings.
                      if (msg == fulcrum::windows::kAcceptanceSettingsMessage &&
                          self != nullptr && is_acceptance_run()) {
                        self->ShowSettings();
                        return 0;
                      }
                      // Acceptance-only update window: the offline
                      // completed-check fixture, same as the tray entry.
                      if (msg == fulcrum::windows::kAcceptanceUpdateMessage &&
                          self != nullptr && is_acceptance_run()) {
                        self->ShowUpdateWindow(true);
                        return 0;
                      }
                      if (msg == WM_NCHITTEST && self != nullptr) {
                        // The borderless panel has no titlebar to drag by,
                        // and the macOS panel stays movable through its
                        // transparent titlebar region — keep the Windows
                        // one movable the same way: the padding strip above
                        // the query box (16 DIP, QueryBox's top margin) is
                        // the caption. Everything else stays HTCLIENT so
                        // rows and the query box keep their clicks.
                        POINT point{
                            static_cast<LONG>(static_cast<short>(LOWORD(lParam))),
                            static_cast<LONG>(static_cast<short>(HIWORD(lParam)))};
                        if (::ScreenToClient(hWnd, &point) &&
                            point.y >= 0 &&
                            point.y < static_cast<LONG>(
                                          16 * ::GetDpiForWindow(hWnd) / 96)) {
                          return HTCAPTION;
                        }
                      }
                      return DefSubclassProc(hWnd, msg, wParam, lParam);
                    },
                    1,
                    reinterpret_cast<DWORD_PTR>(this));

  if (::AddClipboardFormatListener(hwnd)) {
    clipboard_listener_installed_ = true;
  }

  // Menu bar presence via the first-party tray surface: left click opens
  // the launcher, right click offers Open/Quit — the discoverable way in
  // when the hotkey is forgotten, and the only quit affordance.
  HICON tray_hicon = ::LoadIconW(::GetModuleHandleW(nullptr),
                                 MAKEINTRESOURCEW(1));
  if (tray_hicon == nullptr) {
    tray_hicon = ::LoadIconW(nullptr, IDI_APPLICATION);
  }
  tray_icon_ = std::make_unique<rivet::system::TrayIcon>(
      hwnd, kTrayIconId, kTrayCallbackMessage, L"Fulcrum", tray_hicon);

  AttachStatusBarCopyAffordance();
  InstallExpansionHook();

  // WinUI Window has no Deactivated event; the Activated state carries it.
  this->Activated([this](auto&&,
                         winrt::Microsoft::UI::Xaml::WindowActivatedEventArgs const& args) {
    if (args.WindowActivationState() ==
            winrt::Microsoft::UI::Xaml::WindowActivationState::Deactivated &&
        !is_acceptance_run()) {
      this->HideLauncher();
    }
  });
}

void MainWindow::HandleTrayMessage(std::uint32_t message, std::int64_t lParam,
                                   HWND hwnd) {
  if (message != kTrayCallbackMessage) {
    return;
  }
  switch (LOWORD(lParam)) {
    case WM_LBUTTONUP:
      if (AppWindow().IsVisible()) {
        HideLauncher();
      } else {
        ShowLauncher(false);
      }
      break;
    case WM_RBUTTONUP: {
      HMENU menu = ::CreatePopupMenu();
      if (menu != nullptr) {
        ::AppendMenuW(menu, MF_STRING, kTrayMenuOpen, t("trayOpen").c_str());
        ::AppendMenuW(menu, MF_STRING, kTrayMenuSettings, t("traySettings").c_str());
        ::AppendMenuW(menu, MF_STRING, kTrayMenuUpdates, t("trayCheckUpdates").c_str());
        ::AppendMenuW(menu, MF_STRING, kTrayMenuAbout, t("trayAbout").c_str());
        ::AppendMenuW(menu, MF_STRING, kTrayMenuQuit, t("trayQuit").c_str());
        ::SetForegroundWindow(hwnd);  // so outside clicks dismiss the menu
        // TrackPopupMenu coordinates are screen pixels.  (0, 0) anchored the
        // menu at a screen corner regardless of which tray icon was clicked.
        // The pointer is the stable anchor across bottom, top and side
        // taskbars, including secondary monitors with negative coordinates.
        POINT anchor{};
        if (!::GetCursorPos(&anchor)) {
          anchor.x = 0;
          anchor.y = 0;
        }
        int const choice = ::TrackPopupMenu(
            menu,
            TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON |
                tray_menu_alignment(anchor),
            anchor.x, anchor.y, 0, hwnd, nullptr);
        ::DestroyMenu(menu);
        // Required by the Win32 foreground-menu contract so a subsequent
        // tray invocation is not swallowed after outside-click dismissal.
        ::PostMessageW(hwnd, WM_NULL, 0, 0);
        if (choice == kTrayMenuOpen) {
          ShowLauncher(false);
        } else if (choice == kTrayMenuSettings) {
          ShowSettings();
        } else if (choice == kTrayMenuUpdates) {
          // Update-flow parity with macOS: the tray entry opens the
          // dedicated update window and checks there — never a hidden
          // launcher's status line, never the settings form.
          ShowUpdateWindow(true);
        } else if (choice == kTrayMenuAbout) {
          ShowAbout();
        } else if (choice == kTrayMenuQuit) {
          this->QuitApplication();
        }
      }
      break;
    }
    default:
      break;
  }
}

bool MainWindow::HandleHotkeyMessage(std::uint32_t, std::uint64_t wParam,
                                     std::int64_t) {
  if (wParam != kHotkeyIdPrimary && wParam != kHotkeyIdFallback) {
    return false;
  }
  if (this->AppWindow() && this->AppWindow().IsVisible()) {
    HideLauncher();
  } else {
    // Summoning preserves the query and results: hide/show cycles are
    // navigation, not a new search. Esc clears the query explicitly.
    ShowLauncher(false);
  }
  return true;
}

void MainWindow::OnClipboardUpdate() {
  if (!clipboard_listener_installed_ || api_ == nullptr) {
    return;
  }
  if (!::OpenClipboard(nullptr)) {
    return;
  }
  std::wstring text;
  if (HANDLE handle = ::GetClipboardData(CF_UNICODETEXT)) {
    if (auto const* locked =
            static_cast<wchar_t const*>(::GlobalLock(handle))) {
      text.assign(locked);
      ::GlobalUnlock(handle);
    }
  }
  ::CloseClipboard();

  if (text.empty() || text == last_recorded_clipboard_) {
    return;
  }
  last_recorded_clipboard_ = text;
  // Fire-and-forget: persistence happens on the backend; the UI thread never
  // waits for it.
  api_->clipboard_record(to_utf8(text));
}

void MainWindow::ShowLauncher(bool reset_query) {
  // Never show the UI mid-shutdown.
  if (quitting_) return;
  // An explicit summon (hotkey, second launch, tray) must work even when
  // the first search response never painted. The old startup_presented_
  // gate silently swallowed every summon until some answer rendered — on
  // a big disk the catalog crawl could starve that first paint for hours,
  // leaving the launcher unreachable while the tray said "Ready". Show
  // the panel and kick a search so rows arrive; the automatic startup
  // show still waits for the first native rows (ApplyResults).
  if (!startup_presented_) {
    SearchAsync(std::wstring(QueryBox().Text()));
  }
  if (reset_query) {
    actions_mode_ = false;
    HintBar().Text(t("navigationHint"));
    DismissAiPanel();
    DismissDetailPanel();
    QueryBox().Text(L"");
    SearchAsync(std::wstring(L""));
  }
  // Re-evaluate pointer monitor and DPI for every summon; users may have
  // moved between displays or changed scaling since app startup.
  position_launcher(WindowHandle());
  this->Activate();
  // The hotkey path runs in a WM_HOTKEY handler, which grants the
  // foreground right; claiming it explicitly also covers the tray-open
  // path and the first re-summon after AppWindow().Hide(), which WinUI
  // otherwise shows without bringing to the foreground.
  if (HWND hwnd = WindowHandle()) {
    ::SetForegroundWindow(hwnd);
  }
  // Focusing synchronously with the show races the activation: the caret
  // never appears and the first keystrokes land nowhere, so the user had
  // to click the panel before it accepted typing. Queue the focus for
  // after the activation tick settles.
  DispatcherQueue().TryEnqueue([this]() {
    QueryBox().Focus(winrt::Microsoft::UI::Xaml::FocusState::Programmatic);
  });
}

void MainWindow::HideLauncher() { this->AppWindow().Hide(); }

void MainWindow::QuitApplication() {
  if (quitting_) return;
  quitting_ = true;
  std::fprintf(stderr, "quit: QuitApplication enter\n");
  std::fflush(stderr);
  // The update window hides on close; let an explicit quit close it for
  // real, otherwise its Closing veto keeps the process alive.
  if (update_window_) update_window_->AllowClose();

  // Release native resources before closing their owner HWND.
  if (expansion_hook_) {
    ::UnhookWindowsHookEx(expansion_hook_);
    expansion_hook_ = nullptr;
  }
  g_expansion_window = nullptr;
  if (HWND hwnd = WindowHandle()) {
    auto const property = fulcrum::windows::InstanceProperty();
    ::RemovePropW(hwnd, property.c_str());
    ::UnregisterHotKey(hwnd, kHotkeyIdPrimary);
    ::UnregisterHotKey(hwnd, kHotkeyIdFallback);
    if (clipboard_listener_installed_.exchange(false)) {
      ::RemoveClipboardFormatListener(hwnd);
    }
  }
  fs_watch_.Stop();
  tray_icon_.reset();

  // RVT1 Shutdown can join Racket worker threads: never block WinUI's
  // event pump while stopping them. Exit the *application*, not one window.
  //
  // The exit request closes every owned window explicitly before leaving
  // the message loop: in the packaged acceptance Application.Exit alone
  // closed the settings and update windows but left the borderless main
  // window alive with an idle pump. A watchdog bounds the whole shutdown:
  // after the grace period it requests the exit again, and if the process
  // is still alive five seconds later it terminates itself — an explicit
  // quit must always end the process (the OS releases the instance lease).
  if (backend_) {
    auto backend = backend_;
    auto dispatcher = DispatcherQueue();
    auto exit_once = std::make_shared<std::atomic_bool>(false);
    auto request_exit = [this, dispatcher, exit_once]() {
      if (!exit_once->exchange(true)) {
        std::fprintf(stderr, "quit: requesting window close + Application.Exit\n");
        std::fflush(stderr);
        dispatcher.TryEnqueue([this] {
          std::fprintf(stderr, "quit: closing owned windows\n");
          std::fflush(stderr);
          if (settings_window_) settings_window_.Close();
          if (update_window_) update_window_->CloseForQuit();
          this->Close();  // quitting_ == true: the Closing handler allows it
          std::fprintf(stderr, "quit: Application.Exit\n");
          std::fflush(stderr);
          Microsoft::UI::Xaml::Application::Current().Exit();
        });
      }
    };
    std::thread([backend = std::move(backend), request_exit]() mutable {
      try { backend->stop(); } catch (...) { /* still exit the host */ }
      std::fprintf(stderr, "quit: backend stop returned\n");
      std::fflush(stderr);
      request_exit();
    }).detach();
    std::thread([request_exit]() {
      std::this_thread::sleep_for(std::chrono::seconds(10));
      std::fprintf(stderr, "quit: watchdog grace elapsed\n");
      std::fflush(stderr);
      request_exit();
      std::this_thread::sleep_for(std::chrono::seconds(5));
      std::fprintf(stderr, "quit: forcing termination after grace\n");
      std::fflush(stderr);
      ::TerminateProcess(::GetCurrentProcess(), 0);
    }).detach();
  } else {
    Microsoft::UI::Xaml::Application::Current().Exit();
  }
}

void MainWindow::ApplyLanguage() {
  QueryBox().PlaceholderText(t("searchPlaceholder"));
  HintBar().Text(actions_mode_ ? t("navigationHintActions")
                               : t("navigationHint"));
  DetailHeader().Text(t("detailTitle"));
  if (!api_) {
    StatusText().Text(t("startingStatus"));
    StatusBar().Message(t("startingStatus"));
  }
}

void MainWindow::WriteClipboardText(std::wstring const& text) {
  if (!::OpenClipboard(nullptr)) {
    return;
  }
  auto const bytes = (text.size() + 1) * sizeof(wchar_t);
  if (HANDLE handle = ::GlobalAlloc(GMEM_MOVEABLE, bytes)) {
    if (void* locked = ::GlobalLock(handle)) {
      memcpy(locked, text.c_str(), bytes);
      ::GlobalUnlock(handle);
      ::EmptyClipboard();
      if (::SetClipboardData(CF_UNICODETEXT, handle) == nullptr) {
        ::GlobalFree(handle);
      }
    } else {
      ::GlobalFree(handle);
    }
  }
  ::CloseClipboard();
}

void MainWindow::PasteToFrontmost(std::wstring const& text) {
  WriteClipboardText(text);
  // Hiding the overlay returns focus to the window the user came from.
  HideLauncher();
  std::thread([text]() {
    std::this_thread::sleep_for(std::chrono::milliseconds(180));
    INPUT inputs[4]{};
    for (auto& input : inputs) {
      input.type = INPUT_KEYBOARD;
    }
    inputs[0].ki.wVk = VK_CONTROL;
    inputs[1].ki.wVk = 'V';
    inputs[2].ki.wVk = 'V';
    inputs[2].ki.dwFlags = KEYEVENTF_KEYUP;
    inputs[3].ki.wVk = VK_CONTROL;
    inputs[3].ki.dwFlags = KEYEVENTF_KEYUP;
    ::SendInput(4, inputs, sizeof(INPUT));
  }).detach();
}

void MainWindow::ApplyTheme(std::string const& theme) {
  try {
    auto element = this->Content().try_as<
        winrt::Microsoft::UI::Xaml::FrameworkElement>();
    if (element == nullptr) {
      return;
    }
    if (theme == "dark") {
      element.RequestedTheme(
          winrt::Microsoft::UI::Xaml::ElementTheme::Dark);
    } else if (theme == "light") {
      element.RequestedTheme(
          winrt::Microsoft::UI::Xaml::ElementTheme::Light);
    } else {
      element.RequestedTheme(
          winrt::Microsoft::UI::Xaml::ElementTheme::Default);
    }
  } catch (...) {
    // Theme application must never take the launcher down.
  }
}

void MainWindow::ApplyHotkey(std::string const& spec) {
  HWND hwnd = WindowHandle();
  if (hwnd == nullptr) {
    return;
  }
  ::UnregisterHotKey(hwnd, kHotkeyIdPrimary);
  ::UnregisterHotKey(hwnd, kHotkeyIdFallback);
  hotkey_atom_ = 0;
  HotkeyBinding binding;
  if (parse_hotkey(spec, binding) &&
      ::RegisterHotKey(hwnd, kHotkeyIdPrimary,
                       binding.mods | MOD_NOREPEAT, binding.vk)) {
    hotkey_atom_ = kHotkeyIdPrimary;
    return;
  }
  // The spec did not parse or the combo is taken: the honest fallback
  // keeps the launcher reachable.
  if (::RegisterHotKey(hwnd, kHotkeyIdFallback,
                       MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_SPACE)) {
    hotkey_atom_ = kHotkeyIdFallback;
    if (spec != "ctrl+alt+space") {
      SetStatusOk(t("hotkeyFallbackStatus"));
    }
  } else {
    SetStatusError(t("hotkeyTakenStatus"));
  }
}

void MainWindow::ApplyAiStream(rivet_app::AiStream const& stream) {
  UpdatePanelHeight();
  if (stream.phase == "idle") {
    DismissAiPanel();
    return;
  }
  AiPanel().Visibility(
      winrt::Microsoft::UI::Xaml::Visibility::Visible);
  AiText().Text(to_wide(stream.text));
  if (stream.phase == "running") {
    AiPhase().Text(t("aiRunning"));
  } else if (stream.phase == "error") {
    AiPhase().Text(t("aiFailed"));
  } else {
    AiPhase().Text(t("aiAnswer"));
  }
}

void MainWindow::DismissAiPanel() {
  UpdatePanelHeight();
  AiPanel().Visibility(winrt::Microsoft::UI::Xaml::Visibility::Collapsed);
}

void MainWindow::ApplyPluginDetail(rivet_app::DetailView const& view) {
  UpdatePanelHeight();
  DetailPanel().Visibility(winrt::Microsoft::UI::Xaml::Visibility::Visible);
  DetailText().Text(to_wide(view.text));
  auto items = winrt::single_threaded_observable_vector<winrt::hstring>();
  for (auto const& pair : view.metadata) {
    if (pair.size() >= 2) {
      items.Append(to_wide(pair[0]) + L"  ·  " + to_wide(pair[1]));
    }
  }
  DetailMetadata().ItemsSource(items);
}

void MainWindow::DismissDetailPanel() {
  UpdatePanelHeight();
  DetailPanel().Visibility(winrt::Microsoft::UI::Xaml::Visibility::Collapsed);
}

void MainWindow::RefreshForRevision() {
  // Catalog batches nudge roughly every 750 ms. A 400-ms revision
  // timer started another query BEFORE the prior Windows PowerShell search
  // returned; each new generation discarded the prior answer, so typing
  // 'find <name>' could display no files for the entire catalog crawl.
  // Wait for a genuine quiet period (> the batch cadence), and never
  // invalidate an in-flight answer to the SAME on-screen query here.
  // Only a user edit should invalidate its prior query immediately.
  if (query_timer_.IsRunning()) return;
  revision_timer_.Interval(std::chrono::milliseconds{1200});
  revision_timer_.Stop();
  revision_timer_.Start();
}

void MainWindow::OnRevisionTimerTick(
    winrt::Windows::Foundation::IInspectable const&,
    winrt::Windows::Foundation::IInspectable const&) {
  // Never invalidate an in-flight answer to the same on-screen query:
  // SearchAsync bumps the generation, so refreshing while an answer is
  // still travelling discards it. During the initial catalog crawl that
  // starvation could last the whole crawl — the first paint never
  // happened, and with the old summon gate every hotkey/second-launch
  // summon silently no-oped. Skip this tick; the next revision nudge
  // (including the crawl's final forced one) reschedules the refresh.
  if (search_in_flight_generation_.load() != 0) return;
  SearchAsync(std::wstring(QueryBox().Text()));
}

void MainWindow::OnQueryTimerTick(
    winrt::Windows::Foundation::IInspectable const&,
    winrt::Windows::Foundation::IInspectable const&) {
  SearchAsync(std::wstring(QueryBox().Text()));
}

void MainWindow::PullHostSettings() {
  if (api_ == nullptr) {
    return;
  }
  auto const dispatcher = DispatcherQueue();
  auto const weak = get_weak();
  auto api = api_;
  std::thread([weak, api, dispatcher]() mutable {
    std::string hotkey;
    std::string theme;
    std::string language;
    try {
      hotkey = api->get_hotkey().get();
    } catch (...) {
    }
    try {
      theme = api->get_theme().get();
    } catch (...) {
    }
    try {
      // Row shape per the backend settings-list contract: [key, value, …].
      auto const rows = api->settings_list().get();
      for (auto const& row : rows) {
        if (row.size() >= 2 && row[0] == "language") {
          language = row[1];
        }
      }
    } catch (...) {
    }
    dispatcher.TryEnqueue(
        [weak, hotkey, theme, language]() mutable {
          if (auto window = weak.get()) {
            set_i18n_language(language);
            window->ApplyLanguage();
            if (window->settings_window_) {
              winrt::get_self<SettingsWindow>(window->settings_window_)
                  ->RefreshLanguage(language);
            }
            if (window->update_window_) {
              window->update_window_->RefreshLanguage(language);
            }
            if (!hotkey.empty()) {
              window->ApplyHotkey(hotkey);
            }
            if (!theme.empty()) {
              window->ApplyTheme(theme);
            }
          }
        });
  }).detach();
}

void MainWindow::QueryBox_TextChanged(
    winrt::Windows::Foundation::IInspectable const&,
    Microsoft::UI::Xaml::Controls::TextChangedEventArgs const&) {
  // Invalidate any previous response immediately, even during debounce.
  // Coalescing edits prevents overlapping PowerShell searches for prefixes.
  search_generation_.fetch_add(1);
  query_timer_.Stop();
  query_timer_.Start();
}

void MainWindow::QueryBox_KeyDown(
    winrt::Windows::Foundation::IInspectable const&,
    Microsoft::UI::Xaml::Input::KeyRoutedEventArgs const& args) {
  // ⌘K equivalent: Ctrl+K opens the selected row's secondary actions.
  // Plain Win32 state read: the WinUI InputKeyboardSource projection is
  // not worth its include surface for one modifier check.
  const bool ctrl_down = (::GetAsyncKeyState(VK_CONTROL) & 0x8000) != 0;
  const bool shift_down = (::GetAsyncKeyState(VK_SHIFT) & 0x8000) != 0;
  // IME composition guard (docs/cross-platform-interaction.md): while a
  // composition session is open, Enter/arrows/Tab/Esc/Ctrl+K belong to
  // the IME — no execution, no selection move, no layer change; the
  // first Esc cancels only the composition. Fall through without
  // touching the key.
  if (IsImeComposing()) {
    switch (args.Key()) {
      case winrt::Windows::System::VirtualKey::Enter:
      case winrt::Windows::System::VirtualKey::Up:
      case winrt::Windows::System::VirtualKey::Down:
      case winrt::Windows::System::VirtualKey::Tab:
      case winrt::Windows::System::VirtualKey::Escape:
        return;
      case winrt::Windows::System::VirtualKey::K:
        if (ctrl_down) return;
        break;
      default:
        break;
    }
  }
  if (args.Key() == winrt::Windows::System::VirtualKey::K && ctrl_down) {
    ShowActionsForSelection();
    args.Handled(true);
    return;
  }
  // Ctrl+Y reveals the selected masked clipboard row (local-only RPC).
  if (args.Key() == winrt::Windows::System::VirtualKey::Y && ctrl_down) {
    RevealSensitiveSelection();
    args.Handled(true);
    return;
  }
  switch (args.Key()) {
    case winrt::Windows::System::VirtualKey::Tab:
      // Shift+Tab returns to the query — strictly reversed, never
      // skipping layers.
      if (shift_down) {
        QueryBox().Focus(
            winrt::Microsoft::UI::Xaml::FocusState::Programmatic);
        args.Handled(true);
        break;
      }
      // Autocomplete the selected row's title into the query field;
      // with nothing to complete, focus moves to the results list — the
      // second tab stop as a whole (design v2 focus contract).
      if (actions_mode_) {
        ResultsList().Focus(
            winrt::Microsoft::UI::Xaml::FocusState::Keyboard);
        args.Handled(true);
        break;
      }
      if (auto const index = ResultsList().SelectedIndex();
          index >= 0 && index < static_cast<int>(rows_.size())) {
        QueryBox().Text(to_wide(rows_[static_cast<std::size_t>(index)].title));
        QueryBox().Focus(
            winrt::Microsoft::UI::Xaml::FocusState::Programmatic);
      } else {
        ResultsList().Focus(
            winrt::Microsoft::UI::Xaml::FocusState::Keyboard);
      }
      args.Handled(true);
      break;
    case winrt::Windows::System::VirtualKey::Down:
      MoveSelection(1);
      args.Handled(true);
      break;
    case winrt::Windows::System::VirtualKey::Up:
      MoveSelection(-1);
      args.Handled(true);
      break;
    case winrt::Windows::System::VirtualKey::Enter:
      RunSelected();
      args.Handled(true);
      break;
    case winrt::Windows::System::VirtualKey::Escape:
      // Inside the action panel: back to the search rows first.
      if (actions_mode_) {
        CloseActions();
        args.Handled(true);
        break;
      }
      // The Esc ladder from docs/cross-platform-interaction.md: a plugin
      // detail view dismisses before a finished AI answer, matching the
      // macOS and Linux hosts.
      if (DetailPanel().Visibility() ==
          winrt::Microsoft::UI::Xaml::Visibility::Visible) {
        DismissDetailPanel();
        args.Handled(true);
        break;
      }
      if (AiPanel().Visibility() ==
          winrt::Microsoft::UI::Xaml::Visibility::Visible) {
        DismissAiPanel();
        args.Handled(true);
        break;
      }
      // Alfred/Raycast convention: clear the query first, hide only when
      // it is already empty.
      if (QueryBox().Text().empty()) {
        HideLauncher();
      } else {
        QueryBox().Text(L"");
        SearchAsync(L"");
        QueryBox().Focus(
            winrt::Microsoft::UI::Xaml::FocusState::Programmatic);
      }
      args.Handled(true);
      break;
    default:
      break;
  }
}

void MainWindow::ResultsList_DoubleTapped(
    winrt::Windows::Foundation::IInspectable const&,
    Microsoft::UI::Xaml::Input::DoubleTappedRoutedEventArgs const&) {
  RunSelected();
}

winrt::fire_and_forget MainWindow::SearchAsync(std::wstring const& query) {
  if (api_ == nullptr) {
    co_return;
  }
  auto const generation = search_generation_.fetch_add(1) + 1;
  search_in_flight_generation_.store(generation);
  auto const dispatcher = DispatcherQueue();
  auto const weak = get_weak();
  auto api = api_;
  auto const utf8_query = to_utf8(query);

  try {
    co_await winrt::resume_background();
    auto const raw_rows = api->search(utf8_query).get();
    std::vector<rivet_app::ResultRow> rows;
    rows.reserve(raw_rows.size());
    for (auto const& cells : raw_rows) {
      rows.push_back(rivet_app::ResultRow::from(cells));
    }
    dispatcher.TryEnqueue([weak, rows = std::move(rows), generation]() mutable {
      if (auto window = weak.get()) {
        // This answer is no longer in flight even when a newer query
        // superseded it; only the matching generation clears the marker.
        auto expected = generation;
        window->search_in_flight_generation_.compare_exchange_strong(
            expected, 0);
        // Only the newest query may paint; stale completions are dropped.
        if (generation == window->search_generation_.load()) {
          window->ApplyResults(std::move(rows));
        }
      }
    });
  } catch (std::exception const& e) {
    auto message = std::string(e.what());
    dispatcher.TryEnqueue([weak, message = std::move(message), generation] {
      if (auto window = weak.get()) {
        auto expected = generation;
        window->search_in_flight_generation_.compare_exchange_strong(
            expected, 0);
        if (generation != window->search_generation_.load()) return;
        window->SetStatusError(to_wide(message));
        if (!window->startup_presented_) {
          window->startup_presented_ = true;
          window->ShowLauncher(false);
        }
      }
    });
  }
}

void MainWindow::ApplyActions(std::vector<rivet_app::ResultRow> rows,
                              rivet_app::ResultRow const& parent) {
  ApplyResults(std::move(rows), /*actions=*/true);
  HintBar().Text(t("navigationHintActions"));
  UpdatePanelHeight();
  // Mode bar: the layer's exit pill and the row it acts on — "which
  // layer am I in" is visible, not read (design v2).
  ActionsModeTitle().Text(std::wstring(t("actionsLabel")) + L" " +
                          to_wide(parent.title));
  ActionsModeBadge().Text(to_wide(parent.badge));
  ActionsModeBadge().Visibility(
      parent.badge.empty() ? winrt::Microsoft::UI::Xaml::Visibility::Collapsed
                           : winrt::Microsoft::UI::Xaml::Visibility::Visible);
  ActionsModebar().Visibility(winrt::Microsoft::UI::Xaml::Visibility::Visible);
}

namespace {

bool rows_identical(std::vector<rivet_app::ResultRow> const& a,
                    std::vector<rivet_app::ResultRow> const& b) {
  if (a.size() != b.size()) {
    return false;
  }
  for (std::size_t i = 0; i < a.size(); ++i) {
    auto const& x = a[i];
    auto const& y = b[i];
    if (x.id != y.id || x.title != y.title || x.subtitle != y.subtitle ||
        x.kind != y.kind || x.arg != y.arg || x.icon != y.icon ||
        x.hint != y.hint || x.badge != y.badge) {
      return false;
    }
  }
  return true;
}

}  // namespace

void MainWindow::ApplyResults(std::vector<rivet_app::ResultRow> rows,
                              bool actions) {
  actions_mode_ = actions;
  // A revision-driven re-run usually returns exactly the rows on screen.
  // Rebuilding anyway cleared the whole ListView — the launcher jumped and
  // the selection snapped back to the top on every catalog batch.
  if (rows_identical(rows_, rows)) {
    return;
  }
  // When the rebuild is real, keep the user's selection if the selected
  // row survived the update. Esc-from-actions restore wins: the
  // originating row comes back by item id, never the first row.
  std::string selected_id;
  std::string selected_arg;
  if (!pending_restore_id_.empty()) {
    selected_id = pending_restore_id_;
    selected_arg = pending_restore_arg_;
    pending_restore_id_.clear();
    pending_restore_arg_.clear();
  } else {
    auto const previous = ResultsList().SelectedIndex();
    if (previous >= 0 && previous < static_cast<int>(rows_.size())) {
      selected_id = rows_[static_cast<std::size_t>(previous)].id;
      selected_arg = rows_[static_cast<std::size_t>(previous)].arg;
    }
  }
  rows_ = std::move(rows);
  auto items = ResultsList().Items();
  items.Clear();
  enter_chips_.clear();
  selection_rings_.clear();
  auto const sensitive_label = t("sensitiveBadge");  // t() already returns wstring
  for (auto const& row : rows_) {
    auto content = build_row_content(row, ResultsList().ActualTheme(),
                                     sensitive_label);
    enter_chips_.push_back(content.enter_chip);
    selection_rings_.push_back(content.selection_ring);
    winrt::Microsoft::UI::Xaml::Controls::ListViewItem item;
    item.Content(content.root);
    if (actions) {
      // Actions layer: selection reads as the neutral hover plus the
      // 1.5px inset accent-text ring, not the amber fill — "which layer
      // am I in" is visible, not read. ThemeResource resolves through
      // the element's own resources first, so per-item overrides swap
      // the selection brushes for this container only.
      namespace wum = winrt::Microsoft::UI::Xaml::Media;
      auto const hover = wum::SolidColorBrush{
          hover_color(ResultsList().ActualTheme())};
      auto const transparent = wum::SolidColorBrush{
          winrt::Windows::UI::Color{0x00, 0, 0, 0}};
      item.Resources().Insert(
          winrt::box_value(L"ListViewItemBackgroundSelected"), hover);
      item.Resources().Insert(
          winrt::box_value(L"ListViewItemBackgroundSelectedPointerOver"),
          hover);
      item.Resources().Insert(
          winrt::box_value(L"ListViewItemBackgroundSelectedPressed"),
          transparent);
    }
    items.Append(item);
  }
  if (!rows_.empty()) {
    auto preserved = -1;
    if (!selected_id.empty()) {
      for (std::size_t i = 0; i < rows_.size(); ++i) {
        if (rows_[i].id == selected_id && rows_[i].arg == selected_arg) {
          preserved = static_cast<int>(i);
          break;
        }
      }
    }
    ResultsList().SelectedIndex(preserved >= 0 ? preserved : 0);
    if (preserved > 0) {
      ResultsList().ScrollIntoView(ResultsList().SelectedItem());
    }
  } else {
    ResultsList().SelectedIndex(-1);
  }
  UpdateEnterChips();
  UpdatePanelHeight();
  if (!startup_presented_) {
    startup_presented_ = true;
    // Login-run stays resident in the tray/hotkey, without flashing the UI.
    if (!fulcrum::windows::BackgroundLaunch()) {
      ShowLauncher(false);  // show only after the first native rows are built
    }
  }
}

void MainWindow::UpdateEnterChips() {
  auto const selected = ResultsList().SelectedIndex();
  for (std::size_t i = 0; i < enter_chips_.size(); ++i) {
    const bool is_selected = static_cast<int>(i) == selected;
    enter_chips_[i].Visibility(
        is_selected ? winrt::Microsoft::UI::Xaml::Visibility::Visible
                    : winrt::Microsoft::UI::Xaml::Visibility::Collapsed);
    if (i < selection_rings_.size()) {
      // Actions layer: the 1.5px inset ring marks the selected action;
      // outside it the ring is the 2px focus ring and only shows while
      // the list owns keyboard focus. Focus and selection stay two
      // different visuals in normal mode.
      const bool ring = is_selected && (actions_mode_ || list_has_focus_);
      selection_rings_[i].BorderThickness(actions_mode_
                                              ? winrt::Microsoft::UI::Xaml::
                                                    ThicknessHelper::FromUniformLength(1.5)
                                              : winrt::Microsoft::UI::Xaml::
                                                    ThicknessHelper::FromUniformLength(2));
      selection_rings_[i].Visibility(
          ring ? winrt::Microsoft::UI::Xaml::Visibility::Visible
               : winrt::Microsoft::UI::Xaml::Visibility::Collapsed);
    }
  }
}

bool MainWindow::IsImeComposing() {
  return ime_composition_open(WindowHandle());
}

void MainWindow::ActionsBack_Click(
    winrt::Windows::Foundation::IInspectable const&,
    winrt::Microsoft::UI::Xaml::RoutedEventArgs const&) {
  CloseActions();
}

void MainWindow::RevealSensitiveSelection() {
  auto const index = ResultsList().SelectedIndex();
  if (index < 0 || index >= static_cast<int>(rows_.size()) || api_ == nullptr ||
      actions_mode_) {
    return;
  }
  auto const row = rows_[static_cast<std::size_t>(index)];
  if (!meta_sensitive(row.meta)) {
    return;
  }
  auto const dispatcher = DispatcherQueue();
  auto const weak = get_weak();
  auto api = api_;
  std::thread([weak, api, dispatcher, row]() mutable {
    try {
      auto const raw = api->clipboard_reveal(row.arg).get();
      dispatcher.TryEnqueue([weak, row, raw]() mutable {
        if (auto window = weak.get()) {
          window->ApplyReveal(row, raw);
        }
      });
    } catch (...) {
      // Reveal is best-effort: the masked row simply stays masked.
    }
  }).detach();
}

void MainWindow::ApplyReveal(rivet_app::ResultRow const& row,
                             std::string const& raw) {
  auto rows = rows_;
  for (auto& r : rows) {
    if (r.id == row.id && r.arg == row.arg && r.title == row.title) {
      auto text = raw;
      std::replace(text.begin(), text.end(), '\n', ' ');
      if (text.size() > 120) {
        text = text.substr(0, 120) + "\u2026";
      }
      r.title = text;
      break;
    }
  }
  // Hand ApplyResults a mutated copy: rows_identical() compares the incoming
  // rows against the on-screen rows_, so passing rows_ itself (mutated in
  // place) would read as "no change" and skip the rebuild — the reveal then
  // never reached the screen. The copy differs, forcing the rebuild; the
  // selection preserves by id/arg and the raw text lives in host memory only.
  ApplyResults(std::move(rows), actions_mode_);
}

void MainWindow::UpdatePanelHeight() {
  // Stable panel: 680 x 640 at most, fitted to the work area (55% wide,
  // 65% high) on summon by position_launcher(). Row, action, detail and AI
  // updates never resize the visible launcher.
}

void MainWindow::MoveSelection(int delta) {
  auto const count = static_cast<int>(rows_.size());
  if (count == 0) {
    return;
  }
  auto const current = ResultsList().SelectedIndex();
  auto const next = std::clamp(current + delta, 0, count - 1);
  ResultsList().SelectedIndex(next);
  ResultsList().ScrollIntoView(ResultsList().SelectedItem());
}

void MainWindow::ShowActionsForSelection() {
  auto const index = ResultsList().SelectedIndex();
  if (index < 0 || index >= static_cast<int>(rows_.size()) || api_ == nullptr ||
      actions_mode_) {
    return;
  }
  auto const row = rows_[static_cast<std::size_t>(index)];
  search_rows_ = rows_;
  actions_parent_id_ = row.id;
  actions_parent_arg_ = row.arg;
  auto const dispatcher = DispatcherQueue();
  auto const weak = get_weak();
  auto api = api_;

  std::thread([weak, api, dispatcher, row]() mutable {
    try {
      auto const raw_actions = api->row_actions(row.id, row.arg).get();
      std::vector<rivet_app::ResultRow> actions;
      actions.reserve(raw_actions.size());
      for (auto const& cells : raw_actions) {
        actions.push_back(rivet_app::ResultRow::from(cells));
      }
      dispatcher.TryEnqueue([weak, actions = std::move(actions), row]() mutable {
        if (auto window = weak.get()) {
          window->ApplyActions(std::move(actions), row);
          if (window->rows_.empty()) {
            window->SetStatusError(t("noSecondaryActions"));
          }
        }
      });
    } catch (std::exception const& e) {
      auto message = std::string(e.what());
      dispatcher.TryEnqueue([weak, message = std::move(message)] {
        if (auto window = weak.get()) {
          window->SetStatusError(to_wide(message));
        }
      });
    }
  }).detach();
}

void MainWindow::CloseActions() {
  // Esc restores the originating row by item id — never the first row;
  // a row filtered away falls back to the primary action.
  pending_restore_id_ = actions_parent_id_;
  pending_restore_arg_ = actions_parent_arg_;
  actions_mode_ = false;
  auto saved = std::move(search_rows_);
  search_rows_.clear();
  ApplyResults(std::move(saved));
  ActionsModebar().Visibility(
      winrt::Microsoft::UI::Xaml::Visibility::Collapsed);
  HintBar().Text(t("navigationHint"));
  QueryBox().Focus(winrt::Microsoft::UI::Xaml::FocusState::Programmatic);
}

void MainWindow::RunSelected() {
  auto const index = ResultsList().SelectedIndex();
  if (index < 0 || index >= static_cast<int>(rows_.size()) || api_ == nullptr) {
    return;
  }
  auto const row = rows_[static_cast<std::size_t>(index)];

  // Update-flow parity with macOS: all three update rows open the dedicated
  // update window (check first; download/install happen there). The launcher
  // never drives an update transfer from a row press.
  if (row.id == "update.check" || row.id == "update.download" ||
      row.id == "update.install") {
    HideLauncher();
    ShowUpdateWindow(true);
    return;
  }

  auto const dispatcher = DispatcherQueue();
  auto const weak = get_weak();
  auto api = api_;

  // Fast typing outruns async result repaints: the displayed rows can be
  // one generation behind the query box, so a `!g vflash 刷写` entered
  // mid-repaint would open the search for an earlier tail. Re-run the
  // final query first, then act on the freshest row for this selection —
  // same id+title falls through to the new top row.
  auto const query = to_utf8(std::wstring(QueryBox().Text()));

  // Side effects (app launch, plugin run) belong off the UI thread; the
  // backend Events that follow drive the actual clipboard/URL work.
  std::thread([weak, api, dispatcher, row, query]() mutable {
    try {
      auto fresh_row = row;
      if (!query.empty()) {
        auto const fresh_rows = api->search(query).get();
        for (auto const& cells : fresh_rows) {
          rivet_app::ResultRow const candidate = rivet_app::ResultRow::from(cells);
          if (candidate.id == row.id && candidate.title == row.title) {
            fresh_row = candidate;
            break;
          }
        }
      }
      auto const status = api->run_action(fresh_row.id, fresh_row.arg).get();
      auto const action_row = fresh_row;
      dispatcher.TryEnqueue([weak, dispatcher, status, row, action_row]() mutable {
        if (auto window = weak.get()) {
          if (status == "ok" || status == "launched" || status == "copied" ||
              status == "opened") {
            if (window->actions_mode_) {
              // A mutating action (pin, delete, copy) keeps the launcher
              // open, back on the search rows.
              window->CloseActions();
            } else {
              window->HideLauncher();
            }
          } else if (status == "started") {
            // AI run: the request continues on a backend thread; the
            // ai-stream State drives the streaming panel.
            window->SetStatusOk(t("aiRunning"));
          } else if (status == "stay") {
            // The result is meant to be read (update check, ...): the
            // event already wrote the status line; keep the panel open.
          } else if (status == "detail") {
            // FPP2 plugin detail: fetch the payload and show it in the
            // panel slot. The RPC runs off the UI thread; the result
            // paints through the dispatcher (captured below — the
            // TryEnqueue lambda would not otherwise see it).
            window->DismissDetailPanel();
            auto api2 = window->api_;
            auto const row_id = action_row.id;   // rows are already UTF-8
            auto const row_arg = action_row.arg;
            std::thread([weak, dispatcher, api2, row_id, row_arg]() mutable {
              try {
                auto view = api2->plugin_detail(row_id, row_arg).get();
                dispatcher.TryEnqueue([weak, view]() mutable {
                  if (auto window = weak.get()) {
                    window->ApplyPluginDetail(view);
                  }
                });
              } catch (std::exception const& e) {
                auto message = std::string(e.what());
                dispatcher.TryEnqueue([weak, message = std::move(message)] {
                  if (auto window = weak.get()) {
                    window->SetStatusError(to_wide(message));
                  }
                });
              }
            }).detach();
          } else if (status == "delegated") {
            // Host-native actions: window commands reach other apps'
            // windows; about.open and settings.open render this app's own
            // windows.
            if (action_row.id == "file.open" || action_row.id == "file.reveal") {
              // Execute on the foreground UI thread before hiding. Passing
              // the literal filesystem path avoids URI decoding and quoting.
              std::filesystem::path target(to_wide(action_row.arg));
              if (action_row.id == "file.reveal") {
                auto parent = target.parent_path();
                if (!parent.empty()) target = parent;
              }
              std::error_code ec;
              if (!target.is_absolute() || !std::filesystem::exists(target, ec) || ec) {
                window->SetStatusError(L"File or folder is unavailable.");
              } else {
                auto const result = ::ShellExecuteW(
                    nullptr, L"open", target.c_str(), nullptr, nullptr,
                    SW_SHOWNORMAL);
                if (reinterpret_cast<INT_PTR>(result) > 32) {
                  window->HideLauncher();
                } else {
                  window->SetStatusError(L"Unable to open file or folder.");
                }
              }
            } else if (action_row.id == "about.open") {
              window->ShowAbout();
            } else if (action_row.id == "settings.open") {
              window->HideLauncher();
              window->ShowSettings();
            } else if (fulcrum::RunWindowCommand(action_row.id)) {
              window->HideLauncher();
            } else {
              window->SetStatusError(L"No window found to manage.");
            }
          } else {
            window->SetStatusError(to_wide(status));
          }
        }
      });
    } catch (std::exception const& e) {
      auto message = std::string(e.what());
      dispatcher.TryEnqueue([weak, message = std::move(message)] {
        if (auto window = weak.get()) {
          window->SetStatusError(to_wide(message));
        }
      });
    }
  }).detach();
}

// ---- about ----------------------------------------------------------------

// Unlike the transient Alt+Space search panel, About owns an independent
// titled window. A ContentDialog attached to Content().XamlRoot() remained
// invisible while the launcher was hidden (#149).
void MainWindow::ShowAbout() {
  namespace mxc = winrt::Microsoft::UI::Xaml::Controls;
  namespace mx = winrt::Microsoft::UI::Xaml;

  if (about_window_) {
    about_window_.Activate();
    if (HWND hwnd = rivet::system::NativeWindowHandle(about_window_)) {
      ::SetForegroundWindow(hwnd);
    }
    return;
  }

  auto panel = mxc::StackPanel{};
  panel.Spacing(10);

  auto version = mxc::TextBlock{};
  version.Text(winrt::hstring(L"Fulcrum v" + to_wide(rivet_app::kVersion)));
  version.FontSize(22);
  version.TextAlignment(mx::TextAlignment::Center);

  auto tagline = mxc::TextBlock{};
  tagline.Text(t("aboutContent"));
  tagline.TextAlignment(mx::TextAlignment::Center);
  tagline.TextWrapping(mx::TextWrapping::Wrap);

  auto license = mxc::TextBlock{};
  license.Text(t("aboutLicense"));
  license.TextAlignment(mx::TextAlignment::Center);
  license.FontSize(12);
  license.Opacity(0.75);

  auto website = mxc::HyperlinkButton{};
  website.Content(winrt::box_value(t("aboutWebsite")));
  website.NavigateUri(
      winrt::Windows::Foundation::Uri{L"https://fulcrum.jrtx.site"});
  website.HorizontalAlignment(mx::HorizontalAlignment::Center);
  website.Padding({0, 0, 0, 0});

  auto issue = mxc::HyperlinkButton{};
  issue.Content(winrt::box_value(t("aboutReportIssue")));
  issue.NavigateUri(winrt::Windows::Foundation::Uri{
      L"https://github.com/turlamai/fulcrum/issues"});
  issue.HorizontalAlignment(mx::HorizontalAlignment::Center);
  issue.Padding({0, 0, 0, 0});

  panel.Children().Append(version);
  panel.Children().Append(tagline);
  panel.Children().Append(license);
  panel.Children().Append(website);
  panel.Children().Append(issue);

  auto content = mxc::Border{};
  content.Padding({24, 20, 24, 20});
  content.Child(panel);

  auto window = mx::Window{};
  window.Title(L"About Fulcrum");
  window.Content(content);
  try {
    if (auto appWindow = window.AppWindow()) {
      appWindow.Resize(winrt::Windows::Graphics::SizeInt32{440, 330});
    }
    (void)rivet::system::ApplyAppIcon(window);
  } catch (...) {
    // Window sizing/icon are optional; never lose the About surface.
  }

  auto weak = get_weak();
  window.Closed([weak](auto&&, auto&&) {
    if (auto owner = weak.get()) {
      owner->about_window_ = nullptr;
    }
  });
  about_window_ = window;
  about_window_.Activate();
  if (HWND hwnd = rivet::system::NativeWindowHandle(about_window_)) {
    ::SetForegroundWindow(hwnd);
  }
}

// ---- settings -------------------------------------------------------------

// The tray menu's "Settings…" and the `settings` launcher row land here: a
// separate top-level window over the backend settings store (the launcher
// overlay hides on focus loss, so settings cannot live inside it). One
// instance; every show re-attaches, which reloads the current values.
void MainWindow::ShowSettings() {
  if (api_ == nullptr) {
    SetStatusError(L"Settings open once the backend is ready.");
    return;
  }
  if (settings_window_ == nullptr) {
    auto window = winrt::make<SettingsWindow>();
    window.Closed([this](auto&&, auto&&) { settings_window_ = nullptr; });
    // The Sync & Updates button opens the same dedicated update window as
    // the tray entry and the launcher update rows (update-flow parity).
    winrt::get_self<SettingsWindow>(window)->SetUpdateOpener(
        [this] { ShowUpdateWindow(true); });
    settings_window_ = window;
  }
  winrt::get_self<SettingsWindow>(settings_window_)->Attach(api_);
  settings_window_.Activate();
  // The tray menu holds the foreground right (TrackPopupMenu's owner), so
  // Activate() alone degrades to a taskbar flash — the same fix ShowAbout
  // needed: claim the foreground explicitly for the settings window.
  if (HWND hwnd = rivet::system::NativeWindowHandle(settings_window_)) {
    ::SetForegroundWindow(hwnd);
  }
}

// ---- update window ----------------------------------------------------------

// One dedicated update window for every entry point (tray, launcher update
// rows, Settings Sync & Updates). The verified MSI handoff lives here — the
// window asks, the host launches the installer and quits into it. Acceptance
// runs present the offline completed-check fixture instead of the network
// (the macOS presentCompletedCheckForAcceptance twin).
void MainWindow::ShowUpdateWindow(bool check) {
  if (api_ == nullptr) {
    SetStatusError(L"Update check once the backend is ready.");
    return;
  }
  if (update_window_ == nullptr) {
    auto weak = get_weak();
    update_window_ = std::make_shared<UpdateWindow>(
        api_, [weak](std::wstring const& path,
                     std::wstring const& version) -> std::wstring {
          auto window = weak.get();
          if (window == nullptr) return L"host window is gone";
          try {
            // The handoff records the manifest version next to the queued
            // MSI so a stale queue is refused at the next launch.
            rivet::update::MsiHandoff::LaunchVerifiedInstaller(
                L"site.jrtx.fulcrum", std::filesystem::path(path), version,
                executable_path());
            // The MSI handoff waits for this PID; share the tray's orderly
            // backend shutdown and WinUI application exit.
            window->QuitApplication();
            return {};
          } catch (std::exception const& e) {
            return to_wide(e.what());
          } catch (...) {
            return L"unknown error";
          }
        });
  }
  if (is_acceptance_run()) {
    update_window_->PresentCompletedCheckForAcceptance();
    return;
  }
  if (check) {
    update_window_->ShowAndCheck();
  } else {
    update_window_->Show();
  }
}

// ---- snippet auto-expansion ----------------------------------------------

void MainWindow::OnExpansionKey(std::uint32_t vk) {
  // The user typing into Fulcrum's own panel must never self-expand.
  if (::GetForegroundWindow() == WindowHandle()) {
    expansion_buffer_.clear();
    return;
  }
  if (vk == VK_BACK) {
    if (!expansion_buffer_.empty()) expansion_buffer_.pop_back();
    return;
  }
  wchar_t ch = 0;
  if (vk == VK_SPACE) {
    ch = L' ';
  } else if ((vk >= 0x21 && vk <= 0x7E) || (vk >= 0xBA && vk <= 0xC0) ||
             (vk >= 0xDB && vk <= 0xDF)) {
    ch = static_cast<wchar_t>(::MapVirtualKeyW(vk, MAPVK_VK_TO_CHAR) & 0xFFFF);
  }
  if (ch == 0) {
    expansion_buffer_.clear();
    return;
  }
  bool const boundary =
      ch == L' ' || ch == L'.' || ch == L',' || ch == L';' || ch == L':' ||
      ch == L'!' || ch == L'?';
  if (!boundary) {
    expansion_buffer_ += ch;
    return;
  }
  std::wstring const candidate = expansion_buffer_;
  expansion_buffer_.clear();
  if (candidate.empty() || !expansion_enabled_) {
    return;
  }
  for (std::size_t i = 0; i < expansion_triggers_.size(); ++i) {
    if (expansion_triggers_[i].first == candidate) {
      expansion_ignore_.store(true, std::memory_order_relaxed);
      HWND const hwnd = WindowHandle();
      if (hwnd != nullptr) {
        ::PostMessageW(hwnd, kExpansionRepairMessage,
                       static_cast<WPARAM>(i), 0);
      }
      break;
    }
  }
}

void MainWindow::RepairExpansion(std::size_t trigger_index) {
  if (trigger_index >= expansion_triggers_.size()) {
    return;
  }
  std::wstring const text = expansion_triggers_[trigger_index].second;
  expansion_ignore_.store(true, std::memory_order_relaxed);
  std::vector<INPUT> inputs;
  // Erase the keyword (the boundary character already landed after it).
  for (std::size_t i = 0; i < expansion_buffer_.size(); ++i) {
    INPUT down{};
    down.type = INPUT_KEYBOARD;
    down.ki.wVk = VK_BACK;
    inputs.push_back(down);
    INPUT up{};
    up.type = INPUT_KEYBOARD;
    up.ki.wVk = VK_BACK;
    up.ki.dwFlags = KEYEVENTF_KEYUP;
    inputs.push_back(up);
  }
  // Type the expansion as unicode key input (no clipboard churn).
  for (wchar_t const unit : text) {
    INPUT down{};
    down.type = INPUT_KEYBOARD;
    down.ki.wVk = 0;
    down.ki.dwFlags = KEYEVENTF_UNICODE;
    down.ki.wScan = static_cast<WORD>(unit);
    inputs.push_back(down);
    INPUT up{};
    up.type = INPUT_KEYBOARD;
    up.ki.wVk = 0;
    up.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
    up.ki.wScan = static_cast<WORD>(unit);
    inputs.push_back(up);
  }
  if (!inputs.empty()) {
    ::SendInput(static_cast<UINT>(inputs.size()), inputs.data(),
                sizeof(INPUT));
  }
  expansion_ignore_.store(false, std::memory_order_relaxed);
}

void MainWindow::InstallExpansionHook() {
  g_expansion_window = this;
  expansion_hook_ = ::SetWindowsHookExW(
      WH_KEYBOARD_LL, expansion_hook_proc, ::GetModuleHandleW(nullptr), 0);
}

void MainWindow::RefreshExpansionData() {
  if (api_ == nullptr) {
    return;
  }
  auto const dispatcher = DispatcherQueue();
  auto const weak = get_weak();
  auto api = api_;
  std::thread([weak, api, dispatcher]() mutable {
    bool enabled = true;
    std::vector<std::pair<std::wstring, std::wstring>> triggers;
    try {
      auto const rows = api->settings_list().get();
      for (auto const& row : rows) {
        if (row.size() >= 3 && row[0] == "expansion-enabled") {
          enabled = row[1] != "off";
        }
      }
      if (enabled) {
        auto const snippets = api->snippet_list().get();
        for (auto const& cells : snippets) {
          if (cells.size() >= 4 && !cells[2].empty() && !cells[3].empty()) {
            triggers.emplace_back(to_wide(cells[2]), to_wide(cells[3]));
          }
        }
      }
    } catch (...) {
      return;  // silent: a failed refresh keeps the previous table
    }
    dispatcher.TryEnqueue(
        [weak, enabled, triggers = std::move(triggers)]() mutable {
          if (auto window = weak.get()) {
            window->expansion_enabled_ = enabled;
            window->expansion_triggers_ = std::move(triggers);
          }
        });
  }).detach();
}

void MainWindow::SetStatusOk(std::wstring const& message) {
  // Routine status lives quietly in the footer; the InfoBar strip is
  // reserved for things that need attention (errors, download failures).
  last_status_ = message;
  StatusText().Text(message);
  StatusBar().IsOpen(false);
}

void MainWindow::SetStatusError(std::wstring const& message) {
  last_status_ = message;
  StatusText().Text(message);
  StatusBar().IsOpen(true);
  StatusBar().Severity(Microsoft::UI::Xaml::Controls::InfoBarSeverity::Error);
  StatusBar().Message(message);
}

// Right-click either status surface → "Copy message": errors and results
// that only live in the status line must be copyable.
void MainWindow::AttachStatusBarCopyAffordance() {
  auto flyout = winrt::Microsoft::UI::Xaml::Controls::MenuFlyout{};
  auto item = winrt::Microsoft::UI::Xaml::Controls::MenuFlyoutItem{};
  item.Text(L"Copy message");
  item.Click([this](auto&&, auto&&) {
    WriteClipboardText(last_status_);
  });
  flyout.Items().Append(item);
  auto footer_flyout = winrt::Microsoft::UI::Xaml::Controls::MenuFlyout{};
  auto footer_item = winrt::Microsoft::UI::Xaml::Controls::MenuFlyoutItem{};
  footer_item.Text(L"Copy message");
  footer_item.Click([this](auto&&, auto&&) {
    WriteClipboardText(last_status_);
  });
  footer_flyout.Items().Append(footer_item);
  StatusBar().ContextFlyout(flyout);
  StatusText().ContextFlyout(footer_flyout);
}

// Silent startup check: the 4-hour throttle and manifest verification are
// backend-owned; this is one cheap RPC the backend may decline. An eligible
// update is presented in the dedicated update window (macOS silent-check
// parity) — never a nag in the transient launcher footer. Failures stay
// silent, and acceptance runs skip the network entirely.
void MainWindow::StartSilentUpdateCheck() {
  if (api_ == nullptr || is_acceptance_run()) {
    return;
  }
  auto const dispatcher = DispatcherQueue();
  auto const weak = get_weak();
  auto api = api_;
  std::thread([weak, api, dispatcher]() mutable {
    try {
      auto const check = api->update_check(false).get();
      if (check.status != "available") {
        return;
      }
      auto const version = to_wide(check.available_version.value_or("?"));
      auto const size = check.size_bytes.value_or(0);
      dispatcher.TryEnqueue([weak, version, size]() mutable {
        if (auto window = weak.get()) {
          if (window->update_window_ == nullptr) {
            window->ShowUpdateWindow(false);
          }
          window->update_window_->PresentAvailable(version, size);
        }
      });
    } catch (...) {
      // silent: network down, feed unreachable — never nag
    }
  }).detach();
}

}  // namespace winrt::RivetHost::implementation

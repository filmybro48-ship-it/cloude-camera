// CloudeCam for Windows: receives H.264 from the iPhone (USB via usbmuxd, or Wi-Fi),
// decodes it and feeds the Cloude Camera (Media Foundation virtual camera, Windows 11).
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <windowsx.h>
#include <shellapi.h>
#include <uxtheme.h>
#include <dwmapi.h>
#include <windns.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfvirtualcamera.h>
#include <atomic>
#include <string>
#include <thread>
#include <vector>
#include <mutex>
#include <algorithm>
#include <deque>
#include <fstream>
#include <ctime>
#include <chrono>
#include "common.h"
#include "usbmux.h"
#include "decoder.h"
#include "bridge.h"
#include "lan_scan.h"
#include "softcam_out.h"
#include "controls.h"

namespace {

HWND g_hwnd, g_ipEdit, g_status, g_logEdit;
std::deque<std::wstring> g_log;
std::atomic<bool> g_run{true};
std::atomic<bool> g_wifiRequested{false};
std::mutex g_mutex;
std::string g_wifiHost;
std::wstring g_statusText = L"Starting...";
VcamBridge g_bridge;
SoftcamOut g_softcam;
ComPtr<IMFVirtualCamera> g_vcam;

constexpr int ID_CONNECT = 101;
constexpr UINT WM_STATUS = WM_APP + 1;
constexpr UINT WM_STATE = WM_APP + 2;
constexpr UINT WM_LINK = WM_APP + 3;
RECT g_pv{};                       // preview rectangle (client coords), recomputed on resize
double g_sc = 1.0;                 // DPI scale
HWND g_panel, g_title, g_ipLabel, g_ipBtn;
HFONT g_font, g_fontBold, g_fontTitle, g_fontMono;
HBRUSH g_bgBrush, g_whiteBrush;
int g_panelContentH = 0, g_panelScroll = 0;
constexpr COLORREF kBg = RGB(20, 20, 24), kPanel = RGB(30, 30, 36), kAccent = RGB(96, 165, 250), kText = RGB(228, 228, 234);
inline int S(int v) { return (int)(v * g_sc + 0.5); }
HWND g_phoneStatus;
std::string g_stateJson;
SOCKET g_sock = INVALID_SOCKET;
std::mutex g_sendMutex;
int g_angle = 0;
bool g_mirror = false;
HWND g_stats;
std::atomic<uint64_t> g_rxPackets{0}, g_rxBytes{0}, g_decoded{0}, g_decodeN{0}, g_decodeUs{0};

void SetStatus(const std::wstring& s) {
    {
        std::lock_guard<std::mutex> lk(g_mutex);
        if (s != g_statusText) {
            g_statusText = s;
            time_t t = time(nullptr); tm lt{}; localtime_s(&lt, &t);
            wchar_t ts[16]; wcsftime(ts, 16, L"%H:%M:%S ", &lt);
            g_log.push_back(std::wstring(ts) + s);
            if (g_log.size() > 300) g_log.pop_front();
            wchar_t tmp[MAX_PATH]; GetTempPathW(MAX_PATH, tmp);
            std::wofstream f(std::wstring(tmp) + L"CloudeCam.log", std::ios::app);
            f << g_log.back() << L"\n";
        }
    }
    if (g_hwnd) PostMessage(g_hwnd, WM_STATUS, 0, 0);
}

// ---- Wi-Fi auto-discovery (Bonjour / DNS-SD: _cloudecam._tcp) ----
std::string g_foundHost;
uint16_t g_foundPort = 0;

VOID WINAPI ResolveCb(DWORD status, PVOID, PDNS_SERVICE_INSTANCE inst) {
    if (status == ERROR_SUCCESS && inst && inst->ip4Address) {
        IN_ADDR a; a.S_un.S_addr = *inst->ip4Address;
        char ip[INET_ADDRSTRLEN] = {};
        inet_ntop(AF_INET, &a, ip, sizeof(ip));
        std::lock_guard<std::mutex> lk(g_mutex);
        g_foundHost = ip;
        g_foundPort = inst->wPort;
    }
    if (inst) DnsServiceFreeInstance(inst);
}

VOID WINAPI BrowseCb(DWORD, PVOID, PDNS_RECORD rec) {
    for (PDNS_RECORD r = rec; r; r = r->pNext) {
        if (r->wType != DNS_TYPE_PTR || !r->Data.PTR.pNameHost || r->dwTtl == 0) continue;
        DNS_SERVICE_RESOLVE_REQUEST rr{};
        rr.Version = DNS_QUERY_REQUEST_VERSION1;
        rr.InterfaceIndex = 0;
        rr.QueryName = r->Data.PTR.pNameHost;
        rr.pResolveCompletionCallback = ResolveCb;
        auto* cancel = new DNS_SERVICE_CANCEL{};   // small, lives for the process
        DnsServiceResolve(&rr, cancel);
    }
    if (rec) DnsRecordListFree(rec, DnsFreeRecordList);
}

void StartDiscovery() {
    static DNS_SERVICE_CANCEL cancel{};
    DNS_SERVICE_BROWSE_REQUEST req{};
    req.Version = DNS_QUERY_REQUEST_VERSION1;
    req.InterfaceIndex = 0;
    req.QueryName = L"_cloudecam._tcp.local";
    req.pBrowseCallback = BrowseCb;
    DnsServiceBrowse(&req, &cancel);
}

bool RecvAll(SOCKET s, void* buf, int len) {
    char* p = (char*)buf;
    while (len > 0) {
        int n = recv(s, p, len, 0);
        if (n <= 0) return false;
        p += n; len -= n;
    }
    return true;
}

bool SendControl(SOCKET s, const char* json) {
    std::lock_guard<std::mutex> lk(g_sendMutex);
    PacketHeader h{ PT_CONTROL, 0, 0, (uint32_t)strlen(json) };
    return send(s, (const char*)&h, sizeof(h), 0) == sizeof(h) && send(s, json, (int)h.length, 0) == (int)h.length;
}

void SendToPhone(const std::string& json) {
    SOCKET s = g_sock;
    if (s != INVALID_SOCKET) SendControl(s, json.c_str());
}

int JsonInt(const std::string& j, const char* key, int def) {
    std::string k = std::string("\"") + key + "\":";
    size_t p = j.find(k);
    return p == std::string::npos ? def : atoi(j.c_str() + p + k.size());
}

std::string JsonStr(const std::string& j, const char* key, const char* def) {
    std::string k = std::string("\"") + key + "\":\"";
    size_t p = j.find(k);
    if (p == std::string::npos) return def;
    p += k.size();
    size_t e = j.find('"', p);
    return e == std::string::npos ? def : j.substr(p, e - p);
}

void RunSession(SOCKET s, const std::wstring& via) {
    VideoDecoder dec;
    g_sock = s;
    if (g_hwnd) PostMessage(g_hwnd, WM_LINK, 1, 0);
    SetStatus(L"Connected via " + via + L" - waiting for video");
    SendControl(s, "{\"cmd\":\"keyframe\"}");
    SendControl(s, "{\"cmd\":\"state\"}");
    std::vector<uint8_t> payload;
    int fails = 0;
    for (;;) {
        PacketHeader h;
        if (!RecvAll(s, &h, sizeof(h))) break;
        if (h.length > (64u << 20)) break;
        payload.resize(h.length);
        if (h.length && !RecvAll(s, payload.data(), (int)h.length)) break;

        if (h.type == PT_HELLO) {
            std::string j((char*)payload.data(), payload.size());
            int w = JsonInt(j, "width", 1920), hh = JsonInt(j, "height", 1080), fps = JsonInt(j, "fps", 30);
            std::string codec = JsonStr(j, "codec", "h264");
            if (!dec.Init(codec, w, hh, fps)) {
                if (codec == "hevc") {
                    // No HEVC decoder (install "HEVC Video Extensions" from the Microsoft Store): ask for H.264.
                    SetStatus(L"HEVC decoder missing - falling back to H.264 (install HEVC Video Extensions for best quality)");
                    SendControl(s, "{\"cmd\":\"codec\",\"value\":\"h264\"}");
                    continue;
                }
                SetStatus(L"Decoder init failed");
                break;
            }
            SetStatus(L"Streaming " + std::wstring(codec.begin(), codec.end()) + L" " + std::to_wstring(w) + L"x" +
                      std::to_wstring(hh) + L"@" + std::to_wstring(fps) + (dec.Accelerated() ? L" (GPU decode)" : L" (CPU decode)") +
                      L" via " + via);
            SendControl(s, "{\"cmd\":\"keyframe\"}");
        } else if (h.type == PT_STATE) {
            { std::lock_guard<std::mutex> lk(g_mutex); g_stateJson.assign((char*)payload.data(), payload.size()); }
            if (g_hwnd) PostMessage(g_hwnd, WM_STATE, 0, 0);
        } else if (h.type == PT_VIDEO && payload.size() > 8 && dec.Ready()) {
            g_rxPackets++; g_rxBytes += payload.size();
            uint64_t pts; memcpy(&pts, payload.data(), 8);
            auto t0 = std::chrono::steady_clock::now();
            bool ok = dec.Decode(payload.data() + 8, payload.size() - 8, (int64_t)pts,
                [](const uint8_t* b, uint32_t st, uint32_t ph, uint32_t w, uint32_t hh, int64_t t) {
                    g_decoded++;
                    g_bridge.Push(b, st, ph, w, hh, t);
                });
            g_decodeUs += (uint64_t)std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() - t0).count();
            g_decodeN++;
            if (!ok && ++fails > 30) { SendControl(s, "{\"cmd\":\"keyframe\"}"); fails = 0; }
        }
    }
}

void NetworkThread() {
    WSADATA wsa; WSAStartup(MAKEWORD(2, 2), &wsa);
    CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    MFStartup(MF_VERSION);
    StartDiscovery();
    while (g_run) {
        SOCKET s = INVALID_SOCKET;
        std::wstring via;
        std::wstring diag;
        // 1) USB through Apple's usbmuxd
        if (!usbmux::DaemonReachable()) {
            diag = L"USB: Apple Devices / iTunes service not running (install Apple Devices from the Microsoft Store). ";
        } else {
            auto ids = usbmux::ListDevices();
            if (ids.empty()) diag = L"USB: no iPhone detected (unlock it and tap Trust). ";
            for (int id : ids) {
                s = usbmux::Connect(id, kPhonePort);
                if (s != INVALID_SOCKET) { via = L"USB"; break; }
                diag = L"USB: iPhone found but the app isn't answering (open CloudeCam on the phone). ";
            }
        }
        // 2) Wi-Fi: auto-discovered phone, then manual IP
        if (s == INVALID_SOCKET) {
            std::string host; uint16_t port = kPhonePort;
            { std::lock_guard<std::mutex> lk(g_mutex);
              host = g_foundHost; if (g_foundPort) port = g_foundPort;
              if (host.empty() && g_wifiRequested) host = g_wifiHost; }
            if (host.empty()) {   // mDNS found nothing: probe the LAN directly
                static int tick = 0;
                if ((tick++ % 3) == 0) {
                    SetStatus(L"Scanning the Wi-Fi network for the phone app...");
                    host = ScanLanForPhone(kPhonePort);
                    if (!host.empty()) SetStatus(L"Found phone on Wi-Fi at " + std::wstring(host.begin(), host.end()));
                }
            }
            if (!host.empty()) {
                addrinfo hints{}, *res = nullptr;
                hints.ai_family = AF_INET; hints.ai_socktype = SOCK_STREAM;
                if (getaddrinfo(host.c_str(), std::to_string(port).c_str(), &hints, &res) == 0 && res) {
                    SOCKET t = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
                    if (connect(t, res->ai_addr, (int)res->ai_addrlen) == 0) { s = t; via = L"Wi-Fi"; }
                    else { closesocket(t); diag += L"Wi-Fi: found a phone but couldn't connect. "; }
                    freeaddrinfo(res);
                }
            } else diag += L"Wi-Fi: no phone found yet (same network, app open). ";
        }
        if (s == INVALID_SOCKET) {
            SetStatus(L"Searching... " + diag);
            Sleep(1500);
            continue;
        }
        int nd = 1; setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (char*)&nd, sizeof(nd));
        DWORD to = 8000; setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (char*)&to, sizeof(to));
        RunSession(s, via);
        g_sock = INVALID_SOCKET;
        if (g_hwnd) PostMessage(g_hwnd, WM_LINK, 0, 0);
        closesocket(s);
        SetStatus(L"Disconnected (no data from phone for 8s, or phone app closed) - reconnecting");
        Sleep(500);
    }
    MFShutdown();
    CoUninitialize();
    WSACleanup();
}

bool IsRegistered() {
    HKEY k;
    std::wstring path = L"Software\\Classes\\CLSID\\" CLOUDECAM_CLSID_STR L"\\InprocServer32";
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, path.c_str(), 0, KEY_READ | KEY_WOW64_64KEY, &k) != ERROR_SUCCESS) return false;
    RegCloseKey(k);
    return true;
}

std::wstring ExeDir() {
    wchar_t p[MAX_PATH];
    GetModuleFileNameW(nullptr, p, MAX_PATH);
    std::wstring s(p);
    return s.substr(0, s.find_last_of(L'\\'));
}

// Copies the DLL to Program Files (the Frame Server runs as LocalService and cannot read user folders)
// and registers it. Needs one UAC prompt.
bool InstallCameraDriver() {
    std::wstring src = ExeDir() + L"\\cloudecam_vcam.dll";
    std::wstring args = L"/c mkdir \"%ProgramFiles%\\CloudeCam\" 2>nul & copy /y \"" + src +
                        L"\" \"%ProgramFiles%\\CloudeCam\\cloudecam_vcam.dll\" & "
                        L"regsvr32 /s \"%ProgramFiles%\\CloudeCam\\cloudecam_vcam.dll\" & "
                        L"if exist \"" + ExeDir() + L"\\softcam.dll\" ( copy /y \"" + ExeDir() + L"\\softcam.dll\" \"%ProgramFiles%\\CloudeCam\\softcam.dll\" & "
                        L"regsvr32 /s \"%ProgramFiles%\\CloudeCam\\softcam.dll\" )";
    SHELLEXECUTEINFOW sei{ sizeof(sei) };
    sei.fMask = SEE_MASK_NOCLOSEPROCESS;
    sei.lpVerb = L"runas";
    sei.lpFile = L"cmd.exe";
    sei.lpParameters = args.c_str();
    sei.nShow = SW_HIDE;
    if (!ShellExecuteExW(&sei)) return false;
    WaitForSingleObject(sei.hProcess, 20000);
    CloseHandle(sei.hProcess);
    return IsRegistered();
}

bool StartVirtualCamera() {
    HRESULT hr = MFCreateVirtualCamera(MFVirtualCameraType_SoftwareCameraSource,
                                       MFVirtualCameraLifetime_Session, MFVirtualCameraAccess_CurrentUser,
                                       L"Cloude Camera", CLOUDECAM_CLSID_STR, nullptr, 0, &g_vcam);
    if (FAILED(hr)) return false;
    return SUCCEEDED(g_vcam->Start(nullptr));
}

void UpdatePanelScroll() {
    RECT rc; GetClientRect(g_panel, &rc);
    SCROLLINFO si{ sizeof(si), SIF_RANGE | SIF_PAGE | SIF_POS, 0, std::max(0, g_panelContentH - 1), (UINT)rc.bottom, g_panelScroll };
    SetScrollInfo(g_panel, SB_VERT, &si, TRUE);
}

void ScrollPanelTo(int pos) {
    RECT rc; GetClientRect(g_panel, &rc);
    int maxPos = std::max(0, g_panelContentH - (int)rc.bottom);
    pos = std::max(0, std::min(pos, maxPos));
    int dy = g_panelScroll - pos;
    if (dy) {
        g_panelScroll = pos;
        ScrollWindowEx(g_panel, 0, dy, nullptr, nullptr, nullptr, nullptr, SW_SCROLLCHILDREN | SW_INVALIDATE | SW_ERASE);
    }
    UpdatePanelScroll();
}

LRESULT CALLBACK PanelProc(HWND h, UINT m, WPARAM w, LPARAM l) {
    switch (m) {
    case WM_COMMAND: case WM_HSCROLL:
        return SendMessageW(g_hwnd, m, w, l);   // controls report to the main window
    case WM_ERASEBKGND: { RECT r; GetClientRect(h, &r); FillRect((HDC)w, &r, g_whiteBrush); return 1; }
    case WM_CTLCOLOREDIT: case WM_CTLCOLORLISTBOX: { HDC dc = (HDC)w; SetBkColor(dc, RGB(44, 44, 52)); SetTextColor(dc, kText); static HBRUSH eb = CreateSolidBrush(RGB(44, 44, 52)); return (LRESULT)eb; }
    case WM_CTLCOLORSTATIC: case WM_CTLCOLORBTN: {
        HDC dc = (HDC)w;
        bool head = false;
        for (HWND hd : ctl::g_headings) if (hd == (HWND)l) head = true;
        SetBkColor(dc, kPanel);
        SetTextColor(dc, head ? kAccent : kText);
        return (LRESULT)g_whiteBrush;
    }
    case WM_VSCROLL: {
        SCROLLINFO si{ sizeof(si), SIF_ALL }; GetScrollInfo(h, SB_VERT, &si);
        int pos = si.nPos;
        switch (LOWORD(w)) {
        case SB_LINEUP: pos -= S(30); break;
        case SB_LINEDOWN: pos += S(30); break;
        case SB_PAGEUP: pos -= (int)si.nPage; break;
        case SB_PAGEDOWN: pos += (int)si.nPage; break;
        case SB_THUMBTRACK: pos = si.nTrackPos; break;
        }
        ScrollPanelTo(pos);
        return 0;
    }
    case WM_MOUSEWHEEL:
        ScrollPanelTo(g_panelScroll - GET_WHEEL_DELTA_WPARAM(w) / 120 * S(60));
        return 0;
    }
    return DefWindowProcW(h, m, w, l);
}

void Layout(HWND hwnd) {
    RECT rc; GetClientRect(hwnd, &rc);
    const int cw = rc.right, ch = rc.bottom;
    const int mg = S(18), panelW = S(410);
    const int leftW = std::max(S(320), cw - panelW - 2 * mg);
    MoveWindow(g_panel, cw - panelW, 0, panelW, ch, TRUE);
    UpdatePanelScroll();
    MoveWindow(g_title, mg, S(12), leftW, S(32), TRUE);
    MoveWindow(g_status, mg, S(46), leftW, S(24), TRUE);
    const int top = S(78);
    const int below = S(26) + S(62) + S(34) + S(90) + S(24);     // stats + phone line + IP row + minimum log + gaps
    const int pvH = std::max(S(150), std::min(leftW * 9 / 16, ch - top - below));
    g_pv = { mg, top, mg + leftW, top + pvH };
    int y = top + pvH + S(10);
    MoveWindow(g_stats, mg, y, leftW, S(24), TRUE); y += S(28);
    MoveWindow(g_phoneStatus, mg, y, leftW, S(60), TRUE); y += S(64);
    MoveWindow(g_ipLabel, mg, y + S(4), S(210), S(22), TRUE);
    MoveWindow(g_ipEdit, mg + S(214), y, S(150), S(26), TRUE);
    MoveWindow(g_ipBtn, mg + S(372), y, S(120), S(26), TRUE);
    y += S(36);
    MoveWindow(g_logEdit, mg, y, leftW, std::max(S(60), ch - y - mg), TRUE);
    InvalidateRect(hwnd, nullptr, TRUE);
}

LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_CREATE: {
        HINSTANCE inst = GetModuleHandleW(nullptr);
        g_sc = GetDpiForWindow(hwnd) / 96.0;
        auto mkfont = [&](int px, int weight, const wchar_t* face) {
            return CreateFontW(-S(px), 0, 0, 0, weight, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, face); };
        g_font = mkfont(14, FW_NORMAL, L"Segoe UI");
        g_fontBold = mkfont(14, FW_SEMIBOLD, L"Segoe UI");
        g_fontTitle = mkfont(24, FW_SEMIBOLD, L"Segoe UI");
        g_fontMono = mkfont(13, FW_NORMAL, L"Consolas");
        g_bgBrush = CreateSolidBrush(kBg);
        g_whiteBrush = CreateSolidBrush(kPanel);

        auto st = [&](const wchar_t* t) { return CreateWindowW(L"STATIC", t, WS_CHILD | WS_VISIBLE, 0, 0, 10, 10, hwnd, nullptr, inst, nullptr); };
        g_title = st(L"CloudeCam");
        g_status = st(L"");
        g_stats = st(L"");
        g_phoneStatus = st(L"");
        g_ipLabel = st(L"Manual IP (only if auto fails)");
        g_ipEdit = CreateWindowW(L"EDIT", L"", WS_CHILD | WS_VISIBLE | WS_BORDER, 0, 0, 10, 10, hwnd, nullptr, inst, nullptr);
        g_ipBtn = CreateWindowW(L"BUTTON", L"Connect Wi-Fi", WS_CHILD | WS_VISIBLE, 0, 0, 10, 10, hwnd, (HMENU)ID_CONNECT, inst, nullptr);
        g_logEdit = CreateWindowW(L"EDIT", L"", WS_CHILD | WS_VISIBLE | WS_BORDER | WS_VSCROLL | ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL,
                                  0, 0, 10, 10, hwnd, nullptr, inst, nullptr);

        g_panel = CreateWindowExW(0, L"CloudeCamPanel", L"", WS_CHILD | WS_VISIBLE | WS_VSCROLL | WS_CLIPCHILDREN,
                                  0, 0, S(410), 100, hwnd, nullptr, inst, nullptr);
        ctl::g_send = [](const std::string& j) { SendToPhone(j); };
        g_panelContentH = ctl::Create(g_panel, inst, g_sc, S(410) - GetSystemMetrics(SM_CXVSCROLL));

        EnumChildWindows(hwnd, [](HWND c, LPARAM l) -> BOOL { SendMessageW(c, WM_SETFONT, l, TRUE); return TRUE; }, (LPARAM)g_font);
        SendMessageW(g_title, WM_SETFONT, (WPARAM)g_fontTitle, TRUE);
        SendMessageW(g_status, WM_SETFONT, (WPARAM)g_fontBold, TRUE);
        SendMessageW(g_logEdit, WM_SETFONT, (WPARAM)g_fontMono, TRUE);
        for (HWND hd : ctl::g_headings) SendMessageW(hd, WM_SETFONT, (WPARAM)g_fontBold, TRUE);
        {   // dark theme: title bar + common controls
            BOOL dark = TRUE; DwmSetWindowAttribute(hwnd, 20, &dark, sizeof(dark));
            auto theme = [](HWND c, LPARAM) -> BOOL {
                wchar_t cls[32] = {}; GetClassNameW(c, cls, 32);
                if (!_wcsicmp(cls, L"ComboBox")) SetWindowTheme(c, L"DarkMode_CFD", L"ComboBox");
                else if (!_wcsicmp(cls, L"Edit")) SetWindowTheme(c, L"DarkMode_CFD", L"Edit");
                else SetWindowTheme(c, L"DarkMode_Explorer", nullptr);
                return TRUE; };
            SetWindowTheme(g_panel, L"DarkMode_Explorer", nullptr);
            EnumChildWindows(hwnd, theme, 0);
            EnumChildWindows(g_panel, theme, 0);
        }
        Layout(hwnd);
        SetTimer(hwnd, 1, 66, nullptr);
        return 0;
    }
    case WM_SIZE:
        if (g_panel && wp != SIZE_MINIMIZED) Layout(hwnd);
        return 0;
    case WM_GETMINMAXINFO: {
        auto* mm = (MINMAXINFO*)lp;
        mm->ptMinTrackSize.x = S(1000); mm->ptMinTrackSize.y = S(640);
        return 0;
    }
    case WM_ERASEBKGND: {
        RECT r; GetClientRect(hwnd, &r);
        FillRect((HDC)wp, &r, g_bgBrush);
        return 1;
    }
    case WM_CTLCOLOREDIT: case WM_CTLCOLORLISTBOX: { HDC dc = (HDC)wp; SetBkColor(dc, RGB(44, 44, 52)); SetTextColor(dc, kText); static HBRUSH eb2 = CreateSolidBrush(RGB(44, 44, 52)); return (LRESULT)eb2; }
    case WM_CTLCOLORSTATIC: {
        HDC dc = (HDC)wp;
        SetBkColor(dc, kBg);
        SetTextColor(dc, (HWND)lp == g_title ? kAccent : kText);
        return (LRESULT)g_bgBrush;
    }
    case WM_COMMAND:
        if (LOWORD(wp) == ID_CONNECT) {
            wchar_t buf[128]; GetWindowTextW(g_ipEdit, buf, 128);
            std::wstring w(buf);
            { std::lock_guard<std::mutex> lk(g_mutex); g_wifiHost.assign(w.begin(), w.end()); }
            g_wifiRequested = !w.empty();
        } else if (LOWORD(wp) >= ctl::kZoomBase && LOWORD(wp) <= ctl::kResetId) {
            ctl::OnButton(LOWORD(wp));
        } else if (LOWORD(wp) >= ctl::kBaseId && LOWORD(wp) < ctl::kZoomBase) {
            ctl::OnCommand(LOWORD(wp), HIWORD(wp));
        }
        return 0;
    case WM_HSCROLL:
        ctl::OnScroll((HWND)lp, LOWORD(wp));
        return 0;
    case WM_LINK:
        ctl::SetEnabled(wp != 0);
        if (!wp) SetWindowTextW(g_phoneStatus, L"");
        return 0;
    case WM_STATE: {
        std::string j;
        { std::lock_guard<std::mutex> lk(g_mutex); j = g_stateJson; }
        ctl::Update(j);
        g_angle = atoi(ctl::Raw(j, "angle").c_str()) & 3;
        g_mirror = ctl::Raw(j, "mirror") == "true";
        auto W = [](const std::string& s) { return std::wstring(s.begin(), s.end()); };
        std::string nt = ctl::Raw(j, "note");
        std::wstring w = L"Phone: " + W(ctl::Raw(j, "status"));
        w += L"\r\ncapture " + W(ctl::Raw(j, "capFps")) + L" fps, encode " + W(ctl::Raw(j, "encFps")) + L" fps, dropped " + W(ctl::Raw(j, "dropped")) +
             L"/s, stream " + W(ctl::Raw(j, "encW")) + L"x" + W(ctl::Raw(j, "encH")) +
             L"  |  stabilization: " + W(ctl::Raw(j, "stabActive")) +
             L"  |  HDR " + (ctl::Raw(j, "hdrActive") == "true" ? L"on" : L"off") +
             L", low-light " + (ctl::Raw(j, "lowLightActive") == "true" ? L"active" : L"idle");
        if (!nt.empty()) w += L"\r\nNOTE: " + W(nt);
        SetWindowTextW(g_phoneStatus, w.c_str());
        return 0;
    }
    case WM_LBUTTONDOWN: {   // tap-to-focus on the preview
        int mx = GET_X_LPARAM(lp), my = GET_Y_LPARAM(lp);
        std::vector<uint32_t> px; int pw = 0, ph = 0;
        const int PW = g_pv.right - g_pv.left, PH = g_pv.bottom - g_pv.top;
        if (g_sock != INVALID_SOCKET && g_bridge.GetPreview(px, pw, ph)) {
            double sc = std::min((double)PW / pw, (double)PH / ph);
            double dw = pw * sc, dh = ph * sc, ox = g_pv.left + (PW - dw) / 2, oy = g_pv.top + (PH - dh) / 2;
            double x = (mx - ox) / dw, y = (my - oy) / dh;
            if (x >= 0 && x <= 1 && y >= 0 && y <= 1) {
                if (g_mirror) x = 1 - x;
                double u = x, v = y;   // image -> sensor coordinates (undo the rotation)
                if (g_angle == 1) { x = v; y = 1 - u; }
                else if (g_angle == 2) { x = 1 - u; y = 1 - v; }
                else if (g_angle == 3) { x = 1 - v; y = u; }
                char b[128]; snprintf(b, sizeof(b), "{\"cmd\":\"focus\",\"x\":%.4f,\"y\":%.4f}", x, y);
                SendToPhone(b);
            }
        }
        return 0;
    }
    case WM_STATUS: {
        std::wstring t, all;
        { std::lock_guard<std::mutex> lk(g_mutex); t = g_statusText; for (auto& l : g_log) all += l + L"\r\n"; }
        SetWindowTextW(g_status, t.c_str());
        SetWindowTextW(g_logEdit, all.c_str());
        SendMessage(g_logEdit, EM_LINESCROLL, 0, 100000);
        return 0;
    }
    case WM_TIMER: {
        static DWORD t0 = GetTickCount(); static uint64_t p0 = 0, b0 = 0, d0 = 0, s0 = 0;
        DWORD now = GetTickCount();
        if (now - t0 >= 1000) {
            double dt = (now - t0) / 1000.0;
            uint64_t p = g_rxPackets, b = g_rxBytes, d = g_decoded, s = g_bridge.Sent();
            uint64_t dn = g_decodeN.exchange(0), du = g_decodeUs.exchange(0);
            wchar_t buf[320];
            swprintf(buf, 320, L"PC: receive %.0f fps  %.1f Mbps  |  decode %.0f fps (%.1f ms/frame)  |  virtual cam %.0f fps  |  %s",
                     (p - p0) / dt, (b - b0) * 8.0 / dt / 1e6, (d - d0) / dt, dn ? du / 1000.0 / dn : 0.0, (s - s0) / dt,
                     g_sock != INVALID_SOCKET ? L"linked" : L"no phone");
            SetWindowTextW(g_stats, buf);
            p0 = p; b0 = b; d0 = d; s0 = s; t0 = now;
        }
        InvalidateRect(hwnd, &g_pv, FALSE);
        return 0;
    }
    case WM_PAINT: {
        PAINTSTRUCT ps; HDC dc = BeginPaint(hwnd, &ps);
        const int PW = g_pv.right - g_pv.left, PH = g_pv.bottom - g_pv.top;
        if (PW > 0 && PH > 0) {
            std::vector<uint32_t> px; int pw = 0, ph = 0;
            HDC mem = CreateCompatibleDC(dc);
            HBITMAP bmp = CreateCompatibleBitmap(dc, PW, PH);
            HGDIOBJ old = SelectObject(mem, bmp);
            RECT area{ 0, 0, PW, PH };
            FillRect(mem, &area, (HBRUSH)GetStockObject(BLACK_BRUSH));
            if (g_bridge.GetPreview(px, pw, ph)) {
                // keep the video's own aspect ratio (letterbox) - never stretch
                double sc = std::min((double)PW / pw, (double)PH / ph);
                int dw = (int)(pw * sc), dh = (int)(ph * sc);
                BITMAPINFO bi{}; bi.bmiHeader = { sizeof(BITMAPINFOHEADER), pw, -ph, 1, 32, BI_RGB };
                SetStretchBltMode(mem, HALFTONE);
                StretchDIBits(mem, (PW - dw) / 2, (PH - dh) / 2, dw, dh, 0, 0, pw, ph, px.data(), &bi, DIB_RGB_COLORS, SRCCOPY);
            }
            BitBlt(dc, g_pv.left, g_pv.top, PW, PH, mem, 0, 0, SRCCOPY);   // one blit = no flicker
            SelectObject(mem, old); DeleteObject(bmp); DeleteDC(mem);
        }
        EndPaint(hwnd, &ps);
        return 0;
    }
    case WM_DESTROY:
        g_run = false;
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

}  // namespace

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE, PWSTR, int show) {
    CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    WSADATA wsa; WSAStartup(MAKEWORD(2, 2), &wsa);
    MFStartup(MF_VERSION);

    const bool softcamShipped = GetFileAttributesW((ExeDir() + L"\\softcam.dll").c_str()) != INVALID_FILE_ATTRIBUTES;
    if ((!IsRegistered() || (softcamShipped && !SoftcamOut::Installed())) && !InstallCameraDriver())
        MessageBoxW(nullptr, L"Could not register the CloudeCam camera (admin approval is required once).", L"CloudeCam", MB_ICONWARNING);

    WNDCLASSW wc{};
    wc.lpfnWndProc = WndProc; wc.hInstance = inst; wc.lpszClassName = L"CloudeCamWnd";
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW); wc.hbrBackground = nullptr;
    wc.hIcon = LoadIcon(nullptr, IDI_APPLICATION);
    RegisterClassW(&wc);
    WNDCLASSW pc{};
    pc.lpfnWndProc = PanelProc; pc.hInstance = inst; pc.lpszClassName = L"CloudeCamPanel";
    pc.hCursor = LoadCursor(nullptr, IDC_ARROW); pc.hbrBackground = nullptr;
    RegisterClassW(&pc);
    SetProcessDPIAware();
    g_sc = GetDpiForSystem() / 96.0;
    g_hwnd = CreateWindowW(L"CloudeCamWnd", L"CloudeCam - iPhone camera", WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
                           CW_USEDEFAULT, CW_USEDEFAULT, S(1420), S(860), nullptr, nullptr, inst, nullptr);
    ShowWindow(g_hwnd, show);

    g_bridge.Start();
    if (SoftcamOut::Installed()) g_softcam.Start(&g_bridge);
    if (!StartVirtualCamera()) SetStatus(L"Virtual camera failed to start (needs Windows 11 and the registered DLL)");
    std::thread net(NetworkThread);

    MSG m;
    while (GetMessage(&m, nullptr, 0, 0)) { TranslateMessage(&m); DispatchMessage(&m); }

    g_run = false;
    if (g_vcam) { g_vcam->Remove(); g_vcam.Reset(); }
    g_softcam.Stop();
    g_bridge.Stop();
    if (net.joinable()) net.detach();   // blocked in recv; process exit tears it down
    return 0;
}

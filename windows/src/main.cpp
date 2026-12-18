// LensLink for Windows: receives H.264 from the iPhone (USB via usbmuxd, or Wi-Fi),
// decodes it and feeds the LensLink Camera (Media Foundation virtual camera, Windows 11).
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <shellapi.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfvirtualcamera.h>
#include <atomic>
#include <string>
#include <thread>
#include <vector>
#include <mutex>
#include <algorithm>
#include "common.h"
#include "usbmux.h"
#include "decoder.h"
#include "bridge.h"

namespace {

HWND g_hwnd, g_ipEdit, g_status;
std::atomic<bool> g_run{true};
std::atomic<bool> g_wifiRequested{false};
std::mutex g_mutex;
std::string g_wifiHost;
std::wstring g_statusText = L"Starting...";
VcamBridge g_bridge;
ComPtr<IMFVirtualCamera> g_vcam;

constexpr int ID_CONNECT = 101;
constexpr UINT WM_STATUS = WM_APP + 1;

void SetStatus(const std::wstring& s) {
    { std::lock_guard<std::mutex> lk(g_mutex); g_statusText = s; }
    if (g_hwnd) PostMessage(g_hwnd, WM_STATUS, 0, 0);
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
    PacketHeader h{ PT_CONTROL, 0, 0, (uint32_t)strlen(json) };
    return send(s, (const char*)&h, sizeof(h), 0) == sizeof(h) && send(s, json, (int)h.length, 0) == (int)h.length;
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
    SetStatus(L"Connected via " + via + L" - waiting for video");
    SendControl(s, "{\"cmd\":\"keyframe\"}");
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
        } else if (h.type == PT_VIDEO && payload.size() > 8 && dec.Ready()) {
            uint64_t pts; memcpy(&pts, payload.data(), 8);
            bool ok = dec.Decode(payload.data() + 8, payload.size() - 8, (int64_t)pts,
                [](const uint8_t* b, uint32_t st, uint32_t ph, uint32_t w, uint32_t hh, int64_t t) {
                    g_bridge.Push(b, st, ph, w, hh, t);
                });
            if (!ok && ++fails > 30) { SendControl(s, "{\"cmd\":\"keyframe\"}"); fails = 0; }
        }
    }
}

void NetworkThread() {
    WSADATA wsa; WSAStartup(MAKEWORD(2, 2), &wsa);
    CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    MFStartup(MF_VERSION);
    while (g_run) {
        SOCKET s = INVALID_SOCKET;
        std::wstring via;
        if (g_wifiRequested) {
            std::string host; { std::lock_guard<std::mutex> lk(g_mutex); host = g_wifiHost; }
            addrinfo hints{}, *res = nullptr;
            hints.ai_family = AF_INET; hints.ai_socktype = SOCK_STREAM;
            if (getaddrinfo(host.c_str(), std::to_string(kPhonePort).c_str(), &hints, &res) == 0 && res) {
                SOCKET t = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
                if (connect(t, res->ai_addr, (int)res->ai_addrlen) == 0) { s = t; via = L"Wi-Fi"; }
                else closesocket(t);
                freeaddrinfo(res);
            }
        }
        if (s == INVALID_SOCKET) {
            for (int id : usbmux::ListDevices()) {
                s = usbmux::Connect(id, kPhonePort);
                if (s != INVALID_SOCKET) { via = L"USB"; break; }
            }
        }
        if (s == INVALID_SOCKET) {
            SetStatus(L"Searching for iPhone (USB needs Apple Devices; open LensLink on the phone)...");
            Sleep(1500);
            continue;
        }
        int nd = 1; setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (char*)&nd, sizeof(nd));
        RunSession(s, via);
        closesocket(s);
        SetStatus(L"Disconnected");
        Sleep(500);
    }
    MFShutdown();
    CoUninitialize();
    WSACleanup();
}

bool IsRegistered() {
    HKEY k;
    std::wstring path = L"Software\\Classes\\CLSID\\" LENSLINK_CLSID_STR L"\\InprocServer32";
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
    std::wstring src = ExeDir() + L"\\lenslink_vcam.dll";
    std::wstring args = L"/c mkdir \"%ProgramFiles%\\LensLink\" 2>nul & copy /y \"" + src +
                        L"\" \"%ProgramFiles%\\LensLink\\lenslink_vcam.dll\" & "
                        L"regsvr32 /s \"%ProgramFiles%\\LensLink\\lenslink_vcam.dll\"";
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
                                       L"LensLink Camera", LENSLINK_CLSID_STR, nullptr, 0, &g_vcam);
    if (FAILED(hr)) return false;
    return SUCCEEDED(g_vcam->Start(nullptr));
}

LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_CREATE:
        g_status = CreateWindowW(L"STATIC", L"", WS_CHILD | WS_VISIBLE, 10, 8, 640, 22, hwnd, nullptr, nullptr, nullptr);
        CreateWindowW(L"STATIC", L"Wi-Fi: iPhone IP", WS_CHILD | WS_VISIBLE, 10, 38, 110, 22, hwnd, nullptr, nullptr, nullptr);
        g_ipEdit = CreateWindowW(L"EDIT", L"", WS_CHILD | WS_VISIBLE | WS_BORDER, 125, 36, 160, 24, hwnd, nullptr, nullptr, nullptr);
        CreateWindowW(L"BUTTON", L"Connect Wi-Fi", WS_CHILD | WS_VISIBLE, 295, 36, 110, 24, hwnd, (HMENU)ID_CONNECT, nullptr, nullptr);
        SetTimer(hwnd, 1, 66, nullptr);
        return 0;
    case WM_COMMAND:
        if (LOWORD(wp) == ID_CONNECT) {
            wchar_t buf[128]; GetWindowTextW(g_ipEdit, buf, 128);
            std::wstring w(buf);
            { std::lock_guard<std::mutex> lk(g_mutex); g_wifiHost.assign(w.begin(), w.end()); }
            g_wifiRequested = !w.empty();
        }
        return 0;
    case WM_STATUS: {
        std::wstring t; { std::lock_guard<std::mutex> lk(g_mutex); t = g_statusText; }
        SetWindowTextW(g_status, t.c_str());
        return 0;
    }
    case WM_TIMER:
        InvalidateRect(hwnd, nullptr, FALSE);
        return 0;
    case WM_PAINT: {
        PAINTSTRUCT ps; HDC dc = BeginPaint(hwnd, &ps);
        std::vector<uint32_t> px;
        if (g_bridge.GetPreview(px)) {
            BITMAPINFO bi{}; bi.bmiHeader = { sizeof(BITMAPINFOHEADER), 480, -270, 1, 32, BI_RGB };
            StretchDIBits(dc, 10, 72, 480, 270, 0, 0, 480, 270, px.data(), &bi, DIB_RGB_COLORS, SRCCOPY);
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

    if (!IsRegistered() && !InstallCameraDriver())
        MessageBoxW(nullptr, L"Could not register the LensLink camera (admin approval is required once).", L"LensLink", MB_ICONWARNING);

    WNDCLASSW wc{};
    wc.lpfnWndProc = WndProc; wc.hInstance = inst; wc.lpszClassName = L"LensLinkWnd";
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW); wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    RegisterClassW(&wc);
    g_hwnd = CreateWindowW(L"LensLinkWnd", L"LensLink", WS_OVERLAPPEDWINDOW & ~WS_THICKFRAME & ~WS_MAXIMIZEBOX,
                           CW_USEDEFAULT, CW_USEDEFAULT, 530, 420, nullptr, nullptr, inst, nullptr);
    ShowWindow(g_hwnd, show);

    g_bridge.Start();
    if (!StartVirtualCamera()) SetStatus(L"Virtual camera failed to start (needs Windows 11 and the registered DLL)");
    std::thread net(NetworkThread);

    MSG m;
    while (GetMessage(&m, nullptr, 0, 0)) { TranslateMessage(&m); DispatchMessage(&m); }

    g_run = false;
    if (g_vcam) { g_vcam->Remove(); g_vcam.Reset(); }
    g_bridge.Stop();
    if (net.joinable()) net.detach();   // blocked in recv; process exit tears it down
    return 0;
}

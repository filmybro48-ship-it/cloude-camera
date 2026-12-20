#pragma once
// Feeds the DirectShow virtual camera provided by the Softcam library (MIT, github.com/tshino/softcam),
// so DirectShow-only apps such as OBS "Video Capture Device" can see the phone camera.
// softcam.dll is loaded dynamically; if it is not installed this class does nothing.
#include <windows.h>
#include <atomic>
#include <chrono>
#include <string>
#include <thread>
#include <vector>
#include "bridge.h"
#include "nv12scale.h"

class SoftcamOut {
public:
    ~SoftcamOut() { Stop(); }

    static std::wstring InstalledDllPath() {
        wchar_t pf[MAX_PATH];
        GetEnvironmentVariableW(L"ProgramFiles", pf, MAX_PATH);
        return std::wstring(pf) + L"\\CloudeCam\\softcam.dll";
    }

    static bool Installed() { return GetFileAttributesW(InstalledDllPath().c_str()) != INVALID_FILE_ATTRIBUTES; }

    bool Start(VcamBridge* bridge) {
        dll_ = LoadLibraryW(InstalledDllPath().c_str());
        if (!dll_) return false;
        create_ = (CreateFn)GetProcAddress(dll_, "scCreateCamera");
        send_ = (SendFn)GetProcAddress(dll_, "scSendFrame");
        del_ = (DeleteFn)GetProcAddress(dll_, "scDeleteCamera");
        if (!create_ || !send_ || !del_) { FreeLibrary(dll_); dll_ = nullptr; return false; }
        bridge_ = bridge;
        running_ = true;
        thread_ = std::thread([this] { Run(); });
        return true;
    }

    void Stop() {
        if (!running_.exchange(false)) return;
        if (thread_.joinable()) thread_.join();
        if (cam_ && del_) del_(cam_);
        cam_ = nullptr;
    }

private:
    using CreateFn = void* (*)(int, int, float);
    using SendFn = void (*)(void*, const void*);
    using DeleteFn = void (*)(void*);

    void Run() {
        constexpr int W = 1920, H = 1080;
        cam_ = create_(W, H, 60.0f);
        std::vector<uint8_t> src, fit((size_t)W * H * 3 / 2), bgr((size_t)W * H * 3);
        uint64_t lastSeq = 0;
        auto next = std::chrono::steady_clock::now();
        while (running_) {
            next += std::chrono::microseconds(16667);
            std::this_thread::sleep_until(next);
            uint32_t sw = 0, sh = 0; uint64_t seq = 0;
            if (!bridge_->CopyLatest(src, sw, sh, seq) || seq == lastSeq) continue;
            lastSeq = seq;
            Nv12FitScale(src.data(), sw, sh, fit.data(), W, H);
            const uint8_t* Y = fit.data();
            const uint8_t* UV = Y + (size_t)W * H;
            for (int y = 0; y < H; ++y) {
                uint8_t* d = &bgr[(size_t)y * W * 3];
                for (int x = 0; x < W; ++x) {
                    int yy = Y[(size_t)y * W + x] - 16;
                    int u = UV[(size_t)(y >> 1) * W + (x & ~1)] - 128;
                    int v = UV[(size_t)(y >> 1) * W + (x & ~1) + 1] - 128;
                    int c = 298 * yy + 128;
                    int r = (c + 409 * v) >> 8, g = (c - 100 * u - 208 * v) >> 8, b = (c + 516 * u) >> 8;
                    d[0] = (uint8_t)(b < 0 ? 0 : b > 255 ? 255 : b);
                    d[1] = (uint8_t)(g < 0 ? 0 : g > 255 ? 255 : g);
                    d[2] = (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
                    d += 3;
                }
            }
            send_(cam_, bgr.data());
        }
    }

    HMODULE dll_ = nullptr;
    CreateFn create_ = nullptr;
    SendFn send_ = nullptr;
    DeleteFn del_ = nullptr;
    void* cam_ = nullptr;
    VcamBridge* bridge_ = nullptr;
    std::atomic<bool> running_{false};
    std::thread thread_;
};

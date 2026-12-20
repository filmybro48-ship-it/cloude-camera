#pragma once
// Serves decoded NV12 frames (native resolution, tightly packed) to the virtual camera source
// over loopback TCP. Also keeps a small BGRA preview for the UI.
#include <winsock2.h>
#include <ws2tcpip.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <thread>
#include <vector>
#include "common.h"

class VcamBridge {
public:
    ~VcamBridge() { Stop(); }

    void Start() {
        running_ = true;
        thread_ = std::thread([this] { Run(); });
    }

    void Stop() {
        if (!running_.exchange(false)) return;
        cv_.notify_all();
        if (listen_ != INVALID_SOCKET) closesocket(listen_);
        if (thread_.joinable()) thread_.join();
    }

    bool ClientConnected() const { return connected_; }

    void Push(const uint8_t* base, uint32_t stride, uint32_t planeH, uint32_t w, uint32_t h, int64_t pts) {
        if (w == 0 || h == 0 || (w & 1) || (h & 1) || w > 7680 || h > 4320) return;
        {
            std::lock_guard<std::mutex> lk(m_);
            if (pending_) dropped_++;
            w_ = w; h_ = h;
            latest_.resize((size_t)w * h * 3 / 2);
            for (uint32_t y = 0; y < h; ++y) memcpy(&latest_[(size_t)y * w], base + (size_t)y * stride, w);
            const uint8_t* uv = base + (size_t)stride * planeH;
            uint8_t* duv = latest_.data() + (size_t)w * h;
            for (uint32_t y = 0; y < h / 2; ++y) memcpy(duv + (size_t)y * w, uv + (size_t)y * stride, w);
            pts_ = pts;
            pending_ = true;
            frames_++;
            BuildPreview();
        }
        cv_.notify_one();
    }

    bool GetPreview(std::vector<uint32_t>& out, int& pw, int& ph) {
        std::lock_guard<std::mutex> lk(m_);
        if (preview_.empty()) return false;
        out = preview_; pw = pw_; ph = ph_;
        return true;
    }

    uint64_t Frames() const { return frames_; }
    uint64_t Sent() const { return sent_; }

    bool CopyLatest(std::vector<uint8_t>& out, uint32_t& w, uint32_t& h, uint64_t& seq) {
        std::lock_guard<std::mutex> lk(m_);
        if (latest_.empty()) return false;
        out = latest_; w = w_; h = h_; seq = frames_;
        return true;
    }

private:
    void BuildPreview() {   // 640 wide, same aspect as the video, BGRA, nearest sampling (m_ held)
        if ((frames_ & 1) && !preview_.empty()) return;   // every 2nd frame is plenty
        pw_ = 640; ph_ = (int)((uint64_t)640 * h_ / w_) & ~1;
        if (ph_ < 2) ph_ = 2;
        preview_.resize((size_t)pw_ * ph_);
        const uint8_t* Y = latest_.data();
        const uint8_t* UV = Y + (size_t)w_ * h_;
        for (int y = 0; y < ph_; ++y)
            for (int x = 0; x < pw_; ++x) {
                uint32_t sx = (uint32_t)((uint64_t)x * w_ / pw_) & ~1u, sy = (uint32_t)((uint64_t)y * h_ / ph_);
                int yy = Y[(size_t)sy * w_ + sx] - 16;
                int u = UV[(size_t)(sy / 2) * w_ + sx] - 128;
                int v = UV[(size_t)(sy / 2) * w_ + sx + 1] - 128;
                int r = (298 * yy + 409 * v + 128) >> 8;
                int g = (298 * yy - 100 * u - 208 * v + 128) >> 8;
                int b = (298 * yy + 516 * u + 128) >> 8;
                auto c = [](int t) { return (uint32_t)(t < 0 ? 0 : t > 255 ? 255 : t); };
                preview_[(size_t)y * pw_ + x] = (c(r) << 16) | (c(g) << 8) | c(b);
            }
    }

    void Run() {
        listen_ = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        sockaddr_in a{};
        a.sin_family = AF_INET;
        a.sin_port = htons(kVcamPort);
        inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
        BOOL reuse = TRUE;
        setsockopt(listen_, SOL_SOCKET, SO_REUSEADDR, (char*)&reuse, sizeof(reuse));
        if (bind(listen_, (sockaddr*)&a, sizeof(a)) != 0 || listen(listen_, 1) != 0) return;

        while (running_) {
            SOCKET c = accept(listen_, nullptr, nullptr);
            if (c == INVALID_SOCKET) break;
            int nodelay = 1;
            setsockopt(c, IPPROTO_TCP, TCP_NODELAY, (char*)&nodelay, sizeof(nodelay));
            connected_ = true;
            Serve(c);
            connected_ = false;
            closesocket(c);
        }
    }

    void Serve(SOCKET c) {
        std::vector<uint8_t> frame;
        while (running_) {
            VcamFrameHeader h{};
            {
                std::unique_lock<std::mutex> lk(m_);
                cv_.wait_for(lk, std::chrono::milliseconds(200), [&] { return pending_ || !running_; });
                if (!pending_) continue;
                frame = latest_;
                h = { kVcamMagic, w_, h_, 0, (uint64_t)pts_ };
                pending_ = false;
            }
            if (!SendAll(c, (const char*)&h, sizeof(h)) || !SendAll(c, (const char*)frame.data(), (int)frame.size())) return;
            sent_++;
        }
    }

    static bool SendAll(SOCKET s, const char* p, int len) {
        while (len > 0) {
            int n = send(s, p, len, 0);
            if (n <= 0) return false;
            p += n; len -= n;
        }
        return true;
    }

    std::atomic<bool> running_{false};
    std::atomic<bool> connected_{false};
    SOCKET listen_ = INVALID_SOCKET;
    std::thread thread_;
    std::mutex m_;
    std::condition_variable cv_;
    std::vector<uint8_t> latest_;
    std::vector<uint32_t> preview_;
    uint32_t w_ = 0, h_ = 0;
    int pw_ = 0, ph_ = 0;
    int64_t pts_ = 0;
    bool pending_ = false;
    uint64_t dropped_ = 0;
    std::atomic<uint64_t> frames_{0};
    std::atomic<uint64_t> sent_{0};
};

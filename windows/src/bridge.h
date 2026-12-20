#pragma once
// Serves decoded NV12 frames (native resolution, tightly packed) to the virtual camera source
// over loopback TCP. Also keeps a small BGRA preview for the UI.
#include <winsock2.h>
#include <ws2tcpip.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <memory>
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

    struct Frame {
        std::unique_ptr<uint8_t[]> data;
        size_t cap = 0, size = 0;
        uint32_t w = 0, h = 0;
        int64_t pts = 0;
    };

    void Push(const uint8_t* base, uint32_t stride, uint32_t planeH, uint32_t w, uint32_t h, int64_t pts) {
        if (w == 0 || h == 0 || (w & 1) || (h & 1) || w > 7680 || h > 7680) return;
        const size_t need = (size_t)w * h * 3 / 2;
        // Reuse a buffer nobody is reading (the pool avoids a 12 MB malloc + zero-fill per 4K frame).
        std::shared_ptr<Frame> f;
        for (auto& p : pool_) if (p.use_count() == 1 && p->cap >= need) { f = p; break; }
        if (!f) {
            f = std::make_shared<Frame>();
            f->data.reset(new uint8_t[need]);     // uninitialised on purpose
            f->cap = need;
            if (pool_.size() < 6) pool_.push_back(f);
        }
        f->size = need; f->w = w; f->h = h; f->pts = pts;
        for (uint32_t y = 0; y < h; ++y) memcpy(f->data.get() + (size_t)y * w, base + (size_t)y * stride, w);
        const uint8_t* uv = base + (size_t)stride * planeH;
        uint8_t* duv = f->data.get() + (size_t)w * h;
        for (uint32_t y = 0; y < h / 2; ++y) memcpy(duv + (size_t)y * w, uv + (size_t)y * stride, w);
        {
            std::lock_guard<std::mutex> lk(m_);
            latest_ = f;
            pending_ = true;
            frames_++;
        }
        cv_.notify_all();
        // Preview at most ~30x/s and outside the lock, so it never slows the video path.
        auto now = std::chrono::steady_clock::now();
        if (now - lastPreview_ >= std::chrono::milliseconds(33)) { lastPreview_ = now; BuildPreview(*f); }
    }

    /// Latest decoded frame (shared, read-only). `seq` increments for every new frame.
    std::shared_ptr<Frame> Latest(uint64_t& seq) {
        std::lock_guard<std::mutex> lk(m_);
        seq = frames_;
        return latest_;
    }

    bool GetPreview(std::vector<uint32_t>& out, int& pw, int& ph) {
        std::lock_guard<std::mutex> lk(pm_);
        if (preview_.empty()) return false;
        out = preview_; pw = pw_; ph = ph_;
        return true;
    }

    uint64_t Frames() const { return frames_; }
    uint64_t Sent() const { return sent_; }

private:
    void BuildPreview(const Frame& f) {   // 640 wide, same aspect as the video, BGRA, nearest sampling
        const int pw = 640;
        int ph = (int)((uint64_t)pw * f.h / f.w) & ~1;
        if (ph < 2) ph = 2;
        std::vector<uint32_t> out((size_t)pw * ph);
        const uint8_t* Y = f.data.get();
        const uint8_t* UV = Y + (size_t)f.w * f.h;
        for (int y = 0; y < ph; ++y) {
            uint32_t sy = (uint32_t)((uint64_t)y * f.h / ph);
            for (int x = 0; x < pw; ++x) {
                uint32_t sx = (uint32_t)((uint64_t)x * f.w / pw) & ~1u;
                int yy = Y[(size_t)sy * f.w + sx] - 16;
                int u = UV[(size_t)(sy / 2) * f.w + sx] - 128;
                int v = UV[(size_t)(sy / 2) * f.w + sx + 1] - 128;
                int r = (298 * yy + 409 * v + 128) >> 8;
                int g = (298 * yy - 100 * u - 208 * v + 128) >> 8;
                int bl = (298 * yy + 516 * u + 128) >> 8;
                auto c = [](int t) { return (uint32_t)(t < 0 ? 0 : t > 255 ? 255 : t); };
                out[(size_t)y * pw + x] = (c(r) << 16) | (c(g) << 8) | c(bl);
            }
        }
        std::lock_guard<std::mutex> lk(pm_);
        preview_.swap(out); pw_ = pw; ph_ = ph;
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
        uint64_t lastSeq = 0;
        while (running_) {
            std::shared_ptr<Frame> f;
            {
                std::unique_lock<std::mutex> lk(m_);
                cv_.wait_for(lk, std::chrono::milliseconds(200), [&] { return frames_ != lastSeq || !running_; });
                if (frames_ == lastSeq || !latest_) continue;
                lastSeq = frames_;
                f = latest_;          // shared pointer: no copy, no lock held while sending
            }
            VcamFrameHeader h = { kVcamMagic, f->w, f->h, 0, (uint64_t)f->pts };
            if (!SendAll(c, (const char*)&h, sizeof(h)) || !SendAll(c, (const char*)f->data.get(), (int)f->size)) return;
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
    std::shared_ptr<Frame> latest_;
    std::vector<std::shared_ptr<Frame>> pool_;
    std::mutex pm_;
    std::vector<uint32_t> preview_;
    int pw_ = 0, ph_ = 0;
    std::chrono::steady_clock::time_point lastPreview_{};
    bool pending_ = false;
    std::atomic<uint64_t> frames_{0};
    std::atomic<uint64_t> sent_{0};
};

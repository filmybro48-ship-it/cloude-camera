// Cloude Camera: Media Foundation virtual camera media source (Windows 11).
// Loaded by the Windows Frame Server. Receives NV12 1920x1080 frames from CloudeCam.exe
// over loopback TCP (127.0.0.1:5587) and hands them to the camera pipeline at 30 fps.
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <initguid.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mferror.h>
#include <ks.h>
#include <ksmedia.h>
#include <ksproxy.h>
#include <wrl/client.h>
#include <atomic>
#include <chrono>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
#include <timeapi.h>
#include "common.h"
#include "nv12scale.h"

using Microsoft::WRL::ComPtr;

static HMODULE g_module;
static std::atomic<long> g_objects{0};
static const CLSID CLSID_CloudeCamSource =
    { 0x1c72c19c, 0x2506, 0x41e8, { 0x8c, 0xf3, 0xde, 0x18, 0xd2, 0x2e, 0xaf, 0x4f } };

BOOL APIENTRY DllMain(HMODULE m, DWORD reason, LPVOID) {
    if (reason == DLL_PROCESS_ATTACH) { g_module = m; DisableThreadLibraryCalls(m); }
    return TRUE;
}

class VCamSource;

// ---------------------------------------------------------------------------------------------
class VCamStream : public IMFMediaStream2 {
public:
    VCamStream(IMFMediaSource* parent, IMFStreamDescriptor* sd) : parent_(parent), sd_(sd) {
        MFCreateEventQueue(&queue_);
        sd_->GetMediaTypeHandler(&handler_);
    }

    // IUnknown
    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
        if (!ppv) return E_POINTER;
        if (riid == __uuidof(IUnknown) || riid == __uuidof(IMFMediaEventGenerator) ||
            riid == __uuidof(IMFMediaStream) || riid == __uuidof(IMFMediaStream2)) {
            *ppv = static_cast<IMFMediaStream2*>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    STDMETHODIMP_(ULONG) AddRef() override { return ++ref_; }
    STDMETHODIMP_(ULONG) Release() override {
        ULONG r = --ref_;
        if (r == 0) delete this;
        return r;
    }

    // IMFMediaEventGenerator
    STDMETHODIMP GetEvent(DWORD f, IMFMediaEvent** e) override { return queue_->GetEvent(f, e); }
    STDMETHODIMP BeginGetEvent(IMFAsyncCallback* cb, IUnknown* s) override { return queue_->BeginGetEvent(cb, s); }
    STDMETHODIMP EndGetEvent(IMFAsyncResult* r, IMFMediaEvent** e) override { return queue_->EndGetEvent(r, e); }
    STDMETHODIMP QueueEvent(MediaEventType t, REFGUID ext, HRESULT hr, const PROPVARIANT* v) override {
        return queue_->QueueEventParamVar(t, ext, hr, v);
    }

    // IMFMediaStream
    STDMETHODIMP GetMediaSource(IMFMediaSource** s) override {
        if (!parent_) return MF_E_SHUTDOWN;
        *s = parent_.Get(); (*s)->AddRef();
        return S_OK;
    }
    STDMETHODIMP GetStreamDescriptor(IMFStreamDescriptor** d) override {
        *d = sd_.Get(); (*d)->AddRef();
        return S_OK;
    }
    STDMETHODIMP RequestSample(IUnknown* token) override {
        if (!running_) return MF_E_MEDIA_SOURCE_WRONGSTATE;
        std::lock_guard<std::mutex> lk(m_);
        if (token) token->AddRef();
        tokens_.push_back(token);
        return S_OK;
    }

    // IMFMediaStream2
    STDMETHODIMP SetStreamState(MF_STREAM_STATE s) override { state_ = s; return S_OK; }
    STDMETHODIMP GetStreamState(MF_STREAM_STATE* s) override { *s = state_; return S_OK; }

    // lifecycle
    void Start() {
        if (running_.exchange(true)) return;
        stop_ = false;
        timeBeginPeriod(1);
        rx_ = std::thread([this] { ReceiveLoop(); });
        pump_ = std::thread([this] { PumpLoop(); });
        queue_->QueueEventParamVar(MEStreamStarted, GUID_NULL, S_OK, nullptr);
    }
    void Stop() {
        if (!running_.exchange(false)) return;
        stop_ = true;
        if (sock_ != INVALID_SOCKET) closesocket(sock_);
        if (rx_.joinable()) rx_.join();
        if (pump_.joinable()) pump_.join();
        timeEndPeriod(1);
        std::lock_guard<std::mutex> lk(m_);
        for (auto* t : tokens_) if (t) t->Release();
        tokens_.clear();
        queue_->QueueEventParamVar(MEStreamStopped, GUID_NULL, S_OK, nullptr);
    }
    void Shutdown() {
        Stop();
        if (queue_) queue_->Shutdown();
        parent_.Reset();
    }

private:
    void ReceiveLoop() {
        WSADATA wsa; WSAStartup(MAKEWORD(2, 2), &wsa);
        std::vector<uint8_t> buf;
        while (!stop_) {
            SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
            sockaddr_in a{};
            a.sin_family = AF_INET;
            a.sin_port = htons(kVcamPort);
            inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
            if (connect(s, (sockaddr*)&a, sizeof(a)) != 0) {
                closesocket(s);
                std::this_thread::sleep_for(std::chrono::milliseconds(400));
                continue;
            }
            sock_ = s;
            for (;;) {
                VcamFrameHeader h;
                if (!RecvAll(s, &h, sizeof(h)) || h.magic != kVcamMagic ||
                    h.width < 2 || h.height < 2 || h.width > 7680 || h.height > 4320 ||
                    (h.width & 1) || (h.height & 1)) break;
                buf.resize((size_t)h.width * h.height * 3 / 2);
                if (!RecvAll(s, buf.data(), (int)buf.size())) break;
                std::lock_guard<std::mutex> lk(m_);
                latest_.swap(buf);
                srcW_ = h.width; srcH_ = h.height;
                haveFrame_ = true;
                lastRx_ = std::chrono::steady_clock::now();
            }
            sock_ = INVALID_SOCKET;
            closesocket(s);
        }
        WSACleanup();
    }

    static bool RecvAll(SOCKET s, void* p, int len) {
        char* c = (char*)p;
        while (len > 0) {
            int n = recv(s, c, len, 0);
            if (n <= 0) return false;
            c += n; len -= n;
        }
        return true;
    }

    void PumpLoop() {
        auto next = std::chrono::steady_clock::now();
        while (running_) {
            // The app (Zoom, OBS, ...) picks the output mode; follow whatever it selected.
            UINT32 tw = 1920, th = 1080, fn = 30, fd = 1;
            ComPtr<IMFMediaType> cur;
            if (handler_ && SUCCEEDED(handler_->GetCurrentMediaType(&cur))) {
                MFGetAttributeSize(cur.Get(), MF_MT_FRAME_SIZE, &tw, &th);
                MFGetAttributeRatio(cur.Get(), MF_MT_FRAME_RATE, &fn, &fd);
            }
            if (fd == 0 || fn == 0) { fn = 30; fd = 1; }
            const auto period = std::chrono::nanoseconds(1000000000LL * fd / fn);
            next += period;
            auto now = std::chrono::steady_clock::now();
            if (next < now) next = now;   // don't burst after a stall
            std::this_thread::sleep_until(next);

            IUnknown* token = nullptr;
            ComPtr<IMFMediaBuffer> mb;
            const DWORD bytes = tw * th * 3 / 2;
            {
                std::lock_guard<std::mutex> lk(m_);
                if (tokens_.empty()) continue;
                token = tokens_.front();
                tokens_.pop_front();
                MFCreateMemoryBuffer(bytes, &mb);
                BYTE* dst = nullptr;
                mb->Lock(&dst, nullptr, nullptr);
                bool fresh = haveFrame_ &&
                    std::chrono::steady_clock::now() - lastRx_ < std::chrono::seconds(2);
                if (fresh) Nv12FitScale(latest_.data(), srcW_, srcH_, dst, tw, th);
                else {  // black frame while no phone is streaming
                    memset(dst, 16, (size_t)tw * th);
                    memset(dst + (size_t)tw * th, 128, (size_t)tw * th / 2);
                }
                mb->Unlock();
                mb->SetCurrentLength(bytes);
            }
            ComPtr<IMFSample> sample;
            MFCreateSample(&sample);
            sample->AddBuffer(mb.Get());
            sample->SetSampleTime(MFGetSystemTime());
            sample->SetSampleDuration(10000000LL * fd / fn);
            sample->SetUINT32(MFSampleExtension_CleanPoint, TRUE);
            if (token) sample->SetUnknown(MFSampleExtension_Token, token);
            queue_->QueueEventParamUnk(MEMediaSample, GUID_NULL, S_OK, sample.Get());
            if (token) token->Release();
        }
    }

    std::atomic<ULONG> ref_{1};
    ComPtr<IMFMediaSource> parent_;
    ComPtr<IMFStreamDescriptor> sd_;
    ComPtr<IMFMediaTypeHandler> handler_;
    ComPtr<IMFMediaEventQueue> queue_;
    uint32_t srcW_ = 0, srcH_ = 0;
    std::atomic<MF_STREAM_STATE> state_{MF_STREAM_STATE_STOPPED};
    std::atomic<bool> running_{false}, stop_{false};
    std::atomic<SOCKET> sock_{INVALID_SOCKET};
    std::thread rx_, pump_;
    std::mutex m_;
    std::deque<IUnknown*> tokens_;
    std::vector<uint8_t> latest_;
    bool haveFrame_ = false;
    std::chrono::steady_clock::time_point lastRx_;
};

// ---------------------------------------------------------------------------------------------
class VCamSource : public IMFMediaSourceEx, public IMFGetService, public IKsControl {
public:
    VCamSource() {
        ++g_objects;
        MFStartup(MF_VERSION, MFSTARTUP_LITE);
        MFCreateEventQueue(&queue_);
        MFCreateAttributes(&attrs_, 2);

        // Modes offered to apps (first one is the default). The phone may stream anything up to
        // 4K/120; frames are fitted to whichever mode the app selects.
        struct M { UINT32 w, h, fps; };
        const M modes[] = { {1920, 1080, 30}, {1920, 1080, 60}, {1280, 720, 30}, {1280, 720, 60},
                            {3840, 2160, 30}, {3840, 2160, 60}, {1920, 1080, 120}, {3840, 2160, 120} };
        ComPtr<IMFMediaType> mts[8];
        IMFMediaType* types[8];
        for (int i = 0; i < 8; ++i) {
            MFCreateMediaType(&mts[i]);
            IMFMediaType* mt = mts[i].Get();
            mt->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
            mt->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
            MFSetAttributeSize(mt, MF_MT_FRAME_SIZE, modes[i].w, modes[i].h);
            MFSetAttributeRatio(mt, MF_MT_FRAME_RATE, modes[i].fps, 1);
            MFSetAttributeRatio(mt, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
            mt->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
            mt->SetUINT32(MF_MT_ALL_SAMPLES_INDEPENDENT, TRUE);
            mt->SetUINT32(MF_MT_DEFAULT_STRIDE, modes[i].w);
            mt->SetUINT32(MF_MT_SAMPLE_SIZE, modes[i].w * modes[i].h * 3 / 2);
            types[i] = mt;
        }
        MFCreateStreamDescriptor(0, 8, types, &sd_);
        ComPtr<IMFMediaTypeHandler> h;
        sd_->GetMediaTypeHandler(&h);
        h->SetCurrentMediaType(types[0]);
        sd_->SetGUID(MF_DEVICESTREAM_STREAM_CATEGORY, PINNAME_VIDEO_CAPTURE);
        sd_->SetUINT32(MF_DEVICESTREAM_STREAM_ID, 0);
        sd_->SetUINT32(MF_DEVICESTREAM_FRAMESERVER_SHARED, 1);
        sd_->SetUINT32(MF_DEVICESTREAM_ATTRIBUTE_FRAMESOURCE_TYPES, MFFrameSourceTypes_Color);

        stream_ = new VCamStream(this, sd_.Get());
        MFCreatePresentationDescriptor(1, sd_.GetAddressOf(), &pd_);
        pd_->SelectStream(0);
    }

    ~VCamSource() {
        if (stream_) { stream_->Shutdown(); stream_->Release(); }
        MFShutdown();
        --g_objects;
    }

    // IUnknown
    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
        if (!ppv) return E_POINTER;
        *ppv = nullptr;
        if (riid == __uuidof(IUnknown) || riid == __uuidof(IMFMediaEventGenerator) ||
            riid == __uuidof(IMFMediaSource) || riid == __uuidof(IMFMediaSourceEx))
            *ppv = static_cast<IMFMediaSourceEx*>(this);
        else if (riid == __uuidof(IMFGetService)) *ppv = static_cast<IMFGetService*>(this);
        else if (riid == __uuidof(IKsControl)) *ppv = static_cast<IKsControl*>(this);
        else return E_NOINTERFACE;
        AddRef();
        return S_OK;
    }
    STDMETHODIMP_(ULONG) AddRef() override { return ++ref_; }
    STDMETHODIMP_(ULONG) Release() override {
        ULONG r = --ref_;
        if (r == 0) delete this;
        return r;
    }

    // IMFMediaEventGenerator
    STDMETHODIMP GetEvent(DWORD f, IMFMediaEvent** e) override { return queue_->GetEvent(f, e); }
    STDMETHODIMP BeginGetEvent(IMFAsyncCallback* cb, IUnknown* s) override { return queue_->BeginGetEvent(cb, s); }
    STDMETHODIMP EndGetEvent(IMFAsyncResult* r, IMFMediaEvent** e) override { return queue_->EndGetEvent(r, e); }
    STDMETHODIMP QueueEvent(MediaEventType t, REFGUID ext, HRESULT hr, const PROPVARIANT* v) override {
        return queue_->QueueEventParamVar(t, ext, hr, v);
    }

    // IMFMediaSource
    STDMETHODIMP GetCharacteristics(DWORD* c) override { *c = MFMEDIASOURCE_IS_LIVE; return S_OK; }
    STDMETHODIMP CreatePresentationDescriptor(IMFPresentationDescriptor** p) override { return pd_->Clone(p); }
    STDMETHODIMP Start(IMFPresentationDescriptor*, const GUID*, const PROPVARIANT* start) override {
        queue_->QueueEventParamUnk(MENewStream, GUID_NULL, S_OK, static_cast<IMFMediaStream2*>(stream_));
        stream_->Start();
        PROPVARIANT pv;
        if (start) pv = *start; else PropVariantInit(&pv);
        queue_->QueueEventParamVar(MESourceStarted, GUID_NULL, S_OK, &pv);
        return S_OK;
    }
    STDMETHODIMP Stop() override {
        stream_->Stop();
        queue_->QueueEventParamVar(MESourceStopped, GUID_NULL, S_OK, nullptr);
        return S_OK;
    }
    STDMETHODIMP Pause() override { return MF_E_INVALID_STATE_TRANSITION; }
    STDMETHODIMP Shutdown() override {
        stream_->Shutdown();
        queue_->Shutdown();
        return S_OK;
    }

    // IMFMediaSourceEx
    STDMETHODIMP GetSourceAttributes(IMFAttributes** a) override { *a = attrs_.Get(); (*a)->AddRef(); return S_OK; }
    STDMETHODIMP GetStreamAttributes(DWORD id, IMFAttributes** a) override {
        if (id != 0) return MF_E_INVALIDSTREAMNUMBER;
        *a = sd_.Get(); (*a)->AddRef();
        return S_OK;
    }
    STDMETHODIMP SetD3DManager(IUnknown*) override { return S_OK; }

    // IMFGetService
    STDMETHODIMP GetService(REFGUID, REFIID, LPVOID*) override { return MF_E_UNSUPPORTED_SERVICE; }

    // IKsControl (no controls exposed)
    STDMETHODIMP KsProperty(PKSPROPERTY, ULONG, LPVOID, ULONG, ULONG*) override { return HRESULT_FROM_WIN32(ERROR_SET_NOT_FOUND); }
    STDMETHODIMP KsMethod(PKSMETHOD, ULONG, LPVOID, ULONG, ULONG*) override { return HRESULT_FROM_WIN32(ERROR_SET_NOT_FOUND); }
    STDMETHODIMP KsEvent(PKSEVENT, ULONG, LPVOID, ULONG, ULONG*) override { return HRESULT_FROM_WIN32(ERROR_SET_NOT_FOUND); }

private:
    std::atomic<ULONG> ref_{1};
    ComPtr<IMFMediaEventQueue> queue_;
    ComPtr<IMFAttributes> attrs_;
    ComPtr<IMFStreamDescriptor> sd_;
    ComPtr<IMFPresentationDescriptor> pd_;
    VCamStream* stream_ = nullptr;
};

// ---------------------------------------------------------------------------------------------
class Factory : public IClassFactory {
public:
    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
        if (riid == __uuidof(IUnknown) || riid == __uuidof(IClassFactory)) { *ppv = this; AddRef(); return S_OK; }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    STDMETHODIMP_(ULONG) AddRef() override { return 2; }
    STDMETHODIMP_(ULONG) Release() override { return 1; }
    STDMETHODIMP CreateInstance(IUnknown* outer, REFIID riid, void** ppv) override {
        if (outer) return CLASS_E_NOAGGREGATION;
        VCamSource* s = new VCamSource();
        HRESULT hr = s->QueryInterface(riid, ppv);
        s->Release();
        return hr;
    }
    STDMETHODIMP LockServer(BOOL) override { return S_OK; }
};
static Factory g_factory;

STDAPI DllGetClassObject(REFCLSID clsid, REFIID riid, LPVOID* ppv) {
    if (clsid != CLSID_CloudeCamSource) return CLASS_E_CLASSNOTAVAILABLE;
    return g_factory.QueryInterface(riid, ppv);
}

STDAPI DllCanUnloadNow() { return g_objects == 0 ? S_OK : S_FALSE; }

STDAPI DllRegisterServer() {
    wchar_t path[MAX_PATH];
    GetModuleFileNameW(g_module, path, MAX_PATH);
    std::wstring key = L"Software\\Classes\\CLSID\\" CLOUDECAM_CLSID_STR;
    HKEY k;
    if (RegCreateKeyExW(HKEY_LOCAL_MACHINE, key.c_str(), 0, nullptr, 0, KEY_WRITE | KEY_WOW64_64KEY, nullptr, &k, nullptr) != ERROR_SUCCESS)
        return E_ACCESSDENIED;
    const wchar_t* name = L"Cloude Camera Source";
    RegSetValueExW(k, nullptr, 0, REG_SZ, (const BYTE*)name, (DWORD)((wcslen(name) + 1) * 2));
    RegCloseKey(k);
    key += L"\\InprocServer32";
    if (RegCreateKeyExW(HKEY_LOCAL_MACHINE, key.c_str(), 0, nullptr, 0, KEY_WRITE | KEY_WOW64_64KEY, nullptr, &k, nullptr) != ERROR_SUCCESS)
        return E_ACCESSDENIED;
    RegSetValueExW(k, nullptr, 0, REG_SZ, (const BYTE*)path, (DWORD)((wcslen(path) + 1) * 2));
    const wchar_t* tm = L"Both";
    RegSetValueExW(k, L"ThreadingModel", 0, REG_SZ, (const BYTE*)tm, (DWORD)((wcslen(tm) + 1) * 2));
    RegCloseKey(k);
    return S_OK;
}

STDAPI DllUnregisterServer() {
    std::wstring key = L"Software\\Classes\\CLSID\\" CLOUDECAM_CLSID_STR;
    RegDeleteTreeW(HKEY_LOCAL_MACHINE, key.c_str());
    return S_OK;
}

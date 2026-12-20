#pragma once
// H.264 / HEVC (Annex-B) -> NV12 using a Media Foundation decoder MFT with DXVA (D3D11) acceleration
// when available. HEVC needs the "HEVC Video Extensions" decoder from the Microsoft Store (or a GPU vendor decoder).
#include <windows.h>
#include <d3d11.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <mferror.h>
#include <wmcodecdsp.h>
#include <codecapi.h>
#include <strmif.h>
#include <wrl/client.h>
#include <functional>
#include <string>
#include <vector>

using Microsoft::WRL::ComPtr;

class VideoDecoder {
public:
    // base points at the NV12 Y plane; the UV plane follows at stride * planeHeight.
    using FrameCb = std::function<void(const uint8_t* base, uint32_t stride, uint32_t planeHeight,
                                       uint32_t width, uint32_t height, int64_t ptsUs)>;

    bool Init(const std::string& codec, uint32_t w, uint32_t h, uint32_t fps) {
        Reset();
        w_ = w; h_ = h;
        // At >300 Mpx/s (4K60 and up) a synchronous GPU read-back per frame caps the frame rate; overlap it with the next decode.
        pipelined_ = (uint64_t)w * h * fps > 300000000ull;
        const bool hevc = (codec == "hevc");
        if (!CreateMft(hevc ? MFVideoFormat_HEVC_ES : MFVideoFormat_H264)) return false;

        ComPtr<IMFAttributes> attrs;
        if (SUCCEEDED(mft_->GetAttributes(&attrs))) attrs->SetUINT32(MF_LOW_LATENCY, TRUE);

        {   // minimum decode latency: no reorder / frame-delay buffering
            ComPtr<ICodecAPI> api;
            if (SUCCEEDED(mft_.As(&api))) {
                VARIANT v; VariantInit(&v);
                v.vt = VT_BOOL; v.boolVal = VARIANT_TRUE;
                api->SetValue(&CODECAPI_AVLowLatencyMode, &v);
            }
        }

        SetupD3D();

        ComPtr<IMFMediaType> in;
        MFCreateMediaType(&in);
        in->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        in->SetGUID(MF_MT_SUBTYPE, hevc ? MFVideoFormat_HEVC_ES : MFVideoFormat_H264);
        MFSetAttributeSize(in.Get(), MF_MT_FRAME_SIZE, w, h);
        MFSetAttributeRatio(in.Get(), MF_MT_FRAME_RATE, fps, 1);
        in->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
        if (FAILED(mft_->SetInputType(0, in.Get(), 0))) { mft_.Reset(); return false; }
        if (!SelectNV12Output()) { mft_.Reset(); return false; }

        mft_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
        mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
        mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
        return true;
    }

    void Reset() {
        mft_.Reset(); staging_.Reset(); staging2_.Reset(); havePrev_ = false; mgr_.Reset(); ctx_.Reset(); dev_.Reset();
        useD3D_ = false;
    }
    bool Ready() const { return mft_ != nullptr; }
    bool Accelerated() const { return useD3D_; }

    bool Decode(const uint8_t* data, size_t len, int64_t ptsUs, const FrameCb& cb) {
        if (!mft_) return false;
        ComPtr<IMFMediaBuffer> buf;
        if (FAILED(MFCreateMemoryBuffer((DWORD)len, &buf))) return false;
        BYTE* dst = nullptr;
        buf->Lock(&dst, nullptr, nullptr);
        memcpy(dst, data, len);
        buf->Unlock();
        buf->SetCurrentLength((DWORD)len);
        ComPtr<IMFSample> sample;
        MFCreateSample(&sample);
        sample->AddBuffer(buf.Get());
        sample->SetSampleTime(ptsUs * 10);

        HRESULT hr = mft_->ProcessInput(0, sample.Get(), 0);
        if (hr == MF_E_NOTACCEPTING) { Drain(cb); hr = mft_->ProcessInput(0, sample.Get(), 0); }
        if (FAILED(hr)) return false;
        Drain(cb);
        return true;
    }

private:
    bool CreateMft(const GUID& subtype) {
        MFT_REGISTER_TYPE_INFO in{ MFMediaType_Video, subtype };
        IMFActivate** acts = nullptr;
        UINT32 n = 0;
        if (FAILED(MFTEnumEx(MFT_CATEGORY_VIDEO_DECODER, MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER,
                             &in, nullptr, &acts, &n)) || n == 0) {
            if (acts) CoTaskMemFree(acts);
            return false;
        }
        HRESULT hr = acts[0]->ActivateObject(IID_PPV_ARGS(&mft_));
        for (UINT32 i = 0; i < n; ++i) acts[i]->Release();
        CoTaskMemFree(acts);
        return SUCCEEDED(hr);
    }

    void SetupD3D() {
        D3D_FEATURE_LEVEL fl;
        if (FAILED(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                                     D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                                     nullptr, 0, D3D11_SDK_VERSION, &dev_, &fl, &ctx_))) return;
        ComPtr<ID3D10Multithread> mt;
        if (SUCCEEDED(dev_.As(&mt))) mt->SetMultithreadProtected(TRUE);
        UINT token = 0;
        if (FAILED(MFCreateDXGIDeviceManager(&token, &mgr_))) return;
        if (FAILED(mgr_->ResetDevice(dev_.Get(), token))) { mgr_.Reset(); return; }
        if (SUCCEEDED(mft_->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, (ULONG_PTR)mgr_.Get()))) useD3D_ = true;
    }

    bool SelectNV12Output() {
        for (DWORD i = 0;; ++i) {
            ComPtr<IMFMediaType> t;
            if (FAILED(mft_->GetOutputAvailableType(0, i, &t))) return false;
            GUID sub{};
            t->GetGUID(MF_MT_SUBTYPE, &sub);
            if (sub == MFVideoFormat_NV12) {
                if (FAILED(mft_->SetOutputType(0, t.Get(), 0))) return false;
                UINT32 cw = 0, ch = 0;
                MFGetAttributeSize(t.Get(), MF_MT_FRAME_SIZE, &cw, &ch);
                codedW_ = cw; codedH_ = ch;
                // Real picture size (HEVC/H.264 coded size is padded, e.g. 1088) - trust the decoder, not the HELLO.
                MFVideoArea ap{};
                if (SUCCEEDED(t->GetBlob(MF_MT_MINIMUM_DISPLAY_APERTURE, (UINT8*)&ap, sizeof(ap), nullptr)) && ap.Area.cx > 0 && ap.Area.cy > 0) {
                    w_ = (uint32_t)ap.Area.cx; h_ = (uint32_t)ap.Area.cy;
                } else if (cw && ch) { w_ = cw; h_ = ch; }
                UINT32 stride = 0;
                if (FAILED(t->GetUINT32(MF_MT_DEFAULT_STRIDE, &stride)) || stride == 0) stride = cw;
                stride_ = (int32_t)stride < 0 ? (uint32_t)(-(int32_t)stride) : stride;
                return true;
            }
        }
    }

    void Drain(const FrameCb& cb) {
        for (;;) {
            MFT_OUTPUT_STREAM_INFO info{};
            mft_->GetOutputStreamInfo(0, &info);
            MFT_OUTPUT_DATA_BUFFER out{};
            ComPtr<IMFSample> own;
            const bool provides = (info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) != 0;
            if (!provides) {
                ComPtr<IMFMediaBuffer> mb;
                MFCreateMemoryBuffer(info.cbSize ? info.cbSize : codedW_ * codedH_ * 3 / 2, &mb);
                MFCreateSample(&own);
                own->AddBuffer(mb.Get());
                out.pSample = own.Get();
            }
            DWORD status = 0;
            HRESULT hr = mft_->ProcessOutput(0, 1, &out, &status);
            ComPtr<IMFSample> provided;
            if (provides && out.pSample) provided.Attach(out.pSample);
            if (out.pEvents) { out.pEvents->Release(); out.pEvents = nullptr; }
            if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) return;
            if (hr == MF_E_TRANSFORM_STREAM_CHANGE) { SelectNV12Output(); continue; }
            if (FAILED(hr)) return;

            IMFSample* s = provides ? provided.Get() : own.Get();
            if (s) Deliver(s, cb);
        }
    }

    void Deliver(IMFSample* s, const FrameCb& cb) {
        LONGLONG t = 0;
        s->GetSampleTime(&t);
        ComPtr<IMFMediaBuffer> mb;
        if (FAILED(s->GetBufferByIndex(0, &mb))) return;

        ComPtr<IMFDXGIBuffer> dxb;
        if (useD3D_ && SUCCEEDED(mb.As(&dxb))) {
            ComPtr<ID3D11Texture2D> tex;
            UINT sub = 0;
            if (SUCCEEDED(dxb->GetResource(IID_PPV_ARGS(&tex))) && SUCCEEDED(dxb->GetSubresourceIndex(&sub))) {
                D3D11_TEXTURE2D_DESC d{};
                tex->GetDesc(&d);
                if (!staging_ || stagingW_ != d.Width || stagingH_ != d.Height) {
                    D3D11_TEXTURE2D_DESC sd = d;
                    sd.Usage = D3D11_USAGE_STAGING;
                    sd.BindFlags = 0;
                    sd.MiscFlags = 0;
                    sd.ArraySize = 1;
                    sd.MipLevels = 1;
                    sd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
                    staging_.Reset(); staging2_.Reset(); havePrev_ = false;
                    if (FAILED(dev_->CreateTexture2D(&sd, nullptr, &staging_))) return;
                    if (FAILED(dev_->CreateTexture2D(&sd, nullptr, &staging2_))) staging2_.Reset();
                    stagingW_ = d.Width; stagingH_ = d.Height;
                }
                if (pipelined_ && staging2_) {
                    // Copy this frame into one staging texture, then read back the PREVIOUS one (already finished on the GPU).
                    ID3D11Texture2D* cur = flip_ ? staging2_.Get() : staging_.Get();
                    ID3D11Texture2D* prev = flip_ ? staging_.Get() : staging2_.Get();
                    ctx_->CopySubresourceRegion(cur, 0, 0, 0, 0, tex.Get(), sub, nullptr);
                    ctx_->Flush();
                    if (havePrev_) {
                        D3D11_MAPPED_SUBRESOURCE m{};
                        if (SUCCEEDED(ctx_->Map(prev, 0, D3D11_MAP_READ, 0, &m))) {
                            cb((const uint8_t*)m.pData, m.RowPitch, d.Height, w_, h_, prevT_ / 10);
                            ctx_->Unmap(prev, 0);
                        }
                    }
                    prevT_ = t; havePrev_ = true; flip_ = !flip_;
                    return;
                }
                ctx_->CopySubresourceRegion(staging_.Get(), 0, 0, 0, 0, tex.Get(), sub, nullptr);
                D3D11_MAPPED_SUBRESOURCE m{};
                if (SUCCEEDED(ctx_->Map(staging_.Get(), 0, D3D11_MAP_READ, 0, &m))) {
                    cb((const uint8_t*)m.pData, m.RowPitch, d.Height, w_, h_, t / 10);
                    ctx_->Unmap(staging_.Get(), 0);
                }
                return;
            }
        }

        ComPtr<IMFMediaBuffer> contiguous;
        if (FAILED(s->ConvertToContiguousBuffer(&contiguous))) return;
        BYTE* p = nullptr; DWORD maxLen = 0, curLen = 0;
        if (SUCCEEDED(contiguous->Lock(&p, &maxLen, &curLen))) {
            cb(p, stride_, codedH_, w_, h_, t / 10);
            contiguous->Unlock();
        }
    }

    ComPtr<IMFTransform> mft_;
    ComPtr<ID3D11Device> dev_;
    ComPtr<ID3D11DeviceContext> ctx_;
    ComPtr<IMFDXGIDeviceManager> mgr_;
    ComPtr<ID3D11Texture2D> staging_, staging2_;
    bool pipelined_ = false, flip_ = false, havePrev_ = false;
    LONGLONG prevT_ = 0;
    UINT stagingW_ = 0, stagingH_ = 0;
    bool useD3D_ = false;
    uint32_t w_ = 0, h_ = 0, codedW_ = 0, codedH_ = 0, stride_ = 0;
};

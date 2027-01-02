// capture-wgc.cpp: a window's pictures as Windows makes them (Windows.Graphics.Capture), in a build with WITH_WGC. Needs the session of a user.
// SPDX-License-Identifier: GPL-2.0-or-later
#include <windows.h>
#include <d3d11_4.h>
#include <dxgi.h>
#include <dwmapi.h>
#include <string.h>
#include <mutex>
#include <winrt/base.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Graphics.Capture.h>
#include <winrt/Windows.Graphics.DirectX.h>
#include <winrt/Windows.Graphics.DirectX.Direct3D11.h>
#include <windows.graphics.capture.interop.h>
#include <windows.graphics.directx.direct3d11.interop.h>
#include "capture.h"
#pragma comment(lib, "d3d11")
#pragma comment(lib, "dwmapi")
#pragma comment(lib, "windowsapp")
using namespace winrt;
using namespace winrt::Windows::Graphics::Capture;
using namespace winrt::Windows::Graphics::DirectX;
using namespace winrt::Windows::Graphics::DirectX::Direct3D11;

static com_ptr<ID3D11Device> g_gpu;
static com_ptr<ID3D11DeviceContext> g_ctx;
static IDirect3DDevice g_dev{nullptr};

static bool start() {
    static int ok = -1;
    if (ok >= 0) return ok;
    ok = 0;
    try {
        init_apartment(apartment_type::multi_threaded);
        if (!GraphicsCaptureSession::IsSupported()) { note("Windows can't capture windows here"); return false; }
        HRESULT hr = E_FAIL;
        for (auto type : {D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_WARP})
            if (SUCCEEDED(hr = D3D11CreateDevice(nullptr, type, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT, nullptr, 0, D3D11_SDK_VERSION, g_gpu.put(), nullptr, g_ctx.put()))) break;
        check_hresult(hr);
        g_ctx.as<ID3D11Multithread>()->SetMultithreadProtected(TRUE);
        com_ptr<::IInspectable> i;
        check_hresult(CreateDirect3D11DeviceFromDXGIDevice(g_gpu.as<IDXGIDevice>().get(), i.put()));
        g_dev = i.as<IDirect3DDevice>();
        ok = 1;
    } catch (hresult_error const &e) { note("no capture of windows: %08x", (unsigned)e.code()); }
    return ok;
}

struct Wgc : Feed {
    HWND h; HANDLE wake;
    // What the frames' thread shares with ours. It may still hold this when the feed is gone.
    struct Now { std::mutex m; Direct3D11CaptureFrame frame{nullptr}; bool fresh = false; };
    std::shared_ptr<Now> at = std::make_shared<Now>();
    GraphicsCaptureItem item{nullptr};
    Direct3D11CaptureFramePool pool{nullptr};
    GraphicsCaptureSession session{nullptr};
    Direct3D11CaptureFramePool::FrameArrived_revoker told;
    com_ptr<ID3D11Texture2D> copy;
    UINT cw = 0, ch = 0;
    ULONGLONG wrong = 0;                                        // since when the pictures have another size than the window

    void begin() {
        check_hresult(get_activation_factory<GraphicsCaptureItem, IGraphicsCaptureItemInterop>()->CreateForWindow(h, guid_of<GraphicsCaptureItem>(), put_abi(item)));
        pool = Direct3D11CaptureFramePool::CreateFreeThreaded(g_dev, DirectXPixelFormat::B8G8R8A8UIntNormalized, 2, item.Size());
        session = pool.CreateCaptureSession(item);
        try { session.IsCursorCaptureEnabled(false); } catch (...) {}
        try { session.IsBorderRequired(false); } catch (...) {}                    // Windows 11
        told = pool.FrameArrived(auto_revoke, [at = at, wake = wake](Direct3D11CaptureFramePool const &p, auto const &) {
            try {
                auto f = p.TryGetNextFrame();                   // always the newest: one that nobody fetched makes room
                if (!f) return;
                std::lock_guard<std::mutex> l(at->m);
                if (at->frame) at->frame.Close();
                at->frame = f;
                at->fresh = true;
            } catch (...) { return; }
            SetEvent(wake);
        });
        session.StartCapture();
    }
    void end() {
        told.revoke();
        try { if (session) session.Close(); if (pool) pool.Close(); } catch (...) {}
        session = nullptr; pool = nullptr; item = nullptr;
        std::lock_guard<std::mutex> l(at->m);
        at->frame = nullptr;
        at->fresh = false;
    }
    ~Wgc() { end(); }
    bool fresh() override { std::lock_guard<std::mutex> l(at->m); return at->fresh; }
    bool take(const RECT &part, std::vector<uint32_t> *out) override {
        // A frame holds what DWM calls the window's extended frame, without the invisible edges where it can be resized. Others, like menus, have it all.
        RECT e, r;
        if (!GetWindowRect(h, &r)) return false;
        if (FAILED(DwmGetWindowAttribute(h, DWMWA_EXTENDED_FRAME_BOUNDS, &e, sizeof e))) e = r;
        int w = part.right - part.left, hh = part.bottom - part.top;
        try {
            std::unique_lock<std::mutex> l(at->m);
            if (!at->frame) return again(l, 1000);
            auto size = at->frame.ContentSize();
            const RECT *o = size.Width == e.right - e.left && size.Height == e.bottom - e.top ? &e : size.Width == r.right - r.left && size.Height == r.bottom - r.top ? &r : nullptr;
            com_ptr<ID3D11Texture2D> t;
            check_hresult(at->frame.Surface().as<::Windows::Graphics::DirectX::Direct3D11::IDirect3DDxgiInterfaceAccess>()->GetInterface(guid_of<ID3D11Texture2D>(), t.put_void()));
            D3D11_TEXTURE2D_DESC d;
            t->GetDesc(&d);
            if (!o || (int)d.Width < size.Width || (int)d.Height < size.Height) return again(l, 100);
            wrong = 0;
            int x = part.left - o->left, y = part.top - o->top;
            if (x < 0 || y < 0 || x + w > size.Width || y + hh > size.Height) return false;
            if (!copy || cw != d.Width || ch != d.Height) {
                copy = nullptr;
                cw = d.Width; ch = d.Height;
                d.Usage = D3D11_USAGE_STAGING; d.BindFlags = 0; d.MiscFlags = 0; d.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
                check_hresult(g_gpu->CreateTexture2D(&d, nullptr, copy.put()));
            }
            D3D11_BOX b = {(UINT)x, (UINT)y, 0, (UINT)(x + w), (UINT)(y + hh), 1};
            g_ctx->CopySubresourceRegion(copy.get(), 0, 0, 0, 0, t.get(), 0, &b);
            at->fresh = false;
            l.unlock();
            D3D11_MAPPED_SUBRESOURCE m;
            check_hresult(g_ctx->Map(copy.get(), 0, D3D11_MAP_READ, 0, &m));
            out->resize((size_t)w * hh);
            for (int i = 0; i < hh; i++) memcpy(&(*out)[(size_t)i * w], (const char *)m.pData + (size_t)i * m.RowPitch, (size_t)w * 4);
            g_ctx->Unmap(copy.get(), 0);
            return true;
        } catch (hresult_error const &x) { note("a picture of %p: %08x", (void *)h, (unsigned)x.code()); return false; }
    }
    // The window has another size now. Windows sends a picture of that size only when the window changes once more, so a new session asks for one.
    bool again(std::unique_lock<std::mutex> &l, ULONGLONG after) {
        at->fresh = false;
        l.unlock();
        if (!wrong) { wrong = GetTickCount64(); return false; }
        if (GetTickCount64() - wrong < after) return false;
        wrong = 0;
        end();
        begin();
        return false;
    }
};

std::unique_ptr<Feed> Feed::open(HWND h, HANDLE wake) {
    if (!start()) return nullptr;
    auto f = std::make_unique<Wgc>();
    f->h = h; f->wake = wake;
    try { f->begin(); } catch (hresult_error const &e) { note("no pictures of %p from Windows yet: %08x", (void *)h, (unsigned)e.code()); return nullptr; }
    return f;
}

/* Direct3D 9, checked by reading pixels back: every way a program hands the
 * GPU data (user-pointer draws, dynamic and managed buffers, textures locked,
 * updated and filled, shader constants) and gets results from it (a render
 * target's pixels, an occlusion query's count). For DXMT's d3d9.dll, 32- and
 * 64-bit. Exits with the number of failed checks; the last frames are
 * presented, so the window shows a picture too.
 *   x86_64-w64-mingw32-clang -O2 -o d3d9-check-x64.exe d3d9-check.c -ld3d9 -luser32
 *   i686-w64-mingw32-clang   -O2 -o d3d9-check-x86.exe d3d9-check.c -ld3d9 -luser32
 */
#define COBJMACROS
#include <windows.h>
#include <d3d9.h>
#include <stdio.h>
#include <string.h>

#define W 64
#define H 64

static int checks, fails;
#define CHECK(cond, ...) do { \
    checks++; \
    if (!(cond)) fails++; \
    printf("  %s ", (cond) ? "ok   " : "FAIL "); printf(__VA_ARGS__); printf("\n"); fflush(stdout); \
} while (0)

static IDirect3DDevice9 *dev;
static IDirect3DSurface9 *target, *copy;
static DWORD px[H][W];

struct v { float x, y, z, rhw; DWORD c; float u, v; };
#define FVF (D3DFVF_XYZRHW | D3DFVF_DIFFUSE | D3DFVF_TEX1)

/* a rectangle in pixels, as two triangles */
static void quad(struct v *q, float x0, float y0, float x1, float y1, DWORD c)
{
    const struct v t[6] = {
        { x0, y0, 0.5f, 1, c, 0, 0 }, { x1, y0, 0.5f, 1, c, 1, 0 }, { x0, y1, 0.5f, 1, c, 0, 1 },
        { x0, y1, 0.5f, 1, c, 0, 1 }, { x1, y0, 0.5f, 1, c, 1, 0 }, { x1, y1, 0.5f, 1, c, 1, 1 } };
    memcpy(q, t, sizeof t);
}
static void begin(DWORD clear)
{
    IDirect3DDevice9_SetRenderTarget(dev, 0, target);
    IDirect3DDevice9_Clear(dev, 0, NULL, D3DCLEAR_TARGET, clear, 1.0f, 0);
    IDirect3DDevice9_BeginScene(dev);
    IDirect3DDevice9_SetFVF(dev, FVF);
}
static HRESULT finish(void)
{
    D3DLOCKED_RECT r;
    HRESULT hr;
    int y;
    IDirect3DDevice9_EndScene(dev);
    memset(px, 0xcd, sizeof px);
    if (FAILED(hr = IDirect3DDevice9_GetRenderTargetData(dev, target, copy))) return hr;
    if (FAILED(hr = IDirect3DSurface9_LockRect(copy, &r, NULL, D3DLOCK_READONLY))) return hr;
    for (y = 0; y < H; y++) memcpy(px[y], (const char *)r.pBits + y * r.Pitch, sizeof px[y]);
    return IDirect3DSurface9_UnlockRect(copy);
}
static int near_(DWORD a, DWORD b)
{
    int k;
    for (k = 0; k < 24; k += 8) {
        int d = (int)((a >> k) & 255) - (int)((b >> k) & 255);
        if (d < -2 || d > 2) return 0;
    }
    return 1;
}
static int all(int x0, int y0, int x1, int y1, DWORD c)
{
    int x, y;
    for (y = y0; y < y1; y++) for (x = x0; x < x1; x++) if (!near_(px[y][x], c)) return 0;
    return 1;
}

static const DWORD vs_offset[] = { 0xfffe0200, 0x0200001f, 0x80000000, 0x900f0000, /* dcl_position v0 */
    0x03000002, 0xc00f0000, 0x90e40000, 0xa0e40000, 0x0000ffff };                 /* add oPos, v0, c0 */
static const DWORD ps_constant[] = { 0xffff0200, 0x02000001, 0x800f0800, 0xa0e40000, 0x0000ffff }; /* mov oC0, c0 */

static LRESULT CALLBACK proc(HWND w, UINT m, WPARAM a, LPARAM b) { return DefWindowProcA(w, m, a, b); }

int main(void)
{
    WNDCLASSA wc = { 0 };
    D3DPRESENT_PARAMETERS pp = { 0 };
    IDirect3D9 *d3d;
    IDirect3DVertexBuffer9 *vb = NULL, *mvb = NULL;
    IDirect3DIndexBuffer9 *ib = NULL;
    IDirect3DTexture9 *tex = NULL, *dyn = NULL, *sys = NULL, *def = NULL;
    IDirect3DSurface9 *back = NULL, *s = NULL;
    IDirect3DVertexShader9 *vs = NULL;
    IDirect3DPixelShader9 *ps = NULL;
    IDirect3DQuery9 *query = NULL;
    D3DLOCKED_RECT r;
    struct v q[6];
    void *p;
    WORD *idx;
    HRESULT hr;
    HWND win;
    int i, x, y;

    wc.lpfnWndProc = proc; wc.lpszClassName = "d3d9check"; wc.hInstance = GetModuleHandleA(NULL);
    RegisterClassA(&wc);
    win = CreateWindowA("d3d9check", "Direct3D 9", WS_OVERLAPPEDWINDOW | WS_VISIBLE, 0, 0, 320, 240, NULL, NULL, wc.hInstance, NULL);
    d3d = Direct3DCreate9(D3D_SDK_VERSION);
    CHECK(win && d3d, "window and Direct3DCreate9");
    if (!d3d) return 100;
    pp.Windowed = TRUE; pp.SwapEffect = D3DSWAPEFFECT_DISCARD; pp.BackBufferFormat = D3DFMT_X8R8G8B8;
    pp.BackBufferWidth = 320; pp.BackBufferHeight = 240; pp.hDeviceWindow = win; pp.PresentationInterval = D3DPRESENT_INTERVAL_IMMEDIATE;
    hr = IDirect3D9_CreateDevice(d3d, 0, D3DDEVTYPE_HAL, win, D3DCREATE_HARDWARE_VERTEXPROCESSING, &pp, &dev);
    CHECK(hr == D3D_OK, "device (%#lx)", (unsigned long)hr);
    if (FAILED(hr)) return 101;
    hr = IDirect3DDevice9_CreateRenderTarget(dev, W, H, D3DFMT_A8R8G8B8, D3DMULTISAMPLE_NONE, 0, FALSE, &target, NULL);
    CHECK(hr == D3D_OK, "render target (%#lx)", (unsigned long)hr);
    hr = IDirect3DDevice9_CreateOffscreenPlainSurface(dev, W, H, D3DFMT_A8R8G8B8, D3DPOOL_SYSTEMMEM, &copy, NULL);
    CHECK(hr == D3D_OK, "system memory surface (%#lx)", (unsigned long)hr);
    IDirect3DDevice9_SetRenderState(dev, D3DRS_LIGHTING, FALSE);
    IDirect3DDevice9_SetRenderState(dev, D3DRS_CULLMODE, D3DCULL_NONE);
    IDirect3DDevice9_SetRenderState(dev, D3DRS_ZENABLE, D3DZB_FALSE);

    begin(0xff204060);
    hr = finish();
    CHECK(hr == D3D_OK && all(0, 0, W, H, 0x204060), "a cleared target reads back (%#lx, %08lx)", (unsigned long)hr, (unsigned long)px[0][0]);

    begin(0xff000000);
    quad(q, 0, 0, 32, 64, 0xffff8000);
    hr = IDirect3DDevice9_DrawPrimitiveUP(dev, D3DPT_TRIANGLELIST, 2, q, sizeof q[0]);
    finish();
    CHECK(hr == D3D_OK && all(1, 1, 31, 63, 0xff8000) && all(33, 1, 63, 63, 0), "a user-pointer draw (%08lx, %08lx)", (unsigned long)px[32][16], (unsigned long)px[32][48]);

    /* a dynamic buffer: discarded and appended to within a frame, the draws in flight keep theirs */
    hr = IDirect3DDevice9_CreateVertexBuffer(dev, 4 * sizeof q, D3DUSAGE_DYNAMIC | D3DUSAGE_WRITEONLY, FVF, D3DPOOL_DEFAULT, &vb, NULL);
    CHECK(hr == D3D_OK, "dynamic vertex buffer (%#lx)", (unsigned long)hr);
    begin(0xff000000);
    IDirect3DDevice9_SetStreamSource(dev, 0, vb, 0, sizeof q[0]);
    for (i = 0; i < 4; i++) {
        static const DWORD c[4] = { 0xffff0000, 0xff00ff00, 0xff0000ff, 0xffffff00 };
        const int at = i == 0 ? 0 : i == 1 ? 1 : i == 2 ? 0 : 1; /* discard, append, discard, append */
        IDirect3DVertexBuffer9_Lock(vb, at * sizeof q, sizeof q, &p, at ? D3DLOCK_NOOVERWRITE : D3DLOCK_DISCARD);
        quad(p, (i & 1) * 32.0f, (i >> 1) * 32.0f, (i & 1) * 32.0f + 32, (i >> 1) * 32.0f + 32, c[i]);
        IDirect3DVertexBuffer9_Unlock(vb);
        IDirect3DDevice9_DrawPrimitive(dev, D3DPT_TRIANGLELIST, at * 6, 2);
    }
    finish();
    CHECK(all(1, 1, 31, 31, 0xff0000) && all(33, 1, 63, 31, 0x00ff00) && all(1, 33, 31, 63, 0x0000ff) && all(33, 33, 63, 63, 0xffff00),
          "a dynamic buffer discarded and appended to (%08lx %08lx %08lx %08lx)", (unsigned long)px[16][16], (unsigned long)px[16][48], (unsigned long)px[48][16], (unsigned long)px[48][48]);

    /* managed buffers, with indices, written again between draws */
    IDirect3DDevice9_CreateVertexBuffer(dev, 4 * sizeof q[0], D3DUSAGE_WRITEONLY, FVF, D3DPOOL_MANAGED, &mvb, NULL);
    hr = IDirect3DDevice9_CreateIndexBuffer(dev, 12, D3DUSAGE_WRITEONLY, D3DFMT_INDEX16, D3DPOOL_MANAGED, &ib, NULL);
    CHECK(mvb && hr == D3D_OK, "managed buffers (%#lx)", (unsigned long)hr);
    for (i = 0; i < 2; i++) {
        const DWORD c = i ? 0xff40c080 : 0xffc04080;
        struct v *m;
        IDirect3DVertexBuffer9_Lock(mvb, 0, 0, (void **)&m, 0);
        quad(q, 16, 16, 48, 48, c);
        m[0] = q[0]; m[1] = q[1]; m[2] = q[2]; m[3] = q[5];
        IDirect3DVertexBuffer9_Unlock(mvb);
        IDirect3DIndexBuffer9_Lock(ib, 0, 0, (void **)&idx, 0);
        idx[0] = 0; idx[1] = 1; idx[2] = 2; idx[3] = 2; idx[4] = 1; idx[5] = 3;
        IDirect3DIndexBuffer9_Unlock(ib);
        begin(0xff000000);
        IDirect3DDevice9_SetStreamSource(dev, 0, mvb, 0, sizeof q[0]);
        IDirect3DDevice9_SetIndices(dev, ib);
        hr = IDirect3DDevice9_DrawIndexedPrimitive(dev, D3DPT_TRIANGLELIST, 0, 0, 4, 0, 2);
        finish();
        CHECK(hr == D3D_OK && all(17, 17, 47, 47, c & 0xffffff) && all(0, 0, W, 15, 0), "indexed draw %d from managed buffers (%08lx)", i, (unsigned long)px[32][32]);
    }

    /* textures: managed, written twice; dynamic; updated from system memory */
    IDirect3DDevice9_SetTextureStageState(dev, 0, D3DTSS_COLOROP, D3DTOP_SELECTARG1);
    IDirect3DDevice9_SetTextureStageState(dev, 0, D3DTSS_COLORARG1, D3DTA_TEXTURE);
    IDirect3DDevice9_CreateTexture(dev, 16, 16, 1, 0, D3DFMT_A8R8G8B8, D3DPOOL_MANAGED, &tex, NULL);
    IDirect3DDevice9_CreateTexture(dev, 16, 16, 1, D3DUSAGE_DYNAMIC, D3DFMT_A8R8G8B8, D3DPOOL_DEFAULT, &dyn, NULL);
    IDirect3DDevice9_CreateTexture(dev, 16, 16, 1, 0, D3DFMT_A8R8G8B8, D3DPOOL_SYSTEMMEM, &sys, NULL);
    IDirect3DDevice9_CreateTexture(dev, 16, 16, 1, 0, D3DFMT_A8R8G8B8, D3DPOOL_DEFAULT, &def, NULL);
    CHECK(tex && dyn && sys && def, "textures");
    quad(q, 0, 0, W, H, 0xffffffff);
    for (i = 0; i < 4 && tex && dyn && sys && def; i++) {
        static const char *const what[4] = { "a managed texture", "the managed texture written again", "a dynamic texture", "a texture updated from system memory" };
        IDirect3DTexture9 *t = i < 2 ? tex : i == 2 ? dyn : def, *w = i == 3 ? sys : t;
        const DWORD c0 = 0xff102030 + 0x202020 * i, c1 = 0xffe0d0c0 - 0x101010 * i;
        hr = IDirect3DTexture9_LockRect(w, 0, &r, NULL, i == 2 ? D3DLOCK_DISCARD : 0);
        for (y = 0; y < 16 && hr == D3D_OK; y++) for (x = 0; x < 16; x++) ((DWORD *)((char *)r.pBits + y * r.Pitch))[x] = (x < 8) != (y < 8) ? c0 : c1;
        IDirect3DTexture9_UnlockRect(w, 0);
        if (i == 3) hr = IDirect3DDevice9_UpdateTexture(dev, (IDirect3DBaseTexture9 *)sys, (IDirect3DBaseTexture9 *)def);
        begin(0xff000000);
        IDirect3DDevice9_SetTexture(dev, 0, (IDirect3DBaseTexture9 *)t);
        IDirect3DDevice9_DrawPrimitiveUP(dev, D3DPT_TRIANGLELIST, 2, q, sizeof q[0]);
        finish();
        CHECK(hr == D3D_OK && all(1, 1, 30, 30, c1 & 0xffffff) && all(34, 1, 63, 30, c0 & 0xffffff) && all(34, 34, 63, 63, c1 & 0xffffff),
              "%s (%08lx %08lx)", what[i], (unsigned long)px[10][10], (unsigned long)px[10][50]);
    }
    IDirect3DDevice9_SetTexture(dev, 0, NULL);
    IDirect3DDevice9_SetTextureStageState(dev, 0, D3DTSS_COLORARG1, D3DTA_DIFFUSE);

    /* shaders, their constants changed between draws; and how many pixels passed */
    IDirect3DDevice9_CreateVertexShader(dev, vs_offset, &vs);
    hr = IDirect3DDevice9_CreatePixelShader(dev, ps_constant, &ps);
    CHECK(vs && hr == D3D_OK, "shaders (%#lx)", (unsigned long)hr);
    hr = IDirect3DDevice9_CreateQuery(dev, D3DQUERYTYPE_OCCLUSION, &query);
    CHECK(hr == D3D_OK, "occlusion query (%#lx)", (unsigned long)hr);
    if (vs && ps) {
        static const float tri[6][3] = { { -1, 1, 0 }, { 0, 1, 0 }, { -1, -1, 0 }, { -1, -1, 0 }, { 0, 1, 0 }, { 0, -1, 0 } }; /* the left half */
        const float none[4] = { 0, 0, 0.5f, 0 }, right[4] = { 1, 0, 0.5f, 0 }, a[4] = { 1, 0.5f, 0, 1 }, b[4] = { 0, 0.5f, 1, 1 };
        DWORD n = 0xdead;
        begin(0xff000000);
        IDirect3DDevice9_SetFVF(dev, D3DFVF_XYZ);
        IDirect3DDevice9_SetVertexShader(dev, vs);
        IDirect3DDevice9_SetPixelShader(dev, ps);
        if (query) IDirect3DQuery9_Issue(query, D3DISSUE_BEGIN);
        IDirect3DDevice9_SetVertexShaderConstantF(dev, 0, none, 1);
        IDirect3DDevice9_SetPixelShaderConstantF(dev, 0, a, 1);
        IDirect3DDevice9_DrawPrimitiveUP(dev, D3DPT_TRIANGLELIST, 2, tri, sizeof tri[0]);
        if (query) IDirect3DQuery9_Issue(query, D3DISSUE_END);
        IDirect3DDevice9_SetVertexShaderConstantF(dev, 0, right, 1);
        IDirect3DDevice9_SetPixelShaderConstantF(dev, 0, b, 1);
        IDirect3DDevice9_DrawPrimitiveUP(dev, D3DPT_TRIANGLELIST, 2, tri, sizeof tri[0]);
        finish();
        CHECK(all(1, 1, 31, 63, 0xff8000) && all(33, 1, 63, 63, 0x0080ff), "two draws, each with its constants (%08lx %08lx)", (unsigned long)px[32][16], (unsigned long)px[32][48]);
        if (query) {
            for (i = 0; i < 2000 && (hr = IDirect3DQuery9_GetData(query, &n, sizeof n, D3DGETDATA_FLUSH)) == S_FALSE; i++) Sleep(1);
            CHECK(hr == S_OK && n >= 32 * 60 && n <= 32 * 64, "%lu pixels passed (%#lx)", (unsigned long)n, (unsigned long)hr);
        }
        IDirect3DDevice9_SetVertexShader(dev, NULL);
        IDirect3DDevice9_SetPixelShader(dev, NULL);
    }

    /* fills and stretches; and a few frames on the window */
    begin(0xff000000);
    IDirect3DDevice9_EndScene(dev);
    { RECT a = { 8, 8, 24, 24 }; hr = IDirect3DDevice9_ColorFill(dev, target, &a, 0xff336699); }
    IDirect3DDevice9_BeginScene(dev);
    finish();
    CHECK(hr == D3D_OK && all(8, 8, 24, 24, 0x336699) && all(26, 26, W, H, 0), "ColorFill (%#lx, %08lx)", (unsigned long)hr, (unsigned long)px[16][16]);
    IDirect3DDevice9_GetBackBuffer(dev, 0, 0, D3DBACKBUFFER_TYPE_MONO, &back);
    for (i = 0; i < 120 && back; i++) {
        MSG m;
        while (PeekMessageA(&m, NULL, 0, 0, PM_REMOVE)) DispatchMessageA(&m);
        IDirect3DDevice9_SetRenderTarget(dev, 0, back);
        IDirect3DDevice9_Clear(dev, 0, NULL, D3DCLEAR_TARGET, 0xff102040, 1, 0);
        IDirect3DDevice9_BeginScene(dev);
        IDirect3DDevice9_SetFVF(dev, FVF);
        quad(q, 40.0f + i, 60, 140.0f + i, 160, 0xffffc020);
        IDirect3DDevice9_DrawPrimitiveUP(dev, D3DPT_TRIANGLELIST, 2, q, sizeof q[0]);
        if (tex) {
            quad(q, 200, 20, 300, 120, 0xffffffff);
            IDirect3DDevice9_SetTextureStageState(dev, 0, D3DTSS_COLORARG1, D3DTA_TEXTURE);
            IDirect3DDevice9_SetTexture(dev, 0, (IDirect3DBaseTexture9 *)tex);
            IDirect3DDevice9_DrawPrimitiveUP(dev, D3DPT_TRIANGLELIST, 2, q, sizeof q[0]);
            IDirect3DDevice9_SetTexture(dev, 0, NULL);
            IDirect3DDevice9_SetTextureStageState(dev, 0, D3DTSS_COLORARG1, D3DTA_DIFFUSE);
        }
        IDirect3DDevice9_EndScene(dev);
        hr = IDirect3DDevice9_Present(dev, NULL, NULL, NULL, NULL);
        if (FAILED(hr)) break;
    }
    CHECK(i == 120 && hr == D3D_OK, "%d frames presented (%#lx)", i, (unsigned long)hr);

    if (s) IDirect3DSurface9_Release(s);
    if (back) IDirect3DSurface9_Release(back);
    if (query) IDirect3DQuery9_Release(query);
    if (vs) IDirect3DVertexShader9_Release(vs);
    if (ps) IDirect3DPixelShader9_Release(ps);
    if (def) IDirect3DTexture9_Release(def);
    if (sys) IDirect3DTexture9_Release(sys);
    if (dyn) IDirect3DTexture9_Release(dyn);
    if (tex) IDirect3DTexture9_Release(tex);
    if (ib) IDirect3DIndexBuffer9_Release(ib);
    if (mvb) IDirect3DVertexBuffer9_Release(mvb);
    if (vb) IDirect3DVertexBuffer9_Release(vb);
    IDirect3DSurface9_Release(copy);
    IDirect3DSurface9_Release(target);
    IDirect3DDevice9_Release(dev);
    IDirect3D9_Release(d3d);
    printf("%d checks, %d failed\n", checks, fails);
    return fails;
}

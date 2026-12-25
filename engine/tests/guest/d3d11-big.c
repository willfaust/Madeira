// Direct3D 11 (Windows): a dynamic buffer of 40 MB and a staging texture of 64 MB, written
// in one Map each, are what was written: more than a channel to the app takes at once.
//   guest/programs build: x86_64-w64-mingw32-gcc -O2 d3d11-big.c -o d3d11-big.exe -ld3d11 -ldxguid
#define COBJMACROS
#include <d3d11.h>
#include <stdio.h>
#include <stdint.h>

static int bad;
static void check(int ok, const char *what) { printf("%s %s\n", ok ? "ok  " : "FAIL", what); fflush(stdout); bad += !ok; }
static uint32_t at(uint32_t i, uint32_t salt) { return (i ^ salt) * 2654435761u; }

int main(void) {
  ID3D11Device *d = NULL; ID3D11DeviceContext *c = NULL;
  HRESULT hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0, D3D11_SDK_VERSION, &d, NULL, &c);
  check(hr == S_OK, "a device");
  if (hr != S_OK) return 1;
  enum { BYTES = 40 << 20, PART = 64 << 10 };
  ID3D11Buffer *big = NULL, *part = NULL;
  D3D11_BUFFER_DESC bd = { BYTES, D3D11_USAGE_DYNAMIC, D3D11_BIND_VERTEX_BUFFER, D3D11_CPU_ACCESS_WRITE, 0, 0 };
  check(ID3D11Device_CreateBuffer(d, &bd, NULL, &big) == S_OK, "a dynamic buffer of 40 MB");
  D3D11_BUFFER_DESC sd = { PART, D3D11_USAGE_STAGING, 0, D3D11_CPU_ACCESS_READ, 0, 0 };
  check(ID3D11Device_CreateBuffer(d, &sd, NULL, &part) == S_OK, "and one to read it by");
  for (uint32_t pass = 1; pass <= 3 && big && part; pass++) { // (discard, no-overwrite, discard)
    D3D11_MAPPED_SUBRESOURCE m = { 0 };
    hr = ID3D11DeviceContext_Map(c, (ID3D11Resource *)big, 0, pass == 2 ? D3D11_MAP_WRITE_NO_OVERWRITE : D3D11_MAP_WRITE_DISCARD, 0, &m);
    if (hr != S_OK) { check(0, "mapped to write"); break; }
    for (uint32_t i = 0; i < BYTES / 4; i++) ((uint32_t *)m.pData)[i] = at(i, pass);
    ID3D11DeviceContext_Unmap(c, (ID3D11Resource *)big, 0);
    uint32_t wrong = 0;
    const uint32_t offs[] = { 0, (8 << 20) - PART, 8 << 20, (31 << 20) + PART, 32 << 20, BYTES - PART };
    for (int k = 0; k < 6; k++) {
      const D3D11_BOX b = { offs[k], 0, 0, offs[k] + PART, 1, 1 };
      ID3D11DeviceContext_CopySubresourceRegion(c, (ID3D11Resource *)part, 0, 0, 0, 0, (ID3D11Resource *)big, 0, &b);
      if (ID3D11DeviceContext_Map(c, (ID3D11Resource *)part, 0, D3D11_MAP_READ, 0, &m) != S_OK) { wrong++; continue; }
      for (uint32_t i = 0; i < PART / 4; i++) wrong += ((uint32_t *)m.pData)[i] != at(offs[k] / 4 + i, pass);
      ID3D11DeviceContext_Unmap(c, (ID3D11Resource *)part, 0);
    }
    check(!wrong, pass == 2 ? "written with NO_OVERWRITE, all there" : "written with DISCARD, all there");
  }
  enum { W = 4096, H = 4096 };
  ID3D11Texture2D *t = NULL, *tp = NULL;
  D3D11_TEXTURE2D_DESC td = { W, H, 1, 1, DXGI_FORMAT_R8G8B8A8_UINT, { 1, 0 }, D3D11_USAGE_STAGING, 0, D3D11_CPU_ACCESS_WRITE, 0 };
  check(ID3D11Device_CreateTexture2D(d, &td, NULL, &t) == S_OK, "a staging texture of 64 MB");
  td.Width = td.Height = 64; td.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
  check(ID3D11Device_CreateTexture2D(d, &td, NULL, &tp) == S_OK, "and one to read it by");
  D3D11_MAPPED_SUBRESOURCE m = { 0 };
  if (t && tp && ID3D11DeviceContext_Map(c, (ID3D11Resource *)t, 0, D3D11_MAP_WRITE, 0, &m) == S_OK) {
    for (uint32_t y = 0; y < H; y++) for (uint32_t x = 0; x < W; x++) *(uint32_t *)((char *)m.pData + (size_t)y * m.RowPitch + 4 * x) = at(y * W + x, 7);
    ID3D11DeviceContext_Unmap(c, (ID3D11Resource *)t, 0);
    uint32_t wrong = 0;
    const uint32_t xy[][2] = { { 0, 0 }, { 4032, 480 }, { 100, 512 }, { 17, 2047 }, { 4032, 4032 } };
    for (int k = 0; k < 5; k++) {
      const D3D11_BOX b = { xy[k][0], xy[k][1], 0, xy[k][0] + 64, xy[k][1] + 64, 1 };
      ID3D11DeviceContext_CopySubresourceRegion(c, (ID3D11Resource *)tp, 0, 0, 0, 0, (ID3D11Resource *)t, 0, &b);
      if (ID3D11DeviceContext_Map(c, (ID3D11Resource *)tp, 0, D3D11_MAP_READ, 0, &m) != S_OK) { wrong++; continue; }
      for (uint32_t y = 0; y < 64; y++) for (uint32_t x = 0; x < 64; x++) wrong += *(uint32_t *)((char *)m.pData + (size_t)y * m.RowPitch + 4 * x) != at((xy[k][1] + y) * W + xy[k][0] + x, 7);
      ID3D11DeviceContext_Unmap(c, (ID3D11Resource *)tp, 0);
    }
    check(!wrong, "written with one Map, all there");
  } else check(0, "mapped to write");
  printf("%d failed\n", bad);
  return bad != 0;
}

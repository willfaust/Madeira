#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""dxmt-swap-retry-early: DXMT's real CreateSwapChain and its real format table (dxmt/src/d3d11/d3d11_swapchain.cpp),
with the device and the chain replaced by stand-ins. A window buffer format that does not exist (LEGO City Undercover:
0x81460001) must become BGRA8 when env.MADEIRA_SWAP_RETRY_BGRA8 = 1, before the format is refused. Run from anywhere."""
import os, pathlib, re, shutil, subprocess, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched

source = (dxmt_patched.root() / 'dxmt/src/d3d11/d3d11_swapchain.cpp').read_text()
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


def cut(start, end):
    a = source.index(start)
    return source[a:source.index(end, a) + len(end)]


formats = cut('WMTPixelFormat ConvertSwapChainFormat(DXGI_FORMAT format) {', '\n}\n')
create = cut('HRESULT\nCreateSwapChain(\n', '\n};\n')

STUB = r'''
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <iostream>
#include <string>
typedef long HRESULT; typedef unsigned UINT; typedef void *HWND;
enum DXGI_FORMAT : uint32_t { DXGI_FORMAT_R16G16B16A16_FLOAT = 10, DXGI_FORMAT_R10G10B10A2_UNORM = 24,
  DXGI_FORMAT_R8G8B8A8_UNORM = 28, DXGI_FORMAT_R8G8B8A8_UNORM_SRGB = 29, DXGI_FORMAT_B8G8R8A8_UNORM = 87,
  DXGI_FORMAT_B8G8R8A8_UNORM_SRGB = 91 };
enum WMTPixelFormat { WMTPixelFormatInvalid, WMTPixelFormatBGRA8Unorm, WMTPixelFormatBGRA8Unorm_sRGB,
  WMTPixelFormatRGB10A2Unorm, WMTPixelFormatRGBA16Float };
enum { DXGI_SWAP_EFFECT_DISCARD = 0, DXGI_SWAP_EFFECT_FLIP_DISCARD = 4 };
constexpr HRESULT S_OK = 0, E_FAIL = 0x80004005, E_INVALIDARG = 0x80070057, DXGI_ERROR_INVALID_CALL = 0x887a0001;
#define FAILED(hr) ((hr) != S_OK)
#define IID_PPV_ARGS(p) (p)
struct DXGI_SWAP_CHAIN_DESC1 { UINT Width, Height; DXGI_FORMAT Format; UINT BufferCount; int SwapEffect; };
struct DXGI_SWAP_CHAIN_FULLSCREEN_DESC {}; struct IDXGIFactory1 {}; struct IMTLDXGIDevice {};
struct IDXGISwapChain1 { DXGI_SWAP_CHAIN_DESC1 desc; void Release() { delete this; } };
template <typename T> struct Com { T *p = nullptr; T **operator&() { return &p; } T *ptr() { return p; } };
struct MetalDevice { bool supportsFXSpatialScaler() { return true; } };
struct MTLD3D11Device { template <typename T> HRESULT QueryInterface(T) { return S_OK; } MetalDevice GetMTLDevice() { return {}; } };
template <typename T> void InitReturnPtr(T **p) { *p = nullptr; }
namespace env { std::string getEnvVar(const char *n) { auto v = getenv(n); return v ? v : ""; } }
template <typename... A> void say(A... a) { (std::cout << ... << a) << '\n'; }
#define WARN(...) say(__VA_ARGS__)
#define ERR(...) say(__VA_ARGS__)
template <bool scaler> struct MTLD3D11SwapChain : IDXGISwapChain1 {
  MTLD3D11SwapChain(IDXGIFactory1 *, MTLD3D11Device *, IMTLDXGIDevice *, HWND, const DXGI_SWAP_CHAIN_DESC1 *d,
                    const DXGI_SWAP_CHAIN_FULLSCREEN_DESC *, HRESULT &) { desc = *d; }
};
'''
MAIN = r'''
int main(int, char **argv) {
  const DXGI_SWAP_CHAIN_DESC1 asked{1280, 720, DXGI_FORMAT(strtoul(argv[1], nullptr, 0)), 2, 0};
  MTLD3D11Device device; IDXGIFactory1 factory; IDXGISwapChain1 *chain = nullptr;
  HRESULT hr = CreateSwapChain(&factory, &device, nullptr, &asked, nullptr, &chain);
  printf("hr=%08x format=%u size=%ux%u\n", unsigned(hr), chain ? unsigned(chain->desc.Format) : 0,
         chain ? chain->desc.Width : 0, chain ? chain->desc.Height : 0);
}
'''
compiler = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
if not compiler:
    sys.exit('no C++ compiler')
with tempfile.TemporaryDirectory() as t:
    cpp, exe = pathlib.Path(t, 'swap.cpp'), pathlib.Path(t, 'swap')
    cpp.write_text(STUB + formats + create + MAIN)
    built = subprocess.run([compiler, '-std=c++20', '-w', str(cpp), '-o', str(exe)], capture_output=True, text=True)
    if built.returncode:
        sys.exit('does not compile:\n' + built.stderr[-3000:])

    def run(fmt, switch=None, **more):
        e = {k: v for k, v in os.environ.items() if k not in ('MADEIRA_SWAP_RETRY_BGRA8', 'DXMT_METALFX_SPATIAL_SWAPCHAIN')}
        if switch is not None:
            e['MADEIRA_SWAP_RETRY_BGRA8'] = switch
        return subprocess.run([str(exe), str(fmt)], env={**e, **more}, capture_output=True, text=True).stdout

    made, refused = 'hr=00000000 format=87 size=1280x720', 'hr=80070057 format=0'
    out = run(0x81460001, '1')
    check(made in out and '[swap-retry]' in out and '2168848385' in out, 'switch on: the impossible format becomes BGRA8, and the log names it')
    check(made in run(0x81460001, '1', DXMT_METALFX_SPATIAL_SWAPCHAIN='1'), 'the same with the MetalFX window buffer')
    for switch in (None, '0'):
        out = run(0x81460001, switch)
        check(refused in out and '[swap-retry]' in out, f'switch {switch or "not set"}: refused as before, with a log line')
    out = run(2, '1')
    check(refused in out and '[swap-retry]' not in out and 'unsupported format 2' in out, 'a real format that no window takes is still refused')
    for fmt in (10, 24, 28, 29, 87, 91):
        check(run(fmt, '1') == run(fmt) == f'hr=00000000 format={fmt} size=1280x720\n', f'format {fmt} is left alone')
check(len(re.findall(r'getEnvVar\("MADEIRA_SWAP_RETRY_BGRA8"\)', source)) == 1, 'the switch is read in one place')
sys.exit(1 if failures else 0)

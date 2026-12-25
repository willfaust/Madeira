#!/usr/bin/env python3
"""Compile the actual launch compatibility helpers with the pinned engine policies.

This is a host-side policy test, not an iOS build or a playback/FP accuracy test.
"""
from pathlib import Path
import json
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
bridge = (root / "app/Madeira/WineProcessBridge.m").read_text()
fex = (root / "FEX/Source/Windows/Common/CPUFeatures.cpp").read_text()
config = (root / "FEX/FEXCore/include/FEXCore/Config/Config.h").read_text()
dxmt = (root / "dxmt/src/d3d11/d3d11.cpp").read_text()
wine = (root / "build/ntdll-unix/winegstreamer_unixlib_ios.c").read_text()
virtual = (root / "build/ntdll-unix/virtual_ios.c").read_text()
env = (root / "build/ntdll-unix/env_ios.c").read_text()

def section(text, start, stop):
    i = text.index(start)
    return text[i:text.index(stop, i)]

helpers = section(bridge, "static const char *const madeira_av_compat_keys[]", "/* Decode Windows argument")
locked = section(bridge, "static int madeira_env_is_locked(", "static int madeira_cfg_off_word(")
fex_policy = section(fex, '    const char* Probe = getenv("FEX_MADEIRA_HOSTPROBE");\n    const auto Has',
                     '    LogMan::Msg::IFmt("FEX: ml1231')
fex_policy = fex_policy.replace("    FEX_CONFIG_OPT(HostFeaturesOverride, HOSTFEATURES);\n", "")
fex_parser = section(config, "template<typename PairTypes, typename ArrayPairType>", "\n}\n") + "\n}\n"
dxmt_policy = section(dxmt, "  if ((Flags & D3D11_CREATE_DEVICE_VIDEO_SUPPORT)", "  Com<IMTLDXGIAdapter>")
format_policy = section(wine, "static enum mav_pixel_format wg_video_native_format", "static pthread_once_t wgp_config_once")
parser_policy = section(wine, "static NTSTATUS wgp_create64( void *args )", "/* The index layout below")
binder_policy = section(virtual, "static BOOL ios_wg_64bit_enabled(void)", "/* dnsapi")
# The launch path must save before both config exports and apply after both,
# before Wine snapshots environ. Both normal and invalid-argument exits restore.
thread = section(bridge, "static void *wine_process_thread(void *arg)", "int wine_process_start(")
assert thread.index("madeira_av_compat_save(av_compat_saved)") < thread.index("setenv(k.UTF8String, v.UTF8String, 1)")
assert thread.rindex("setenv(k.UTF8String, v.UTF8String, 1)") < thread.index("madeira_av_compat_apply(")
assert thread.index("madeira_publish_host_probe();") < thread.index("madeira_av_compat_apply(") < thread.index("__wine_main(argc, argv)")
assert thread.count("madeira_av_compat_restore(av_compat_saved)") == 2
assert thread.index("madeira_av_compat_restore(av_compat_saved)") < thread.index("STATUS_INVALID_PARAMETER")
assert thread.rindex("madeira_av_compat_restore(av_compat_saved)") > thread.index("__wine_main(argc, argv)")
assert "for (e = environ; *e && ptr < end; e++)" in env
assert 'FEX::Config::LoadConfig(AppConfigName, _environ' in (root / "FEX/Source/Windows/ARM64EC/Module.cpp").read_text()

# Derive the bit values from the pinned FEX config schema, as its generator
# does. Use the actual EnumParser, with only its logging/string types stubbed.
schema = json.loads((root / "FEX/FEXCore/Source/Interface/Config/Config.json.in").read_text())
def find_host_features(node):
    if isinstance(node, dict):
        if "HostFeatures" in node:
            return node["HostFeatures"]["Enums"]
        for value in node.values():
            result = find_host_features(value)
            if result is not None:
                return result
    return None
flags = find_host_features(schema)
assert flags and flags["ENABLEAFP"] == "enableafp" and flags["DISABLEAFP"] == "disableafp"
enum = ",\n".join(f"{name} = 1ULL << {i}" for i, name in enumerate(flags))
pairs = ",\n".join(f'{{"{value}", HostFeatures::{name}}}' for name, value in flags.items())

preamble = r'''
#include <cassert>
#include <cstdlib>
#include <cstring>
#include <strings.h>
#include <cstdint>
#include <string>
#include <string_view>
#include <optional>
#include <charconv>
#include <algorithm>
#include <array>
#include <utility>
using BOOL = bool;
using NTSTATUS = int;
constexpr int STATUS_NOT_IMPLEMENTED = -1;
static NTSTATUS wgp_create(void *) { return 123; }
enum mav_pixel_format { MAV_PIX_NV12, MAV_PIX_I420, MAV_PIX_YV12, MAV_PIX_YUY2,
    MAV_PIX_BGRx, MAV_PIX_BGRA, MAV_PIX_RGBA };
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define mav_log(...) do {} while (0)
namespace LogMan::Msg { template<typename... Args> void IFmt(Args...) {} }
namespace fextl {
using string = std::string;
namespace fmt { static string format(const char *, uint64_t mask) { return std::to_string(mask); } }
}
namespace FEXCore {
template<typename E> uint64_t ToUnderlying(E e) { return static_cast<uint64_t>(e); }
namespace Config {
enum HostFeatures : uint64_t { OFF = 0, @ENUM@ };
using Pair = std::pair<std::string_view, HostFeatures>;
const std::array<Pair, @COUNT@> HostPairs = {{{"off", OFF}, @PAIRS@}};
@PARSER@
}
}
namespace env {
static std::string getEnvVar(const char *name) {
    const char *v = getenv(name); return v ? v : "";
}
}
constexpr unsigned D3D11_CREATE_DEVICE_VIDEO_SUPPORT = 0x800;
constexpr int DXGI_ERROR_UNSUPPORTED = -1;
static uint64_t feature_mask() {
    using namespace FEXCore::Config;
    const char *v = getenv("FEX_HOSTFEATURES");
    if (!v) return 0;
    auto result = EnumParser<Pair>(HostPairs, v);
    return strtoull(result ? result->c_str() : v, nullptr, 10);
}
struct Features { bool SupportsTSOImm9, SupportsAFP, SupportsCSSC, SupportsFRINTTS, SupportsRPRES; };
static Features fex_features() {
    auto HostFeaturesOverride = [] { return feature_mask(); };
    Features HostFeatures = {};
@FEX@
    return HostFeatures;
}
static int create_device(unsigned Flags) {
@DXMT@
  return 0;
}
'''
checks = r'''
static void clear() {
    for (const char *key : madeira_av_compat_keys) unsetenv(key);
    unsetenv("FEX_MADEIRA_HOSTPROBE");
    unsetenv("MADEIRA_FEX_APPLE_FEATURES");
    unsetenv("FEX_APP_CONFIG");
    unsetenv("MADEIRA_ENV_LOCKED");
}
static void probe(const char *p) {
    if (p) setenv("FEX_MADEIRA_HOSTPROBE", p, 1);
    else unsetenv("FEX_MADEIRA_HOSTPROBE");
    madeira_av_compat_apply(p);
}
static bool value(const char *key, const char *expected) {
    const char *v = getenv(key);
    return expected ? v && !strcmp(v, expected) : !v;
}
int main() {
    clear();
    const char *denormals = "MADEIRA_FEX_INDEPENDENT_DENORMALS";
    const char *features = "FEX_HOSTFEATURES";
    const char *cpu = "MADEIRA_MF_CPU_VIDEO";
    const char *parser = "MADEIRA_WG_64BIT";
    const char *format = "MADEIRA_WG_VIDEO_FORMAT";
    const char *device = "MADEIRA_D3D11_NO_VIDEO_DEVICE";
    constexpr unsigned video = D3D11_CREATE_DEVICE_VIDEO_SUPPORT;

    probe("AFP=1");
    assert(!fex_features().SupportsAFP && value(features, nullptr));
    assert(wg_video_native_format() == MAV_PIX_NV12 && wgp_create64(nullptr) == STATUS_NOT_IMPLEMENTED);
    assert(ios_wg_64bit_enabled() && create_device(video) == 0);
    setenv(denormals, "1", 1);
    for (const char *p : {"AFP=0", "AFP=?", "OTHERAFP=1", "AFP=10", "AFP=1x", "FLAGM=1", "AFP=1,AFP=0", (const char*)nullptr}) {
        probe(p); assert(value(features, nullptr));
    }
    setenv("MADEIRA_FEX_APPLE_FEATURES", "1", 1);
    probe("FLAGM=1,AFP=1,LRCPC2=1,CSSC=1,FRINTTS=1,RPRES=1");
    auto f = fex_features();
    assert(f.SupportsAFP && f.SupportsTSOImm9 && f.SupportsCSSC && f.SupportsFRINTTS && f.SupportsRPRES);
    setenv(features, "disablelrcpc2,disableavx", 1);
    probe("AFP=1,LRCPC2=1");
    assert(value(features, "disablelrcpc2,disableavx,enableafp"));
    assert(fex_features().SupportsAFP && !fex_features().SupportsTSOImm9);
    setenv(features, "disableafp,disablelrcpc2", 1);
    probe("AFP=1,LRCPC2=1,RPRES=1");
    assert(value(features, "disableafp,disablelrcpc2") && !fex_features().SupportsAFP && !fex_features().SupportsRPRES);
    setenv(features, "enableafp", 1);
    probe("AFP=?"); assert(fex_features().SupportsAFP); // explicit upstream override
    probe("AFP=0"); assert(!fex_features().SupportsAFP);
    setenv(features, "32", 1);
    probe("AFP=1"); assert(value(features, "32")); // numeric expert mask kept
    setenv(features, "disablelrcpc2,,disableavx", 1);
    probe("AFP=1"); assert(value(features, "disablelrcpc2,,disableavx"));
    unsetenv(features);
    setenv("FEX_APP_CONFIG", "custom.json", 1);
    probe("AFP=1"); assert(value(features, nullptr));
    unsetenv("FEX_APP_CONFIG");
    setenv("MADEIRA_ENV_LOCKED", "FEX_HOSTFEATURES,MADEIRA_WG_64BIT", 1);
    setenv(cpu, "1", 1);
    probe("AFP=1"); assert(value(features, nullptr) && value(parser, nullptr));
    unsetenv("MADEIRA_ENV_LOCKED");

    clear();
    setenv(cpu, "1", 1);
    probe(nullptr);
    assert(wg_video_native_format() == MAV_PIX_BGRA && wgp_create64(nullptr) == 123);
    assert(ios_wg_64bit_enabled() && create_device(video) == DXGI_ERROR_UNSUPPORTED);
    assert(create_device(0) == 0 && create_device(0x20) == 0);
    setenv(format, "nv12", 1); setenv(parser, "0", 1); setenv(device, "0", 1);
    probe(nullptr);
    assert(wg_video_native_format() == MAV_PIX_NV12 && wgp_create64(nullptr) == STATUS_NOT_IMPLEMENTED);
    assert(!ios_wg_64bit_enabled() && create_device(video) == 0);
    setenv(format, "", 1); setenv(parser, "", 1); setenv(device, "", 1);
    probe(nullptr);
    assert(wg_video_native_format() == MAV_PIX_BGRA && wgp_create64(nullptr) == 123 && create_device(video) == DXGI_ERROR_UNSUPPORTED);
    clear();
    setenv(cpu, "0", 1); setenv(parser, "1", 1); setenv(format, "argb32", 1); setenv(device, "1", 1);
    probe(nullptr);
    assert(wg_video_native_format() == MAV_PIX_BGRA && wgp_create64(nullptr) == 123 && create_device(video) == DXGI_ERROR_UNSUPPORTED);

    // Session baseline has a test-default and an explicitly empty value.
    clear(); setenv(parser, "1", 1); setenv(format, "", 1);
    char *saved[madeira_av_compat_count];
    assert(madeira_av_compat_save(saved));
    // Model global config then per-game config, then the launch helper.
    setenv(cpu, "0", 1); setenv(cpu, "1", 1); setenv(denormals, "1", 1);
    probe("AFP=1");
    assert(value(device, "1") && value(format, "argb32") && value(features, "enableafp"));
    madeira_av_compat_restore(saved);
    assert(value(cpu, nullptr) && value(denormals, nullptr) && value(device, nullptr) &&
           value(features, nullptr) && value(parser, "1") && value(format, ""));
    assert(madeira_av_compat_save(saved));
    probe("AFP=1");
    assert(value(features, nullptr) && wg_video_native_format() == MAV_PIX_NV12 && create_device(video) == 0);
    madeira_av_compat_restore(saved);
    clear();
}
'''
# initializer_list needs a consistent pointer type, including nullptr.
checks = checks.replace('for (const char *p : {', 'for (const char *p : std::initializer_list<const char*>{')
with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / "av.cpp"
    exe = Path(tmp) / "av"
    src.write_text(preamble.replace("@ENUM@", enum).replace("@COUNT@", str(len(flags)+1))
                   .replace("@PAIRS@", pairs).replace("@PARSER@", fex_parser)
                   .replace("@FEX@", fex_policy).replace("@DXMT@", dxmt_policy)
                   + locked + helpers + format_policy + parser_policy + binder_policy + checks)
    subprocess.run([os.environ.get("CXX", "c++"), "-std=c++17", "-Wall", "-Wextra", str(src), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
print("PASS: launch environment, FEX AFP policy, Media Foundation policy and session restore")

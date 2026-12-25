# Sourced by the scripts here: where things are. MADEIRA_GUEST_OUT moves the outputs.
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
G=${MADEIRA_GUEST_OUT:-$ROOT/engine/out/guest}
S=$G/sysroot                      # x86-64 Linux, musl
RD=$G/clang-rt                    # clang's resource dir for it
T=x86_64-linux-musl
L=${LLVM_BIN:-/opt/homebrew/opt/llvm/bin}
MINGW=${LLVM_MINGW:-$ROOT/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin}
LLVM_PROJECT=${LLVM_PROJECT:-$ROOT/toolchains/llvm-project}
J=${JOBS:-$(sysctl -n hw.ncpu)}

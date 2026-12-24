// SPDX-License-Identifier: GPL-3.0-or-later
// Direct3D 9 shader -> Metal IR text, for check-dxmt-d3d9-varyings.py. Linked with DXMT's own translator (src/airconv).
// dxso_tool <shader> [vertex shader it is paired with | -]   prints the optimised IR; "missing=<mask>" first for a pair.
#include "airconv_context.hpp"
#include "airconv_public.h"
#include "dxso_compile.hpp"
#if __has_include("madeira_d3d9_varyings.hpp")
#include "madeira_d3d9_varyings.hpp"
#define HAVE_VARYINGS 1
#endif
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Verifier.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/Support/raw_ostream.h"
#include <cstdio>
#include <fstream>
#include <iterator>
static dxmt::DxsoShader *load(const char *p) {
  std::ifstream f(p, std::ios::binary);
  std::string s((std::istreambuf_iterator<char>(f)), {});
  auto *r = dxmt::dxso_shader_initialize(s.data(), s.size());
  if (!r) { fprintf(stderr, "cannot read %s\n", p); exit(2); }
  return r;
}
int main(int argc, char **argv) {
  auto *shader = load(argv[1]);
  DXSO_SHADER_PSO_PIXEL_SHADER_DATA ps{};
  ps.type = DXSO_SHADER_PSO_PIXEL_SHADER;
  ps.alpha_test_func = 8;
#ifdef HAVE_VARYINGS
  if (argc > 2) {
    ps.missing_input_mask = dxmt::dxso_missing_ps_inputs(shader->metadata, argv[2][0] == '-' ? nullptr : &load(argv[2])->metadata, false);
    printf("missing=%u\n", ps.missing_input_mask);
    fflush(stdout);
  }
#endif
  llvm::LLVMContext context;
  context.setOpaquePointers(false);
  llvm::Module module("dxso.air", context);
  dxmt::initializeModule(module);
  const bool pixel = shader->header.kind == dxmt::DxsoShaderKind::Pixel;
  dxmt::compile_dxso(shader, nullptr, pixel ? &ps : nullptr, nullptr, false, false, -1, false, "shader_main", context, module);
  if (llvm::verifyModule(module, &llvm::errs())) return 3;
  llvm::LoopAnalysisManager l; llvm::FunctionAnalysisManager f; llvm::CGSCCAnalysisManager c; llvm::ModuleAnalysisManager m;
  llvm::PassBuilder b;
  b.registerModuleAnalyses(m); b.registerCGSCCAnalyses(c); b.registerFunctionAnalyses(f); b.registerLoopAnalyses(l); b.crossRegisterProxies(l, f, c, m);
  b.buildPerModuleDefaultPipeline(llvm::OptimizationLevel::O3).run(module, m);
  module.print(llvm::outs(), nullptr);
  return 0;
}

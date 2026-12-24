#!/bin/bash
# Host tests for ios_store_decode.h (needs clang + llvm-objdump/objcopy). Pass = "mismatch 3" (SVE only) and "fail 0".
set -e; cd "$(dirname "$0")"
clang -O1 -o classify classify.c && clang -O1 -o harness harness.c
python3 sweep.py | tail -4      # classification vs llvm-objdump, 200k random words; the 3 mismatches are SVE STR (not covered on purpose)
python3 semantic.py             # 34 forms: address, size, data bytes, writeback checked against hand-computed values

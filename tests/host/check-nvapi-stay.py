#!/usr/bin/env python3
"""nvapi-stay: after "no NVIDIA card" nvapi64.dll pins itself, so a program that frees it and calls it again does not jump into unloaded code."""
import pathlib, sys
s = (pathlib.Path(__file__).resolve().parents[2] / 'dxmt/src/nvapi/nvapi.cpp').read_text()
i = s.index('StayLoaded() {'); pin = s[i:s.index('\n}\n', i)]
j = s.index('NvAPI_Initialize() {'); init = s[j:s.index('\n};', j)]
bad = 0
for good, what in (('GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS' in pin, 'pins the DLL that holds this code'),
                   ('MADEIRA_NVAPI_STAY' in pin and '!= "0"' in pin, 'off line'),
                   (0 < init.index('StayLoaded();') < init.index('return NVAPI_NVIDIA_DEVICE_NOT_FOUND'), 'before the "no NVIDIA card" answer'),
                   (s.count('StayLoaded()') == 2, 'and only there')):
    print(('ok   ' if good else 'FAIL ') + what); bad += not good
print('PASS' if not bad else 'FAILED: %d' % bad); sys.exit(bool(bad))

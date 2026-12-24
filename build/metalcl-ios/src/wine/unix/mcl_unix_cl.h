/* The Khronos headers as for any macOS program, though Wine's headers came first. */
#pragma push_macro("_WIN32")
#undef _WIN32
#include <CL/cl.h>
#include <CL/cl_ext.h>
#include <CL/cl_gl.h>
#include <CL/cl_icd.h>
#include "metalcl/direct3d.h"
#pragma pop_macro("_WIN32")
/* The runtime exports these too; cl_ext.h declares them for CL_EXTENSION users. */

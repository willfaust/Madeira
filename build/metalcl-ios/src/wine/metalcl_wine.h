/* What metalcl.dll (PE) and metalcl.so (unix) share.
 *
 * opencl.dll in the prefix forwards every function to metalcl.dll, a Wine builtin, whose
 * functions make one unix call each (tools/gen/gen_wine.py). metalcl.so passes the call to
 * libMetalCL.dylib.
 *
 * All parameters travel as UINT64, so 32- and 64-bit programs share the unix side. The
 * 32-bit PE side widens arrays of handles, sizes and pointers, and narrows results.
 * Handles need no conversion: the library allocates a 32-bit program's objects below 4 GB
 * (include/metalcl/client.h), and an object starts with the PE side's dispatch table, as
 * Windows ICD loaders expect. */
#ifndef METALCL_WINE_H
#define METALCL_WINE_H

struct init_params
{
    UINT64 dispatch;
    UINT64 pointer_size;
};

/* Callbacks run on a thread of metalcl.dll's, which waits for them in the unix side: OpenCL's
 * own threads cannot run Windows code. */
enum callback_kind { callback_context_error, callback_program, callback_event, callback_object, callback_svm_free };

struct wait_callback_params
{
    UINT64 function, data, object;
    INT32 status;
    UINT32 kind;
    char text[1024];
};

/* A call returns STATUS_MORE_ENTRIES when kernels have printed something to take. */
struct take_output_params
{
    UINT64 buffer, size;
};

#include "params.gen.h"

#endif

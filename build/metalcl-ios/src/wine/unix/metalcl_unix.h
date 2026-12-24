#ifndef METALCL_UNIX_H
#define METALCL_UNIX_H
#include <stdarg.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "ntstatus.h"
#define WIN32_NO_STATUS
#include "windef.h"
#include "winbase.h"
#include "winternl.h"
#include "wingdi.h"
#include "ddk/d3dkmthk.h"
#include "wine/unixlib.h"
#undef CALLBACK
#define CL_TARGET_OPENCL_VERSION 310
#define CL_USE_DEPRECATED_OPENCL_1_0_APIS
#define CL_USE_DEPRECATED_OPENCL_1_1_APIS
#define CL_USE_DEPRECATED_OPENCL_1_2_APIS
#define CL_USE_DEPRECATED_OPENCL_2_0_APIS
#define CL_USE_DEPRECATED_OPENCL_2_1_APIS
#define CL_USE_DEPRECATED_OPENCL_2_2_APIS
#include "mcl_unix_cl.h"
#include "metalcl/client.h"
#include "../metalcl_wine.h"

NTSTATUS mcl_unix_init( void *args );
NTSTATUS mcl_unix_wait_callback( void *args );
NTSTATUS mcl_unix_take_output( void *args );
NTSTATUS mcl_status(void); /* what every call returns */
extern __thread const char *mcl_build_options;
void *mcl_callback_record( UINT64 function, UINT64 data );
void mcl_context_error_callback( const char *text, const void *info, size_t size, void *record );
void mcl_program_callback( cl_program program, void *record );
void mcl_event_callback( cl_event event, cl_int status, void *record );
void mcl_object_callback( void *object, void *record );
void mcl_svm_free_callback( cl_command_queue queue, cl_uint count, void *pointers[], void *record );

#endif

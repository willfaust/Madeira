/* How a host such as Wine's opencl module adapts libMetalCL.dylib to its programs. */
#ifndef METALCL_CLIENT_H
#define METALCL_CLIENT_H
#include <stddef.h>

/* cl_ext.h has these only with CL_ENABLE_BETA_EXTENSIONS. */
#ifndef CL_SEMAPHORE_HANDLE_OPAQUE_WIN32_KHR
#define CL_SEMAPHORE_HANDLE_OPAQUE_WIN32_KHR 0x2056
#define CL_SEMAPHORE_HANDLE_OPAQUE_WIN32_KMT_KHR 0x2057
#define CL_SEMAPHORE_HANDLE_OPAQUE_WIN32_NAME_KHR 0x2068
#endif

struct mcl_client {
    size_t size;            /* sizeof(struct mcl_client) */
    /* What every handle's first word points to: the functions an ICD loader in the program
     * calls, in the order of cl_icd.h. */
    const void *dispatch;
    /* Size of the program's handles and pointers, 4 or 8. With 4, alloc and free must be set. */
    size_t pointer_size;
    /* Zeroed or not, 16 KB aligned memory that the program can address. alloc is only called
     * on threads that called into the library; free on any thread. */
    void *(*alloc)( size_t size );
    void (*free)( void *memory, size_t size );
    /* The rest may be NULL. Takes what kernels print, on any thread; stdout otherwise. */
    void (*print)( const char *text, size_t size );
    /* For the build call this thread is making: its options with paths as macOS has them,
     * or NULL to use them as they are. */
    const char *(*build_options)( void );
    /* For OpenGL sharing: what the program gave as CL_GL_CONTEXT_KHR, as a wmgl_share_group of
     * WineMetalGL (winemetalgl/driver.h), which the caller releases, or NULL if it is not a
     * context of WineMetalGL's. Without this function it is taken as a wmgl_context. */
    void *(*gl_share_group)( size_t context );
    /* For memory and semaphores of other APIs: the file descriptor behind a Windows handle,
     * which the caller closes, or -1. type is one of the CL_EXTERNAL_MEMORY_HANDLE_OPAQUE_WIN32
     * or CL_SEMAPHORE_HANDLE_OPAQUE_WIN32 types, handle a HANDLE, a D3DKMT handle or the
     * address of a name. Without this function there are no such extensions. */
    int (*open_handle)( unsigned int type, unsigned long long handle );
    /* Not 0 if the caller has Direct3D's side of cl_khr_d3d10_sharing and cl_khr_d3d11_sharing
     * (metalcl/direct3d.h). */
    int direct3d;
};

/* Before any other call. Returns 0, or -1 if the library does not know the struct's size. */
#ifdef __cplusplus
extern "C"
#endif
int mcl_set_client( const struct mcl_client *client );

#endif

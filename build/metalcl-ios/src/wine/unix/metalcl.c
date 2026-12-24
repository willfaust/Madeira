/* metalcl.so: hands the program's calls to libMetalCL.dylib, its callbacks to the thread
 * that metalcl.dll keeps for them, a 32-bit program's objects memory it can address, and the
 * library the file descriptors behind Windows handles. */
#include "metalcl_unix.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <stdio.h>

/* -------------------------------------------------------------- callbacks */

struct record
{
    UINT64 function, data;
};

struct message
{
    struct message *next;
    struct wait_callback_params params;
};

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t arrived = PTHREAD_COND_INITIALIZER;
static struct message *first, **last = &first;

void *mcl_callback_record( UINT64 function, UINT64 data )
{
    struct record *record = malloc( sizeof(*record) );
    if (!record) return NULL;
    record->function = function;
    record->data = data;
    return record;
}

static void post( enum callback_kind kind, const struct record *record, const void *object, INT32 status, const char *text )
{
    struct message *message;

    if (!record || !(message = calloc( 1, sizeof(*message) ))) return;
    message->params.function = record->function;
    message->params.data = record->data;
    message->params.object = (uintptr_t)object;
    message->params.status = status;
    message->params.kind = kind;
    if (text) strlcpy( message->params.text, text, sizeof(message->params.text) );
    pthread_mutex_lock( &lock );
    *last = message;
    last = &message->next;
    pthread_cond_signal( &arrived );
    pthread_mutex_unlock( &lock );
}

/* The only one that can be called more than once, so its record stays. */
void mcl_context_error_callback( const char *text, const void *info, size_t size, void *record )
{
    post( callback_context_error, record, NULL, 0, text );
}
void mcl_program_callback( cl_program program, void *record )
{
    post( callback_program, record, program, 0, NULL );
    free( record );
}
void mcl_event_callback( cl_event event, cl_int status, void *record )
{
    post( callback_event, record, event, status, NULL );
    free( record );
}
void mcl_object_callback( void *object, void *record )
{
    post( callback_object, record, object, 0, NULL );
    free( record );
}
void mcl_svm_free_callback( cl_command_queue queue, cl_uint count, void *pointers[], void *record )
{
    post( callback_svm_free, record, queue, 0, NULL );
    free( record );
}

NTSTATUS mcl_unix_wait_callback( void *args )
{
    struct message *message;

    pthread_mutex_lock( &lock );
    while (!(message = first)) pthread_cond_wait( &arrived, &lock );
    if (!(first = message->next)) last = &first;
    pthread_mutex_unlock( &lock );
    *(struct wait_callback_params *)args = message->params;
    free( message );
    return mcl_status();
}

/* ------------------------------------------------ output and build options */

/* What kernels print goes to the program's standard output, which only its side can write to:
 * it collects the text after the call that finds some. */
static pthread_mutex_t output_lock = PTHREAD_MUTEX_INITIALIZER;
static char *output;
static size_t output_size, output_room;

static void print( const char *text, size_t size )
{
    pthread_mutex_lock( &output_lock );
    if (output_room - output_size < size)
    {
        size_t room = (output_size + size) * 2;
        char *bigger = realloc( output, room );
        if (!bigger)
        {
            pthread_mutex_unlock( &output_lock );
            return;
        }
        output = bigger;
        output_room = room;
    }
    memcpy( output + output_size, text, size );
    __atomic_store_n( &output_size, output_size + size, __ATOMIC_RELEASE );
    pthread_mutex_unlock( &output_lock );
}

NTSTATUS mcl_status(void)
{
    return __atomic_load_n( &output_size, __ATOMIC_ACQUIRE ) ? STATUS_MORE_ENTRIES : STATUS_SUCCESS;
}

NTSTATUS mcl_unix_take_output( void *args )
{
    struct take_output_params *params = args;
    size_t size;

    pthread_mutex_lock( &output_lock );
    size = output_size < params->size ? output_size : params->size;
    if (size) memcpy( (void *)(uintptr_t)params->buffer, output, size );
    memmove( output, output + size, output_size - size );
    output_size -= size;
    params->size = size;
    pthread_mutex_unlock( &output_lock );
    return STATUS_SUCCESS;
}

__thread const char *mcl_build_options;
static const char *build_options(void)
{
    return mcl_build_options;
}

/* ------------------------------------------------------- memory below 4 GB */

static ULONG_PTR zero_bits;

/* Small pieces share 1 MiB chunks in 16 KiB pages (one bit each), the smallest that Metal
 * can wrap: a reservation of its own takes 64 KiB of the 32-bit address space. */
#define CHUNK_SIZE (1 << 20)
#define CHUNK_PAGE (16 << 10)

struct chunk
{
    char *base;
    UINT64 used;
    struct chunk *next;
};
static struct chunk *chunks;

/* Reservations to give back. Metal's threads free memory too, and only a thread of the
 * program's can call Wine. */
struct released
{
    void *memory;
    struct released *next;
};
static struct released *releases;
static pthread_mutex_t memory_lock = PTHREAD_MUTEX_INITIALIZER;

static void *reserve( size_t size )
{
    void *memory = NULL;
    SIZE_T length = size;

    while (releases)
    {
        struct released *r = releases;
        SIZE_T none = 0;
        releases = r->next;
        NtFreeVirtualMemory( GetCurrentProcess(), &r->memory, &none, MEM_RELEASE );
        free( r );
    }
    /* From the top: the program's own heap grows from the bottom. */
    if (NtAllocateVirtualMemory( GetCurrentProcess(), &memory, zero_bits, &length, MEM_COMMIT | MEM_RESERVE | MEM_TOP_DOWN,
                                 PAGE_READWRITE ))
    {
        fprintf( stderr, "MetalCL: no room below 4 GB for %zu bytes\n", size );
        return NULL;
    }
    return memory;
}

static void *low_alloc( size_t size )
{
    unsigned int pages = (size + CHUNK_PAGE - 1) / CHUNK_PAGE, at;
    UINT64 run = ((UINT64)1 << (pages & 63)) - 1;
    struct chunk *chunk;
    void *memory = NULL;

    pthread_mutex_lock( &memory_lock );
    if (size > CHUNK_SIZE / 2)
    {
        memory = reserve( size );
        pthread_mutex_unlock( &memory_lock );
        return memory;
    }
    for (chunk = chunks; chunk && !memory; chunk = chunk->next)
        for (at = 0; at + pages <= 64 && !memory; at++)
            if (!(chunk->used & (run << at)))
            {
                chunk->used |= run << at;
                memory = chunk->base + at * CHUNK_PAGE;
            }
    if (!memory && (chunk = malloc( sizeof(*chunk) )))
    {
        if ((chunk->base = reserve( CHUNK_SIZE )))
        {
            chunk->used = run;
            chunk->next = chunks;
            chunks = chunk;
            memory = chunk->base;
        }
        else free( chunk );
    }
    pthread_mutex_unlock( &memory_lock );
    return memory;
}

static void low_free( void *memory, size_t size )
{
    pthread_mutex_lock( &memory_lock );
    if (size > CHUNK_SIZE / 2)
    {
        struct released *r = malloc( sizeof(*r) );
        if (r)
        {
            r->memory = memory;
            r->next = releases;
            releases = r;
        }
    }
    else
    {
        unsigned int pages = (size + CHUNK_PAGE - 1) / CHUNK_PAGE;
        UINT64 run = ((UINT64)1 << pages) - 1;
        struct chunk *chunk;

        for (chunk = chunks; chunk; chunk = chunk->next)
            if ((char *)memory >= chunk->base && (char *)memory < chunk->base + CHUNK_SIZE)
            {
                chunk->used &= ~(run << (((char *)memory - chunk->base) / CHUNK_PAGE));
                break;
            }
    }
    pthread_mutex_unlock( &memory_lock );
}

/* A unix library that the process has loaded. */
static void *loaded( const char *name )
{
    uint32_t i, count = _dyld_image_count();

    for (i = 0; i < count; i++)
    {
        const char *path = _dyld_get_image_name( i ), *file = path ? strrchr( path, '/' ) : NULL;
        if (file && !strcmp( file + 1, name )) return dlopen( path, RTLD_LAZY | RTLD_NOLOAD );
    }
    return NULL;
}

/* An HGLRC of WineMetalGL's as its share group: WineMetalGL's unix library knows its handles. */
static void *gl_share_group( size_t context )
{
    static void *(*share_group)( UINT64 context );
    void *module;

    if (!share_group && (module = loaded( "winemetalgl.so" )))
        share_group = (void *(*)( UINT64 ))dlsym( module, "wmgl_wine_share_group" );
    return share_group ? share_group( context ) : NULL;
}

/* ------------------------------------------------- handles of other APIs */

/* Wine keeps the file descriptor of Vulkan memory or of a semaphore in a D3DKMT object, and
 * gives it to its own libraries with an escape (since Wine 12.0). */
static NTSTATUS (WINAPI *pD3DKMTEscape)( const D3DKMT_ESCAPE * );
static NTSTATUS (WINAPI *pD3DKMTOpenAdapterFromLuid)( D3DKMT_OPENADAPTERFROMLUID * );
static NTSTATUS (WINAPI *pD3DKMTCreateDevice)( D3DKMT_CREATEDEVICE * );
static NTSTATUS (WINAPI *pD3DKMTOpenResource2)( D3DKMT_OPENRESOURCE * );
static NTSTATUS (WINAPI *pD3DKMTOpenResourceFromNtHandle)( D3DKMT_OPENRESOURCEFROMNTHANDLE * );
static NTSTATUS (WINAPI *pD3DKMTOpenNtHandleFromName)( D3DKMT_OPENNTHANDLEFROMNAME * );
static NTSTATUS (WINAPI *pD3DKMTDestroyAllocation2)( const D3DKMT_DESTROYALLOCATION2 * );
static NTSTATUS (WINAPI *pD3DKMTDestroyKeyedMutex)( const D3DKMT_DESTROYKEYEDMUTEX * );
static NTSTATUS (WINAPI *pD3DKMTOpenSynchronizationObject)( D3DKMT_OPENSYNCHRONIZATIONOBJECT * );
static NTSTATUS (WINAPI *pD3DKMTOpenSyncObjectFromNtHandle)( D3DKMT_OPENSYNCOBJECTFROMNTHANDLE * );
static NTSTATUS (WINAPI *pD3DKMTOpenSyncObjectNtHandleFromName)( D3DKMT_OPENSYNCOBJECTNTHANDLEFROMNAME * );
static NTSTATUS (WINAPI *pD3DKMTDestroySynchronizationObject)( const D3DKMT_DESTROYSYNCHRONIZATIONOBJECT * );

static NTSTATUS unix_fd( D3DKMT_HANDLE object, int *fd )
{
    D3DKMT_ESCAPE escape = { 0 };
    escape.Type = (D3DKMT_ESCAPETYPE)0x80000003; /* D3DKMT_ESCAPE_GET_UNIX_FD_WINE, which Wine's headers have since 12.0 */
    escape.hContext = object;
    escape.pPrivateDriverData = fd;
    escape.PrivateDriverDataSize = sizeof(*fd);
    return pD3DKMTEscape( &escape );
}

static BOOL find_d3dkmt(void)
{
    void *win32u = loaded( "win32u.so" );
    int fd;

    if (!win32u) return FALSE;
#define FIND( name ) if (!(*(void **)&pD3DKMT##name = dlsym( win32u, "NtGdiDdDDI" #name ))) return FALSE
    FIND( Escape );
    FIND( OpenAdapterFromLuid );
    FIND( CreateDevice );
    FIND( OpenResource2 );
    FIND( OpenResourceFromNtHandle );
    FIND( OpenNtHandleFromName );
    FIND( DestroyAllocation2 );
    FIND( DestroyKeyedMutex );
    FIND( OpenSynchronizationObject );
    FIND( OpenSyncObjectFromNtHandle );
    FIND( OpenSyncObjectNtHandleFromName );
    FIND( DestroySynchronizationObject );
#undef FIND
    /* A Wine that knows the escape finds fault with the object, others with the escape. */
    return unix_fd( 0, &fd ) == STATUS_INVALID_PARAMETER;
}

/* The device that resources are opened on. Nothing depends on which adapter it is. */
static D3DKMT_HANDLE d3dkmt_device(void)
{
    static pthread_mutex_t device_lock = PTHREAD_MUTEX_INITIALIZER;
    static D3DKMT_HANDLE device;

    pthread_mutex_lock( &device_lock );
    if (!device)
    {
        D3DKMT_OPENADAPTERFROMLUID open = { 0 };
        D3DKMT_CREATEDEVICE create = { 0 };
        if (!pD3DKMTOpenAdapterFromLuid( &open ))
        {
            create.hAdapter = open.hAdapter;
            if (!pD3DKMTCreateDevice( &create )) device = create.hDevice;
        }
    }
    pthread_mutex_unlock( &device_lock );
    return device;
}

static HANDLE open_name( const WCHAR *name, BOOL semaphore )
{
    WCHAR path[MAX_PATH * 2];
    char prefix[64];
    UNICODE_STRING string = { 0 };
    OBJECT_ATTRIBUTES attr;
    size_t i, n = snprintf( prefix, sizeof(prefix), "\\Sessions\\%u\\BaseNamedObjects\\", (unsigned int)NtCurrentTeb()->Peb->SessionId );

    for (i = 0; i < n; i++) path[i] = prefix[i];
    for (; *name && n < sizeof(path) / sizeof(*path); n++) path[n] = *name++;
    if (*name) return NULL;
    string.Buffer = path;
    string.Length = string.MaximumLength = n * sizeof(WCHAR);
    InitializeObjectAttributes( &attr, &string, OBJ_OPENIF, NULL, NULL );
    if (semaphore)
    {
        D3DKMT_OPENSYNCOBJECTNTHANDLEFROMNAME open = { 0 };
        open.dwDesiredAccess = GENERIC_ALL;
        open.pObjAttrib = &attr;
        return pD3DKMTOpenSyncObjectNtHandleFromName( &open ) ? NULL : open.hNtHandle;
    }
    else
    {
        D3DKMT_OPENNTHANDLEFROMNAME open = { 0 };
        open.dwDesiredAccess = GENERIC_ALL;
        open.pObjAttrib = &attr;
        return pD3DKMTOpenNtHandleFromName( &open ) ? NULL : open.hNtHandle;
    }
}

static int open_semaphore( HANDLE handle, D3DKMT_HANDLE global )
{
    D3DKMT_DESTROYSYNCHRONIZATIONOBJECT destroy = { 0 };
    int fd = -1;

    if (handle)
    {
        D3DKMT_OPENSYNCOBJECTFROMNTHANDLE open = { 0 };
        open.hNtHandle = handle;
        if (pD3DKMTOpenSyncObjectFromNtHandle( &open )) return -1;
        destroy.hSyncObject = open.hSyncObject;
    }
    else
    {
        D3DKMT_OPENSYNCHRONIZATIONOBJECT open = { 0 };
        open.hSharedHandle = global;
        if (pD3DKMTOpenSynchronizationObject( &open )) return -1;
        destroy.hSyncObject = open.hSyncObject;
    }
    if (unix_fd( destroy.hSyncObject, &fd )) fd = -1;
    pD3DKMTDestroySynchronizationObject( &destroy );
    return fd;
}

static int open_memory( HANDLE handle, D3DKMT_HANDLE global )
{
    D3DKMT_DESTROYALLOCATION2 destroy = { 0 };
    D3DDDI_OPENALLOCATIONINFO2 allocation = { 0 };
    char runtime[16], driver[16]; /* Not read, so the size stays 0. The server takes that or the exact one. */
    int fd = -1;

    if (!(destroy.hDevice = d3dkmt_device())) return -1;
    if (handle)
    {
        D3DKMT_OPENRESOURCEFROMNTHANDLE open = { 0 };
        open.hDevice = destroy.hDevice;
        open.hNtHandle = handle;
        open.NumAllocations = 1;
        open.pOpenAllocationInfo2 = &allocation;
        open.pPrivateRuntimeData = runtime;
        open.pTotalPrivateDriverDataBuffer = driver;
        open.TotalPrivateDriverDataBufferSize = sizeof(driver);
        if (pD3DKMTOpenResourceFromNtHandle( &open )) return -1;
        destroy.hResource = open.hResource;
        if (open.hKeyedMutex)
        {
            D3DKMT_DESTROYKEYEDMUTEX mutex = { open.hKeyedMutex };
            pD3DKMTDestroyKeyedMutex( &mutex );
        }
        if (open.hSyncObject)
        {
            D3DKMT_DESTROYSYNCHRONIZATIONOBJECT sync = { open.hSyncObject };
            pD3DKMTDestroySynchronizationObject( &sync );
        }
    }
    else
    {
        D3DKMT_OPENRESOURCE open = { 0 };
        open.hDevice = destroy.hDevice;
        open.hGlobalShare = global;
        open.NumAllocations = 1;
        open.pOpenAllocationInfo2 = &allocation;
        open.pPrivateRuntimeData = runtime;
        if (pD3DKMTOpenResource2( &open )) return -1;
        destroy.hResource = open.hResource;
    }
    if (unix_fd( destroy.hResource, &fd )) fd = -1;
    pD3DKMTDestroyAllocation2( &destroy );
    return fd;
}

static int open_handle( unsigned int type, unsigned long long value )
{
    BOOL semaphore = type == CL_SEMAPHORE_HANDLE_OPAQUE_WIN32_KHR || type == CL_SEMAPHORE_HANDLE_OPAQUE_WIN32_KMT_KHR ||
                     type == CL_SEMAPHORE_HANDLE_OPAQUE_WIN32_NAME_KHR;
    HANDLE handle = NULL, named = NULL;
    D3DKMT_HANDLE global = 0;
    int fd;

    if (!value) return -1;
    if (type == CL_SEMAPHORE_HANDLE_OPAQUE_WIN32_KMT_KHR || type == CL_EXTERNAL_MEMORY_HANDLE_OPAQUE_WIN32_KMT_KHR) global = value;
    else if (type == CL_SEMAPHORE_HANDLE_OPAQUE_WIN32_NAME_KHR || type == CL_EXTERNAL_MEMORY_HANDLE_OPAQUE_WIN32_NAME_KHR)
    {
        if (!(handle = named = open_name( (const WCHAR *)(uintptr_t)value, semaphore ))) return -1;
    }
    else handle = (HANDLE)(uintptr_t)value;
    fd = semaphore ? open_semaphore( handle, global ) : open_memory( handle, global );
    if (named) NtClose( named );
    return fd;
}

NTSTATUS mcl_unix_init( void *args )
{
    const struct init_params *params = args;
    struct mcl_client client = { sizeof(client), (const void *)(uintptr_t)params->dispatch, params->pointer_size, NULL, NULL, print, build_options, gl_share_group, NULL, 1 };

    if (params->pointer_size != sizeof(void *))
    {
        SYSTEM_BASIC_INFORMATION info;
        NtQuerySystemInformation( SystemEmulationBasicInformation, &info, sizeof(info), NULL );
        zero_bits = (ULONG_PTR)info.HighestUserAddress | 0x7fffffff;
        client.alloc = low_alloc;
        client.free = low_free;
    }
    if (find_d3dkmt()) client.open_handle = open_handle;
    return mcl_set_client( &client ) ? STATUS_NOT_SUPPORTED : STATUS_SUCCESS;
}

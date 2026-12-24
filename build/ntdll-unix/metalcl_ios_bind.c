/* GPL-3.0-or-later WITH the Madeira Converter Exception, version 1.
 *
 * metalcl-ios: MetalCL (OpenCL 3.1 on Metal, by BOR1NG / Avery Felts,
 * https://github.com/metalsharp/MetalCL, LGPL-3.0-or-later) for x64 programs.
 *
 * MetalCL's own Wine unix side (src/wine/unix/metalcl.c and the generated
 * unix.gen.c, compiled unchanged by build/ntdll-unix/build.sh as the
 * "metalcl" unixlib) calls the cl* functions of libMetalCL.dylib. The app
 * does not link MetalCL: build/metalcl-ios/gen-tramp.py writes one stub per
 * function that jumps through madeira_mcl_ptrs[], and this file fills that
 * table from gl/libMetalCL.dylib the first time metalcl.dll starts (its
 * init call). So a session that never turns OpenCL on never loads MetalCL.
 *
 * On only for a game whose config has `opencl = metalcl`
 * (app/Madeira/WineProcessBridge.m links metalcl.dll and opencl.dll into the
 * prefix and sets MADEIRA_METALCL_LIBRARY). env.MADEIRA_METALCL = 0 is the
 * off line: the table is not bound (virtual_ios.c) and the DLLs are not
 * linked. */
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef long NTSTATUS_T;   /* NTSTATUS without the Wine headers */
#define MCL_STATUS_SUCCESS       ((NTSTATUS_T)0x00000000)
#define MCL_STATUS_DLL_NOT_FOUND ((NTSTATUS_T)0xC0000135)

extern void *madeira_mcl_ptrs[];       /* metalcl_ios_tramp.S */
extern const char madeira_mcl_names[]; /* names, NUL after NUL, "" at the end */
extern int madeira_mcl_count(void);

/* MetalCL's own init (src/wine/unix/metalcl.c). unix.gen.c is compiled with
 * -Dmcl_unix_init=madeira_mcl_unix_init, so its table calls the wrapper. */
extern unsigned int mcl_unix_init(void *args);

static pthread_once_t bind_once = PTHREAD_ONCE_INIT;
static int bound;

int madeira_metalcl_enabled(void)
{
    const char *v = getenv("MADEIRA_METALCL");   /* 0 = MetalCL off even where a game's config sets opencl = metalcl */

    return !(v && v[0] == '0');
}

static void bind_metalcl(void)
{
    const char *path = getenv("MADEIRA_METALCL_LIBRARY");   /* set by WineProcessBridge.m when opencl = metalcl */
    const char *name = madeira_mcl_names;
    void *lib;
    int i, n = madeira_mcl_count(), missing = 0;

    if (!madeira_metalcl_enabled() || !path || !*path)
    {
        dprintf(STDERR_FILENO, "[metalcl] not bound: %s\n",
                madeira_metalcl_enabled() ? "MADEIRA_METALCL_LIBRARY is unset (opencl = metalcl not in this game's config)"
                                          : "MADEIRA_METALCL = 0");
        return;
    }
    if (!(lib = dlopen(path, RTLD_NOW | RTLD_LOCAL)))
    {
        dprintf(STDERR_FILENO, "[metalcl] dlopen %s failed: %s\n", path, dlerror());
        return;
    }
    for (i = 0; i < n && *name; i++, name += strlen(name) + 1)
    {
        void *f = dlsym(lib, name);

        if (f) madeira_mcl_ptrs[i] = f;
        else if (missing++ < 8) dprintf(STDERR_FILENO, "[metalcl] %s not exported by %s\n", name, path);
    }
    bound = !missing && i == n;
    dprintf(STDERR_FILENO, "[metalcl] rev=metalcl-ios-1 %s: %d of %d functions from %s\n",
            bound ? "bound" : "NOT bound", i - missing, n, path);
}

unsigned int madeira_mcl_unix_init(void *args)
{
    pthread_once(&bind_once, bind_metalcl);
    if (!bound) return (unsigned int)MCL_STATUS_DLL_NOT_FOUND;
    return mcl_unix_init(args);
}

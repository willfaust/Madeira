/* Portions copyright 2026 thebcd69 (BCD): code taken from https://github.com/thebcd69/bcd-games
 * under GPL-3.0-or-later and modified for Madeira in October and November 2026. See THIRD-PARTY-NOTICES.md. */
/*
 * Window classes functions
 *
 * Copyright 1993, 1996, 2003 Alexandre Julliard
 * Copyright 1995 Martin von Loewis
 * Copyright 1998 Juergen Schmied (jsch)
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA 02110-1301, USA
 */

#if 0
#pragma makedep unix
#endif

#include <pthread.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ntstatus.h"
#include "win32u_private.h"
#include "ntuser_private.h"
#include "wine/server.h"
#include "wine/debug.h"

WINE_DEFAULT_DEBUG_CHANNEL(class);
WINE_DECLARE_DEBUG_CHANNEL(win);

SYSTEM_BASIC_INFORMATION system_info;

#define MAX_ATOM_LEN  255
#define IS_INTATOM(x) (((ULONG_PTR)(x) >> 16) == 0)

#define MAX_WINPROCS  4096
#define WINPROC_PROC16  ((void *)1)  /* placeholder for 16-bit window procs */

typedef struct tagCLASS
{
    struct list  entry;         /* Entry in class list */
    struct dce  *dce;           /* Opaque pointer to class DCE */
    HICON        icon_internal; /* internal small icon, derived from hIcon */
    DWORD        pid;           /* process that registered it; class_list is shared by all of them */
    const shared_object_t *shared; /* class object in session shared memory */
} CLASS;

/* Built-in class descriptor */
struct builtin_class_descr
{
    const char *name;    /* class name */
    UINT       style;    /* class style */
    INT        extra;     /* window extra bytes */
    ULONG_PTR  cursor;    /* cursor id */
    HBRUSH     brush;     /* brush or system color */
    ATOM       atom;      /* class atom */
};

static struct builtin_class_descr builtin_classes[] =
{
    [NTUSER_WNDPROC_SCROLLBAR] =
    {
        .name = "ScrollBar",
        .style = CS_DBLCLKS | CS_VREDRAW | CS_HREDRAW | CS_PARENTDC,
        .extra = sizeof(struct scroll_info *),
        .cursor = IDC_ARROW,
    },
    [NTUSER_WNDPROC_MESSAGE] =
    {
        .name = "Message",
    },
    [NTUSER_WNDPROC_MENU] =
    {
        .name = "#32768", /* POPUPMENU_CLASS_ATOM */
        .style = CS_DROPSHADOW | CS_SAVEBITS | CS_DBLCLKS,
        .extra = sizeof(HMENU),
        .cursor = IDC_ARROW,
        .brush = (HBRUSH)(COLOR_MENU + 1),
    },
    [NTUSER_WNDPROC_DESKTOP] =
    {
        .name = "#32769", /* DESKTOP_CLASS_ATOM */
        .style = CS_DBLCLKS,
        .brush = (HBRUSH)(COLOR_BACKGROUND + 1),
    },
    [NTUSER_WNDPROC_DEFWND] = {0},
    [NTUSER_WNDPROC_ICONTITLE] =
    {
        .name = "#32772", /* ICONTITLE_CLASS_ATOM */
        .cursor = IDC_ARROW,
    },
    [NTUSER_WNDPROC_UNKNOWN] = {0},
    [NTUSER_WNDPROC_BUTTON] =
    {
        .name = "Button",
        .style = CS_DBLCLKS | CS_VREDRAW | CS_HREDRAW | CS_PARENTDC,
        .extra = sizeof(UINT) + 2 * sizeof(HANDLE),
        .cursor = IDC_ARROW,
    },
    [NTUSER_WNDPROC_COMBO] =
    {
        .name = "ComboBox",
        .style = CS_PARENTDC | CS_DBLCLKS | CS_HREDRAW | CS_VREDRAW,
        .extra = sizeof(void *),
        .cursor = IDC_ARROW,
    },
    [NTUSER_WNDPROC_COMBOLBOX] =
    {
        .name = "ComboLBox",
        .style = CS_DBLCLKS | CS_SAVEBITS,
        .extra = sizeof(void *),
        .cursor = IDC_ARROW,
    },
    [NTUSER_WNDPROC_DIALOG] =
    {
        .name = "#32770", /* DIALOG_CLASS_ATOM */
        .style = CS_SAVEBITS | CS_DBLCLKS,
        .extra = DLGWINDOWEXTRA,
        .cursor = IDC_ARROW,
    },
    [NTUSER_WNDPROC_EDIT] =
    {
        .name = "Edit",
        .style = CS_DBLCLKS | CS_PARENTDC,
        .extra = sizeof(UINT64),
        .cursor = IDC_IBEAM,
    },
    [NTUSER_WNDPROC_LISTBOX] =
    {
        .name = "ListBox",
        .style = CS_DBLCLKS,
        .extra = sizeof(void *),
        .cursor = IDC_ARROW,
    },
    [NTUSER_WNDPROC_MDICLIENT] =
    {
        .name = "MDIClient",
        .extra = 2 * sizeof(void *),
        .cursor = IDC_ARROW,
        .brush = (HBRUSH)(COLOR_APPWORKSPACE + 1),
    },
    [NTUSER_WNDPROC_STATIC] =
    {
        .name = "Static",
        .style = CS_DBLCLKS | CS_PARENTDC,
        .extra = 2 * sizeof(HANDLE),
        .cursor = IDC_ARROW,
    },
    [NTUSER_WNDPROC_IME] =
    {
        .name = "IME",
        .extra = 2 * sizeof(LONG_PTR),
        .cursor = IDC_ARROW,
    },
    [NTUSER_WNDPROC_GHOST] = {0},
};
C_ASSERT( ARRAY_SIZE(builtin_classes) == NTUSER_NB_PROCS );

typedef struct tagWINDOWPROC
{
    WNDPROC  procA;    /* ANSI window proc */
    WNDPROC  procW;    /* Unicode window proc */
} WINDOWPROC;

static WINDOWPROC winproc_array[MAX_WINPROCS];
static UINT winproc_used = NTUSER_NB_PROCS;
static pthread_mutex_t winproc_lock = PTHREAD_MUTEX_INITIALIZER;

static struct list class_list = LIST_INIT( class_list );

HINSTANCE user32_module = 0;

/* iOS-Madeira (Thing B root cause): win32u is a single shared instance
 * across pseudo-processes, but the head of winproc_array (the builtin
 * class procs installed by NtUserInitializeClientPfnArrays) and
 * user32_module are PER-PROCESS state on real Windows — every user32
 * instance that boots overwrote them for the whole session. When an
 * x64 child (cube) loaded its sysx64 user32, the session's aarch64
 * builtin wndprocs were replaced by x64 pointers into the child's
 * image; explorer's next builtin-class window (taskbar button)
 * dispatched WM_NCCREATE into x64 code on a session thread → ExitToX64
 * with no FEX thread state → branch-to-1 zero-page crawl (the taskbar
 * wedge). Fix = S1 registry pattern: per-PEB client-proc tables,
 * resolved on the dispatching thread. Builtin CLASS objects stay
 * session-global (they store index handles, arch-neutral); only the
 * handle→pointer resolution becomes owner-aware. Readers are
 * lock-free: slots fully written before the count is published. */
struct ios_client_procs
{
    void      *peb;                          /* NULL = free slot */
    WINDOWPROC procs[NTUSER_NB_PROCS];
    HINSTANCE  user32_module;
};
#define IOS_MAX_CLIENT_PROCS 64
static struct ios_client_procs ios_client_procs_reg[IOS_MAX_CLIENT_PROCS];
static int ios_client_procs_count;

static struct ios_client_procs *ios_client_procs_for_peb(void)
{
    void *peb = NtCurrentTeb()->Peb;
    int i, n = ios_client_procs_count;
    for (i = 0; i < n; i++)
        if (ios_client_procs_reg[i].peb == peb) return &ios_client_procs_reg[i];
    return NULL;
}

/* Redirect a builtin winproc_array entry to the current process's
 * table. Handle identity (proc_to_handle offsets) stays on
 * winproc_array; only value reads go through this. */
static WINDOWPROC *ios_resolve_builtin( WINDOWPROC *ptr )
{
    if (ptr && ptr != WINPROC_PROC16 &&
        (size_t)(ptr - winproc_array) < NTUSER_NB_PROCS)
    {
        struct ios_client_procs *entry = ios_client_procs_for_peb();
        if (entry) return &entry->procs[ptr - winproc_array];
    }
    return ptr;
}

static HINSTANCE ios_cur_user32_module(void)
{
    struct ios_client_procs *entry = ios_client_procs_for_peb();
    return entry ? entry->user32_module : user32_module;
}

/* find an existing winproc for a given function and type */
/* FIXME: probably should do something more clever than a linear search */
static WINDOWPROC *find_winproc( WNDPROC func, BOOL ansi )
{
    unsigned int i;
    /* iOS-Madeira: match builtin procs against the CURRENT process's
     * table (the raw pointer being registered lives in that process's
     * user32); the returned pointer stays on winproc_array so
     * proc_to_handle identity is preserved. */
    struct ios_client_procs *entry = ios_client_procs_for_peb();
    const WINDOWPROC *builtin = entry ? entry->procs : winproc_array;

    for (i = 0; i < NTUSER_NB_PROCS; i++)
    {
        /* match either proc, some apps confuse A and W */
        if (builtin[i].procA != func && builtin[i].procW != func) continue;
        return &winproc_array[i];
    }
    for ( ; i < winproc_used; i++)
    {
        if (ansi && winproc_array[i].procA != func) continue;
        if (!ansi && winproc_array[i].procW != func) continue;
        return &winproc_array[i];
    }
    return NULL;
}

/* A 32-bit program's winproc handle (0xffffNNNN) can reach win32u with its
 * guest window base added.  The WoW64 thunks for
 * CallWindowProc (win_proc_params.func) and RegisterClass (lpfnWndProc)
 * convert those fields as guest addresses, so 0xffff0036 arrives as
 * B + 0xffff0036.  get_winproc_ptr() then does not recognise it as a handle,
 * win32u hands it back as a plain procedure, the conversion back to 32 bits
 * yields 0xffff0036 again, and user32 calls it as code: the CPU module then
 * reports a no-exec entry block at FFFF0036 and every message to that window
 * is dropped.  The top 64 KB of
 * a 32-bit address space never holds code, so a value of that form inside
 * the caller's window is the handle.  MADEIRA_WINPROC_HANDLE=0 disables. */
extern ULONG_PTR ios_wow_base(void);
static WNDPROC ios_winproc_handle_arg( WNDPROC proc )
{
    static int enabled = -1;
    static unsigned int reported;
    ULONG_PTR value = (ULONG_PTR)proc, base;

    if (!(value >> 32)) return proc;
    base = ios_wow_base();
    if (!base || value - base > 0xffffffffu || (value - base) >> 16 != 0xffff /* MAKE_WNDPROC */) return proc;
    if (enabled < 0)
    {
        const char *env = getenv( "MADEIRA_WINPROC_HANDLE" );
        enabled = !env || strcmp( env, "0" );
    }
    if (__atomic_load_n( &reported, __ATOMIC_RELAXED ) < 8 &&
        __atomic_fetch_add( &reported, 1, __ATOMIC_RELAXED ) < 8)
        fprintf( stderr, "[winproc-handle] ml1360 guest=%#lx handle=%#lx enabled=%d\n",
                 (unsigned long)value, (unsigned long)(value - base), enabled );
    return enabled ? (WNDPROC)(value - base) : proc;
}

/* A 32-bit program's ATOM can reach win32u with its guest window base added, the same way as its winproc handles above: dlls/wow64win
 * (the prebuilt aarch64-windows/wow64win.dll, which no build step compiles) converts every non-zero 32-bit value like a pointer, and an atom
 * is a value below 64 KB that win32u tells from a string with IS_INTRESOURCE().  A class given as a MAKEINTATOM (CreateWindowEx's `class`
 * and UNICODE_STRING Buffer, UnregisterClass, GetClassInfoEx) or a property name given as an atom (GetProp, SetProp, RemoveProp) arrived as
 * B + 0x8002 or B + 0xC023 in several 32-bit titles: IS_INTRESOURCE failed, the
 * string branch read the reserved low megabyte of the guest window, and the process ended in the host on `ldrh w9,[x8],#2` (wine_dbgstr_wn
 * or lstrlenW) with "Exception frame is not in stack limits".  The first 64 KB of a 32-bit address space are never mapped, so a value inside
 * [B + 1, B + 0xffff] is the atom, not a pointer: it is given back as the atom.  Everything else is returned as it came (a 64-bit program
 * has no window base, a real string pointer is far above B + 64 KB).  MADEIRA_ATOM_ARG=0 turns it off. */
static int ios_atom_arg_enabled(void)
{
    static int enabled = -1;

    if (enabled < 0)
    {
        const char *env = getenv( "MADEIRA_ATOM_ARG" );
        enabled = !env || strcmp( env, "0" );
    }
    return enabled;
}

static ULONG_PTR ios_atom_unrebase( ULONG_PTR value, ULONG_PTR base )
{
    if (!(value >> 32)) return value;
    if (!base || value <= base || value - base >= 0x10000) return value;
    return value - base;
}

const WCHAR *ios_atom_arg( const WCHAR *ptr )
{
    static unsigned int reported;
    ULONG_PTR value = (ULONG_PTR)ptr, atom;

    if (!(value >> 32)) return ptr;
    atom = ios_atom_unrebase( value, ios_wow_base() );
    if (atom == value || !ios_atom_arg_enabled()) return ptr;
    if (__atomic_load_n( &reported, __ATOMIC_RELAXED ) < 8 &&
        __atomic_fetch_add( &reported, 1, __ATOMIC_RELAXED ) < 8)
        fprintf( stderr, "[atom-arg] guest=%#lx atom=%#lx\n", (unsigned long)value, (unsigned long)atom );
    return (const WCHAR *)atom;
}

/* wndproc-pe (rev=wndproc-pe-1): give a program its window procedures as MODULE addresses.
 *
 * A native (ARM64EC) DLL runs from its JIT-pool copy, so every pointer to its own code that it hands to win32u -- user32's built-in class
 * procedures, or a class a native DLL registers -- is a pool address, and GetWindowLongPtr(GWLP_WNDPROC), GetClassLongPtr(GCLP_WNDPROC)
 * and GetClassInfoEx handed that pool address on to the program.  On Windows the value always lies inside a loaded module.  Black Ops III
 * looks the returned pointer up in the module list shortly before it ends itself.
 *
 * With MADEIRA_WNDPROC_PE=1 the pool address is turned into the module address it was copied from on the way out, and turned back into the
 * stored pool pointer on the way in (SetWindowLongPtr, RegisterClassEx, CallWindowProc), so A/W pairing and superclassing are unchanged.
 * Only built-in procedures and procedures a class was registered with are converted: comctl32 compares a subclassed window's procedure
 * with its own (pool) function pointer, and that value must stay as it is.  64-bit programs only.  Off by default. */
extern uint64_t ios_jit_reverse_translate( uint64_t addr, uint64_t *module_base );
extern void *ios_jit_translate_addr_for_owner( void *addr, void *owner_peb );
static BYTE ios_winproc_is_class[MAX_WINPROCS];   /* registered as a class procedure */

static int ios_wndproc_pe_enabled(void)
{
    static int enabled = -1;

    if (enabled < 0)
    {
        const char *env = getenv( "MADEIRA_WNDPROC_PE" );
        enabled = env && !strcmp( env, "1" );
        if (enabled) fprintf( stderr, "[wndproc-pe] rev=wndproc-pe-1 on\n" );
    }
    return enabled && !ios_wow_base();
}

/* a procedure on its way out to the program; index is its slot in winproc_array */
static WNDPROC ios_wndproc_to_module( WNDPROC proc, UINT index )
{
    static unsigned int reported;
    uint64_t module = 0, addr;

    if (!((ULONG_PTR)proc >> 32) || !ios_wndproc_pe_enabled()) return proc;   /* 0xffffNNNN handles stay handles */
    if (index >= NTUSER_NB_PROCS && !ios_winproc_is_class[index]) return proc;
    addr = ios_jit_reverse_translate( (ULONG_PTR)proc, &module );
    if (!addr || !module) return proc;
    if (__atomic_load_n( &reported, __ATOMIC_RELAXED ) < 32 &&
        __atomic_fetch_add( &reported, 1, __ATOMIC_RELAXED ) < 32)
        fprintf( stderr, "[wndproc-pe] peb=%p index=%u pool %p -> module %#lx+%#lx\n", (void *)NtCurrentTeb()->Peb, index,
                 (void *)proc, (unsigned long)module, (unsigned long)(addr - module) );
    return (WNDPROC)(ULONG_PTR)addr;
}

/* a procedure coming in from the program: a module address we handed out goes back to the stored pointer */
static WNDPROC ios_wndproc_from_module( WNDPROC func )
{
    struct ios_client_procs *entry;
    const WINDOWPROC *builtin;
    WNDPROC pool;
    UINT i;

    if (!((ULONG_PTR)func >> 32) || !ios_wndproc_pe_enabled()) return func;
    pool = ios_jit_translate_addr_for_owner( (void *)func, NtCurrentTeb()->Peb );
    if (pool == func) return func;
    entry = ios_client_procs_for_peb();
    builtin = entry ? entry->procs : winproc_array;
    for (i = 0; i < NTUSER_NB_PROCS; i++)
        if (builtin[i].procA == pool || builtin[i].procW == pool) return pool;
    for ( ; i < winproc_used; i++)
        if (ios_winproc_is_class[i] && (winproc_array[i].procA == pool || winproc_array[i].procW == pool)) return pool;
    return func;
}

/* return the window proc for a given handle, or NULL for an invalid handle,
 * or WINPROC_PROC16 for a handle to a 16-bit proc. */
static WINDOWPROC *get_winproc_ptr( WNDPROC handle )
{
    UINT index;
    handle = ios_winproc_handle_arg( handle );
    index = LOWORD(handle);
    if (handle != MAKE_WNDPROC(index)) return NULL;   /* Wine 11.22: the whole handle must match */
    if (index >= MAX_WINPROCS) return WINPROC_PROC16;
    if (index >= winproc_used) return NULL;
    return &winproc_array[index];
}

/* allocate and initialize a new winproc */
static inline WINDOWPROC *alloc_winproc_ptr( WNDPROC func, BOOL ansi )
{
    WINDOWPROC *proc;

    /* check if the function is already a win proc */
    if (!func) return NULL;
    if ((proc = get_winproc_ptr( func ))) return proc;
    func = ios_wndproc_from_module( func );

    pthread_mutex_lock( &winproc_lock );

    /* check if we already have a winproc for that function */
    if (!(proc = find_winproc( func, ansi )))
    {
        if (winproc_used < MAX_WINPROCS)
        {
            proc = &winproc_array[winproc_used++];
            if (ansi) proc->procA = func;
            else proc->procW = func;
            TRACE_(win)( "allocated %p for %c %p (%d/%d used)\n", MAKE_WNDPROC(proc - winproc_array),
                         ansi ? 'A' : 'W', func, winproc_used, MAX_WINPROCS );
        }
        else WARN_(win)( "too many winprocs, cannot allocate one for %p\n", func );
    }
    else TRACE_(win)( "reusing %p for %p\n", MAKE_WNDPROC(proc - winproc_array), func );

    pthread_mutex_unlock( &winproc_lock );
    return proc;
}

/**********************************************************************
 *	     alloc_winproc
 *
 * Allocate a window procedure for a window or class.
 *
 * Note that allocated winprocs are never freed; the idea is that even if an app creates a
 * lot of windows, it will usually only have a limited number of window procedures, so the
 * array won't grow too large, and this way we avoid the need to track allocations per window.
 */
WNDPROC alloc_winproc( WNDPROC func, BOOL ansi )
{
    WINDOWPROC *proc;

    if (!(proc = alloc_winproc_ptr( func, ansi ))) return func;
    if (proc == WINPROC_PROC16) return func;
    return MAKE_WNDPROC(proc - winproc_array);
}

/* Get a window procedure pointer that can be passed to the Windows program. */
/* wndproc-trace (rev=wndproc-trace-1), LOG ONLY.  MADEIRA_WNDPROC_TRACE=1 prints every window-procedure pointer win32u hands back to a
 * program (GetWindowLongPtr GWLP_WNDPROC, GetClassLongPtr GCLP_WNDPROC, GetClassInfoEx), with the caller's PEB and that PEB's user32
 * base, so the value can be matched against the module map in the same log.  Written for Black Ops III: its protector reads the window
 * procedure of its own windows and quits when the pointer lies outside every loaded module.  Off by default; changes no value. */
static void ios_wndproc_trace( WNDPROC proc, BOOL ansi, WINDOWPROC *raw, WINDOWPROC *ptr, WNDPROC ret )
{
    static int enabled = -1;
    static unsigned int count;
    unsigned int n;
    const char *kind;
    long index = -1;

    if (enabled < 0)
    {
        const char *env = getenv( "MADEIRA_WNDPROC_TRACE" );
        enabled = env && !strcmp( env, "1" );
    }
    if (!enabled) return;
    if ((n = __atomic_fetch_add( &count, 1, __ATOMIC_RELAXED )) >= 600) return;
    if (!raw) kind = "plain";                                     /* not a handle: the program's own pointer, returned as it is */
    else if (raw == WINPROC_PROC16) kind = "proc16";
    else
    {
        index = raw - winproc_array;
        if (index < NTUSER_NB_PROCS) kind = (ptr != raw) ? "builtin-own" : "builtin-session";  /* session = no table for this PEB */
        else kind = (ret == proc) ? "handle-kept" : "handle";     /* handle-kept: other charset, the 0xffffNNNN handle goes back */
    }
    fprintf( stderr, "[wndproc-trace] rev=wndproc-trace-1 #%u peb=%p user32=%p proc=%#lx ansi=%d kind=%s index=%ld -> %#lx\n",
             n + 1, (void *)NtCurrentTeb()->Peb, (void *)ios_cur_user32_module(), (unsigned long)(ULONG_PTR)proc, !!ansi, kind, index,
             (unsigned long)(ULONG_PTR)ret );
}

WNDPROC get_winproc( WNDPROC proc, BOOL ansi )
{
    WINDOWPROC *raw = get_winproc_ptr( proc );
    WINDOWPROC *ptr = ios_resolve_builtin( raw );
    WNDPROC ret = proc;

    if (ptr && ptr != WINPROC_PROC16)
    {
        if (ansi) { if (ptr->procA) ret = ptr->procA; }
        else      { if (ptr->procW) ret = ptr->procW; }
    }
    if (raw && raw != WINPROC_PROC16) ret = ios_wndproc_to_module( ret, raw - winproc_array );
    ios_wndproc_trace( proc, ansi, raw, ptr, ret );
    return ret;
}

void get_winproc_params( struct win_proc_params *params, BOOL fixup_ansi_dst )
{
    /* iOS-Madeira: resolve builtin procs against the DISPATCHING
     * process — this is the call that fed explorer an x64 wndproc. */
    WINDOWPROC *proc = ios_resolve_builtin( get_winproc_ptr( params->func ));

    if (!proc)
    {
        params->func = ios_wndproc_from_module( params->func );
        params->procW = params->procA = NULL;
    }
    else if (proc == WINPROC_PROC16)
    {
        params->procW = params->procA = WINPROC_PROC16;
    }
    else
    {
        params->procA = proc->procA;
        params->procW = proc->procW;

        if (fixup_ansi_dst)
        {
            if (params->ansi)
            {
                if (params->procA) params->ansi_dst = TRUE;
                else if (params->procW) params->ansi_dst = FALSE;
            }
            else
            {
                if (params->procW) params->ansi_dst = FALSE;
                else if (params->procA) params->ansi_dst = TRUE;
            }
        }
    }

    if (!params->procA) params->procA = params->func;
    if (!params->procW) params->procW = params->func;
}

DLGPROC get_dialog_proc( DLGPROC ret, BOOL ansi )
{
    WINDOWPROC *proc;

    if (!(proc = ios_resolve_builtin( get_winproc_ptr( (WNDPROC)ret )))) return ret;
    if (proc == WINPROC_PROC16) return WINPROC_PROC16;
    return (DLGPROC)(ansi ? proc->procA : proc->procW);
}

/* iOS: PEB of the pseudo-process that ran init_user (read by
 * get_desktop_window in winstation_ios.c). */
void *ios_win32u_session_peb = NULL;

static void init_user(void)
{
    /* gdi_init() -> font_init()
     * dereferences Peb->AnsiCodePageData / OemCodePageData /
     * UnicodeCaseTableData.  In a 32-bit process those three PEB64 fields were
     * written by the guest's own ntdll with the WoW64 identity conversion, so
     * they hold GUEST addresses; repair them before the first native read.
     * Defined in build/ntdll-unix/env_ios.c (same image); no-op for a 64-bit
     * process.  RtlInitCodePageTable() also guards itself. */
    extern void ios_wow_fixup_peb64_ptrs(void);
    ios_wow_fixup_peb64_ptrs();

    NtQuerySystemInformation( SystemBasicInformation, &system_info, sizeof(system_info), NULL );

    init_startup_info();
    shared_session_init();
    gdi_init();
    sysparams_init();
    winstation_init();
    register_desktop_class();
    /* iOS: only this pseudo-process got winstation_init and the desktop
     * classes; get_desktop_window (winstation_ios.c) gives a later child the
     * same when it needs them. Published last: the child path stays off until
     * the session's own init is complete. */
    __atomic_store_n( &ios_win32u_session_peb, NtCurrentTeb()->Peb, __ATOMIC_RELEASE );
}

/* Process exit (ios_exit_release_slots, server_ios.c): give the ended process's slot back. */
void ios_client_procs_release( void *peb )
{
    int i;

    pthread_mutex_lock( &winproc_lock );
    for (i = 0; i < ios_client_procs_count; i++)
        if (ios_client_procs_reg[i].peb == peb) ios_client_procs_reg[i].peb = NULL;
    pthread_mutex_unlock( &winproc_lock );
}

/***********************************************************************
 *	     NtUserInitializeClientPfnArrays   (win32u.@)
 */
NTSTATUS WINAPI NtUserInitializeClientPfnArrays( const ntuser_client_func_ptr *client_procsA,
                                                 const ntuser_client_func_ptr *client_procsW,
                                                 const ntuser_client_func_ptr *client_workers,
                                                 HINSTANCE user_module )
{
    static pthread_once_t init_once = PTHREAD_ONCE_INIT;
    void *peb = NtCurrentTeb()->Peb;
    struct ios_client_procs *entry = NULL;
    int slot, n;
    UINT i;

    /* iOS-Madeira: install into THIS pseudo-process's table instead of
     * clobbering the session-wide array (the Thing B taskbar wedge).
     * The first initializer (the session) also populates the legacy
     * globals as the fallback for processes that never load user32. */
    pthread_mutex_lock( &winproc_lock );
    n = ios_client_procs_count;
    for (slot = 0; slot < n; slot++)
        if (ios_client_procs_reg[slot].peb == peb) { entry = &ios_client_procs_reg[slot]; break; }
    /* an ended process's slot (ios_client_procs_release) before a new one */
    for (slot = 0; !entry && slot < n; slot++)
        if (!ios_client_procs_reg[slot].peb) entry = &ios_client_procs_reg[slot];
    if (!entry && n < IOS_MAX_CLIENT_PROCS) entry = &ios_client_procs_reg[n];
    if (entry)
    {
        for (i = 0; i < NTUSER_NB_PROCS; i++)
        {
            entry->procs[i].procA = client_procsA[i][0];
            entry->procs[i].procW = client_procsW[i][0];
        }
        entry->user32_module = user_module;
        if (!entry->peb)
        {
            __sync_synchronize();
            entry->peb = peb;
            __sync_synchronize();
            if (entry == &ios_client_procs_reg[n]) ios_client_procs_count = n + 1;
        }
        dprintf(2, "[pfn] peb=%p user32=%p slot=%d\n", peb, user_module,
                (int)(entry - ios_client_procs_reg));
    }
    else dprintf(2, "[pfn] registry FULL — peb=%p falls back to session procs\n", peb);
    if (!user32_module)
    {
        for (i = 0; i < NTUSER_NB_PROCS; i++)
        {
            winproc_array[i].procA = client_procsA[i][0];
            winproc_array[i].procW = client_procsW[i][0];
        }
        user32_module = user_module;
    }
    pthread_mutex_unlock( &winproc_lock );

    pthread_once( &init_once, init_user );
#ifdef WINE_IOS
    /* madeira-gdi-shared-every-process: init_user() ran in whichever
     * pseudo-process loaded user32 first; this one needs the table too. */
    win32u_gdi_check_publish();
#endif
    return STATUS_SUCCESS;
}

/***********************************************************************
 *           get_int_atom_value
 */
static ATOM get_int_atom_value( UNICODE_STRING *name )
{
    const WCHAR *ptr = ios_atom_arg( name->Buffer );   /* an atom that arrived with the guest window base added */
    const WCHAR *end = ptr + name->Length / sizeof(WCHAR);
    UINT ret = 0;

    if (IS_INTRESOURCE(ptr)) return LOWORD(ptr);

    if (*ptr++ != '#') return 0;
    while (ptr < end)
    {
        if (*ptr < '0' || *ptr > '9') return 0;
        ret = ret * 10 + *ptr++ - '0';
        if (ret >= MAXINTATOM) return 0;
    }
    return ret;
}

atom_t wine_server_add_atom( void *req, UNICODE_STRING *str )
{
    atom_t atom;
    if (!(atom = get_int_atom_value( str ))) wine_server_add_data( req, str->Buffer, str->Length );
    return atom;
}

BOOL is_desktop_class( UNICODE_STRING *name )
{
    static const WCHAR desktopW[] = {'#','3','2','7','6','9'};
    return name->Length == sizeof(desktopW) && !wcsnicmp( name->Buffer, desktopW, ARRAY_SIZE(desktopW) );
}

BOOL is_message_class( UNICODE_STRING *name )
{
    static const WCHAR messageW[] = {'M','e','s','s','a','g','e'};
    return name->Length == sizeof(messageW) && !wcsnicmp( name->Buffer, messageW, ARRAY_SIZE(messageW) );
}

static unsigned int is_integral_atom( const WCHAR *atomstr, ULONG len, RTL_ATOM *ret_atom )
{
    RTL_ATOM atom;

    if ((ULONG_PTR)atomstr >> 16)
    {
        const WCHAR* ptr = atomstr;
        if (!len) return STATUS_OBJECT_NAME_INVALID;

        if (*ptr++ == '#')
        {
            atom = 0;
            while (ptr < atomstr + len && *ptr >= '0' && *ptr <= '9')
            {
                atom = atom * 10 + *ptr++ - '0';
            }
            if (ptr > atomstr + 1 && ptr == atomstr + len) goto done;
        }
        if (len > MAX_ATOM_LEN) return STATUS_INVALID_PARAMETER;
        return STATUS_MORE_ENTRIES;
    }
    else if ((atom = LOWORD( atomstr )) >= MAXINTATOM) return STATUS_INVALID_PARAMETER;
done:
    if (atom >= MAXINTATOM) atom = 0;
    if (!(*ret_atom = atom)) return STATUS_INVALID_PARAMETER;
    return STATUS_SUCCESS;
}

static ULONG integral_atom_name( WCHAR *buffer, ULONG len, RTL_ATOM atom )
{
    char tmp[16];
    int ret = snprintf( tmp, sizeof(tmp), "#%u", atom );

    len /= sizeof(WCHAR);
    if (len)
    {
        if (len <= ret) ret = len - 1;
        ascii_to_unicode( buffer, tmp, ret );
        buffer[ret] = 0;
    }
    return ret * sizeof(WCHAR);
}

/***********************************************************************
 *           get_class_ptr
 */
static CLASS *get_class_ptr( HWND hwnd, BOOL write_access )
{
    WND *ptr = get_win_ptr( hwnd );

    if (ptr)
    {
        if (ptr != WND_OTHER_PROCESS && ptr != WND_DESKTOP) return ptr->class;
        if (!write_access) return OBJ_OTHER_PROCESS;

        /* modifying classes in other processes is not allowed */
        if (ptr == WND_DESKTOP || is_window( hwnd ))
        {
            RtlSetLastWin32Error( ERROR_ACCESS_DENIED );
            return NULL;
        }
    }
    RtlSetLastWin32Error( ERROR_INVALID_WINDOW_HANDLE );
    return NULL;
}

static NTSTATUS get_shared_class( CLASS *class, struct object_lock *lock, const class_shm_t **class_shm )
{
    const shared_object_t *object;

    TRACE( "class %p, lock %p, class_shm %p\n", class, lock, class_shm );

    if (!(object = class->shared)) return STATUS_INVALID_HANDLE;

    if (!lock->id || !shared_object_release_seqlock( object, lock->seq ))
    {
        shared_object_acquire_seqlock( object, &lock->seq );
        /* iOS (task #21): a freed class shared object (id==0, from a dead
         * pseudo-process's class) leaves lock->id==0 forever → caller's
         * while(==PENDING) spins under user_lock → whole-desktop freeze
         * (repro: close regedit, then a Run-dialog class lookup). Fail out. */
        if (!object->id) return STATUS_INVALID_HANDLE;
        *class_shm = &object->shm.class;
        lock->id = object->id;
        return STATUS_PENDING;
    }

    return STATUS_SUCCESS;
}

static NTSTATUS get_shared_window_class( HWND hwnd, struct object_lock *lock, const class_shm_t **class_shm )
{
    const shared_object_t *object;

    TRACE( "hwnd %p, lock %p, class_shm %p\n", hwnd, lock, class_shm );

    if (lock->id) object = CONTAINING_RECORD( *class_shm, shared_object_t, shm.class );
    else
    {
        struct obj_locator locator = get_window_class_locator( hwnd );
        object = find_shared_session_object( locator.id, locator.offset );
        if (!object) return STATUS_INVALID_HANDLE;
    }

    if (!lock->id || !shared_object_release_seqlock( object, lock->seq ))
    {
        shared_object_acquire_seqlock( object, &lock->seq );
        /* iOS (task #21): freed-object guard — see get_shared_class. */
        if (!object->id) return STATUS_INVALID_HANDLE;
        *class_shm = &object->shm.class;
        lock->id = object->id;
        return STATUS_PENDING;
    }

    return STATUS_SUCCESS;
}

/***********************************************************************
 *           release_class_ptr
 */
static void release_class_ptr( CLASS *ptr )
{
    user_unlock();
}

static BOOL class_name_matches( CLASS *class, UNICODE_STRING *name )
{
    /* class name is safe to read without shared object locking as it is constant */
    const WCHAR *class_name = (WCHAR *)class->shared->shm.class.name;
    UINT len = class->shared->shm.class.name_len;
    return name->Length == len && !wcsnicmp( class_name, name->Buffer, len / sizeof(WCHAR) );
}

static BOOL is_local_class( CLASS *class )
{
    /* class local flag is safe to read without shared object locking as it is constant */
    return class->shared->shm.class.local;
}

static UINT_PTR get_class_instance( CLASS *class )
{
    struct object_lock lock = OBJECT_LOCK_INIT;
    const class_shm_t *class_shm;
    UINT_PTR instance = 0;
    NTSTATUS status;

    while ((status = get_shared_class( class, &lock, &class_shm )) == STATUS_PENDING)
        instance = class_shm->info.instance;
    if (status) return 0;
    return instance;
}

static int ios_builtin_per_process_enabled(void);

/* [class-own-process] On Windows every process has its own class list. Here GetClassInfo gave a later
 * program the first program's window procedure for a control both register (SysListView32, BUTTON),
 * and "class does not exist" once that first program had ended. Look only at the caller's classes.
 * Needs the builtin classes of every process in the list, so it follows
 * MADEIRA_BUILTIN_CLASS_PER_PROCESS. env.MADEIRA_CLASS_OWN_PROCESS=0 = the old shared search. */
static int ios_class_own_process(void)
{
    static int on = -1;
    if (on < 0)
    {
        const char *e = getenv( "MADEIRA_CLASS_OWN_PROCESS" );
        on = !(e && e[0] == '0') && ios_builtin_per_process_enabled();
    }
    return on;
}

static CLASS *find_class( HINSTANCE module, UNICODE_STRING *name )
{
    ULONG_PTR instance = (UINT_PTR)module;
    CLASS *class;
    int is_win16;
    /* Task #21: class_list is a SINGLE win32u global shared by every
     * pseudo-process in our single-Mach-task model (same shared-state class
     * as Thing B). A pseudo-process exiting without cleaning its class
     * entries can leave the shared list cyclic — and an unbounded walk of a
     * corrupt shared list hangs FOREVER holding user_lock, freezing the
     * whole desktop (observed: close regedit → next Run-dialog class lookup
     * spins in NtUserGetClassInfoEx). Bound the walk: a real class_list is
     * at most a few hundred entries even with many processes; >8192 = the
     * list is corrupt, so bail (as "not found") instead of hanging. This
     * makes the corruption survivable + loud rather than fatal. */
    unsigned walked = 0;
    extern int dprintf(int fd, const char *fmt, ...);
    const int own = ios_class_own_process();
    const DWORD pid = GetCurrentProcessId();

    user_lock();
    LIST_FOR_EACH_ENTRY( class, &class_list, CLASS, entry )
    {
        if (++walked > 8192)
        {
            static int logged;
            if (!logged++)
                dprintf( 2, "[class-cycle] find_class walked >8192 entries — class_list "
                         "corrupt (cyclic?), bailing to avoid user_lock hang\n" );
            break;
        }
        if (own && class->pid != pid) continue;
        {
            UINT_PTR class_instance = get_class_instance( class );
            if (!class_name_matches( class, name )) continue;
            is_win16 = !(class_instance >> 16);
            if (!instance || !is_local_class( class ) || class_instance == instance ||
                (!is_win16 && ((class_instance & ~0xffff) == (instance & ~0xffff))))
            {
                TRACE( "%s %lx -> %p\n", debugstr_us(name), instance, class );
                return class;
            }
        }
    }
    user_unlock();
    return NULL;
}

/***********************************************************************
 *           get_class_dce
 */
struct dce *get_class_dce( CLASS *class )
{
    return class->dce;
}

/***********************************************************************
 *           set_class_dce
 */
struct dce *set_class_dce( CLASS *class, struct dce *dce )
{
    if (class->dce) return class->dce;  /* already set, don't change it */
    class->dce = dce;
    return dce;
}

/***********************************************************************
 *	     NtUserRegisterClassExWOW   (win32u.@)
 */
ATOM WINAPI NtUserRegisterClassExWOW( const WNDCLASSEXW *wc, UNICODE_STRING *name, UNICODE_STRING *version,
                                      struct client_menu_name *menu_name, DWORD fnid, DWORD flags, DWORD *wow )
{
    const BOOL ansi = flags;
    const shared_object_t *shared;
    struct obj_locator locator;
    HICON icon_internal;
    HINSTANCE instance;
    WNDPROC wndproc;
    CLASS *class;
    ATOM atom;
    BOOL ret;

    /* create the desktop window to trigger builtin class registration */
    if (!fnid) get_desktop_window();

    if (wc->cbSize != sizeof(*wc) || wc->cbClsExtra < 0 || wc->cbWndExtra < 0 ||
        (!fnid && wc->hInstance == ios_cur_user32_module()))  /* we can't register a class for user32 */
    {
         RtlSetLastWin32Error( ERROR_INVALID_PARAMETER );
         return 0;
    }
    /* Madeira: the CALLING pseudo-process's image (RtlGetCurrentPeb answers per thread, env_ios.c) */
    if (!(instance = wc->hInstance)) instance = NtCurrentTeb()->Peb->ImageBaseAddress;
    wndproc = alloc_winproc( wc->lpfnWndProc, ansi );
    if (wndproc == MAKE_WNDPROC(LOWORD(wndproc)) && LOWORD(wndproc) < MAX_WINPROCS)
        ios_winproc_is_class[LOWORD(wndproc)] = 1;   /* wndproc-pe */

    TRACE( "name=%s hinst=%p style=0x%x clExtr=0x%x winExtr=0x%x\n",
           debugstr_us(name), instance, wc->style, wc->cbClsExtra, wc->cbWndExtra );

    /* Fix the extra bytes value */

    if (wc->cbClsExtra > 40)  /* Extra bytes are limited to 40 in Win32 */
        WARN( "Class extra bytes %d is > 40\n", wc->cbClsExtra);
    if (wc->cbWndExtra > 40)  /* Extra bytes are limited to 40 in Win32 */
        WARN("Win extra bytes %d is > 40\n", wc->cbWndExtra );

    if (!(class = calloc( 1, sizeof(*class) ))) return 0;

    /* Other non-null values must be set by caller */
    icon_internal = wc->hIconSm ? 0 : create_small_icon( wc->hIcon );

    user_lock();
    SERVER_START_REQ( create_class )
    {
        struct class_info info =
        {
            .style      = wc->style,
            .cls_extra  = wc->cbClsExtra,
            .win_extra  = wc->cbWndExtra,
            .cursor     = wine_server_user_handle( wc->hCursor ),
            .background = wine_server_user_handle( wc->hbrBackground ),
            .icon       = wine_server_user_handle( wc->hIcon ),
            .icon_small = wine_server_user_handle( wc->hIconSm ),
            .instance   = wine_server_client_ptr( instance ),
            .wndproc    = wine_server_client_ptr( wndproc ),
            .menu_name  = wine_server_client_ptr( menu_name ),
        };
        wine_server_add_data( req, &info, sizeof(info) );
        req->client_ptr = wine_server_client_ptr( class );
        req->atom       = wine_server_add_atom( req, name );
        req->fnid       = fnid;
        req->ansi       = ansi;
        req->name_offset = version->Length / sizeof(WCHAR);
        ret = !wine_server_call_err( req );
        locator = reply->locator;
        atom = reply->atom;
    }
    SERVER_END_REQ;
    if (!ret) goto failed;

    if (!(shared = find_shared_session_object( locator.id, locator.offset )))
    {
        ERR( "Failed to get shared session object for window class\n" );
        SERVER_START_REQ( destroy_class )
        {
            req->instance = wine_server_client_ptr( instance );
            wine_server_add_data( req, name->Buffer, name->Length );
            wine_server_call( req );
        }
        SERVER_END_REQ;

        goto failed;
    }

    TRACE( "name=%s->%s atom=%04x wndproc=%p hinst=%p bg=%p style=%08x clsExt=%d winExt=%d class=%p\n",
           debugstr_w(wc->lpszClassName), debugstr_us(name), atom, wc->lpfnWndProc, instance,
           wc->hbrBackground, wc->style, wc->cbClsExtra, wc->cbWndExtra, class );

    class->icon_internal = icon_internal;
    class->pid           = GetCurrentProcessId();
    class->shared        = shared;

    if (is_local_class( class )) list_add_head( &class_list, &class->entry );
    else list_add_tail( &class_list, &class->entry );

    release_class_ptr( class );
    return atom;

failed:
    user_unlock();
    NtUserDestroyCursor( icon_internal, 0 );
    free( class );
    return 0;

}

/***********************************************************************
 *	     NtUserUnregisterClass   (win32u.@)
 */
BOOL WINAPI NtUserUnregisterClass( UNICODE_STRING *name, HINSTANCE instance, struct client_menu_name **menu_name )
{
    struct list drawables = LIST_INIT( drawables );
    CLASS *class = NULL;
    HBRUSH background;

    /* create the desktop window to trigger builtin class registration */
    get_desktop_window();

    user_lock();

    SERVER_START_REQ( destroy_class )
    {
        req->instance = wine_server_client_ptr( instance );
        req->atom     = wine_server_add_atom( req, name );
        wine_server_call_err( req );
        class = wine_server_get_ptr( reply->client_ptr );
        background = wine_server_ptr_handle( reply->background );
        *menu_name = wine_server_get_ptr( reply->menu_name );
    }
    SERVER_END_REQ;
    if (!class)
    {
        user_unlock();
        return FALSE;
    }

    TRACE( "%p\n", class );

    if (class->dce) free_dce( class->dce, 0, &drawables );
    list_remove( &class->entry );
    if (background > (HBRUSH)(COLOR_GRADIENTINACTIVECAPTION + 1))
        NtGdiDeleteObjectApp( background );
    NtUserDestroyCursor( class->icon_internal, 0 );
    free( class );
    user_unlock();

    release_opengl_drawables( &drawables );
    return TRUE;
}

/***********************************************************************
 *	     NtUserGetClassInfo   (win32u.@)
 */
ATOM WINAPI NtUserGetClassInfoEx( HINSTANCE instance, UNICODE_STRING *name, WNDCLASSEXW *wc,
                                  struct client_menu_name **menu_name, BOOL ansi )
{
    struct object_lock lock = OBJECT_LOCK_INIT;
    const class_shm_t *class_shm;
    NTSTATUS status;
    CLASS *class;
    ATOM atom = 0;

    /* create the desktop window to trigger builtin class registration */
    if (!is_desktop_class( name ) && !is_message_class( name )) get_desktop_window();

    if (!(class = find_class( instance, name ))) return 0;

    while ((status = get_shared_class( class, &lock, &class_shm )) == STATUS_PENDING)
    {
        if (wc)
        {
            wc->style         = class_shm->info.style;
            wc->lpfnWndProc   = get_winproc( wine_server_get_ptr( class_shm->info.wndproc ), ansi );
            wc->cbClsExtra    = class_shm->info.cls_extra;
            wc->cbWndExtra    = class_shm->info.win_extra;
            wc->hInstance     = (instance == ios_cur_user32_module()) ? 0 : instance;
            wc->hIcon         = wine_server_ptr_handle( class_shm->info.icon );
            wc->hIconSm       = wine_server_ptr_handle( class_shm->info.icon_small );
            wc->hCursor       = wine_server_ptr_handle( class_shm->info.cursor );
            wc->hbrBackground = wine_server_ptr_handle( class_shm->info.background );
            wc->lpszMenuName  = wine_server_get_ptr( class_shm->info.menu_name );
            wc->lpszClassName = name->Buffer;
            *menu_name        = wine_server_get_ptr( class_shm->info.menu_name );
        }
        atom = class_shm->info.atom;
    }
    if (wc && !wc->hIconSm) wc->hIconSm = class->icon_internal;
    release_class_ptr( class );
    return status ? 0 : atom;
}

/***********************************************************************
 *	     NtUserGetAtomName   (win32u.@)
 */
ULONG WINAPI NtUserGetAtomName( ATOM atom, UNICODE_STRING *name )
{
    WCHAR buffer[MAX_ATOM_LEN + 1];
    UINT size = 0;

    if (atom < MAXINTATOM)
    {
        if (!atom)
        {
            set_ntstatus( STATUS_INVALID_PARAMETER );
            return 0;
        }

        size = integral_atom_name( buffer, sizeof(buffer), atom );
    }
    else
    {
        SERVER_START_REQ( get_user_atom_name )
        {
            req->atom = atom;
            wine_server_set_reply( req, buffer, sizeof(buffer) );
            if (!wine_server_call_err( req ))
            {
                size = wine_server_reply_size( reply );
                buffer[size / sizeof(WCHAR)] = 0;
            }
        }
        SERVER_END_REQ;
        if (!size) return 0;
    }

    if (name->MaximumLength < sizeof(WCHAR))
    {
        RtlSetLastWin32Error( ERROR_INSUFFICIENT_BUFFER );
        return 0;
    }

    size = min( size, name->MaximumLength - sizeof(WCHAR) );
    if (size) memcpy( name->Buffer, buffer, size );
    name->Buffer[size / sizeof(WCHAR)] = 0;
    return size / sizeof(WCHAR);
}

/***********************************************************************
 *       NtUserRegisterWindowMessage   (win32u.@)
 */
ATOM WINAPI NtUserRegisterWindowMessage( UNICODE_STRING *name )
{
    unsigned int status;
    RTL_ATOM atom = 0;

    TRACE( "%s\n", debugstr_us(name) );

    if (!name)
    {
        RtlSetLastWin32Error( ERROR_INVALID_PARAMETER );
        return 0;
    }

    status = is_integral_atom( name->Buffer, name->Length / sizeof(WCHAR), &atom );
    if (status == STATUS_MORE_ENTRIES)
    {
        SERVER_START_REQ( add_user_atom )
        {
            wine_server_add_data( req, name->Buffer, name->Length );
            status = wine_server_call( req );
            atom = reply->atom;
        }
        SERVER_END_REQ;
    }

    TRACE( "%s -> %x\n", debugstr_us(name), status == STATUS_SUCCESS ? atom : 0 );
    set_ntstatus( status );
    return atom;
}

/***********************************************************************
 *	     NtUserGetClassName   (win32u.@)
 */
INT WINAPI NtUserGetClassName( HWND hwnd, BOOL real, UNICODE_STRING *name )
{
    struct object_lock lock = OBJECT_LOCK_INIT;
    const class_shm_t *class_shm;
    WCHAR buffer[MAX_ATOM_LEN];
    NTSTATUS status;
    UINT len = 0;
    ATOM atom;
    WORD fnid;
    int ret;

    TRACE( "%p %x %p\n", hwnd, real, name );

    if (name->MaximumLength <= sizeof(WCHAR))
    {
        RtlSetLastWin32Error( ERROR_INSUFFICIENT_BUFFER );
        return 0;
    }

    if (real && (fnid = get_window_fnid( hwnd )) && (fnid & 0x7fff) < ARRAY_SIZE(builtin_classes))
    {
        get_desktop_window(); /* create the desktop window to trigger builtin class registration */
        atom = builtin_classes[fnid & 0x7fff].atom;
        return NtUserGetAtomName( atom, name );
    }

    while ((status = get_shared_window_class( hwnd, &lock, &class_shm )) == STATUS_PENDING)
    {
        len = class_shm->name_len - class_shm->name_offset * sizeof(WCHAR);
        if (len) memcpy( buffer, (WCHAR *)class_shm->name + class_shm->name_offset, len );
    }

    ret = min( name->MaximumLength - sizeof(WCHAR), len );
    if (ret) memcpy( name->Buffer, buffer, ret );
    name->Buffer[ret / sizeof(WCHAR)] = 0;
    return ret / sizeof(WCHAR);
}

/* Set class info with the wine server. */
static BOOL server_set_class_info( HWND hwnd, INT offset, LONG_PTR newval, UINT size, ULONG_PTR *oldval, BOOL ansi )
{
    BOOL ret;

    SERVER_START_REQ( set_class_info )
    {
        req->window = wine_server_user_handle( hwnd );
        req->offset = offset;
        req->size = size;
        req->new_info = newval;
        req->ansi = ansi;
        ret = !wine_server_call_err( req );
        *oldval = reply->old_info;
    }
    SERVER_END_REQ;
    return ret;
}

static ULONG_PTR set_class_long_size( HWND hwnd, INT offset, LONG_PTR newval, UINT size, BOOL ansi )
{
    ULONG_PTR retval = 0;
    CLASS *class;

    if (!(class = get_class_ptr( hwnd, TRUE ))) return 0;

    switch(offset)
    {
    case GCL_CBWNDEXTRA:
    case GCL_STYLE:
    case GCLP_HBRBACKGROUND:
    case GCLP_HCURSOR:
    case GCLP_HICON:
    case GCLP_HICONSM:
    case GCLP_HMODULE:
    case GCLP_MENUNAME:
        server_set_class_info( hwnd, offset, newval, size, &retval, ansi );
        break;
    case GCLP_WNDPROC:
        newval = (ULONG_PTR)alloc_winproc( (WNDPROC)newval, ansi );
        if (!server_set_class_info( hwnd, offset, newval, size, &retval, ansi )) break;
        retval = (ULONG_PTR)get_winproc( (WNDPROC)retval, ansi );
        break;
    case GCL_CBCLSEXTRA:  /* cannot change this one */
        RtlSetLastWin32Error( ERROR_INVALID_PARAMETER );
        break;
    default:
        if (offset >= 0) server_set_class_info( hwnd, offset, newval, size, &retval, ansi );
        else RtlSetLastWin32Error( ERROR_INVALID_INDEX );
        break;
    }

    if (offset == GCLP_HICON || offset == GCLP_HICONSM)
    {
        struct object_lock lock = OBJECT_LOCK_INIT;
        HICON icon = 0, icon_small = 0;
        const class_shm_t *class_shm;
        NTSTATUS status;

        while ((status = get_shared_class( class, &lock, &class_shm )) == STATUS_PENDING)
        {
            icon_small = wine_server_get_ptr( class_shm->info.icon_small );
            icon = wine_server_get_ptr( class_shm->info.icon );
        }

        NtUserDestroyCursor( class->icon_internal, 0 );
        class->icon_internal = icon_small ? 0 : create_small_icon( icon );
    }

    release_class_ptr( class );
    return retval;
}

/***********************************************************************
 *	     NtUserSetClassLong   (win32u.@)
 */
DWORD WINAPI NtUserSetClassLong( HWND hwnd, INT offset, LONG newval, BOOL ansi )
{
    return set_class_long_size( hwnd, offset, newval, sizeof(LONG), ansi );
}

/***********************************************************************
 *	     NtUserSetClassLongPtr   (win32u.@)
 */
ULONG_PTR WINAPI NtUserSetClassLongPtr( HWND hwnd, INT offset, LONG_PTR newval, BOOL ansi )
{
    return set_class_long_size( hwnd, offset, newval, sizeof(LONG_PTR), ansi );
}

/***********************************************************************
 *	     NtUserSetClassWord   (win32u.@)
 */
WORD WINAPI NtUserSetClassWord( HWND hwnd, INT offset, WORD newval )
{
    return set_class_long_size( hwnd, offset, newval, sizeof(WORD), TRUE );
}

static ULONG_PTR get_class_long_size( HWND hwnd, INT offset, UINT size, BOOL ansi )
{
    struct object_lock lock = OBJECT_LOCK_INIT;
    const class_shm_t *class_shm;
    ULONG_PTR ret = 0;
    BOOL valid = TRUE;
    NTSTATUS status;
    CLASS *class;

    while ((status = get_shared_window_class( hwnd, &lock, &class_shm )) == STATUS_PENDING)
    {
        switch (offset)
        {
        case GCW_ATOM:           ret = class_shm->info.atom; break;
        case GCL_STYLE:          ret = class_shm->info.style; break;
        case GCLP_WNDPROC:       ret = class_shm->info.wndproc; break;
        case GCL_CBCLSEXTRA:     ret = class_shm->info.cls_extra; break;
        case GCL_CBWNDEXTRA:     ret = class_shm->info.win_extra; break;
        case GCLP_HMODULE:       ret = class_shm->info.instance; break;
        case GCLP_HICON:         ret = class_shm->info.icon; break;
        case GCLP_HICONSM:       ret = class_shm->info.icon_small; break;
        case GCLP_HCURSOR:       ret = class_shm->info.cursor; break;
        case GCLP_HBRBACKGROUND: ret = class_shm->info.background; break;
        case GCLP_MENUNAME:      ret = (ULONG_PTR)wine_server_get_ptr( class_shm->info.menu_name ); break;
        default:
            valid = offset >= 0 && offset <= (INT)(class_shm->info.cls_extra - size);
            if (valid) memcpy( &ret, (char *)class_shm->extra + offset, size );
            break;
        }
    }
    if (status)
    {
        RtlSetLastWin32Error( ERROR_INVALID_WINDOW_HANDLE );
        return 0;
    }
    if (!valid)
    {
        WARN( "Invalid window %p offset %d size %u\n", hwnd, offset, size );
        RtlSetLastWin32Error( ERROR_INVALID_INDEX );
        return 0;
    }

    if (offset == GCLP_WNDPROC) return (ULONG_PTR)get_winproc( (WNDPROC)ret, ansi );
    if (offset == GCLP_HICONSM && !ret && (class = get_class_ptr( hwnd, FALSE )))
    {
        ret = (UINT_PTR)class->icon_internal;
        release_class_ptr( class );
    }
    return ret;
}

DWORD get_class_long( HWND hwnd, INT offset, BOOL ansi )
{
    return get_class_long_size( hwnd, offset, sizeof(DWORD), ansi );
}

ULONG_PTR get_class_long_ptr( HWND hwnd, INT offset, BOOL ansi )
{
    return get_class_long_size( hwnd, offset, sizeof(ULONG_PTR), ansi );
}

WORD get_class_word( HWND hwnd, INT offset )
{
    return get_class_long_size( hwnd, offset, sizeof(WORD), TRUE );
}

ATOM get_builtin_class_atom( enum ntuser_client_procs proc )
{
    get_desktop_window(); /* create the desktop window to trigger builtin class registration */
    return builtin_classes[proc].atom;
}

/***********************************************************************
 *           register_builtin
 *
 * Register a builtin control class.
 * This allows having both ANSI and Unicode winprocs for the same class.
 */
/* iOS-Madeira (builtin-class-per-process): builtin_classes[] lives in the unix
 * image every pseudo-process shares, so after the first process registered a
 * class its cached atom made register_builtin return early for every later
 * process, which then had no #32770/BUTTON/STATIC/... class on the server and
 * failed CreateWindow with ERROR_INVALID_HANDLE (grab_class).  Fallout: New
 * Vegas's launcher: "create_window_handle error 6 creating window" for its
 * #32770 dialog (0.2.70, Nov 21 2026).  While register_builtin_classes()
 * registers for a new pseudo-process this flag skips the cached-atom check.
 * Off: env MADEIRA_BUILTIN_CLASS_PER_PROCESS=0. */
static __thread int ios_builtin_force;

static int ios_builtin_per_process_enabled(void)
{
    static int enabled = -1;
    if (enabled < 0)
    {
        const char *e = getenv( "MADEIRA_BUILTIN_CLASS_PER_PROCESS" );
        enabled = !(e && e[0] == '0');   /* 0: a builtin class registers once per iOS process (the regression) */
    }
    return enabled;
}

static void register_builtin( enum ntuser_client_procs proc )
{
    struct builtin_class_descr *descr = builtin_classes + proc;
    UNICODE_STRING name, version = { .Length = 0 };
    WCHAR nameW[64];
    WNDCLASSEXW class =
    {
        .cbSize = sizeof(class),
        .hInstance = user32_module,
        .style = descr->style,
        .cbWndExtra = descr->extra,
        .hbrBackground = descr->brush,
        .lpfnWndProc = MAKE_WNDPROC( proc ),
    };

    if (descr->atom && !ios_builtin_force) return; /* already registered (in this pseudo-process) */
    if (descr->cursor)
        class.hCursor = LoadImageW( 0, (const WCHAR *)descr->cursor, IMAGE_CURSOR,
                                    0, 0, LR_SHARED | LR_DEFAULTSIZE );

    asciiz_to_unicode( nameW, descr->name );
    RtlInitUnicodeString( &name, nameW );

    {
        /* The user atom table is global, so the atom is the same in every
         * pseudo-process; a refused duplicate (session process) keeps it. */
        ATOM atom = NtUserRegisterClassExWOW( &class, &name, &version, NULL, MAKE_FNID(proc), 0, NULL );
        if (atom) { descr->atom = atom; return; }
    }
    if (class.hCursor) NtUserDestroyCursor( class.hCursor, 0 );
}

static void register_builtins(void)
{
    struct builtin_class_descr *edit_class = builtin_classes + NTUSER_WNDPROC_EDIT;
    ULONG ret_len, i;
    void *ret_ptr;

    /* 64-bit Windows use sizeof(UINT64) for all processes, while 32-bit Windows use 6 for extra
     * bytes size. Civilization II depends on the size being 6, so we use that even in wow64. */
    if (sizeof(void *) == 4 || NtCurrentTeb()->WowTebOffset) edit_class->extra = 6;
    /* iOS-Madeira (builtin-class-per-process): the table is shared, so a 64-bit
     * pseudo-process after a 32-bit one gets the 64-bit size back. */
    else if (ios_builtin_force) edit_class->extra = sizeof(UINT64);

    for (i = 0; i < ARRAY_SIZE(builtin_classes); i++) if (builtin_classes[i].name) register_builtin( i );
    KeUserModeCallback( NtUserInitBuiltinClasses, NULL, 0, &ret_ptr, &ret_len );
}

/***********************************************************************
 *           register_builtin_classes
 */
void register_builtin_classes(void)
{
    /* iOS-Madeira: all pseudo-processes share this unix-side image, so a
     * pthread_once here registers the builtin classes only for the FIRST
     * process — but the wineserver tracks window classes per process, so
     * every later pseudo-process fails any builtin-control create with
     * STATUS_INVALID_HANDLE (grab_class).  Steam's update UI (STATIC/
     * BUTTON/msctls_progress32 children) was the first victim.
     * Register once per pseudo-process instead, keyed on (pid, peb) so a
     * reused PEB address or ptid alone can't false-positive.  On table
     * overflow we simply re-register: the server rejects duplicates with
     * CLASS_ALREADY_EXISTS, which register_builtin tolerates.
     * The mutex is held across register_builtins to mirror pthread_once's
     * blocking semantics for concurrent first callers (dedicated lock —
     * winproc_lock is taken inside NtUserRegisterClassExWOW). */
    static pthread_mutex_t builtin_lock = PTHREAD_MUTEX_INITIALIZER;
    static struct { DWORD pid; void *peb; } done[128];
    static unsigned int done_count;
    DWORD pid = HandleToULong( NtCurrentTeb()->ClientId.UniqueProcess );
    void *peb = NtCurrentTeb()->Peb;
    unsigned int i;

    pthread_mutex_lock( &builtin_lock );
    for (i = 0; i < done_count; i++)
    {
        if (done[i].pid == pid && done[i].peb == peb)
        {
            pthread_mutex_unlock( &builtin_lock );
            return;
        }
    }
    /* The "Message" class (HWND_MESSAGE windows) is NOT in builtin_classes:
     * upstream registers it with the desktop class in init_user, once per
     * process.  Here init_user runs once per iOS process, so only the
     * session's first pseudo-process had it, and every later one (a Steam
     * game the Dock starts) failed CreateWindow(L"Message", ..., HWND_MESSAGE)
     * with ERROR_INVALID_HANDLE (grab_class).  winmm's devices thread makes
     * exactly that window, so waveOut had no device and such games were
     * silent (Muv-Luv photonflowers: "SoundDeviceError(557)", winmm
     * "CreateWindow failed: 6").  Register it per process with the rest.  The
     * desktop class is left to init_user and ios_child_desktop_fixup.  In the
     * session process this is a duplicate the server refuses, which
     * register_builtin tolerates. */
    ios_builtin_force = ios_builtin_per_process_enabled();
    register_builtin( NTUSER_WNDPROC_MESSAGE );
    register_builtins();
    ios_builtin_force = 0;
    if (done_count < ARRAYSIZE(done))
    {
        done[done_count].pid = pid;
        done[done_count].peb = peb;
        done_count++;
    }
    else dprintf(2, "[builtin-classes] registry FULL — pid=%04x will re-register per call\n", (int)pid);
    dprintf(2, "[builtin-classes] registered builtin classes (with Message) for pid=%04x peb=%p per-process=%d\n", (int)pid, peb, ios_builtin_per_process_enabled());
    pthread_mutex_unlock( &builtin_lock );
}

/***********************************************************************
 *           register_desktop_class
 */
void register_desktop_class(void)
{
    register_builtin( NTUSER_WNDPROC_DESKTOP );
    register_builtin( NTUSER_WNDPROC_MESSAGE );
}

/***********************************************************************
 *           register_desktop_class_child
 *
 * iOS-Madeira (child-desktop-class): register_desktop_class() for a later
 * pseudo-process.  builtin_classes[] is shared by every pseudo-process, so
 * after init_user the plain call returns at the cached atom and asks the
 * server for nothing: the child keeps having no desktop class, and creating
 * the desktop window in it fails in grab_class (STATUS_INVALID_HANDLE).
 * ios_builtin_force skips the cached-atom check, as register_builtin_classes
 * does.  A duplicate is refused by the server, which register_builtin
 * tolerates.
 */
void register_desktop_class_child(void)
{
    int prev = ios_builtin_force;

    ios_builtin_force = 1;
    register_desktop_class();
    ios_builtin_force = prev;
}

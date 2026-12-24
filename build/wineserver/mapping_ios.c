/* Portions copyright 2026 thebcd69 (BCD): code taken from https://github.com/thebcd69/bcd-games
 * under GPL-3.0-or-later and modified for Madeira in October and November 2026. See THIRD-PARTY-NOTICES.md. */
/*
 * Server-side file mapping management
 *
 * Copyright (C) 1999 Alexandre Julliard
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

#include "config.h"

/* The madeira.cfg reader comes before Wine's headers: winnt.h poisons strncpy, which
 * the header-only reader uses. env.MADEIRA_ILONLY_WOW64 is read before the bridge
 * exports env. lines (ml1236). */
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-function"
#include "../madeira_cfg.h"
#pragma GCC diagnostic pop

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>

#ifdef WINE_IOS
extern void ws_log(const char *fmt, ...);
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>   /* ilonly-machine: strdup, strtok_r */
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <unistd.h>
#ifdef HAVE_SYS_RANDOM_H
# include <sys/random.h>
#endif
#ifdef HAVE_LINUX_MEMFD_H
# include <linux/memfd.h>
#endif

#include "ntstatus.h"
#include "windef.h"
#include "winternl.h"
#include "ddk/wdm.h"

#include "file.h"
#include "handle.h"
#include "thread.h"
#include "process.h"
#include "request.h"
#include "security.h"

/* ml936: iOS reserves the low 4GB of every task; no PE can be mapped below it.
 * Measured four ways -- see reference_ios_va_budget and the ml938 block in
 * signal_arm64_ios.c. */
#define PE_LOW_BASE_FLOOR 0x100000000ull

/* list of memory ranges, used to store committed info */
struct ranges
{
    struct object   obj;             /* object header */
    unsigned int    count;           /* number of used ranges */
    unsigned int    max;             /* number of allocated ranges */
    struct range
    {
        file_pos_t  start;
        file_pos_t  end;
    } *ranges;
};

static void ranges_dump( struct object *obj, int verbose );
static void ranges_destroy( struct object *obj );

static const struct object_ops ranges_ops =
{
    .size    = sizeof(struct ranges),
    .type    = &no_type,
    .dump    = ranges_dump,
    .destroy = ranges_destroy,
};

/* file backing the shared sections of a PE image mapping */
struct shared_map
{
    struct object   obj;             /* object header */
    struct fd      *fd;              /* file descriptor of the mapped PE file */
    struct file    *file;            /* temp file holding the shared data */
    struct list     entry;           /* entry in global shared maps list */
};

static void shared_map_dump( struct object *obj, int verbose );
static void shared_map_destroy( struct object *obj );

static const struct object_ops shared_map_ops =
{
    .size    = sizeof(struct shared_map),
    .type    = &no_type,
    .dump    = shared_map_dump,
    .destroy = shared_map_destroy,
};

static struct list shared_map_list = LIST_INIT( shared_map_list );

/* memory view mapped in client address space */
struct memory_view
{
    struct list     entry;           /* entry in per-process view list */
    struct fd      *fd;              /* fd for mapped file */
    struct ranges  *committed;       /* list of committed ranges in this mapping */
    struct shared_map *shared;       /* temp file for shared PE mapping */
    struct pe_image_info image;      /* image info (for PE image mapping) */
    unsigned int    flags;           /* SEC_* flags */
    client_ptr_t    base;            /* view base address (in process addr space) */
    mem_size_t      size;            /* view size */
    file_pos_t      start;           /* start offset in mapping */
    data_size_t     namelen;
    WCHAR           name[1];         /* filename for .so dll image views */
};


static const WCHAR mapping_name[] = {'S','e','c','t','i','o','n'};

struct type_descr mapping_type =
{
    { mapping_name, sizeof(mapping_name) },   /* name */
    SECTION_ALL_ACCESS | SYNCHRONIZE,         /* valid_access */
    {                                         /* mapping */
        STANDARD_RIGHTS_READ | SECTION_QUERY | SECTION_MAP_READ,
        STANDARD_RIGHTS_WRITE | SECTION_MAP_WRITE,
        STANDARD_RIGHTS_EXECUTE | SECTION_MAP_EXECUTE,
        SECTION_ALL_ACCESS
    },
};

struct mapping
{
    struct object        obj;        /* object header */
    mem_size_t           size;       /* mapping size */
    unsigned int         flags;      /* SEC_* flags */
    struct fd           *fd;         /* fd for mapped file */
    struct pe_image_info image;      /* image info (for PE image mapping) */
    struct ranges       *committed;  /* list of committed ranges in this mapping */
    struct shared_map   *shared;     /* temp file for shared PE mapping */
    char                *exp_name;   /* export name (for PE image mapping) */
    void                *ver_res;    /* version resource (for PE image mapping) */
    data_size_t          exp_len;    /* length of export name (for PE image mapping) */
    data_size_t          ver_len;    /* length of version resource (for PE image mapping) */
};

struct mapping_init_data
{
    mem_size_t   size;
    unsigned int flags;
    unsigned int file_access;
    struct fd   *fd;
};

static void mapping_dump( struct object *obj, int verbose );
static bool mapping_init( struct object *obj, const void *init_data );
static struct fd *mapping_get_fd( struct object *obj );
extern int madeira_luajit_compat_fd( int unix_fd, off_t file_size );   /* luajit_compat.c */
static void mapping_destroy( struct object *obj );
static enum server_fd_type mapping_get_fd_type( struct fd *fd );

static const struct object_ops mapping_ops =
{
    .size    = sizeof(struct mapping),
    .type    = &mapping_type,
    .dump    = mapping_dump,
    .init    = mapping_init,
    .get_fd  = mapping_get_fd,
    .destroy = mapping_destroy,
};

static const struct fd_ops mapping_fd_ops =
{
    .get_fd_type = mapping_get_fd_type,
};

/* free address ranges for PE image mappings */
struct addr_range
{
    unsigned int count;
    unsigned int size;
    struct
    {
        client_ptr_t base;
        mem_size_t size;
    } *free;
};

static size_t host_page_mask;
static const size_t page_mask = 0xfff;
static const size_t granularity_mask = 0xffff;
static struct addr_range ranges32;
static struct addr_range ranges64;

struct session_block
{
    struct list entry;      /* entry in the session block list */
    const char *data;       /* base pointer for the mmaped data */
    mem_size_t offset;      /* offset of data in the session shared mapping */
    mem_size_t used_size;   /* used size for previously allocated objects  */
    mem_size_t block_size;  /* total size of the block */
};

struct session_object
{
    struct list entry;      /* entry in the session free object list */
    mem_size_t offset;      /* offset of obj in the session shared mapping */
    mem_size_t size;        /* size of obj in the session shared mapping */
    shared_object_t obj;    /* object actually shared with the client */
};

struct session
{
    struct list blocks;
    struct list free_objects;
    object_id_t last_object_id;
};

session_shm_t *shared_session;
static struct mapping *session_mapping;
static struct session session =
{
    .blocks = LIST_INIT(session.blocks),
    .free_objects = LIST_INIT(session.free_objects),
};

static inline mem_size_t round_size( mem_size_t size, mem_size_t mask )
{
    return (size + mask) & ~mask;
}

#ifndef HAVE_GETRANDOM
static ssize_t getrandom( void *buffer, size_t size, unsigned int flags )
{
    static int urandom_fd = -2;

    if (urandom_fd == -2) urandom_fd = open( "/dev/urandom", O_RDONLY );
    if (urandom_fd == -1) return 0;
    return read( urandom_fd, buffer, size );
}
#endif

static unsigned int map_random(void)
{
    static unsigned int pos, data[32];

    if (!pos)
    {
        if (getrandom( data, sizeof(data), 0 ) == -1) return 0;
        pos = ARRAY_SIZE( data );
    }
    return data[--pos];
}

void init_memory(void)
{
    unsigned int random = map_random();

    host_page_mask = sysconf( _SC_PAGESIZE ) - 1;
    free_map_addr( 0x60000000, 0x1c000000 - ((random & 0xff) << 16) );
    free_map_addr( 0x600000000000, (0x100000000000 - ((mem_size_t)random << 8)) & ~granularity_mask );
}

static void ranges_dump( struct object *obj, int verbose )
{
    struct ranges *ranges = (struct ranges *)obj;
    fprintf( stderr, "Memory ranges count=%u\n", ranges->count );
}

static void ranges_destroy( struct object *obj )
{
    struct ranges *ranges = (struct ranges *)obj;
    free( ranges->ranges );
}

static void shared_map_dump( struct object *obj, int verbose )
{
    struct shared_map *shared = (struct shared_map *)obj;
    fprintf( stderr, "Shared mapping fd=%p file=%p\n", shared->fd, shared->file );
}

static void shared_map_destroy( struct object *obj )
{
    struct shared_map *shared = (struct shared_map *)obj;

    release_object( shared->fd );
    release_object( shared->file );
    list_remove( &shared->entry );
}

/* extend a file beyond the current end of file */
int grow_file( int unix_fd, file_pos_t new_size )
{
    static const char zero;
    off_t size = new_size;

    if (sizeof(new_size) > sizeof(size) && size != new_size)
    {
        set_error( STATUS_INVALID_PARAMETER );
        return 0;
    }
    /* extend the file one byte beyond the requested size and then truncate it */
    /* this should work around ftruncate implementations that can't extend files */
    if (pwrite( unix_fd, &zero, 1, size ) != -1)
    {
        /* iOS-Madeira ml563: VERIFY the file actually reached the requested size.
         *
         * NOTE (correcting ml562): a discarded ftruncate CANNOT explain a short
         * file. The pwrite above lands at offset `size`, extending the file to
         * size+1; ftruncate then trims one byte. So a failed ftruncate leaves the
         * file one byte too LONG, never short. This check is hygiene, not the
         * explanation for the 0x10000/0x20000 backing files ml561 found.
         *
         * Treat EVERY way of not reaching the requested size as failure — a short
         * file must never be handed out as a full-size section, because the client
         * will map the whole view and SIGBUS past EOF. errno is saved immediately;
         * printing it after later successful calls shows a stale value. */
        int tr = ftruncate( unix_fd, size );
        int saved_errno = errno;
        struct stat vst;
        int fs = fstat( unix_fd, &vst );
        if (tr == -1 || fs == -1 || (file_pos_t)vst.st_size != new_size)
        {
            static unsigned long shortn;
            if (++shortn <= 64)
                ws_log("[srv-grow] SHORT FILE fd=%d requested=%llu actual=%lld "
                       "ftruncate=%d fstat=%d errno=%d — refusing rev=ml563\n",
                       unix_fd, (unsigned long long)new_size,
                       fs == 0 ? (long long)vst.st_size : -1LL, tr, fs, saved_errno);
            errno = saved_errno;
            file_set_error();
            return 0;
        }
        return 1;
    }
    file_set_error();
    return 0;
}

/* simplified version of mkstemps(), rooted at server_dir_fd.
 * iOS-Madeira: wineserver shares one unix cwd with every pseudo-process, and
 * child launches chdir it anywhere (including read-only game dirs) — so temp
 * files must never be created via cwd-relative paths. openat also avoids the
 * upstream fchdir dance, which would race pseudo-processes doing relative
 * file opens (e.g. Thumper's cache/*.pc). Exec-dir probing is gone with it:
 * file-backed PROT_EXEC mmaps never work on iOS anyway (dual-mapped JIT pool
 * handles all exec). */
static int make_temp_file( char name[16] )
{
    static unsigned int value;
    int i, fd = -1;

    value += (current_time >> 16) + current_time;
    for (i = 0; i < 0x8000 && fd < 0; i++, value += 7777)
    {
        snprintf( name, 16, "tmpmap-%08x", value );
        fd = openat( server_dir_fd, name, O_RDWR | O_CREAT | O_EXCL, 0600 );
    }
    return fd;
}

/* create a temp file for anonymous mappings */
static int create_temp_file( file_pos_t size )
{
    char tmpfn[16];
    int fd;

    fd = make_temp_file( tmpfn );
    if (fd != -1)
    {
        unlinkat( server_dir_fd, tmpfn, 0 );
        if (!grow_file( fd, size ))
        {
            ws_log("[srv-map] create_temp_file: grow_file failed errno=%d size=%llu\n",
                   errno, (unsigned long long)size);
            close( fd );
            fd = -1;
        }
    }
    else
    {
        int saved_errno = errno;
        ws_log("[srv-map] create_temp_file: make_temp_file(server_dir) failed errno=%d\n",
               saved_errno);
        errno = saved_errno;
        file_set_error();
    }
    return fd;
}

/* find a memory view from its base address */
struct memory_view *find_mapped_view( struct process *process, client_ptr_t base )
{
    struct memory_view *view;

    LIST_FOR_EACH_ENTRY( view, &process->views, struct memory_view, entry )
        if (view->base == base) return view;

    set_error( STATUS_NOT_MAPPED_VIEW );
    return NULL;
}

/* find a memory view from any address inside it */
static struct memory_view *find_mapped_addr( struct process *process, client_ptr_t addr )
{
    struct memory_view *view;

    LIST_FOR_EACH_ENTRY( view, &process->views, struct memory_view, entry )
        if (addr >= view->base && addr < view->base + view->size) return view;

    set_error( STATUS_NOT_MAPPED_VIEW );
    return NULL;
}

/* check if an address range is valid for creating a view */
static int is_valid_view_addr( struct process *process, client_ptr_t addr, mem_size_t size )
{
    struct memory_view *view;

    if (!size) return 0;
    if (addr & (process->page_size - 1)) return 0;
    if (addr + size < addr) return 0;  /* overflow */

    /* check for overlapping view */
    LIST_FOR_EACH_ENTRY( view, &process->views, struct memory_view, entry )
    {
        if (view->base + view->size <= addr) continue;
        if (view->base >= addr + size) continue;
        return 0;
    }
    return 1;
}

/* get the main exe memory view */
struct memory_view *get_exe_view( struct process *process )
{
    return LIST_ENTRY( list_head( &process->views ), struct memory_view, entry );
}

static int generate_dll_event( struct thread *thread, int code, struct memory_view *view )
{
    if (!(view->flags & SEC_IMAGE)) return 0;
    generate_debug_event( thread, code, view );
    return 1;
}

/* add a view to the process list */
/* return 1 if this is the main exe view */
static int add_process_view( struct thread *thread, struct memory_view *view )
{
    struct process *process = thread->process;
    struct unicode_str name;

    if (view->flags & SEC_IMAGE)
    {
        if (is_process_init_done( process ))
        {
            if (!(view->image.image_charact & IMAGE_FILE_DLL))
                ws_log("[srv-map] add_process_view: EXE view but process %04x already init-done "
                       "(state=%d charact=%x machine=%04x)", process->id,
                       process->startup_state, view->image.image_charact, process->machine);
            generate_dll_event( thread, DbgLoadDllStateChange, view );
        }
        else if (!(view->image.image_charact & IMAGE_FILE_DLL))
        {
            /* main exe */
            free( process->image );
            process->image = NULL;
            if (get_view_nt_name( view, &name ) && (process->image = memdup( name.str, name.len )))
                process->imagelen = name.len;
            process->image_info = view->image;
            list_add_head( &process->views, &view->entry );
            return 1;
        }
    }
    list_add_tail( &process->views, &view->entry );
    return 0;
}

static void free_memory_view( struct memory_view *view )
{
    if (view->fd) release_object( view->fd );
    if (view->committed) release_object( view->committed );
    if (view->shared) release_object( view->shared );
    list_remove( &view->entry );
    free( view );
}

/* free all mapped views at process exit */
void free_mapped_views( struct process *process )
{
    struct list *ptr;

    while ((ptr = list_head( &process->views )))
        free_memory_view( LIST_ENTRY( ptr, struct memory_view, entry ));
}

/* find the shared PE mapping for a given mapping */
static struct shared_map *get_shared_file( struct fd *fd )
{
    struct shared_map *ptr;

    LIST_FOR_EACH_ENTRY( ptr, &shared_map_list, struct shared_map, entry )
        if (is_same_file_fd( ptr->fd, fd ))
            return (struct shared_map *)grab_object( ptr );
    return NULL;
}

/* return the size of the memory mapping and file range of a given section */
static inline void get_section_sizes( const IMAGE_SECTION_HEADER *sec, size_t align_mask,
                                      size_t *map_size, off_t *file_start, size_t *file_size )
{
    static const unsigned int sector_align = 0x1ff;

    if (!sec->Misc.VirtualSize) *map_size = round_size( sec->SizeOfRawData, align_mask );
    else *map_size = round_size( sec->Misc.VirtualSize, align_mask );

    *file_start = sec->PointerToRawData & ~sector_align;
    *file_size = round_size( sec->SizeOfRawData + (sec->PointerToRawData & sector_align), sector_align );
    if (*file_size > *map_size) *file_size = *map_size;
}

/* add a range to the committed list */
static void add_committed_range( struct memory_view *view, file_pos_t start, file_pos_t end )
{
    unsigned int i, j;
    struct ranges *committed = view->committed;
    struct range *ranges;

    if ((start & page_mask) || (end & page_mask) ||
        start >= view->size || end > view->size ||
        start >= end)
    {
        set_error( STATUS_INVALID_PARAMETER );
        return;
    }

    if (!committed) return;  /* everything committed already */

    start += view->start;
    end += view->start;

    for (i = 0, ranges = committed->ranges; i < committed->count; i++)
    {
        if (ranges[i].start > end) break;
        if (ranges[i].end < start) continue;
        if (ranges[i].start > start) ranges[i].start = start;   /* extend downwards */
        if (ranges[i].end < end)  /* extend upwards and maybe merge with next */
        {
            for (j = i + 1; j < committed->count; j++)
            {
                if (ranges[j].start > end) break;
                if (ranges[j].end > end) end = ranges[j].end;
            }
            if (j > i + 1)
            {
                memmove( &ranges[i + 1], &ranges[j], (committed->count - j) * sizeof(*ranges) );
                committed->count -= j - (i + 1);
            }
            ranges[i].end = end;
        }
        return;
    }

    /* now add a new range */

    if (committed->count == committed->max)
    {
        unsigned int new_size = committed->max * 2;
        struct range *new_ptr = realloc( committed->ranges, new_size * sizeof(*new_ptr) );
        if (!new_ptr) return;
        committed->max = new_size;
        ranges = committed->ranges = new_ptr;
    }
    memmove( &ranges[i + 1], &ranges[i], (committed->count - i) * sizeof(*ranges) );
    ranges[i].start = start;
    ranges[i].end = end;
    committed->count++;
}

/* find the range containing start and return whether it's committed */
static int find_committed_range( struct memory_view *view, file_pos_t start, mem_size_t *size )
{
    unsigned int i;
    struct ranges *committed = view->committed;
    struct range *ranges;

    if ((start & page_mask) || start >= view->size)
    {
        set_error( STATUS_INVALID_PARAMETER );
        return 0;
    }
    if (!committed)  /* everything is committed */
    {
        *size = view->size - start;
        return 1;
    }
    for (i = 0, ranges = committed->ranges; i < committed->count; i++)
    {
        if (ranges[i].start > view->start + start)
        {
            *size = min( ranges[i].start, view->start + view->size ) - (view->start + start);
            return 0;
        }
        if (ranges[i].end > view->start + start)
        {
            *size = min( ranges[i].end, view->start + view->size ) - (view->start + start);
            return 1;
        }
    }
    *size = view->size - start;
    return 0;
}

/* allocate and fill the temp file for a shared PE image mapping */
static int build_shared_mapping( struct mapping *mapping, size_t align_mask, int fd,
                                 IMAGE_SECTION_HEADER *sec, unsigned int nb_sec )
{
    struct shared_map *shared;
    struct file *file;
    unsigned int i;
    mem_size_t total_size;
    size_t file_size, map_size, max_size;
    off_t shared_pos, read_pos, write_pos;
    char *buffer = NULL;
    int shared_fd;
    long toread;

    /* compute the total size of the shared mapping */

    total_size = max_size = 0;
    for (i = 0; i < nb_sec; i++)
    {
        if ((sec[i].Characteristics & IMAGE_SCN_MEM_SHARED) &&
            (sec[i].Characteristics & IMAGE_SCN_MEM_WRITE))
        {
            get_section_sizes( &sec[i], align_mask, &map_size, &read_pos, &file_size );
            if (file_size > max_size) max_size = file_size;
            total_size += map_size;
        }
    }
    if (!total_size) return 1;  /* nothing to do */

    if ((mapping->shared = get_shared_file( mapping->fd ))) return 1;

    /* create a temp file for the mapping */

    if ((shared_fd = create_temp_file( total_size )) == -1) return 0;
    if (!(file = create_file_for_fd( shared_fd, FILE_GENERIC_READ|FILE_GENERIC_WRITE, 0 ))) return 0;

    if (!(buffer = malloc( max_size ))) goto error;

    /* copy the shared sections data into the temp file */

    shared_pos = 0;
    for (i = 0; i < nb_sec; i++)
    {
        if (!(sec[i].Characteristics & IMAGE_SCN_MEM_SHARED)) continue;
        if (!(sec[i].Characteristics & IMAGE_SCN_MEM_WRITE)) continue;
        get_section_sizes( &sec[i], align_mask, &map_size, &read_pos, &file_size );
        write_pos = shared_pos;
        shared_pos += map_size;
        if (!sec[i].PointerToRawData || !file_size) continue;
        toread = file_size;
        while (toread)
        {
            long res = pread( fd, buffer + file_size - toread, toread, read_pos );
            if (!res && toread < 0x200)  /* partial sector at EOF is not an error */
            {
                file_size -= toread;
                break;
            }
            if (res <= 0) goto error;
            toread -= res;
            read_pos += res;
        }
        if (pwrite( shared_fd, buffer, file_size, write_pos ) != file_size) goto error;
    }

    if (!(shared = alloc_object( &shared_map_ops ))) goto error;
    shared->fd = (struct fd *)grab_object( mapping->fd );
    shared->file = file;
    list_add_head( &shared_map_list, &shared->entry );
    mapping->shared = shared;
    free( buffer );
    return 1;

 error:
    release_object( file );
    free( buffer );
    return 0;
}

/* load a data directory header from its section */
static int load_data_dir( void *dir, size_t dir_size, size_t va, size_t size, size_t align_mask,
                          int unix_fd, IMAGE_SECTION_HEADER *sec, unsigned int nb_sec )
{
    size_t map_size, file_size;
    off_t file_start;
    unsigned int i;

    if (!va || !size) return 0;

    for (i = 0; i < nb_sec; i++)
    {
        if (va < sec[i].VirtualAddress) continue;
        if (sec[i].Misc.VirtualSize && va - sec[i].VirtualAddress >= sec[i].Misc.VirtualSize) continue;
        get_section_sizes( &sec[i], align_mask, &map_size, &file_start, &file_size );
        if (size >= map_size) continue;
        if (va - sec[i].VirtualAddress >= map_size - size) continue;
        if (size > dir_size) size = dir_size;
        if (size > file_size) size = file_size;
        return pread( unix_fd, dir, size, file_start + va - sec[i].VirtualAddress );
    }
    return 0;
}

/* load EXPORT_DIRECTORY.Name from its section */
static int load_export_name( char **ret_buf, IMAGE_DATA_DIRECTORY *data, size_t align_mask,
                             int unix_fd, IMAGE_SECTION_HEADER *sec, unsigned int nb_sec )
{
    char *end, buffer[1024];
    IMAGE_EXPORT_DIRECTORY exp;
    size_t va = data->VirtualAddress, size = data->Size;
    int ret = load_data_dir( &exp, sizeof(exp), va, size, align_mask, unix_fd, sec, nb_sec );

    if (ret != sizeof(exp)) return 0;
    if (!exp.Name || exp.Name <= va || exp.Name >= va + size) return 0;
    size -= exp.Name - va;
    va = exp.Name;
    ret = load_data_dir( buffer, sizeof(buffer), va, size, align_mask, unix_fd, sec, nb_sec );
    if (ret <= 0) return 0;
    if (!(end = memchr( buffer, 0, ret ))) return 0;
    if (!(*ret_buf = memdup( buffer, end - buffer ))) return 0;
    return end - buffer;
}

/* find a resource entry by id */
static size_t find_resource_id( const IMAGE_RESOURCE_DIRECTORY_ENTRY *entries, unsigned int count,
                                unsigned int id, int want_dir )
{
    for (unsigned int i = 0; i < count; i++)
        if (entries[i].Id == id && !entries[i].DataIsDirectory == !want_dir)
            return entries[i].OffsetToDirectory;
    return 0;
}

/* find a resource entry in a directory */
static size_t find_resource_entry( unsigned int id, IMAGE_DATA_DIRECTORY *data,
                                   size_t offset, size_t align_mask, int unix_fd,
                                   IMAGE_SECTION_HEADER *sec, unsigned int nb_sec )
{
    IMAGE_RESOURCE_DIRECTORY_ENTRY *entries;
    IMAGE_RESOURCE_DIRECTORY res;
    size_t size;
    int ret;

    if (offset >= data->Size) return 0;
    ret = load_data_dir( &res, sizeof(res), data->VirtualAddress + offset, data->Size - offset,
                         align_mask, unix_fd, sec, nb_sec );
    if (ret != sizeof(res)) return 0;
    offset += ret + res.NumberOfNamedEntries * sizeof(*entries);
    if (offset >= data->Size) return 0;
    size = res.NumberOfIdEntries * sizeof(*entries);
    if (!(entries = malloc( size ))) return 0;
    ret = load_data_dir( entries, size, data->VirtualAddress + offset, data->Size - offset,
                         align_mask, unix_fd, sec, nb_sec );
    offset = 0;
    if (ret >= sizeof(*entries))
    {
        unsigned int count = ret / sizeof(*entries);
        if (!id)  /* try various languages */
        {
            if (!(offset = find_resource_id( entries, count, 0x0409, 0 )) &&
                !(offset = find_resource_id( entries, count, 0x0000, 0 )) &&
                !entries[0].DataIsDirectory)
                offset = entries[0].OffsetToData;
        }
        else offset = find_resource_id( entries, count, id, 1 );
    }
    free( entries );
    return offset;
}

/* load the version resource */
static int load_version_resource( void **ret_buf, IMAGE_DATA_DIRECTORY *data, size_t align_mask,
                                  int unix_fd, IMAGE_SECTION_HEADER *sec, unsigned int nb_sec )
{
    IMAGE_RESOURCE_DATA_ENTRY entry;
    size_t offset;
    int ret;

    if (!(offset = find_resource_entry( RT_VERSION, data, 0, align_mask, unix_fd, sec, nb_sec ))) return 0;
    if (!(offset = find_resource_entry( 1, data, offset, align_mask, unix_fd, sec, nb_sec ))) return 0;
    if (!(offset = find_resource_entry( 0, data, offset, align_mask, unix_fd, sec, nb_sec ))) return 0;
    if (offset >= data->Size) return 0;
    ret = load_data_dir( &entry, sizeof(entry), data->VirtualAddress + offset, data->Size - offset,
                         align_mask, unix_fd, sec, nb_sec );
    if (ret != sizeof(entry)) return 0;
    if (!(*ret_buf = malloc( entry.Size + 3 ))) return 0;
    if ((ret = load_data_dir( *ret_buf, entry.Size, entry.OffsetToData, entry.Size,
                              align_mask, unix_fd, sec, nb_sec )) > 0)
    {
        if (ret % 4) memset( (char *)*ret_buf + ret, 0, 4 - ret % 4 );
        return (ret + 3) & ~3;
    }
    free( *ret_buf );
    *ret_buf = NULL;
    return 0;
}

/* load the CLR header from its section */
static int load_clr_header( IMAGE_COR20_HEADER *hdr, IMAGE_DATA_DIRECTORY *data, size_t align_mask,
                            int unix_fd, IMAGE_SECTION_HEADER *sec, unsigned int nb_sec )
{
    int ret = load_data_dir( hdr, sizeof(*hdr), data->VirtualAddress, data->Size,
                             align_mask, unix_fd, sec, nb_sec );

    if (ret <= 0) return 0;
    if (ret < sizeof(*hdr)) memset( (char *)hdr + ret, 0, sizeof(*hdr) - ret );
    return (hdr->MajorRuntimeVersion > COR_VERSION_MAJOR_V2 ||
            (hdr->MajorRuntimeVersion == COR_VERSION_MAJOR_V2 &&
             hdr->MinorRuntimeVersion >= COR_VERSION_MINOR));
}

/* load the LOAD_CONFIG header from its section */
static int load_cfg_header( IMAGE_LOAD_CONFIG_DIRECTORY64 *cfg, IMAGE_DATA_DIRECTORY *data, size_t align_mask,
                            int unix_fd, IMAGE_SECTION_HEADER *sec, unsigned int nb_sec )
{
    unsigned int cfg_size;
    int ret = load_data_dir( cfg, sizeof(*cfg), data->VirtualAddress, data->Size,
                             align_mask, unix_fd, sec, nb_sec );

    if (ret <= 0) return 0;
    cfg_size = ret;
    if (cfg_size < offsetof( IMAGE_LOAD_CONFIG_DIRECTORY64, Size ) + sizeof(cfg_size)) return 0;
    if (cfg_size > cfg->Size) cfg_size = cfg->Size;
    if (cfg_size < sizeof(*cfg)) memset( (char *)cfg + cfg_size, 0, sizeof(*cfg) - cfg_size );
    return 1;
}

/* Madeira ilonly-machine: an IL-only PE32 .NET image without
 * COMIMAGE_FLAGS_32BITREQUIRED (AnyCPU) is "native ready": upstream runs it as a
 * process of the NATIVE machine, here ARM64 (map_image_view and the ios child
 * bring-up read the flag). A native ARM64 process loads its .NET host, mscoree.dll,
 * from the aarch64 set, and that set has none (Wine Mono has no ARM64 build; the
 * arm64ec set's and the i386 set's mscoree.dll belong to other machines), so such an
 * image ended with "mscoree.dll not found, IL-only binary ... cannot be loaded",
 * c000007b. Without the flag the image keeps its own machine, i386, and runs as a
 * WoW64 process with the i386 mscoree.dll and Wine Mono, as 32BITREQUIRED .NET
 * programs already do. The flag is withheld only while the native set has no
 * mscoree.dll, so a set that gets one runs AnyCPU images natively again.
 * MADEIRA_ILONLY_WOW64=0 (env or madeira.cfg env. line) restores upstream's flag. */

/* Kill switch, read once: 0 turns the check off. */
static int ios_ilonly_wow64_enabled( void )
{
    static int enabled = -1;

    if (enabled < 0)
    {
        char buf[16];
        const char *v = madeira_cfg_get( "env.MADEIRA_ILONLY_WOW64", buf, sizeof(buf) ) ? buf
                        : getenv( "MADEIRA_ILONLY_WOW64" );
        enabled = !(v && !strcmp( v, "0" ));
    }
    return enabled;
}

/* Can the native machine run an IL-only image: is there an mscoree.dll in its set under
 * one of the WINEDLLPATH directories? 1 when it cannot be told (no path, a native machine
 * other than ARM64), which is upstream's answer. */
static int ios_native_has_mscoree( const char *dll_path, unsigned short native )
{
    char *copy, *tok, *save = NULL, file[1024];
    int found = 0;

    if (native != IMAGE_FILE_MACHINE_ARM64 || !dll_path || !*dll_path) return 1;
    if (!(copy = strdup( dll_path ))) return 1;
    for (tok = strtok_r( copy, ":", &save ); tok && !found; tok = strtok_r( NULL, ":", &save ))
        found = snprintf( file, sizeof(file), "%s/aarch64-windows/mscoree.dll", tok ) < (int)sizeof(file) &&
                access( file, R_OK ) == 0;
    free( copy );
    return found;
}

/* The image flags of an IL-only PE32 image (COMIMAGE_FLAGS_ILONLY seen): upstream's three,
 * ComPlusNativeReady only while the native machine can run it. */
static unsigned int ios_ilonly_image_flags( DWORD clr_flags, int native_runs_ilonly )
{
    unsigned int flags = IMAGE_FLAGS_ComPlusILOnly;

    if (!(clr_flags & COMIMAGE_FLAGS_32BITREQUIRED) && native_runs_ilonly)
        flags |= IMAGE_FLAGS_ComPlusNativeReady;
    if (clr_flags & COMIMAGE_FLAGS_32BITPREFERRED)
        flags |= IMAGE_FLAGS_ComPlusPrefer32bit;
    return flags;
}

/* The first few times the flag is withheld, with the image's CLR flags (the log never had them). */
static void ios_ilonly_say( DWORD clr_flags, unsigned short machine )
{
    static int said;

    if (said++ < 6)
        fprintf( stderr, "[ilonly-machine] an IL-only PE32 image (CLR flags=%#x, machine=%#x) is not promoted to the "
                 "native machine %#x: its set has no mscoree.dll, so it runs as its own machine (WoW64) "
                 "(MADEIRA_ILONLY_WOW64=0 restores the native promotion)\n",
                 (unsigned int)clr_flags, (unsigned int)machine, (unsigned int)native_machine );
}

/* retrieve the mapping parameters for an executable (PE) image */
static unsigned int get_image_params( struct mapping *mapping, file_pos_t file_size, int unix_fd )
{
    static const char builtin_signature[] = "Wine builtin DLL";
    static const char fakedll_signature[] = "Wine placeholder DLL";

    IMAGE_COR20_HEADER clr;
    IMAGE_SECTION_HEADER *sec;
    struct
    {
        IMAGE_DOS_HEADER dos;
        char buffer[32];
    } mz;
    struct
    {
        DWORD Signature;
        IMAGE_FILE_HEADER FileHeader;
        union
        {
            IMAGE_OPTIONAL_HEADER32 hdr32;
            IMAGE_OPTIONAL_HEADER64 hdr64;
        } opt;
    } nt;
    union
    {
        IMAGE_LOAD_CONFIG_DIRECTORY32 cfg32;
        IMAGE_LOAD_CONFIG_DIRECTORY64 cfg64;
    } cfg;
    off_t pos;
    int size;
    IMAGE_DATA_DIRECTORY *data_dirs, *exp_dir, *res_dir, *cfg_dir, *clr_dir, *rel_dir;
    size_t mz_size, align_mask;
    unsigned int i, ret, nb_data_dirs;

    /* load the headers */

    if (!file_size) return STATUS_INVALID_FILE_FOR_SECTION;
    size = pread( unix_fd, &mz, sizeof(mz), 0 );
    if (size < sizeof(mz.dos)) return STATUS_INVALID_IMAGE_NOT_MZ;
    if (mz.dos.e_magic != IMAGE_DOS_SIGNATURE) return STATUS_INVALID_IMAGE_NOT_MZ;
    mz_size = size;
    pos = (unsigned int)mz.dos.e_lfanew;
    if (pos >= RTL_IMAGE_MAX_DOS_HEADER) return STATUS_INVALID_IMAGE_PROTECT;

    size = pread( unix_fd, &nt, sizeof(nt), pos );
    if (size < (int)(sizeof(nt.Signature) + sizeof(nt.FileHeader))) return STATUS_INVALID_IMAGE_PROTECT;
    if (size < sizeof(nt)) memset( (char *)&nt + size, 0, sizeof(nt) - size );
    if (nt.Signature != IMAGE_NT_SIGNATURE)
    {
        IMAGE_OS2_HEADER *os2 = (IMAGE_OS2_HEADER *)&nt;
        if (os2->ne_magic != IMAGE_OS2_SIGNATURE) return STATUS_INVALID_IMAGE_PROTECT;
        if (os2->ne_exetyp == 2) return STATUS_INVALID_IMAGE_WIN_16;
        if (os2->ne_exetyp == 5) return STATUS_INVALID_IMAGE_PROTECT;
        return STATUS_INVALID_IMAGE_NE_FORMAT;
    }

    switch (nt.opt.hdr32.Magic)
    {
    case IMAGE_NT_OPTIONAL_HDR32_MAGIC:
        if (!is_machine_32bit( nt.FileHeader.Machine )) return STATUS_INVALID_IMAGE_FORMAT;
        if (!is_machine_supported( nt.FileHeader.Machine )) return STATUS_INVALID_IMAGE_FORMAT;

        if (nt.FileHeader.Machine != IMAGE_FILE_MACHINE_I386)  /* non-x86 platforms are more strict */
        {
            if (nt.opt.hdr32.SectionAlignment & page_mask)
                return STATUS_INVALID_IMAGE_FORMAT;
            if (!(nt.opt.hdr32.DllCharacteristics & IMAGE_DLLCHARACTERISTICS_NX_COMPAT))
                return STATUS_INVALID_IMAGE_FORMAT;
            if (!(nt.opt.hdr32.DllCharacteristics & IMAGE_DLLCHARACTERISTICS_DYNAMIC_BASE))
                return STATUS_INVALID_IMAGE_FORMAT;
        }
        mapping->image.base            = nt.opt.hdr32.ImageBase;
        mapping->image.entry_point     = nt.opt.hdr32.AddressOfEntryPoint;
        mapping->image.map_size        = nt.opt.hdr32.SizeOfImage;
        mapping->image.alignment       = nt.opt.hdr32.SectionAlignment;
        mapping->image.stack_size      = nt.opt.hdr32.SizeOfStackReserve;
        mapping->image.stack_commit    = nt.opt.hdr32.SizeOfStackCommit;
        mapping->image.subsystem       = nt.opt.hdr32.Subsystem;
        mapping->image.subsystem_minor = nt.opt.hdr32.MinorSubsystemVersion;
        mapping->image.subsystem_major = nt.opt.hdr32.MajorSubsystemVersion;
        mapping->image.osversion_minor = nt.opt.hdr32.MinorOperatingSystemVersion;
        mapping->image.osversion_major = nt.opt.hdr32.MajorOperatingSystemVersion;
        mapping->image.dll_charact     = nt.opt.hdr32.DllCharacteristics;
        mapping->image.contains_code   = (nt.opt.hdr32.SizeOfCode ||
                                          nt.opt.hdr32.AddressOfEntryPoint ||
                                          nt.opt.hdr32.SectionAlignment & page_mask);
        mapping->image.header_size     = nt.opt.hdr32.SizeOfHeaders;
        mapping->image.checksum        = nt.opt.hdr32.CheckSum;
        nb_data_dirs                   = nt.opt.hdr32.NumberOfRvaAndSizes;
        data_dirs                      = nt.opt.hdr32.DataDirectory;
        break;

    case IMAGE_NT_OPTIONAL_HDR64_MAGIC:
        if (!is_machine_64bit( native_machine )) return STATUS_INVALID_IMAGE_WIN_64;
        if (!is_machine_64bit( nt.FileHeader.Machine )) return STATUS_INVALID_IMAGE_FORMAT;
        if (!is_machine_supported( nt.FileHeader.Machine )) return STATUS_INVALID_IMAGE_FORMAT;

        if (nt.FileHeader.Machine != IMAGE_FILE_MACHINE_AMD64)  /* non-x86 platforms are more strict */
        {
            if (nt.opt.hdr64.SectionAlignment & page_mask)
                return STATUS_INVALID_IMAGE_FORMAT;
            if (!(nt.opt.hdr64.DllCharacteristics & IMAGE_DLLCHARACTERISTICS_NX_COMPAT))
                return STATUS_INVALID_IMAGE_FORMAT;
            if (!(nt.opt.hdr64.DllCharacteristics & IMAGE_DLLCHARACTERISTICS_DYNAMIC_BASE))
                return STATUS_INVALID_IMAGE_FORMAT;
        }
        mapping->image.base            = nt.opt.hdr64.ImageBase;
        mapping->image.entry_point     = nt.opt.hdr64.AddressOfEntryPoint;
        mapping->image.map_size        = nt.opt.hdr64.SizeOfImage;
        mapping->image.alignment       = nt.opt.hdr64.SectionAlignment;
        mapping->image.stack_size      = nt.opt.hdr64.SizeOfStackReserve;
        mapping->image.stack_commit    = nt.opt.hdr64.SizeOfStackCommit;
        mapping->image.subsystem       = nt.opt.hdr64.Subsystem;
        mapping->image.subsystem_minor = nt.opt.hdr64.MinorSubsystemVersion;
        mapping->image.subsystem_major = nt.opt.hdr64.MajorSubsystemVersion;
        mapping->image.osversion_minor = nt.opt.hdr64.MinorOperatingSystemVersion;
        mapping->image.osversion_major = nt.opt.hdr64.MajorOperatingSystemVersion;
        mapping->image.dll_charact     = nt.opt.hdr64.DllCharacteristics;
        mapping->image.contains_code   = (nt.opt.hdr64.SizeOfCode ||
                                          nt.opt.hdr64.AddressOfEntryPoint ||
                                          nt.opt.hdr64.SectionAlignment & page_mask);
        mapping->image.header_size     = nt.opt.hdr64.SizeOfHeaders;
        mapping->image.checksum        = nt.opt.hdr64.CheckSum;
        nb_data_dirs                   = nt.opt.hdr64.NumberOfRvaAndSizes;
        data_dirs                      = nt.opt.hdr64.DataDirectory;
        break;

    default:
        return STATUS_INVALID_IMAGE_FORMAT;
    }

#define GET_DATA_DIR(dir) \
    (dir < nb_data_dirs && data_dirs[dir].VirtualAddress && data_dirs[dir].Size ? &data_dirs[dir] : NULL)

    exp_dir = GET_DATA_DIR( IMAGE_DIRECTORY_ENTRY_EXPORT );
    res_dir = GET_DATA_DIR( IMAGE_DIRECTORY_ENTRY_RESOURCE );
    cfg_dir = GET_DATA_DIR( IMAGE_DIRECTORY_ENTRY_LOAD_CONFIG );
    clr_dir = GET_DATA_DIR( IMAGE_DIRECTORY_ENTRY_COM_DESCRIPTOR );
    rel_dir = GET_DATA_DIR( IMAGE_DIRECTORY_ENTRY_BASERELOC );
#undef GET_DATA_DIR

    mapping->image.is_hybrid     = 0;
    mapping->image.padding       = 0;
    mapping->image.map_addr      = get_fd_map_address( mapping->fd );
    mapping->image.image_charact = nt.FileHeader.Characteristics;
    mapping->image.machine       = nt.FileHeader.Machine;
    mapping->image.dbg_offset    = nt.FileHeader.PointerToSymbolTable;
    mapping->image.dbg_size      = nt.FileHeader.NumberOfSymbols;
    mapping->image.zerobits      = 0; /* FIXME */
    mapping->image.file_size     = file_size;
    mapping->image.image_flags   = 0;
    mapping->image.loader_flags  = !!clr_dir;
    mapping->image.wine_builtin  = (mz_size == sizeof(mz) &&
                                    !memcmp( mz.buffer, builtin_signature, sizeof(builtin_signature) ));
    mapping->image.wine_fakedll  = (mz_size == sizeof(mz) &&
                                    !memcmp( mz.buffer, fakedll_signature, sizeof(fakedll_signature) ));

    if (mapping->image.alignment & page_mask)
        mapping->image.image_flags |= IMAGE_FLAGS_ImageMappedFlat;
    else if ((mapping->image.dll_charact & IMAGE_DLLCHARACTERISTICS_DYNAMIC_BASE) &&
             !(mapping->image.image_charact & IMAGE_FILE_RELOCS_STRIPPED) &&
             (rel_dir || mapping->image.contains_code) && !clr_dir)
        mapping->image.image_flags |= IMAGE_FLAGS_ImageDynamicallyRelocated;
    /* ml936: an image whose preferred base is below PE_LOW_BASE_FLOOR can never
     * be mapped there -- for it the choice is not "preferred base or relocated",
     * it is "relocated or cannot load at all". Gate on rel_dir (11.22: directory presence alone), NOT on RELOCS_STRIPPED:
     * RELOCS_STRIPPED images are exactly the interesting case, and moving one
     * leaves its uncovered absolute addresses pointing at the preferred base.
     * That is deliberate and it is SAFE, because ml938 registers the vacated
     * range as a sub-floor window and services accesses to it against this
     * mapping -- fixups that were applied resolve high, the rest resolve through
     * the window, and both reach the same bytes. Without ml938 this branch
     * would be producing a half-relocated image; with it, the image is whole. */
    /* A 32-bit (WoW64) process maps a PE32 image at its preferred base inside
     * its own 4 GB guest window, so a base below the floor is mappable there and
     * must not be forced through the session-wide sub-floor relocation, which
     * would let two 32-bit processes re-point each other's images.  Sections
     * created by 64-bit processes keep the upstream rule. */
    else if (rel_dir && mapping->image.base && mapping->image.base < PE_LOW_BASE_FLOOR &&
             !(nt.opt.hdr32.Magic == IMAGE_NT_OPTIONAL_HDR32_MAGIC &&
               current && ios_process_is_wow64( current->process )))
    {
        fprintf( stderr, "ml936: image base %#llx below the %#llx floor, unmappable here; "
                 "relocating anyway (dynamic_base=%d relocs_stripped=%d) -- ml938 will "
                 "service the vacated range\n",
                 (unsigned long long)mapping->image.base, (unsigned long long)PE_LOW_BASE_FLOOR,
                 !!(mapping->image.dll_charact & IMAGE_DLLCHARACTERISTICS_DYNAMIC_BASE),
                 !!(nt.FileHeader.Characteristics & IMAGE_FILE_RELOCS_STRIPPED) );
        mapping->image.image_flags |= IMAGE_FLAGS_ImageDynamicallyRelocated;
    }

    align_mask = max( mapping->image.alignment - 1, page_mask );
    mapping->image.map_size = round_size( mapping->image.map_size, align_mask );

    /* load the section headers */

    pos += sizeof(nt.Signature) + sizeof(nt.FileHeader) + nt.FileHeader.SizeOfOptionalHeader;
    size = sizeof(*sec) * nt.FileHeader.NumberOfSections;
    if (!mapping->size) mapping->size = mapping->image.map_size;
    else if (mapping->size > mapping->image.map_size) return STATUS_SECTION_TOO_BIG;
    if (pos + size > mapping->image.map_size) return STATUS_INVALID_FILE_FOR_SECTION;
    if (pos + size > mapping->image.header_size) mapping->image.header_size = pos + size;
    if (!(sec = malloc( size ))) return STATUS_NO_MEMORY;
    ret = STATUS_INVALID_FILE_FOR_SECTION;
    if (pread( unix_fd, sec, size, pos ) != size) goto done;

    mapping->image.header_map_size = mapping->image.map_size;
    for (i = 0; i < nt.FileHeader.NumberOfSections; i++)
    {
        mapping->image.header_map_size = min( mapping->image.header_map_size, sec[i].VirtualAddress );
        if (sec[i].Characteristics & IMAGE_SCN_MEM_EXECUTE) mapping->image.contains_code = 1;
    }

    if (mapping->image.wine_builtin || mapping->image.wine_fakedll)
    {
        if (exp_dir) mapping->exp_len = load_export_name( &mapping->exp_name, exp_dir, align_mask,
                                                          unix_fd, sec, nt.FileHeader.NumberOfSections );
    }
    else if (res_dir)
        mapping->ver_len = load_version_resource( &mapping->ver_res, res_dir, align_mask,
                                                  unix_fd, sec, nt.FileHeader.NumberOfSections );

    if (clr_dir &&
        load_clr_header( &clr, clr_dir, align_mask, unix_fd, sec, nt.FileHeader.NumberOfSections ) &&
        (clr.Flags & COMIMAGE_FLAGS_ILONLY))
    {
        mapping->image.image_flags |= IMAGE_FLAGS_ComPlusILOnly;
        if (nt.opt.hdr32.Magic == IMAGE_NT_OPTIONAL_HDR32_MAGIC)
        {
            /* Madeira ilonly-machine: ComPlusNativeReady only while the native machine has an mscoree.dll */
            int native_ilonly = !ios_ilonly_wow64_enabled() ||
                                ios_native_has_mscoree( getenv( "WINEDLLPATH" ), native_machine );
            mapping->image.image_flags |= ios_ilonly_image_flags( clr.Flags, native_ilonly );
            if (!native_ilonly && !(clr.Flags & COMIMAGE_FLAGS_32BITREQUIRED))
                ios_ilonly_say( clr.Flags, nt.FileHeader.Machine );
        }
    }

    if (cfg_dir && load_cfg_header( &cfg.cfg64, cfg_dir, align_mask,
                                    unix_fd, sec, nt.FileHeader.NumberOfSections ))
    {
        if (nt.opt.hdr32.Magic == IMAGE_NT_OPTIONAL_HDR32_MAGIC)
            mapping->image.is_hybrid = !!cfg.cfg32.CHPEMetadataPointer;
        else
            mapping->image.is_hybrid = !!cfg.cfg64.CHPEMetadataPointer;
    }

    if (build_shared_mapping( mapping, align_mask, unix_fd, sec, nt.FileHeader.NumberOfSections ))
        ret = STATUS_SUCCESS;

done:
    free( sec );
    return ret;
}

static struct ranges *create_ranges(void)
{
    struct ranges *ranges = alloc_object( &ranges_ops );

    if (!ranges) return NULL;
    ranges->count = 0;
    ranges->max   = 8;
    if (!(ranges->ranges = mem_alloc( ranges->max * sizeof(*ranges->ranges) )))
    {
        release_object( ranges );
        return NULL;
    }
    return ranges;
}

static unsigned int get_mapping_flags( obj_handle_t handle, unsigned int flags )
{
    switch (flags & (SEC_IMAGE | SEC_RESERVE | SEC_COMMIT | SEC_FILE))
    {
    case SEC_IMAGE:
        if (flags & (SEC_WRITECOMBINE | SEC_LARGE_PAGES)) break;
        if (handle) return SEC_FILE | SEC_IMAGE;
        set_error( STATUS_INVALID_FILE_FOR_SECTION );
        return 0;
    case SEC_COMMIT:
        if (!handle) return flags;
        /* fall through */
    case SEC_RESERVE:
        if (flags & SEC_LARGE_PAGES) break;
        if (handle) return SEC_FILE | (flags & (SEC_NOCACHE | SEC_WRITECOMBINE));
        return flags;
    }
    set_error( STATUS_INVALID_PARAMETER );
    return 0;
}

static bool mapping_init( struct object *obj, const void *init_data )
{
    struct mapping *mapping = (struct mapping *)obj;
    const struct mapping_init_data *data = init_data;
    int unix_fd;
    struct stat st;

    mapping->size        = data->size;
    mapping->flags       = data->flags;
    mapping->fd          = NULL;
    mapping->shared      = NULL;
    mapping->committed   = NULL;
    mapping->exp_name    = NULL;
    mapping->ver_res     = NULL;
    mapping->exp_len     = 0;
    mapping->ver_len     = 0;

    if (data->fd)
    {
        const unsigned int sharing = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
        unsigned int mapping_access = FILE_MAPPING_ACCESS;

        /* file sharing rules for mappings are different so we use magic the access rights */
        if (data->flags & SEC_IMAGE) mapping_access |= FILE_MAPPING_IMAGE;
        else if (data->file_access & FILE_WRITE_DATA) mapping_access |= FILE_MAPPING_WRITE;

        if (!(mapping->fd = get_fd_object_for_mapping( data->fd, mapping_access, sharing )))
        {
            mapping->fd = dup_fd_object( data->fd, mapping_access, sharing, FILE_SYNCHRONOUS_IO_NONALERT );
            if (mapping->fd) set_fd_user( mapping->fd, &mapping_fd_ops, NULL );
        }
        if (!mapping->fd) return false;

        if ((unix_fd = get_unix_fd( mapping->fd )) == -1) goto error;
        if (fstat( unix_fd, &st ) == -1)
        {
            file_set_error();
            goto error;
        }
        if (data->flags & SEC_IMAGE)
        {
            unsigned int err;
            /* Madeira: an x64 LuaJIT that needs memory below 2 GB is mapped from
             * the bundled GC64 build instead (luajit_compat.c). */
            int compat_fd = madeira_luajit_compat_fd( unix_fd, st.st_size );
            if (compat_fd != -1)
            {
                struct stat compat_st;
                struct fd *compat = create_anonymous_fd( &mapping_fd_ops, compat_fd, &mapping->obj,
                                                         FILE_SYNCHRONOUS_IO_NONALERT );
                if (compat && fstat( compat_fd, &compat_st ) != -1)
                {
                    release_object( mapping->fd );
                    mapping->fd = compat;
                    unix_fd = compat_fd;
                    st = compat_st;
                }
                else if (compat) release_object( compat );
            }
            err = get_image_params( mapping, st.st_size, unix_fd );
            if (!err) return true;
            set_error( err );
            goto error;
        }
        if (!mapping->size)
        {
            if (!(mapping->size = st.st_size))
            {
                set_error( STATUS_MAPPED_FILE_SIZE_ZERO );
                goto error;
            }
        }
        else if (st.st_size < mapping->size)
        {
            if (!(data->file_access & FILE_WRITE_DATA) || mapping->size >> 54 /* ntfs limit */)
            {
                set_error( STATUS_SECTION_TOO_BIG );
                goto error;
            }
            if (!grow_file( unix_fd, mapping->size )) goto error;
        }
    }
    else  /* Anonymous mapping (no associated file) */
    {
        if (!mapping->size)
        {
            set_error( STATUS_INVALID_PARAMETER );
            return false;
        }
        if ((data->flags & SEC_RESERVE) && !(mapping->committed = create_ranges())) return false;
        mapping->size = round_size( mapping->size, page_mask );
        if ((unix_fd = create_temp_file( mapping->size )) == -1) goto error;
        if (!(mapping->fd = create_anonymous_fd( &mapping_fd_ops, unix_fd, &mapping->obj,
                                                 FILE_SYNCHRONOUS_IO_NONALERT ))) goto error;
        /* ml571: caching RESTORED. The ml570 A/B test disabled this to prove the
         * stale-fd theory — [map-eof] went from 2-every-run to 0 and the Steam
         * login page rendered correctly for the first time. The cache itself was
         * never the problem; its KEYING was (thread-local for a per-process
         * object). server_ios.c is now PEB-keyed, so caching is safe again and we
         * get the server round-trip back. */
        allow_fd_caching( mapping->fd );
    }
    return true;

 error:
    if (mapping->fd) release_object( mapping->fd );
    if (mapping->committed) release_object( mapping->committed );
    if (mapping->shared) release_object( mapping->shared );
    return false;
}

/* create a read-only file mapping for the specified fd */
struct mapping *create_fd_mapping( struct object *root, struct unicode_str name,
                                   struct fd *fd, unsigned int attr, const struct security_descriptor *sd )
{
    struct mapping_init_data data = { .fd = fd, .flags = SEC_FILE, .file_access = FILE_READ_DATA };
    struct object_params params = { .ops = &mapping_ops, .root = root, .name = name,
                                    .attr = attr, .sd = sd, .init_data = &data };

    return create_named_object( &params );
}

static struct mapping *get_mapping_obj( struct process *process, obj_handle_t handle, unsigned int access )
{
    struct mapping *ret = (struct mapping *)get_handle_obj( process, handle, access, &mapping_ops );
    if (!ret) ws_log("[srv-map] get_mapping_obj FAILED pid=%04x handle=%04x access=%08x err=%08x\n",
                     process->id, handle, access, get_error());
    return ret;
}

/* open a new file for the file descriptor backing the view */
struct file *get_view_file( const struct memory_view *view, unsigned int access, unsigned int sharing )
{
    if (!view->fd) return NULL;
    return create_file_for_fd_obj( view->fd, access, sharing );
}

/* get the image info for a SEC_IMAGE mapped view */
const struct pe_image_info *get_view_image_info( const struct memory_view *view, client_ptr_t *base )
{
    if (!(view->flags & SEC_IMAGE)) return NULL;
    *base = view->base;
    return &view->image;
}

/* get the file name for a mapped view */
int get_view_nt_name( const struct memory_view *view, struct unicode_str *name )
{
    if (view->namelen)  /* .so builtin */
    {
        name->str = view->name;
        name->len = view->namelen;
        return 1;
    }
    if (!view->fd) return 0;
    *name = get_nt_name( view->fd );
    return 1;
}

/* generate all startup events of a given process */
void generate_startup_debug_events( struct process *process )
{
    struct memory_view *view;
    struct list *ptr = list_head( &process->views );
    struct thread *thread, *first_thread = get_process_first_thread( process );

    if (!ptr) return;
    view = LIST_ENTRY( ptr, struct memory_view, entry );
    generate_debug_event( first_thread, DbgCreateProcessStateChange, view );

    /* generate ntdll.dll load event */
    while (ptr && (ptr = list_next( &process->views, ptr )))
    {
        view = LIST_ENTRY( ptr, struct memory_view, entry );
        if (generate_dll_event( first_thread, DbgLoadDllStateChange, view )) break;
    }

    /* generate creation events */
    LIST_FOR_EACH_ENTRY( thread, &process->thread_list, struct thread, proc_entry )
    {
        if (thread->is_system) continue;
        if (thread != first_thread) generate_debug_event( thread, DbgCreateThreadStateChange, NULL );
    }

    /* generate dll events (in loading order) */
    while (ptr && (ptr = list_next( &process->views, ptr )))
    {
        view = LIST_ENTRY( ptr, struct memory_view, entry );
        generate_dll_event( first_thread, DbgLoadDllStateChange, view );
    }
}

static void mapping_dump( struct object *obj, int verbose )
{
    struct mapping *mapping = (struct mapping *)obj;
    assert( obj->ops == &mapping_ops );
    fprintf( stderr, "Mapping size=%08x%08x flags=%08x fd=%p shared=%p\n",
             (unsigned int)(mapping->size >> 32), (unsigned int)mapping->size,
             mapping->flags, mapping->fd, mapping->shared );
}

static struct fd *mapping_get_fd( struct object *obj )
{
    struct mapping *mapping = (struct mapping *)obj;
    return (struct fd *)grab_object( mapping->fd );
}

static void mapping_destroy( struct object *obj )
{
    struct mapping *mapping = (struct mapping *)obj;
    assert( obj->ops == &mapping_ops );
    if (mapping->fd) release_object( mapping->fd );
    if (mapping->committed) release_object( mapping->committed );
    if (mapping->shared) release_object( mapping->shared );
    free( mapping->exp_name );
    free( mapping->ver_res );
}

static enum server_fd_type mapping_get_fd_type( struct fd *fd )
{
    return FD_TYPE_FILE;
}

/* assign a mapping address to an exe image mapping */
static client_ptr_t assign_exe_map_address( struct mapping *mapping )
{
    client_ptr_t start, end;
    mem_size_t size = round_size( mapping->size, granularity_mask );

    if (mapping->image.base >> 32)
    {
        start = 0x7ff600000000;
        end   = 0x7ff800000000;
        if (size >= end - start) return 0;
        end -= size;
    }
    else if (mapping->image.base >> 28)
    {
        start = 0x10000000;
        end   = 0x20000000;
    }
    else
    {
        start = is_machine_64bit( mapping->image.machine ) ? 0x10000 : 0x110000;
        end   = 0x01000000;
    }
    start += ((client_ptr_t)map_random() << 16) % (end - start);
    start &= ~granularity_mask;
    set_fd_map_address( mapping->fd, start, 0 );
    return start;
}

/* assign a mapping address to a PE image mapping */
static client_ptr_t assign_map_address( struct mapping *mapping )
{
    unsigned int i;
    client_ptr_t ret;
    struct addr_range *range = (mapping->image.base >> 32) ? &ranges64 : &ranges32;
    mem_size_t size = round_size( mapping->size, granularity_mask );

    if ((ret = get_fd_map_address( mapping->fd ))) return ret;

    if (!(mapping->image.image_charact & IMAGE_FILE_DLL)) return assign_exe_map_address( mapping );

    for (i = 0; i < range->count; i++)
    {
        if (range->free[i].size < size) continue;
        range->free[i].size -= size;
        ret = range->free[i].base + range->free[i].size;
        set_fd_map_address( mapping->fd, ret, size );
        return ret;
    }
    return 0;
}

/* free a PE mapping address range when the last mapping is closed */
void free_map_addr( client_ptr_t base, mem_size_t size )
{
    unsigned int i;
    client_ptr_t end = base + size;
    struct addr_range *range = (base >> 32) ? &ranges64 : &ranges32;

    if (!size) return;  /* exe mapping */

    for (i = 0; i < range->count; i++)
    {
        if (range->free[i].base > end) continue;
        if (range->free[i].base + range->free[i].size < base) break;
        if (range->free[i].base == end)
        {
            if (i + 1 < range->count && range->free[i + 1].base + range->free[i + 1].size == base)
            {
                size += range->free[i].size;
                range->count--;
                memmove( &range->free[i], &range->free[i + 1], (range->count - i) * sizeof(*range->free) );
            }
            else range->free[i].base = base;
        }
        range->free[i].size += size;
        return;
    }

    if (range->count == range->size)
    {
        unsigned int new_size = max( 256, range->size * 2 );
        void *new_free = realloc( range->free, new_size * sizeof(*range->free) );
        if (!new_free) return;
        range->size = new_size;
        range->free = new_free;
    }
    memmove( &range->free[i + 1], &range->free[i], (range->count - i) * sizeof(*range->free) );
    range->free[i].base = base;
    range->free[i].size = size;
    range->count++;
}

size_t get_page_size(void)
{
    return host_page_mask + 1;
}

struct mapping *create_session_mapping( struct object *root, struct unicode_str name,
                                        unsigned int attr, const struct security_descriptor *sd )
{
    size_t size = max( sizeof(*shared_session) + sizeof(object_shm_t) * 512, 0x10000 );
    struct mapping_init_data data = { .size = round_size( size, host_page_mask ), .flags = SEC_COMMIT,
                                      .file_access = FILE_READ_DATA | FILE_WRITE_DATA };
    struct object_params params = { .ops = &mapping_ops, .root = root, .name = name,
                                    .attr = attr, .sd = sd, .init_data = &data };

    return create_named_object( &params );
}

void set_session_mapping( struct mapping *mapping )
{
    int unix_fd = get_unix_fd( mapping->fd );
    size_t size = mapping->size;
    struct session_block *block;
    void *tmp;

    if (!(block = mem_alloc( sizeof(*block) ))) return;
    if ((tmp = mmap( NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, unix_fd, 0 )) == MAP_FAILED)
    {
        free( block );
        return;
    }
#ifdef WINE_IOS
    /* iOS quirk: mmap(PROT_WRITE, MAP_SHARED) on file fd silently grants
     * read-only pages — writes no-op. mprotect re-asserts the perm. */
    if (mprotect( tmp, size, PROT_READ | PROT_WRITE ) == -1)
        ws_log("[ios] set_session_mapping: mprotect RW failed errno=%d", errno);
#endif

    block->data = tmp;
    block->offset = 0;
    block->used_size = sizeof(*shared_session);
    block->block_size = size;

    shared_session = tmp;
    session_mapping = mapping;
    list_add_tail( &session.blocks, &block->entry );
}

static struct session_block *grow_session_mapping( mem_size_t needed )
{
    size_t old_size = session_mapping->size, new_size;
    struct session_block *block;
    int unix_fd;
    void *tmp;

    new_size = max( old_size * 3 / 2, old_size + max( needed, 0x10000 ) );
    new_size = round_size( new_size, host_page_mask );
    assert( new_size > old_size );

    unix_fd = get_unix_fd( session_mapping->fd );
    if (!grow_file( unix_fd, new_size )) return NULL;

    if (!(block = mem_alloc( sizeof(*block) ))) return NULL;
    if ((tmp = mmap( NULL, new_size - old_size, PROT_READ | PROT_WRITE, MAP_SHARED, unix_fd, old_size )) == MAP_FAILED)
    {
        file_set_error();
        free( block );
        return NULL;
    }
#ifdef WINE_IOS
    /* See set_session_mapping comment — iOS-specific mmap PROT_WRITE
     * silently downgraded; mprotect required to make writes visible. */
    if (mprotect( tmp, new_size - old_size, PROT_READ | PROT_WRITE ) == -1) {
        ws_log("[ios] grow_session_mapping: mprotect RW failed errno=%d", errno);
    }
#endif

    block->data = tmp;
    block->offset = old_size;
    block->used_size = 0;
    block->block_size = new_size - old_size;

    session_mapping->size = new_size;
    list_add_tail( &session.blocks, &block->entry );

    return block;
}

static struct session_block *find_free_session_block( mem_size_t size )
{
    struct session_block *block;

    LIST_FOR_EACH_ENTRY( block, &session.blocks, struct session_block, entry )
        if (size < block->block_size && block->used_size < block->block_size - size) return block;

    return grow_session_mapping( size );
}

static struct session_object *find_free_session_object( mem_size_t size )
{
    struct session_object *object;

    LIST_FOR_EACH_ENTRY( object, &session.free_objects, struct session_object, entry )
    {
        if (size == sizeof(*object) && object->size == size) return object;
        if (size > sizeof(*object) && size <= object->size) return object;
    }

    return NULL;
}

volatile void *alloc_shared_object( mem_size_t shm_size )
{
    struct session_object *object;
    mem_size_t size = round_size( sizeof(*object) - sizeof(object_shm_t) + max(shm_size, sizeof(object_shm_t)), 7 );

    if ((object = find_free_session_object( size )))
        list_remove( &object->entry );
    else
    {
        struct session_block *block;

        if (!(block = find_free_session_block( size ))) return NULL;
        object = (struct session_object *)(block->data + block->used_size);
        object->offset = block->offset + (char *)&object->obj - block->data;
        object->size = size;
        block->used_size += size;
    }

    SHARED_WRITE_BEGIN( &object->obj.shm, object_shm_t )
    {
        /* mark the object data as uninitialized */
        mark_block_uninitialized( (void *)shared, shm_size );
        CONTAINING_RECORD( shared, shared_object_t, shm )->id = ++session.last_object_id;
    }
    SHARED_WRITE_END;

    return &object->obj.shm;
}

void free_shared_object( volatile void *object_shm )
{
    struct session_object *object = CONTAINING_RECORD( object_shm, struct session_object, obj.shm );
    mem_size_t shm_size = object->size - sizeof(*object) + sizeof(object_shm_t);

    SHARED_WRITE_BEGIN( &object->obj.shm, object_shm_t )
    {
        mark_block_noaccess( (void *)shared, shm_size );
        CONTAINING_RECORD( shared, shared_object_t, shm )->id = 0;
    }
    SHARED_WRITE_END;

    list_add_tail( &session.free_objects, &object->entry );
}

/* invalidate client caches for a shared object by giving it a new id */
void invalidate_shared_object( volatile void *object_shm )
{
    struct session_object *object = CONTAINING_RECORD( object_shm, struct session_object, obj.shm );

    SHARED_WRITE_BEGIN( &object->obj.shm, object_shm_t )
    {
        CONTAINING_RECORD( shared, shared_object_t, shm )->id = ++session.last_object_id;
    }
    SHARED_WRITE_END;
}

struct obj_locator get_shared_object_locator( volatile void *object_shm )
{
    struct session_object *object = CONTAINING_RECORD( object_shm, struct session_object, obj.shm );
    struct obj_locator locator = {.offset = object->offset, .id = object->obj.id};
    return locator;
}

#ifdef WINE_IOS
/* Defined in fd_ios.c; no shared header carries the iOS-only server helpers. */
extern int  ios_usd_time_enabled( void );
extern void ios_usd_report_alias( void *ptr, size_t size, const char *when );
#endif

struct object *create_user_data_mapping( struct object *root, struct unicode_str name,
                                        unsigned int attr, const struct security_descriptor *sd )
{
    void *ptr;
    struct mapping *mapping;
    struct mapping_init_data data = { .size = sizeof(KUSER_SHARED_DATA), .flags = SEC_COMMIT,
                                      .file_access = FILE_READ_DATA | FILE_WRITE_DATA };
    struct object_params params = { .ops = &mapping_ops, .root = root, .name = name,
                                    .attr = attr, .sd = sd, .init_data = &data };

    if (!(mapping = create_named_object( &params ))) return NULL;
#ifdef WINE_IOS
    /* ml731c: EVERYTHING here is behind MADEIRA_USD_TIME. The previous attempt put
     * only the risky write behind the switch and left the mapping change beside
     * it ungated, so "flag off" was not the old build and there was no clean
     * baseline to compare against. A kill switch that does not restore the prior
     * behaviour exactly is not a kill switch. */
    if (!ios_usd_time_enabled())
    {
        ptr = mmap( NULL, mapping->size, PROT_WRITE, MAP_SHARED, get_unix_fd( mapping->fd ), 0 );
        if (ptr != MAP_FAILED) user_shared_data = ptr;
        return &mapping->obj;
    }

    /* The writable alias must not live inside a band the guest allocator owns.
     * With a NULL hint the kernel handed us 0x7038000000 -- exactly the lower
     * bound of the guest VA scan window -- and the store into it later wedged
     * forever at one instruction after an initial write had already succeeded.
     * An address that starts writable and stops being writable is what a
     * reclaimed or reprotected range looks like, so keep the alias out of that
     * range and say where it landed. */
    {
        static const uintptr_t GUEST_LO = 0x7038000000ull;   /* FEX guest window base */
        static const uintptr_t GUEST_HI = 0x8000000000ull;   /* PA pools + FEX arena above it */
        const uintptr_t hints[] = { 0, 0x200000000ull, 0x300000000ull, 0x400000000ull };
        unsigned h;

        ptr = MAP_FAILED;
        for (h = 0; h < sizeof(hints)/sizeof(hints[0]); h++)
        {
            void *want = (void *)hints[h];
            void *got = mmap( want, mapping->size, PROT_READ | PROT_WRITE, MAP_SHARED,
                              get_unix_fd( mapping->fd ), 0 );
            if (got == MAP_FAILED) continue;
            if ((uintptr_t)got < GUEST_LO || (uintptr_t)got >= GUEST_HI) { ptr = got; break; }
            ws_log("[usd-map] ml731c alias landed at %p inside the guest band, retrying", got);
            munmap( got, mapping->size );
        }
        if (ptr == MAP_FAILED)
        {
            ws_log("[usd-map] ml731c NO alias outside the guest band -- leaving time frozen");
            return &mapping->obj;
        }
        /* iOS quirk set_session_mapping() already guards: mmap(PROT_WRITE,
         * MAP_SHARED) on a file fd can silently yield read-only pages. */
        if (mprotect( ptr, mapping->size, PROT_READ | PROT_WRITE ) == -1)
            ws_log("[usd-map] ml731c mprotect RW failed errno=%d", errno);

        ios_usd_report_alias( ptr, mapping->size, "create" );
    }
#else
    ptr = mmap( NULL, mapping->size, PROT_WRITE, MAP_SHARED, get_unix_fd( mapping->fd ), 0 );
#endif
    if (ptr != MAP_FAILED) user_shared_data = ptr;
#ifdef WINE_IOS
    /* ml1001: PUBLISH ONCE, HERE, BEFORE ANY CLIENT EXISTS.
     *
     * The periodic publication happens on the server's event loop, which does
     * not run until main_loop() is reached; the page is SEC_COMMIT and starts
     * zeroed.  A guest that reads the tick inside that gap gets 0 -- and 0 is
     * not merely a wrong time, it is the value several timer libraries reserve
     * as "unset" (see ios_usd_time_enabled()).  One seeding call closes the
     * window entirely, costs one gettimeofday plus the same stores the loop
     * makes anyway, and runs exactly once. */
    if (ptr != MAP_FAILED && ios_usd_time_enabled()) set_current_time();
#endif
    return &mapping->obj;
}

/* create a file mapping */
/* madeira-bcd: Social Club's overlay hands its UI frames from SocialClubHelper.exe
 * to the game as a BGRA bitmap in named shared memory
 * ("rgsc_window_%u_mem_%x_inst_%u", width*height*4 + 0x8000 bytes, created with
 * CreateFileMappingW by socialclub.dll). Log the first creates/opens of such
 * names so a GTA log shows whether that transport is up. Returns 1 and the
 * ASCII name in `out` when `name` contains "rgsc_". */
static int ws_rgsc_name( const struct unicode_str *name, char *out, size_t cap )
{
    static const char tag[] = "rgsc_";
    size_t n = name->len / sizeof(WCHAR), i, k;

    for (i = 0; i + 5 <= n; i++)
    {
        for (k = 0; k < 5 && name->str[i + k] == (WCHAR)tag[k]; k++);
        if (k < 5) continue;
        for (k = 0; k < n && k + 1 < cap; k++)
            out[k] = (name->str[k] >= 0x20 && name->str[k] < 0x7f) ? (char)name->str[k] : '?';
        out[k] = 0;
        return 1;
    }
    return 0;
}

/* Madeira: [map-name] -- every named section a process creates or opens, and what became of it.
 *
 * A launcher that shares a block of memory with its service by name failed with "Failed to
 * allocate shared memory" when the service never mapped it, and the log held no name, no status
 * and no process for any section: [srv-map] says only that a create failed (no name), an open
 * that failed was not logged at all, and [sc-shm] knows only the overlay's "rgsc_" names.
 *
 *   [map-name] #N create|open "<name, its last 100 characters>" err=XXXXXXXX pid=XXXX tid=XXXX
 *              [size=N flags=XXXXXXXX] handle=XXXX hits=K
 *
 * once per (operation, name, status): the first, 2nd, 4th, 8th and 16th time it happens; 160 lines in
 * all. Names only, no answer changes. err is the status the call ended with (0 for a new section,
 * 40000000 for one that existed, c0000034 for an open of a name that is not there). */
#define WS_MAPNAME_KEYS  160
#define WS_MAPNAME_LINES 160

static struct { unsigned long long key; unsigned int hits; } ws_mapname_tab[WS_MAPNAME_KEYS];
static unsigned int ws_mapname_lines;

/* `str`/`len`: the name as the server has it (UTF-16, `len` in BYTES). Printable ASCII, '?' for the rest; the last
 * `cap - 1` characters when it is longer. Returns the number of characters written. */
static size_t ws_mapname_ascii( const unsigned short *str, size_t len, char *out, size_t cap )
{
    size_t n = len / sizeof(unsigned short), from = 0, i, k = 0;

    if (!cap) return 0;
    if (n > cap - 1) from = n - (cap - 1);
    for (i = from; i < n; i++)
        out[k++] = (str[i] >= 0x20 && str[i] < 0x7f) ? (char)str[i] : '?';
    out[k] = 0;
    return k;
}

/* 1 when this (operation, name, status) is to be printed now; *hits is its count, *line the line number. */
static int ws_mapname_take( const char *op, const char *name, unsigned int err, unsigned int *hits, unsigned int *line )
{
    unsigned long long key = 14695981039346656037ULL;
    unsigned int i, start, n, l;
    const char *c;

    for (c = op; *c; c++) key = (key ^ (unsigned char)*c) * 1099511628211ULL;
    for (c = name; *c; c++) key = (key ^ (unsigned char)*c) * 1099511628211ULL;
    key = (key ^ err) * 1099511628211ULL;
    key |= 1;
    start = (unsigned int)(key % WS_MAPNAME_KEYS);
    for (i = 0; i < WS_MAPNAME_KEYS; i++)
    {
        unsigned int s = (start + i) % WS_MAPNAME_KEYS;
        unsigned long long cur = __atomic_load_n( &ws_mapname_tab[s].key, __ATOMIC_RELAXED );

        if (!cur && __atomic_compare_exchange_n( &ws_mapname_tab[s].key, &cur, key, 0, __ATOMIC_RELAXED,
                                                 __ATOMIC_RELAXED )) cur = key;
        if (cur != key) continue;
        n = __atomic_add_fetch( &ws_mapname_tab[s].hits, 1, __ATOMIC_RELAXED );
        *hits = n;
        if (n > 16 || (n & (n - 1)) != 0) return 0;
        l = __atomic_fetch_add( &ws_mapname_lines, 1, __ATOMIC_RELAXED );
        *line = l + 1;
        return l < WS_MAPNAME_LINES;
    }
    return 0;   /* the table is full of other kinds */
}

static void ws_map_name_log( const char *op, const struct unicode_str *name, unsigned int err,
                             unsigned long long size, unsigned int flags, int has_size, obj_handle_t handle )
{
    char nm[104], extra[48];
    unsigned int hits = 0, line = 0;

    if (!name || !name->len) return;
    ws_mapname_ascii( (const unsigned short *)name->str, name->len, nm, sizeof(nm) );
    if (!ws_mapname_take( op, nm, err, &hits, &line )) return;
    extra[0] = 0;
    if (has_size) snprintf( extra, sizeof(extra), " size=%llu flags=%08x", size, flags );
    ws_log("[map-name] #%u %s \"%s\" err=%08x pid=%04x tid=%04x%s handle=%04x hits=%u\n",
           line, op, nm, err, current->process->id, current->id, extra, (unsigned int)handle, hits);
}

DECL_HANDLER(create_mapping)
{
    struct file *file = NULL;
    struct mapping_init_data data = { .size = req->size, .file_access = req->file_access };
    struct object_params params = { .ops = &mapping_ops, .access = req->access, .init_data = &data };

    if (!get_req_object_attributes( &params )) return;

    if (!(data.flags = get_mapping_flags( req->file_handle, req->flags )))
    {
        if (params.root) release_object( params.root );
        return;
    }
    if (req->file_handle)
    {
        if (!(file = get_file_obj( current->process, req->file_handle, req->file_access )))
        {
            if (params.root) release_object( params.root );
            return;
        }
        data.fd = get_obj_fd( (struct object *)file );
    }

    reply->handle = create_named_obj_handle( current->process, &params );

    if (!reply->handle)
        ws_log("[srv-map] create_mapping FAILED err=%08x flags=%08x size=%llu pid=%04x\n",
               get_error(), req->flags, (unsigned long long)req->size, current->process->id);
    ws_map_name_log( "create", &params.name, get_error(), req->size, req->flags, 1, reply->handle );
    {
        static int rgsc_n;
        char nm[160];
        if (rgsc_n < 32 && ws_rgsc_name( &params.name, nm, sizeof(nm) ))
        {
            rgsc_n++;
            ws_log("[sc-shm] create_mapping \"%s\" size=%llu flags=%08x pid=%04x -> handle=%04x err=%08x\n",
                   nm, (unsigned long long)req->size, req->flags, current->process->id,
                   reply->handle, get_error());
        }
    }

    if (file) release_object( file );
    if (data.fd) release_object( data.fd );
    if (params.root) release_object( params.root );
}

/* open a handle to a mapping */
DECL_HANDLER(open_mapping)
{
    struct unicode_str name = get_req_unicode_str();

    reply->handle = open_object( current->process, req->rootdir, req->access,
                                 &mapping_ops, name, req->attributes );
    ws_map_name_log( "open", &name, get_error(), 0, 0, 0, reply->handle );
    {
        static int rgsc_n;
        char nm[160];
        if (rgsc_n < 32 && ws_rgsc_name( &name, nm, sizeof(nm) ))
        {
            rgsc_n++;
            ws_log("[sc-shm] open_mapping \"%s\" pid=%04x -> handle=%04x err=%08x\n",
                   nm, current->process->id, reply->handle, get_error());
        }
    }
}

/* get a mapping information */
DECL_HANDLER(get_mapping_info)
{
    struct mapping *mapping;

    if (!(mapping = get_mapping_obj( current->process, req->handle, req->access ))) return;

    reply->size    = mapping->size;
    reply->flags   = mapping->flags;

    if (mapping->flags & SEC_IMAGE)
    {
        struct unicode_str name = mapping->fd ? get_nt_name( mapping->fd ) : empty_str;
        data_size_t size;
        void *data;

        size = reply->total = sizeof(struct pe_image_info) + mapping->ver_len + name.len + mapping->exp_len;
        if (size > get_reply_max_size()) size = sizeof(struct pe_image_info) + mapping->ver_len + name.len;
        if (size > get_reply_max_size()) size = sizeof(struct pe_image_info) + mapping->ver_len;
        if (size > get_reply_max_size()) size = sizeof(struct pe_image_info);
        if ((data = set_reply_data_size( size )))
        {
            data = mem_append( data, &mapping->image, min( sizeof(struct pe_image_info), size ));
            if (size >= sizeof(struct pe_image_info) + mapping->ver_len)
            {
                data = mem_append( data, mapping->ver_res, mapping->ver_len );
                reply->ver_len = mapping->ver_len;
            }
            if (size >= sizeof(struct pe_image_info) + mapping->ver_len + name.len)
            {
                data = mem_append( data, name.str, name.len );
                reply->name_len = name.len;
            }
            if (size == reply->total) mem_append( data, mapping->exp_name, mapping->exp_len );
        }
    }

    if (!(req->access & (SECTION_MAP_READ | SECTION_MAP_WRITE)))  /* query only */
    {
        release_object( mapping );
        return;
    }

    if (mapping->shared)
        reply->shared_file = alloc_handle( current->process, mapping->shared->file,
                                           GENERIC_READ|GENERIC_WRITE, 0 );
    release_object( mapping );
}

/* get the address to use to map an image mapping */
DECL_HANDLER(get_image_map_address)
{
    struct mapping *mapping;

    if (!(mapping = get_mapping_obj( current->process, req->handle, SECTION_MAP_READ ))) return;

    if ((mapping->flags & SEC_IMAGE) &&
        (mapping->image.image_flags & IMAGE_FLAGS_ImageDynamicallyRelocated))
    {
        if (!mapping->image.map_addr) mapping->image.map_addr = assign_map_address( mapping );
        reply->addr = mapping->image.map_addr;
    }
    else set_error( STATUS_INVALID_PARAMETER );

    release_object( mapping );
}

/* add a memory view in the current process */
DECL_HANDLER(map_view)
{
    struct mapping *mapping;
    struct memory_view *view;

    if (!is_valid_view_addr( current->process, req->base, req->size ))
    {
        set_error( STATUS_INVALID_PARAMETER );
        return;
    }

    if (!(mapping = get_mapping_obj( current->process, req->mapping, req->access ))) return;

    /* section-view-grow (credit in build/ntdll-unix/virtual_ios.c): the client extended the file to cover a MEM_RESERVE view, so the
     * section's size follows the file. A request that fits the section as recorded is judged as before. */
    if (!(mapping->flags & SEC_IMAGE) && mapping->fd && req->start + req->size >= req->start &&
        req->start + req->size > round_size( mapping->size, page_mask ))
    {
        int unix_fd = get_unix_fd( mapping->fd );
        struct stat st;
        if (unix_fd == -1) clear_error();
        else if (!fstat( unix_fd, &st ) && S_ISREG( st.st_mode ) && (mem_size_t)st.st_size > mapping->size)
            mapping->size = st.st_size;
    }

    if ((mapping->flags & SEC_IMAGE) ||
        req->start >= mapping->size ||
        req->start + req->size < req->start ||
        req->start + req->size > round_size( mapping->size, page_mask ))
    {
        set_error( STATUS_INVALID_PARAMETER );
        goto done;
    }

    if ((view = mem_alloc( sizeof(*view) )))
    {
        view->base      = req->base;
        view->size      = req->size;
        view->start     = req->start;
        view->flags     = mapping->flags;
        view->namelen   = 0;
        view->fd        = !is_fd_removable( mapping->fd ) ? (struct fd *)grab_object( mapping->fd ) : NULL;
        view->committed = mapping->committed ? (struct ranges *)grab_object( mapping->committed ) : NULL;
        view->shared    = NULL;
        add_process_view( current, view );
    }

done:
    release_object( mapping );
}

/* add a memory view for an image mapping in the current process */
DECL_HANDLER(map_image_view)
{
    struct mapping *mapping;
    struct memory_view *view;

    if (!is_valid_view_addr( current->process, req->base, req->size ))
    {
        set_error( STATUS_INVALID_PARAMETER );
        return;
    }

    if (!(mapping = get_mapping_obj( current->process, req->mapping, SECTION_MAP_READ ))) return;

    if (!(mapping->flags & SEC_IMAGE) || req->size > mapping->image.map_size)
    {
        set_error( STATUS_INVALID_PARAMETER );
        goto done;
    }

    if ((view = mem_alloc( sizeof(*view) )))
    {
        view->base      = req->base;
        view->size      = req->size;
        view->flags     = mapping->flags;
        view->start     = 0;
        view->namelen   = 0;
        view->fd        = !is_fd_removable( mapping->fd ) ? (struct fd *)grab_object( mapping->fd ) : NULL;
        view->committed = NULL;
        view->shared    = mapping->shared ? (struct shared_map *)grab_object( mapping->shared ) : NULL;
        view->image     = mapping->image;
        if (add_process_view( current, view ))
        {
            current->entry_point = view->base + req->entry;
            if (view->image.image_flags & IMAGE_FLAGS_ComPlusNativeReady)
                current->process->machine = is_machine_64bit( native_machine )
                    ? IMAGE_FILE_MACHINE_AMD64 : native_machine;
            else
                current->process->machine = req->machine;
        }

        if (view->base != (mapping->image.map_addr ? mapping->image.map_addr : mapping->image.base) + req->offset)
            set_error( STATUS_IMAGE_NOT_AT_BASE );
        if (req->machine != current->process->machine)
        {
            /* on 32-bit, the native 64-bit machine is allowed */
            if (is_machine_64bit( current->process->machine ) || req->machine != native_machine)
            {
                ws_log("[srv-map] map_view mismatch: pid=%04x req_machine=%04x proc_machine=%04x "
                       "startup_state=%d charact=%x image_flags=%x img_machine=%04x",
                       current->process->id, req->machine, current->process->machine,
                       current->process->startup_state, view->image.image_charact,
                       view->image.image_flags, view->image.machine);
                set_error( STATUS_IMAGE_MACHINE_TYPE_MISMATCH );
            }
        }
    }

done:
    release_object( mapping );
}

/* add a memory view for a builtin dll in the current process */
DECL_HANDLER(map_builtin_view)
{
    struct memory_view *view;
    const struct pe_image_info *image = get_req_data();
    data_size_t namelen = get_req_data_size() - sizeof(*image);

    if (get_req_data_size() < sizeof(*image) ||
        (namelen & (sizeof(WCHAR) - 1)) ||
        !is_valid_view_addr( current->process, image->base, image->map_size ))
    {
        set_error( STATUS_INVALID_PARAMETER );
        return;
    }

    if ((view = mem_alloc( sizeof(struct memory_view) + namelen )))
    {
        memset( view, 0, sizeof(*view) );
        view->base    = image->base;
        view->size    = image->map_size;
        view->flags   = SEC_IMAGE;
        view->image   = *image;
        view->namelen = namelen;
        memcpy( view->name, image + 1, namelen );
        if (add_process_view( current, view ))
        {
            current->entry_point = view->base + image->entry_point;
            current->process->machine = image->machine;
        }
    }
}

/* unmap a memory view from the current process */
DECL_HANDLER(unmap_view)
{
    struct memory_view *view = find_mapped_view( current->process, req->base );

    if (!view) return;
    generate_dll_event( current, DbgUnloadDllStateChange, view );
    free_memory_view( view );
}

/* get information about a mapped image view */
DECL_HANDLER(get_image_view_info)
{
    struct process *process;
    struct memory_view *view;

    if (!(process = get_process_from_handle( req->process, PROCESS_QUERY_INFORMATION ))) return;

    if ((view = find_mapped_addr( process, req->addr )) && (view->flags & SEC_IMAGE))
    {
        reply->base = view->base;
        reply->size = view->size;
    }

    release_object( process );
}

/* get a range of committed pages in a file mapping */
DECL_HANDLER(get_mapping_committed_range)
{
    struct memory_view *view = find_mapped_view( current->process, req->base );

    if (view) reply->committed = find_committed_range( view, req->offset, &reply->size );
}

/* add a range to the committed pages in a file mapping */
DECL_HANDLER(add_mapping_committed_range)
{
    struct memory_view *view = find_mapped_view( current->process, req->base );

    if (view) add_committed_range( view, req->offset, req->offset + req->size );
}

/* check if two memory maps are for the same file */
DECL_HANDLER(is_same_mapping)
{
    struct memory_view *view1 = find_mapped_view( current->process, req->base1 );
    struct memory_view *view2 = find_mapped_view( current->process, req->base2 );

    if (!view1 || !view2) return;
    if (!view1->fd || !view2->fd || !(view1->flags & SEC_IMAGE) || !is_same_file_fd( view1->fd, view2->fd ))
        set_error( STATUS_NOT_SAME_DEVICE );
}

/* get the filename of a mapping */
DECL_HANDLER(get_mapping_filename)
{
    struct process *process;
    struct memory_view *view;
    struct unicode_str name;

    if (!(process = get_process_from_handle( req->process, PROCESS_QUERY_INFORMATION ))) return;

    if ((view = find_mapped_addr( process, req->addr )) && get_view_nt_name( view, &name ))
    {
        reply->len = name.len;
        if (name.len > get_reply_max_size()) set_error( STATUS_BUFFER_OVERFLOW );
        else if (!name.len) set_error( STATUS_FILE_INVALID );
        else set_reply_data( name.str, name.len );
    }
    else set_error( STATUS_INVALID_ADDRESS );

    release_object( process );
}

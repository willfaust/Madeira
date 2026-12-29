/*
 * USER input processing, iOS override
 *
 * Copyright 2026 domainus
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

/* Wraps wine/dlls/win32u/input.c (compiled unchanged, NtUserClipCursor renamed
 * upstream_NtUserClipCursor) to answer a repeated ClipCursor without asking the
 * wineserver. GTA V sends up to 10,000 set_cursor requests a second; one that
 * repeats the last ClipCursor changes nothing on the server, which already
 * tells no one about it (queue_ios.c set_clip_rectangle).
 *
 * The server records the last request it applied (../madeira_clip_shm.h); only
 * an exact match is answered here. Everything else, an empty or invalid
 * rectangle included, runs the upstream function. env.MADEIRA_CLIP_CLIENT = 0:
 * the server records nothing, so every call goes to it, as before. */

#define NtUserClipCursor upstream_NtUserClipCursor
#include "../../wine/dlls/win32u/input.c"
#undef NtUserClipCursor

#include "../madeira_clip_shm.h"

/* build/wineserver/queue_ios.c. Not weak on purpose: with a libwineserver.a that
 * does not write the record, the app does not link. */
extern unsigned long ios_clip_client_repeats;

BOOL WINAPI NtUserClipCursor( const RECT *rect )
{
    /* The desktop object this thread's last sent ClipCursor was applied to. The first
     * one is always sent: it creates the thread's message queue, and a new desktop has
     * no record until then. */
    static __thread object_id_t sent_to;

    struct object_lock lock = OBJECT_LOCK_INIT;
    const desktop_shm_t *desktop_shm;
    struct rectangle req;
    BOOL repeats = FALSE, ret;
    NTSTATUS status;

    if (rect)
    {
        RECT raw;
        if (IsRectEmpty( rect )) return upstream_NtUserClipCursor( rect );
        raw = map_rect_virt_to_raw( *rect, get_thread_dpi() );
        req = wine_server_rectangle( raw );
    }

    while ((status = get_shared_desktop( &lock, &desktop_shm )) == STATUS_PENDING)
        repeats = madeira_clip_repeats( desktop_shm, rect ? SET_CURSOR_CLIP : SET_CURSOR_NOCLIP,
                                        rect ? &req : NULL );

    if (!status && repeats && sent_to == lock.id)
    {
        __atomic_fetch_add( &ios_clip_client_repeats, 1, __ATOMIC_RELAXED );
        return TRUE;
    }

    ret = upstream_NtUserClipCursor( rect );
    sent_to = ret && !status ? lock.id : 0;
    return ret;
}

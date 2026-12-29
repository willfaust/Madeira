/* madeira_clip_shm.h -- the last ClipCursor the wineserver applied, readable by win32u.
 *
 * A game that calls ClipCursor on every frame or loop repeats one rectangle.
 * The server finds that nothing changed, but only after a full round trip. This
 * record lets win32u see the same thing in shared memory first.
 *
 * It lives in the unused end of the desktop's shared object: object_shm_t is a
 * union whose largest member is class_shm_t, and desktop_shm_t is about half of
 * it. So no Wine structure grows, no offset moves, and Wine's server_protocol.h
 * is untouched. The object's own sequence lock covers the record.
 *
 * Writer: build/wineserver/queue_ios.c. Reader: build/win32u-unix/input_ios.c.
 * Include it after wine/server_protocol.h. */
#ifndef MADEIRA_CLIP_SHM_H
#define MADEIRA_CLIP_SHM_H

typedef volatile struct
{
    desktop_shm_t        desktop;
    unsigned __int64     monitors;    /* monitor_serial the rectangle was clamped with */
    unsigned int         flags;       /* SET_CURSOR_* of the request, 0: no request may match */
    struct rectangle     req;         /* rectangle asked for (not set for SET_CURSOR_NOCLIP) */
    struct rectangle     clip;        /* cursor.clip it became */
} madeira_clip_shm_t;

_Static_assert( sizeof(madeira_clip_shm_t) <= sizeof(object_shm_t), "the clip record must fit in every shared object" );

static inline int madeira_clip_rect_equal( const volatile struct rectangle *a, const volatile struct rectangle *b )
{
    return a->left == b->left && a->top == b->top && a->right == b->right && a->bottom == b->bottom;
}

/* Server, inside SHARED_WRITE_BEGIN/END, once cursor.clip is set. flags 0 withdraws the record. */
static inline void madeira_clip_publish( desktop_shm_t *desktop, unsigned int flags, const struct rectangle *req )
{
    madeira_clip_shm_t *shm = (madeira_clip_shm_t *)desktop;

    shm->monitors = desktop->monitor_serial;
    shm->flags    = flags;
    if (req) shm->req = *req;
    shm->clip     = desktop->cursor.clip;
}

/* Client, inside the sequence lock's read loop: would the server find nothing to do for this request?
 * Only for the request it applied last, with its clip and the monitors still in place and the cursor
 * inside, so that it would not be moved either. The record holds whatever the memory held before until
 * the first ClipCursor of a desktop object: the caller must have sent one for this object. */
static inline int madeira_clip_repeats( const desktop_shm_t *desktop, unsigned int flags, const struct rectangle *req )
{
    const madeira_clip_shm_t *shm = (const madeira_clip_shm_t *)desktop;

    return shm->flags == flags && shm->monitors == desktop->monitor_serial &&
           (!req || madeira_clip_rect_equal( &shm->req, req )) &&
           madeira_clip_rect_equal( &shm->clip, &desktop->cursor.clip ) &&
           desktop->cursor.x >= desktop->cursor.clip.left && desktop->cursor.x < desktop->cursor.clip.right &&
           desktop->cursor.y >= desktop->cursor.clip.top && desktop->cursor.y < desktop->cursor.clip.bottom;
}

#endif /* MADEIRA_CLIP_SHM_H */

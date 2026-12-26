/* pool-room: the part of the code pool that nothing uses yet does not count as Madeira's memory.
 *
 * The debugger approves the pool by writing a byte to every 16 KB page of it, so all of it (up to 896 MB) counts against
 * the limit at which iOS ends the app, however little a game uses. With env.MADEIRA_POOL_ROOM on, the unused part is given
 * back to iOS once, at the pool's start; its pages stay approved. A page is taken into use again just before the head or
 * the tail hands it out.
 *
 * From DroidDeck-iOS (GPL-3.0, https://github.com/Droid-Deck/DroidDeck-iOS, wine/Windows.m code_pool_empty, commit
 * e8c291a): each page is read through RX and written through RW before MADV_FREE_REUSABLE, because iOS takes only pages
 * that are this app's alone and in memory; and code buffers that are not filled in advance (value 2).
 * From Playport (GPL-3.0-or-later, https://github.com/playportdev/playport, madeira-unix 0296, decision 0184): the bitmap
 * of pages in use, and reading a returned page through the approved RX mapping before the first write.
 *
 * env.MADEIRA_POOL_ROOM: 0 (default) off, 1 on, 2 also leaves new FEX code buffers unfilled, so only the part of them
 * that holds code counts. Included by virtual_ios.c; the holes of a split pool are never touched. */
#ifndef IOS_POOL_ROOM_H
#define IOS_POOL_ROOM_H

#ifndef MADV_FREE_REUSABLE
#define MADV_FREE_REUSABLE 7
#endif
#ifndef MADV_FREE_REUSE
#define MADV_FREE_REUSE 8
#endif
#define IOS_POOL_ROOM_PAGE ((size_t)0x4000)
#define IOS_POOL_ROOM_MARK 0x69   /* what the debugger writes; a page iOS took back reads 0 */

static unsigned char *ios_pool_room_used;   /* a bit per pool page, set once it is in use; NULL: off */
static size_t ios_pool_room_pages;
static unsigned long ios_pool_room_claimed, ios_pool_room_taken;
static pthread_mutex_t ios_pool_room_lock = PTHREAD_MUTEX_INITIALIZER;   /* taken last */

static int ios_pool_room_mode(void)
{
    static int mode = -1;
    if (mode < 0)
    {
        const char *e = getenv( "MADEIRA_POOL_ROOM" );
        mode = !e || !*e ? 0 : e[0] == '2' ? 2 : e[0] != '0';
    }
    return mode;
}

/* 1 for a page the pool warmer must leave alone: reading it would make it count again. */
static int ios_pool_room_idle( size_t off )
{
    size_t p = off / IOS_POOL_ROOM_PAGE;
    return ios_pool_room_used && p < ios_pool_room_pages &&
           !(__atomic_load_n( &ios_pool_room_used[p / 8], __ATOMIC_ACQUIRE ) & (1u << (p % 8)));
}

/* Makes the pages of [off, off + size) ready for their first use. Offsets outside the pool (region C) are ignored. */
static void ios_pool_room_claim( size_t off, size_t size )
{
    volatile unsigned char *rx = ios_jit_rx_base_global, *rw = ios_jit_rw_base_global;
    size_t p, q, end;
    unsigned long gone = 0;

    if (!ios_pool_room_used || !size || off / IOS_POOL_ROOM_PAGE >= ios_pool_room_pages) return;
    end = off + size < off ? ios_pool_room_pages : (off + size + IOS_POOL_ROOM_PAGE - 1) / IOS_POOL_ROOM_PAGE;
    if (end > ios_pool_room_pages) end = ios_pool_room_pages;

    pthread_mutex_lock( &ios_pool_room_lock );
    for (p = off / IOS_POOL_ROOM_PAGE; p < end; p = q)
    {
        q = p + 1;
        if (!ios_pool_room_idle( p * IOS_POOL_ROOM_PAGE )) continue;
        while (q < end && ios_pool_room_idle( q * IOS_POOL_ROOM_PAGE )) q++;
        madvise( (char *)rw + p * IOS_POOL_ROOM_PAGE, (q - p) * IOS_POOL_ROOM_PAGE, MADV_FREE_REUSE );
        for (; p < q; p++)
        {
            unsigned char b = rx[p * IOS_POOL_ROOM_PAGE];   /* first touch through the approved mapping */
            if (b != IOS_POOL_ROOM_MARK) gone++;
            rw[p * IOS_POOL_ROOM_PAGE] = b;                 /* dirty: iOS compresses it from now on, never drops it */
            __atomic_fetch_or( &ios_pool_room_used[p / 8], (unsigned char)(1u << (p % 8)), __ATOMIC_RELEASE );
            ios_pool_room_claimed++;
        }
    }
    if (gone)
    {
        static unsigned n;
        ios_pool_room_taken += gone;
        if (n++ < 8)
            dprintf( 2, "[pool-room] off=0x%lx+0x%lx: %lu pages iOS had taken back are in use again (%lu of %lu so far)\n",
                     (unsigned long)off, (unsigned long)size, gone, ios_pool_room_taken, ios_pool_room_claimed );
    }
    pthread_mutex_unlock( &ios_pool_room_lock );
}

static unsigned long long ios_pool_room_footprint(void)
{
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info( mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count ) != KERN_SUCCESS) return 0;
    return (unsigned long long)info.phys_footprint >> 20;
}

/* Gives [from, to) back to iOS; 0 when iOS agreed. */
static int ios_pool_room_give( size_t from, size_t to )
{
    enum { PART = 64 << 20 };   /* a page compressed after its touch would count at both addresses: small steps */
    volatile unsigned char *rx = ios_jit_rx_base_global, *rw = ios_jit_rw_base_global;
    int bad = 0;

    while (from < to)
    {
        size_t o, end = to - from > PART ? from + PART : to;
        for (o = from; o < end; o += IOS_POOL_ROOM_PAGE) { (void)rx[o]; rw[o] = IOS_POOL_ROOM_MARK; }
        if (madvise( (char *)rw + from, end - from, MADV_FREE_REUSABLE )) bad = errno ? errno : -1;
        from = end;
    }
    return bad;
}

/* Once, when the pool is set up and before anything but its first page (`first` bytes) is in use. */
static void ios_pool_room_init( size_t size, size_t first )
{
    unsigned long long before, after;
    size_t from = first, at, given = 0;
    int bad = 0;

    if (!ios_pool_room_mode() || ios_pool_room_used || size % IOS_POOL_ROOM_PAGE || first % IOS_POOL_ROOM_PAGE || first >= size) return;
    if (!(ios_pool_room_used = calloc( size / IOS_POOL_ROOM_PAGE / 8 + 1, 1 ))) return;
    ios_pool_room_pages = size / IOS_POOL_ROOM_PAGE;
    before = ios_pool_room_footprint();
    for (at = 0; at < first; at += IOS_POOL_ROOM_PAGE)
        ios_pool_room_used[at / IOS_POOL_ROOM_PAGE / 8] |= 1u << (at / IOS_POOL_ROOM_PAGE % 8);
    for (at = first; at <= size; at += IOS_POOL_ROOM_PAGE)
    {
        int hole = at < size && IOS_POOL_IN_HOLE( at );
        if (hole) ios_pool_room_used[at / IOS_POOL_ROOM_PAGE / 8] |= 1u << (at / IOS_POOL_ROOM_PAGE % 8);
        if (!hole && at < size) continue;
        if (from < at)
        {
            int err = ios_pool_room_give( from, at );
            if (err) bad = err;
            given += at - from;
        }
        from = at + IOS_POOL_ROOM_PAGE;
    }
    after = ios_pool_room_footprint();
    dprintf( 2, "[pool-room] rev=pool-room-1 mode=%d: %lu MB of %lu MB of code memory given back until used, errno=%d, "
                "in use %llu -> %llu MB (off: env.MADEIRA_POOL_ROOM = 0)\n",
             ios_pool_room_mode(), (unsigned long)(given >> 20), (unsigned long)(size >> 20), bad, before, after );
}

/* From the pool warmer, with each full footprint line. idle: pool bytes neither the head nor the tail has reached. */
static void ios_pool_room_report( unsigned cycle, size_t idle, unsigned long long used_mb, long long left_mb )
{
    static int said;
    if (ios_pool_room_used)
    {
        if (cycle == 1 || cycle % 30 == 0)
            dprintf( 2, "[pool-room] %lu MB of code memory still given back, %lu pages in use, %lu of them had been taken by iOS\n",
                     (unsigned long)(idle >> 20), ios_pool_room_claimed, ios_pool_room_taken );
        return;
    }
    if (said || ios_pool_room_mode() || left_mb < 0 || idle < (size_t)96 << 20 ||
        (unsigned long long)left_mb * 5 > used_mb + left_mb) return;
    said = 1;
    dprintf( 2, "[off-fix] %lu MB of code memory that nothing uses counts against the memory limit, %lld MB left "
                "(env.MADEIRA_POOL_ROOM = 1 gives it back until it is needed)\n", (unsigned long)(idle >> 20), left_mb );
}
#endif

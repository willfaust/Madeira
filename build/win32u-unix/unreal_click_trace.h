/*
 * unreal-click-trace: why FNaF Remake Maps ignores a click on Play (LOG ONLY).
 *
 * Copyright (C) 2026 camhawk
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
 */

/* The menu's Play and Settings are objects in the level. Unreal 4.22 hands a click to such an object only when a row of
 * conditions holds; this reads the game's own values for them, in the order the game tests them, and names the first
 * one that is false. The addresses belong to one program file (UE4Game-Win32-Shipping.exe with the three header values
 * below); in any other program nothing is read. Memory is only read, and only through uct_read, which returns 0 for an
 * address that is not there. env.MADEIRA_UNREAL_CLICK_TRACE = 1 turns it on; unset or 0: nothing happens. */

#define UCT_TIMESTAMP  0x5ca05b49u
#define UCT_CHECKSUM   0x024201c3u
#define UCT_IMAGE_SIZE 0x025ae000u
#define UCT_LINKED_AT  0x00400000u
#define UCT_MAX_LINES  160

/* copies size bytes of the program at guest address addr; 0 when they can't be read */
static int uct_read( ULONG_PTR window, unsigned int addr, void *out, unsigned int size );

struct uct_state
{
    unsigned int attached, raw;                      /* Unreal's "a mouse is attached" and raw mouse mode */
    unsigned int path, last, viewport, last_vtable;  /* widgets under the pointer; last: the one on top */
    unsigned int synth;                              /* mouse moves Unreal still makes up by itself */
    int x, y;                                        /* the viewport's pointer position, -1 = none */
    unsigned int controller, flags, keys;            /* flags: 2 = click events, 8 = mouse-over events */
    unsigned int hover, hover_vtable;                /* the object in the level under the pointer */
    const char *gate;
};

static unsigned int uct_u32( ULONG_PTR window, unsigned int addr )
{
    unsigned int value = 0;
    if (addr < 0x10000 || !uct_read( window, addr, &value, sizeof(value) )) return 0;
    return value;
}

static int uct_is_program( ULONG_PTR window, unsigned int base )
{
    unsigned int nt = uct_u32( window, base + 0x3c );

    if (!nt || nt > 0x1000) return 0;
    return uct_u32( window, base + nt ) == 0x4550 && uct_u32( window, base + nt + 0x08 ) == UCT_TIMESTAMP &&
           uct_u32( window, base + nt + 0x50 ) == UCT_IMAGE_SIZE && uct_u32( window, base + nt + 0x58 ) == UCT_CHECKSUM;
}

/* the path of widgets under pointer 10 (the mouse) of user 0; the last one that is still alive in *last */
static unsigned int uct_widget_path( ULONG_PTR window, unsigned int slate, unsigned int *last )
{
    unsigned int map = slate + 0x1f8, data = uct_u32( window, map ), num = uct_u32( window, map + 4 );
    unsigned int bits = uct_u32( window, map + 0x1c ), i, item, count, entry, ref;

    *last = 0;
    if (!bits) bits = map + 0xc;
    for (i = 0; data && i < num && i < 32; i++)
    {
        if (!(uct_u32( window, bits + i / 32 * 4 ) >> (i % 32) & 1)) continue;
        item = data + i * 0x24;
        if (uct_u32( window, item ) || uct_u32( window, item + 4 ) != 10) continue;
        if (!(count = uct_u32( window, item + 0xc )) || count > 256) return 0;
        entry = uct_u32( window, item + 8 ) + (count - 1) * 8;
        ref = uct_u32( window, entry + 4 );
        if (ref && (int)uct_u32( window, ref + 4 ) > 0) *last = uct_u32( window, entry );
        return count;
    }
    return 0;
}

static void uct_sample( ULONG_PTR window, unsigned int base, struct uct_state *s )
{
#define UCT_AT(va) uct_u32( window, (va) - UCT_LINKED_AT + base )
    unsigned int app = UCT_AT( 0x0270cdac ), slate = UCT_AT( 0x0271358c ), engine = UCT_AT( 0x027b5198 );
    unsigned int client, view, game, player, index, serial, item, value;

    memset( s, 0, sizeof(*s) );
    s->x = s->y = -1;
    if (app)
    {
        value = uct_u32( window, app + 0x58 );
        s->raw = value & 0xff;
        s->attached = value >> 8 & 0xff;
    }
    if (slate)
    {
        s->synth = uct_u32( window, slate + 0x128 );
        s->path = uct_widget_path( window, slate, &s->last );
        if (s->last && (value = uct_u32( window, s->last ))) s->last_vtable = value - base + UCT_LINKED_AT;
    }
    client = engine ? uct_u32( window, engine + 0x564 ) : 0;
    if ((view = client ? uct_u32( window, client + 0x6c ) : 0))
    {
        s->x = uct_u32( window, view + 0x13c );
        s->y = uct_u32( window, view + 0x140 );
        s->viewport = uct_u32( window, view + 0x198 );
    }
    game = client ? uct_u32( window, client + 0x58 ) : 0;
    player = game && (int)uct_u32( window, game + 0x28 ) > 0 ? uct_u32( window, uct_u32( window, game + 0x24 )) : 0;
    s->controller = player ? uct_u32( window, player + 0x20 ) : 0;
    if (s->controller && uct_u32( window, s->controller + 0x2d0 ) != player) s->controller = 0;
    if (s->controller)
    {
        s->flags = uct_u32( window, s->controller + 0x400 ) & 0xff;
        s->keys = uct_u32( window, s->controller + 0x40c );
        index = uct_u32( window, s->controller + 0x420 );
        serial = uct_u32( window, s->controller + 0x424 );
        if (serial && (int)index >= 0 && index < UCT_AT( 0x0270b214 ))
        {
            item = uct_u32( window, UCT_AT( 0x0270b208 ) + (index >> 16) * 4 );
            if (item)
            {
                item += (index & 0xffff) * 0x10;
                if (uct_u32( window, item + 0xc ) == serial && !(uct_u32( window, item + 4 ) & 0x30000000))
                    s->hover = uct_u32( window, item );
            }
            if (s->hover && (value = uct_u32( window, s->hover ))) s->hover_vtable = value - base + UCT_LINKED_AT;
        }
    }
#undef UCT_AT

    if (!s->controller) s->gate = "no player controller";
    else if (!(s->flags & 2)) s->gate = "the menu has click events off";
    else if (!s->keys) s->gate = "no button counts as a click";
    else if (!s->attached) s->gate = "the game thinks no mouse is attached";
    else if (s->x < 0 || s->y < 0) s->gate = "the game has no pointer position";
    else if (!(s->flags & 8)) s->gate = "none (it looks up the object at the click)";
    else if (s->hover) s->gate = "none (a click counts now)";
    else if (!s->path || !s->last) s->gate = "nothing under the pointer: no widget is hovered";
    else if (s->last != s->viewport) s->gate = "nothing under the pointer: another widget is over the game";
    else s->gate = "nothing under the pointer: the game's picture is hovered, its look-up found no object";
}

/* what makes a line worth writing; positions and the countdown change all the time */
static int uct_same( const struct uct_state *a, const struct uct_state *b )
{
    return a->attached == b->attached && a->raw == b->raw && a->path == b->path && a->last == b->last &&
           a->controller == b->controller && a->flags == b->flags && a->hover == b->hover && a->gate == b->gate;
}

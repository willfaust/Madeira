/*
 * input-msg-trace: which input and focus messages a program's windows really get (LOG ONLY).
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

/* The wineserver's log says that a tap hit a window; nothing says whether the program then took the message. This names
 * the messages that matter for that: taken from the queue ("got"), thrown away on the way ("dropped") or sent straight
 * to the window ("sent"). env.MADEIRA_INPUT_MSG_TRACE = 1 turns it on; unset or 0: nothing happens. */

#define IMT_MAX_LINES  240   /* a session */
#define IMT_FIRST_MOVES  6   /* mouse moves and raw packets: the first ones, then one in 50 */

/* the message's name, or NULL for one that is not logged */
static const char *imt_name( unsigned int msg )
{
    switch (msg)
    {
    case 0x0006: return "WM_ACTIVATE";
    case 0x0007: return "WM_SETFOCUS";
    case 0x0008: return "WM_KILLFOCUS";
    case 0x000a: return "WM_ENABLE";
    case 0x001c: return "WM_ACTIVATEAPP";
    case 0x001f: return "WM_CANCELMODE";
    case 0x0021: return "WM_MOUSEACTIVATE";
    case 0x00a0: return "WM_NCMOUSEMOVE";
    case 0x00a1: return "WM_NCLBUTTONDOWN";
    case 0x00a2: return "WM_NCLBUTTONUP";
    case 0x00fe: return "WM_INPUT_DEVICE_CHANGE";
    case 0x00ff: return "WM_INPUT";
    case 0x0100: return "WM_KEYDOWN";
    case 0x0101: return "WM_KEYUP";
    case 0x0104: return "WM_SYSKEYDOWN";
    case 0x0105: return "WM_SYSKEYUP";
    case 0x0200: return "WM_MOUSEMOVE";
    case 0x0201: return "WM_LBUTTONDOWN";
    case 0x0202: return "WM_LBUTTONUP";
    case 0x0203: return "WM_LBUTTONDBLCLK";
    case 0x0204: return "WM_RBUTTONDOWN";
    case 0x0205: return "WM_RBUTTONUP";
    case 0x0215: return "WM_CAPTURECHANGED";
    case 0x0245: return "WM_POINTERUPDATE";
    case 0x0246: return "WM_POINTERDOWN";
    case 0x0247: return "WM_POINTERUP";
    case 0x02a3: return "WM_MOUSELEAVE";
    default:     return NULL;
    }
}

/* 1 when this message gets a line; *moves and *lines count what was seen and written */
static int imt_wanted( unsigned int msg, unsigned int *moves, unsigned int *lines )
{
    if (*lines >= IMT_MAX_LINES || !imt_name( msg )) return 0;
    if (msg == 0x0200 || msg == 0x00a0 || msg == 0x00ff || msg == 0x0245)
    {
        unsigned int n = (*moves)++;
        if (n >= IMT_FIRST_MOVES && n % 50) return 0;
    }
    (*lines)++;
    return 1;
}

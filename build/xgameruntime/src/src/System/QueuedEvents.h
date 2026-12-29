/*
 * Xbox Game runtime Library
 *  Events a title hears of on its own task queue
 *
 * Copyright 2026 Madeira contributors (camhawk)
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
#ifndef XGAMERUNTIME_QUEUED_EVENTS_H
#define XGAMERUNTIME_QUEUED_EVENTS_H

#include "../private.h"
#include <functional>
#include <string>

/* mcd2-xbox-events: Minecraft Dungeons II goes on with its online sign-in only after the runtime has told it, on the task
 * queue it named, that the player is signed in and that the network is there. Registering used to succeed and nothing
 * ever came. What the title expects was learnt from Blockintosh (BedrockOnMacOS patches/gdk/0011) and mcd2-crossover.
 * env.MADEIRA_XBOX_EVENTS = 0: as before. = 1: for any game. No line: for Minecraft Dungeons II only. */
bool MadeiraXboxEventsOn();

/* A switch in the environment: "0" is off, any other value is on, and with none it is on for Minecraft Dungeons II only. */
bool MadeiraDungeons2Switch( const char *name );

/* mcd2-xbox-online-1: this title's web requests first ask the runtime which TLS versions and certificates its server needs, and
 * its PlayFab and Minecraft sign-in needs the device named in the token. env.MADEIRA_XBOX_ONLINE, same values as above. */
bool MadeiraXboxOnlineOn();

/* mcd2-xbox-store-1: the Store part, env.MADEIRA_XBOX_STORE, same values as above. */
bool MadeiraXboxStoreOn();

/* The server's name in an address, for the log: never the path, the query or a sign-in part. */
std::string MadeiraHostForLog( const char *url );

/* One line in Madeira's log. Never a token, an account or a full address. */
void MadeiraXboxLog( const char *format, ... ) __attribute__((format( printf, 1, 2 )));

/* Calls `event` once on the queue's completion port (the process queue when `queue` is null), unless it is cancelled first. */
HRESULT MadeiraQueueEvent( XTaskQueueHandle queue, std::function<void()> event, UINT64 *token );

/* The title has unregistered: an event still in the queue is dropped. With `wait`, one that runs on another thread ends first. */
void MadeiraCancelEvent( UINT64 token, bool wait );

#endif

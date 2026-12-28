/*
 * Xbox Game runtime Library
 *  Events a title hears of on its own task queue (see QueuedEvents.h)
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

#include "QueuedEvents.h"
#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstdarg>
#include <cstdio>
#include <map>
#include <memory>

namespace
{
struct PendingEvent
{
    std::function<void()> run;
    DWORD thread = 0;   /* the thread that runs it now */
};

SRWLOCK g_lock = SRWLOCK_INIT;
CONDITION_VARIABLE g_done = CONDITION_VARIABLE_INIT;
std::map<UINT64, std::shared_ptr<PendingEvent>> g_events;
std::atomic<UINT64> g_nextToken{ 0x10000 };   /* clear of the tokens the callers count themselves */

void __stdcall RunEvent( void *context, BOOLEAN canceled )
{
    const UINT64 token = static_cast<UINT64>(reinterpret_cast<ULONG_PTR>(context));
    std::shared_ptr<PendingEvent> event;

    AcquireSRWLockExclusive( &g_lock );
    if (auto it = g_events.find( token ); it != g_events.end())
    {
        event = it->second;
        event->thread = GetCurrentThreadId();
    }
    ReleaseSRWLockExclusive( &g_lock );
    if (!event) return;

    if (!canceled) event->run();

    AcquireSRWLockExclusive( &g_lock );
    g_events.erase( token );
    ReleaseSRWLockExclusive( &g_lock );
    WakeAllConditionVariable( &g_done );
}
}

bool MadeiraDungeons2Switch( const char *name )
{
    char value[8] = {};
    const DWORD len = GetEnvironmentVariableA( name, value, sizeof( value ) );
    if (len && len < sizeof( value )) return value[0] != '0';
    char path[MAX_PATH * 2] = {};
    if (!GetModuleFileNameA( nullptr, path, sizeof( path ) - 1 )) return false;
    const char *program = std::strrchr( path, '\\' );
    return !lstrcmpiA( program ? program + 1 : path, "Dungeons-WinGDK-Shipping.exe" );
}

bool MadeiraXboxEventsOn()
{
    static const bool on = MadeiraDungeons2Switch( "MADEIRA_XBOX_EVENTS" );
    return on;
}

bool MadeiraXboxOnlineOn()
{
    static const bool on = MadeiraDungeons2Switch( "MADEIRA_XBOX_ONLINE" );
    return on;
}

std::string MadeiraHostForLog( const char *url )
{
    std::string host( url ? url : "" );
    if (const size_t scheme = host.find( "://" ); scheme != std::string::npos) host.erase( 0, scheme + 3 );
    host.resize( std::min( host.find_first_of( "/?#" ), host.size() ) );
    if (const size_t at = host.rfind( '@' ); at != std::string::npos) host.erase( 0, at + 1 );
    host.resize( std::min( host.find( ':' ), host.size() ) );
    std::erase_if( host, []( unsigned char c ) { return !std::isalnum( c ) && c != '.' && c != '-'; } );
    if (host.size() > 80) host.resize( 80 );
    return host;
}

void MadeiraXboxLog( const char *format, ... )
{
    using DebugOutput = int (__cdecl *)( const char * );
    static const auto output = reinterpret_cast<DebugOutput>(
        reinterpret_cast<void *>(GetProcAddress( GetModuleHandleA( "ntdll.dll" ), "__wine_dbg_output" )));
    static std::atomic<int> lines{ 0 };
    char text[256];
    va_list args;

    if (!output || ++lines > 60) return;
    va_start( args, format );
    int len = std::vsnprintf( text, sizeof( text ) - 1, format, args );
    va_end( args );
    if (len < 0) return;
    if (len > static_cast<int>(sizeof( text )) - 2) len = sizeof( text ) - 2;
    text[len] = '\n';
    text[len + 1] = 0;
    output( text );
}

HRESULT MadeiraQueueEvent( XTaskQueueHandle queue, std::function<void()> event, UINT64 *token )
{
    XTaskQueueHandle processQueue = nullptr;
    auto pending = std::make_shared<PendingEvent>();

    pending->run = std::move( event );
    *token = ++g_nextToken;
    if (!queue && !::XTaskQueueGetCurrentProcessTaskQueue( &processQueue )) return E_NOT_VALID_STATE;

    AcquireSRWLockExclusive( &g_lock );
    g_events[*token] = pending;
    ReleaseSRWLockExclusive( &g_lock );

    const HRESULT hr = ::XTaskQueueSubmitCallback( queue ? queue : processQueue, XTaskQueuePort::Completion,
                                                   reinterpret_cast<void *>(static_cast<ULONG_PTR>(*token)), RunEvent );
    if (processQueue) ::XTaskQueueCloseHandle( processQueue );
    if (FAILED( hr ))
    {
        AcquireSRWLockExclusive( &g_lock );
        g_events.erase( *token );
        ReleaseSRWLockExclusive( &g_lock );
    }
    return hr;
}

void MadeiraCancelEvent( UINT64 token, bool wait )
{
    AcquireSRWLockExclusive( &g_lock );
    for (;;)
    {
        const auto it = g_events.find( token );
        if (it == g_events.end()) break;
        if (!it->second->thread) { g_events.erase( it ); break; }                       /* not started: dropped */
        if (!wait || it->second->thread == GetCurrentThreadId()) break;                 /* the title unregisters inside it */
        SleepConditionVariableSRW( &g_done, &g_lock, INFINITE, 0 );
    }
    ReleaseSRWLockExclusive( &g_lock );
}

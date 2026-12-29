// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
/* (dock-start-helper) A small Windows program that Madeira Dock's "Steam starts" puts in place of a game's launcher when
 * the game's own program must run from its own folder (Lords of the Fallen, app/Madeira/DockStartProgram.swift).
 * Idea: "call me L" (twentyrru); written here without their code.
 *
 * Steam starts this program under the launcher's name ("LOTF2.exe"). It reads "<its own path>.madeira-start", one line of
 * UTF-8 that names the game's program relative to this program's folder ("LOTF2\Binaries\Win64\LOTF2-Win64-Shipping.exe"),
 * starts it with that program's folder as the working folder and with Steam's arguments as they are, waits for it and
 * exits with its exit code. It changes no file, opens no window and makes no network connection.
 *
 * Its own failures, as exit codes: 0x4d530001 no readable .madeira-start file, 0x4d530002 not a usable path,
 * 0x4d530003 the program could not be started. The reason also goes to standard error.
 *
 * No C runtime, so the program stays a few KB: it is carried inside DockStartProgram.swift (build/start-helper/build.sh). */
#include <windows.h>

#define MAX_TEXT 32768

/* DockStartProgram.isHelper looks for this text to tell this program from a launcher Steam put back. */
__attribute__((used)) static const char marker[] = "madeira-start-helper";

/* The compiler may turn loops and initialisers into calls to these; there is no C runtime to bring them. */
void *memset( void *to, int value, size_t count )
{
    volatile unsigned char *p = to;
    while (count--) *p++ = (unsigned char)value;
    return to;
}

static void fail( UINT code, const char *why )
{
    DWORD done;
    HANDLE err = GetStdHandle( STD_ERROR_HANDLE );
    WriteFile( err, marker, sizeof(marker) - 1, &done, NULL );
    WriteFile( err, why, lstrlenA( why ), &done, NULL );
    ExitProcess( code );
}

/* The command line after the program's own name, as Steam wrote it. */
static const WCHAR *arguments( const WCHAR *line )
{
    BOOL quoted = FALSE;
    while (*line && (quoted || (*line != ' ' && *line != '\t')))
    {
        if (*line == '"') quoted = !quoted;
        line++;
    }
    while (*line == ' ' || *line == '\t') line++;
    return line;
}

void start( void )
{
    static WCHAR path[MAX_TEXT], program[MAX_TEXT], folder[MAX_TEXT], command[MAX_TEXT];
    static char text[4096];
    static STARTUPINFOW startup;
    static PROCESS_INFORMATION process;
    const WCHAR *rest;
    WCHAR *name = NULL;
    DWORD length, size = 0, code = 1, i, base = 0;
    HANDLE file;

    length = GetModuleFileNameW( NULL, path, MAX_TEXT );
    if (!length || length + 16 > MAX_TEXT) fail( 0x4d530001, ": own path not found\r\n" );
    for (i = 0; i < length; i++) if (path[i] == '\\') base = i + 1;
    lstrcpyW( path + length, L".madeira-start" );
    file = CreateFileW( path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL );
    if (file == INVALID_HANDLE_VALUE || !ReadFile( file, text, sizeof(text) - 1, &size, NULL ) || !size)
        fail( 0x4d530001, ": no .madeira-start file\r\n" );
    CloseHandle( file );
    for (i = 0; i < size && text[i] != '\r' && text[i] != '\n'; i++) ;

    /* The named program, relative to this program's folder; GetFullPathNameW takes out any "..". */
    length = MultiByteToWideChar( CP_UTF8, MB_ERR_INVALID_CHARS, text, i, path + base, MAX_TEXT - 1 - base );
    if (!length) fail( 0x4d530002, ": unusable program path\r\n" );
    path[base + length] = 0;
    length = GetFullPathNameW( path, MAX_TEXT, program, &name );
    if (!length || length >= MAX_TEXT || !name) fail( 0x4d530002, ": unusable program path\r\n" );
    lstrcpynW( folder, program, (int)(name - program) + 1 );

    rest = arguments( GetCommandLineW() );
    if (length + lstrlenW( rest ) + 4 > MAX_TEXT) fail( 0x4d530002, ": command line too long\r\n" );
    lstrcpyW( command, L"\"" );
    lstrcatW( command, program );
    lstrcatW( command, L"\"" );
    if (*rest)
    {
        lstrcatW( command, L" " );
        lstrcatW( command, rest );
    }
    startup.cb = sizeof(startup);
    if (!CreateProcessW( program, command, NULL, NULL, FALSE, 0, NULL, folder, &startup, &process ))
        fail( 0x4d530003, ": the program could not be started\r\n" );
    CloseHandle( process.hThread );
    WaitForSingleObject( process.hProcess, INFINITE );
    GetExitCodeProcess( process.hProcess, &code );
    ExitProcess( code );
}

/* A game that asks Steam to start another one: starts "steam.exe" (this program
 * under that name, in the current directory) with steam://run/<App ID>. In a
 * Dock session (MADEIRA_DOCK_SESSION=1) the host is asked and steam.exe isn't
 * started; otherwise it is.
 *   steamrun.exe [App ID] */
#include <windows.h>
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
    char self[MAX_PATH], line[256];
    STARTUPINFOA si = { sizeof si };
    PROCESS_INFORMATION pi;
    if (argc > 1 && strstr(argv[1], "steam://")) { printf("steam.exe started: %s\n", argv[1]); return 0; }
    GetModuleFileNameA(NULL, self, sizeof self);
    CopyFileA(self, "steam.exe", FALSE);
    snprintf(line, sizeof line, "steam.exe steam://run/%s", argc > 1 ? argv[1] : "480");
    if (!CreateProcessA("steam.exe", line, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi)) { printf("not started: error %lu\n", GetLastError()); return 0; }
    WaitForSingleObject(pi.hProcess, INFINITE);
    return 0;
}

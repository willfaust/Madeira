/* What a program learns of the machine: drives, volumes, file times, the
 * display adapter, the processor. The same with Windows' services running and
 * without (a game started by itself has none).
 *   machine.exe */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>

static int checks, failed;
static void check(int ok, const char *what) {
    checks++;
    failed += !ok;
    printf("%s %s", ok ? "ok  " : "FAIL", what);
    if (!ok) printf(" (error %lu)", GetLastError());
    printf("\n");
}
static double seconds(FILETIME a, FILETIME b) {
    return (((long long)a.dwHighDateTime << 32 | a.dwLowDateTime) - ((long long)b.dwHighDateTime << 32 | b.dwLowDateTime)) / 1e7;
}

int main(void) {
    char label[64] = "?", fs[64] = "?", volume[64] = "?", dir[MAX_PATH], file[MAX_PATH], buffer[512];
    DWORD serial = 0, len = 0, flags = 0, n;
    ULARGE_INTEGER avail, total, freeBytes;
    BY_HANDLE_FILE_INFORMATION info;
    FILETIME created, written, again, now;
    HANDLE h;

    check(GetLogicalDrives() & 1 << 2, "a drive C:");
    n = GetLogicalDriveStringsA(sizeof buffer, buffer);
    check(n >= 4 && strstr(buffer, "C:\\"), "in the list of drives");
    check(GetDriveTypeA("C:\\") == DRIVE_FIXED, "a fixed disk");
    check(GetVolumeInformationA("C:\\", label, sizeof label, &serial, &len, &flags, fs, sizeof fs), "its volume");
    printf("     serial %08lx label '%s' file system %s, names up to %lu, flags %lx\n", serial, label, fs, len, flags);
    check(serial && !strcmp(fs, "NTFS") && len == 255, "its serial number and file system");
    check(GetDiskFreeSpaceExA("C:\\", &avail, &total, &freeBytes) && total.QuadPart >= freeBytes.QuadPart && avail.QuadPart, "its size");
    if (GetVolumeNameForVolumeMountPointA("C:\\", volume, sizeof volume)) printf("     %s\n", volume);
    else printf("     no volume name (error %lu)\n", GetLastError());

    GetTempPathA(sizeof dir, dir);
    snprintf(file, sizeof file, "%smachine-test.txt", dir);
    DeleteFileA(file);
    h = CreateFileA(file, GENERIC_READ | GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, 0, NULL);
    check(h != INVALID_HANDLE_VALUE, "a new file");
    GetSystemTimeAsFileTime(&now);
    check(GetFileTime(h, &created, NULL, &written) && seconds(now, created) < 5 && seconds(created, now) < 5, "it was created just now");
    check(GetFileInformationByHandle(h, &info) && info.dwVolumeSerialNumber == serial, "on that volume");
    Sleep(1100);
    WriteFile(h, "more", 4, &n, NULL);
    CloseHandle(h);
    h = CreateFileA(file, GENERIC_READ, 0, NULL, OPEN_EXISTING, 0, NULL);
    check(GetFileTime(h, &again, NULL, &written) && !CompareFileTime(&created, &again), "still, once it's written to");
    check(seconds(written, again) >= 1, "which is later");
    CloseHandle(h);
    DeleteFileA(file);

    DISPLAY_DEVICEA dd = { sizeof dd };
    check(EnumDisplayDevicesA(NULL, 0, &dd, 0), "a display adapter");
    printf("     %s, %s\n", dd.DeviceString, dd.DeviceID);
    n = sizeof buffer;
    GetComputerNameA(buffer, &n);
    printf("     computer %s\n", buffer);
    printf("%d checks, %d failed\n", checks, failed);
    return failed;
}

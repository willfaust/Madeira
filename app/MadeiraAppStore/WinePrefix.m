// WinePrefix.m: the Windows prefix, Documents/wine, before a session reads it.
// What a new one starts with (prefix-template.tar.gz), and what every session
// renews: the drive letter, folders games expect, the Japanese font, links to
// Wine Mono and Gecko. C:\\windows is mostly not here: the guest sees the
// app's own copy under it (engine/host/fs).
#import <Foundation/Foundation.h>
#include <errno.h>
#include <pwd.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "../../build/madeira_cfg.h"
#include "PrefixExtractor.h"
#include "WinePrefix.h"

static void ws_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void ws_log(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
}

static void madeira_ensure_folders(NSString *prefix)
{
    NSString *home = [prefix stringByAppendingPathComponent:@"drive_c/users/madeira"];
    for (NSString *rel in @[ @"Documents", @"Desktop", @"Downloads", @"Music", @"Pictures", @"Videos", @"Saved Games",
                             @"AppData/Local", @"AppData/LocalLow", @"AppData/Roaming" ]) {
        NSString *path = [home stringByAppendingPathComponent:rel];
        struct stat st;
        // (a link whose target is gone: Wine makes some to the host's folders)
        if (lstat(path.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode) && stat(path.fileSystemRepresentation, &st)) unlink(path.fileSystemRepresentation);
        [NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
    }
}

/* Japanese locale (Game details › Compatibility › Japanese locale, or
 * env.MADEIRA_JAPANESE = 1 in madeira.cfg or the game's own config).
 *
 * Japanese games -- visual novels above all -- keep their text in Shift-JIS
 * (code page 932) and ask GDI for MS Gothic / MS Mincho / MS UI Gothic. On a
 * phone set to another language Wine runs them with an English or European
 * ANSI code page, so their text turns into mojibake or squares, and some stop
 * at start-up because a file name or a script does not convert. This mode:
 *  - gives Wine a Japanese system and user locale (LC_ALL = ja_JP.UTF-8, so
 *    ANSI and OEM code page 932), exported by WineSession.swift;
 *  - turns on env.MADEIRA_NLS_EXTRA, which supplies c_932.nls (and the other
 *    CJK tables) from the bundle's nls/extra folder;
 *  - installs a Japanese font (the bundle's fonts-ja/NotoSansJP-Regular.otf,
 *    SIL OFL 1.1) into C:\windows\Fonts, and maps the Windows Japanese font
 *    names onto it with HKCU\Software\Wine\Fonts\Replacements. A replacement
 *    only applies while no real font of that name is installed, so a game that
 *    ships or installs the real MS Gothic keeps it.
 * The font and the registry values are written here, before the wineserver
 * reads the registry. They
 * stay in the prefix afterwards; other games only see them when they ask for
 * one of those Japanese names or draw Japanese text. Log tag [japanese]. */
static int madeira_japanese_on(void)
{
    const char *e = getenv("MADEIRA_JAPANESE");
    char v[16];
    if (e && *e) return e[0] == '1';
    if (madeira_cfg_get("env.MADEIRA_JAPANESE", v, sizeof v) && v[0]) return v[0] == '1';
    return 0;
}

static NSString *madeira_reg_escape(NSString *s)
{
    /* Wine's registry text format: \ and " are escaped, characters above 0x7f as \xNNNN */
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c == '\\') [out appendString:@"\\\\"];
        else if (c == '"') [out appendString:@"\\\""];
        else if (c < 0x20 || c > 0x7e) [out appendFormat:@"\\x%04x", c];
        else [out appendFormat:@"%C", c];
    }
    return out;
}

static void madeira_japanese_prefix(NSString *prefix)
{
    if (!madeira_japanese_on()) return;
    NSFileManager *fm = [NSFileManager defaultManager];

    /* 1. the font, into C:\windows\Fonts (copied again when the bundled file changed size) */
    static NSString *const fontFile = @"NotoSansJP-Regular.otf";
    static NSString *const family = @"Noto Sans JP";
    NSString *src = [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:
                     [@"fonts-ja" stringByAppendingPathComponent:fontFile]];
    NSString *fontsDir = [prefix stringByAppendingPathComponent:@"drive_c/windows/Fonts"];
    NSString *dst = [fontsDir stringByAppendingPathComponent:fontFile];
    unsigned long long srcSize = [[fm attributesOfItemAtPath:src error:nil] fileSize];
    if (!srcSize) {
        ws_log("[japanese] fonts-ja/%s missing from the bundle; Japanese text needs a font the game brings", fontFile.UTF8String);
    } else if ([[fm attributesOfItemAtPath:dst error:nil] fileSize] != srcSize) {
        [fm createDirectoryAtPath:fontsDir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm removeItemAtPath:dst error:nil];
        NSError *err = nil;
        BOOL ok = [fm copyItemAtPath:src toPath:dst error:&err];
        ws_log("[japanese] %s %s C:\\windows\\Fonts", fontFile.UTF8String, ok ? "copied to" : "could NOT be copied to");
    }

    /* 2. the Windows Japanese font names → the bundled family (user.reg, HKCU) */
    NSArray<NSString *> *names = @[
        @"MS Gothic", @"MS PGothic", @"MS UI Gothic", @"MS Mincho", @"MS PMincho",
        @"\uFF2D\uFF33 \u30B4\u30B7\u30C3\u30AF",          /* ＭＳ ゴシック */
        @"\uFF2D\uFF33 \uFF30\u30B4\u30B7\u30C3\u30AF",    /* ＭＳ Ｐゴシック */
        @"\uFF2D\uFF33 \u660E\u671D",                      /* ＭＳ 明朝 */
        @"\uFF2D\uFF33 \uFF30\u660E\u671D",                /* ＭＳ Ｐ明朝 */
        @"Meiryo", @"Meiryo UI", @"\u30E1\u30A4\u30EA\u30AA",   /* メイリオ */
        @"Yu Gothic", @"Yu Gothic UI", @"Yu Mincho",
        @"\u6E38\u30B4\u30B7\u30C3\u30AF", @"\u6E38\u660E\u671D",   /* 游ゴシック, 游明朝 */
    ];
    NSString *regPath = [prefix stringByAppendingPathComponent:@"user.reg"];
    NSString *reg = [NSString stringWithContentsOfFile:regPath encoding:NSUTF8StringEncoding error:nil];
    if (!reg.length) { ws_log("[japanese] user.reg not readable yet; font names not mapped this time"); return; }
    NSMutableArray<NSString *> *lines = [[reg componentsSeparatedByString:@"\n"] mutableCopy];
    NSString *header = @"[software\\\\wine\\\\fonts\\\\replacements]";
    NSInteger start = -1;
    for (NSUInteger i = 0; i < lines.count; i++)
        if ([[lines[i] lowercaseString] hasPrefix:header]) { start = (NSInteger)i; break; }
    if (start < 0) {
        if (lines.count && [lines.lastObject isEqualToString:@""]) [lines removeLastObject];
        [lines addObject:@""];
        [lines addObject:[NSString stringWithFormat:@"[Software\\\\Wine\\\\Fonts\\\\Replacements] %ld", (long)time(NULL)]];
        start = (NSInteger)lines.count - 1;
        [lines addObject:@""];
    }
    NSUInteger end = (NSUInteger)start + 1;
    while (end < lines.count && ![lines[end] hasPrefix:@"["]) end++;
    NSUInteger insertAt = (NSUInteger)start + 1;
    if (insertAt < lines.count && [lines[insertAt] hasPrefix:@"#time="]) insertAt++;
    unsigned added = 0;
    for (NSString *name in names) {
        NSString *key = [NSString stringWithFormat:@"\"%@\"=", madeira_reg_escape(name)];
        BOOL present = NO;
        for (NSUInteger i = (NSUInteger)start + 1; i < end; i++)
            if ([[lines[i] lowercaseString] hasPrefix:[key lowercaseString]]) { present = YES; break; }
        if (present) continue;
        [lines insertObject:[NSString stringWithFormat:@"%@\"%@\"", key, family] atIndex:insertAt++];
        end++; added++;
    }
    if (!added) return;
    NSString *backup = [regPath stringByAppendingPathExtension:@"madeira-bak"];
    if (![fm fileExistsAtPath:backup]) [fm copyItemAtPath:regPath toPath:backup error:nil];
    NSString *text = [lines componentsJoinedByString:@"\n"];
    if (![text hasSuffix:@"\n"]) text = [text stringByAppendingString:@"\n"];
    BOOL ok = [text writeToFile:regPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    ws_log("[japanese] %u Japanese font names %s %s in user.reg", added, ok ? "mapped to" : "could NOT be mapped to",
           family.UTF8String);
}

int madeira_japanese_locale(void) { return madeira_japanese_on(); }

static void madeira_link_wine_mono(NSFileManager *fm, NSString *prefix, NSString *bundle)
{
    NSString *source = [bundle stringByAppendingPathComponent:@"wine-mono"];
    NSString *monoDir = [prefix stringByAppendingPathComponent:@"drive_c/windows/mono"];
    if (access([source stringByAppendingPathComponent:@"bin/libmono-2.0-x86.dll"].fileSystemRepresentation, R_OK) != 0)
    {
        NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
        NSString *downloaded = [support stringByAppendingPathComponent:@"WineMono/wine-mono"];
        if (access([downloaded stringByAppendingPathComponent:@"bin/libmono-2.0-x86.dll"].fileSystemRepresentation, R_OK) == 0)
            source = downloaded;
    }
    NSString *dst = [monoDir stringByAppendingPathComponent:@"mono-2.0"];
    struct stat st;

    if (access([source stringByAppendingPathComponent:@"bin/libmono-2.0-x86.dll"].fileSystemRepresentation, R_OK) != 0)
    {
        /* A link an earlier build with Mono made points into a bundle that is gone. */
        if (lstat(dst.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode))
            [fm removeItemAtPath:dst error:nil];
        dprintf(STDERR_FILENO, "[wine-mono] ml1275 neither this build nor a download has Wine Mono\n");
        return;
    }
    if (lstat(dst.fileSystemRepresentation, &st) == 0 && !S_ISLNK(st.st_mode))
    {
        dprintf(STDERR_FILENO, "[wine-mono] ml1275 C:\\windows\\mono\\mono-2.0 is the prefix's own copy; the bundled one is not linked\n");
        return;
    }
    [fm createDirectoryAtPath:monoDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm removeItemAtPath:dst error:nil];  /* self-heal a stale link on reinstall */
    if ([fm createSymbolicLinkAtPath:dst withDestinationPath:source error:nil])
        dprintf(STDERR_FILENO, "[wine-mono] ml1275 C:\\windows\\mono\\mono-2.0 -> %s wine-mono\n",
                [source hasPrefix:bundle] ? "bundle" : "downloaded");
    else
        dprintf(STDERR_FILENO, "[wine-mono] ml1275 FAILED to link C:\\windows\\mono\\mono-2.0 errno=%d\n", errno);
}

/* Wine Gecko: the MSIs Madeira downloaded (WineGecko.swift, Library/Application
 * Support/WineGecko) go into this prefix's Wine download cache, .cache/wine
 * (XDG_CACHE_HOME in engine/host/Launch.swift). The first program that needs mshtml then gets
 * Gecko from appwiz.cpl's install_from_cache, which checks the same SHA-256,
 * instead of its "Wine Gecko Installer" download window: the x86 MSI for a
 * 32-bit program, x86_64 for a 64-bit one. Renewed every session
 * (the path is per install); a real file there is the prefix's own. */
static void madeira_link_wine_gecko(NSFileManager *fm, NSString *prefix)
{
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *cache = [prefix stringByAppendingPathComponent:@".cache/wine"];
    for (NSString *name in @[ @"wine-gecko-2.47.4-x86.msi", @"wine-gecko-2.47.4-x86_64.msi" ])
    {
        NSString *source = [[support stringByAppendingPathComponent:@"WineGecko"] stringByAppendingPathComponent:name];
        NSString *dst = [cache stringByAppendingPathComponent:name];
        struct stat st;

        if (lstat(dst.fileSystemRepresentation, &st) == 0 && !S_ISLNK(st.st_mode))
            continue;
        if (access(source.fileSystemRepresentation, R_OK) != 0)
        {
            if (lstat(dst.fileSystemRepresentation, &st) == 0)
                [fm removeItemAtPath:dst error:nil];
            dprintf(STDERR_FILENO, "[wine-gecko] %s not downloaded yet; Wine asks for it if a program needs it\n", name.UTF8String);
            continue;
        }
        [fm createDirectoryAtPath:cache withIntermediateDirectories:YES attributes:nil error:nil];
        [fm removeItemAtPath:dst error:nil];
        if ([fm createSymbolicLinkAtPath:dst withDestinationPath:source error:nil])
            dprintf(STDERR_FILENO, "[wine-gecko] Wine's download cache has %s\n", name.UTF8String);
        else
            dprintf(STDERR_FILENO, "[wine-gecko] FAILED to link %s errno=%d\n", name.UTF8String, errno);
    }
}

/* A prefix the native engine used has links into that app's own folders where
 * C:\\windows\\system32 and its like should be. Without them the guest sees
 * this app's Windows files there. */
static void madeira_drop_native_links(NSString *prefix)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *windows = [prefix stringByAppendingPathComponent:@"drive_c/windows"];
    NSMutableArray *dirs = [NSMutableArray arrayWithObject:windows];
    for (NSString *d in @[ @"system32", @"syswow64", @"sysarm32", @"system32/wbem", @"syswow64/wbem", @"winsxs", @"winsxs/manifests" ]) [dirs addObject:[windows stringByAppendingPathComponent:d]];
    unsigned gone = 0;
    for (NSString *d in dirs) {
        struct stat st;
        if (lstat(d.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode)) { gone += !unlink(d.fileSystemRepresentation); continue; }
        for (NSString *n in [fm contentsOfDirectoryAtPath:d error:nil]) {
            NSString *p = [d stringByAppendingPathComponent:n];
            NSString *to = [fm destinationOfSymbolicLinkAtPath:p error:nil];
            if ([to containsString:@".app/"]) gone += !unlink(p.fileSystemRepresentation);
        }
    }
    if (gone) ws_log("[prefix] %u links to another engine's Windows files removed", gone);
}

/* Microsoft's Visual C++ runtime, when the app has it (VCRedist.swift:
 * Documents/vcruntime for 64-bit programs, Documents/vcruntime32 for 32-bit
 * ones), in place of Wine's: links in system32 and syswow64, renewed every
 * session for the app's folder can move. A game's "Wine's C++ runtime"
 * (MADEIRA_WINE_VCRT = 1) runs without them. */
static void madeira_link_vcruntime(NSFileManager *fm, NSString *prefix)
{
    const char *own = getenv("MADEIRA_WINE_VCRT"), *x86 = getenv("MADEIRA_VCREDIST_X86"); /* 1: Wine's C++ runtime for this game | 0: 32-bit programs keep Wine's */
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    unsigned linked = 0;
    for (NSArray<NSString *> *pair in @[ @[ @"vcruntime", @"system32" ], @[ @"vcruntime32", @"syswow64" ] ]) {
        NSString *from = [docs stringByAppendingPathComponent:pair[0]];
        NSString *to = [[prefix stringByAppendingPathComponent:@"drive_c/windows"] stringByAppendingPathComponent:pair[1]];
        for (NSString *n in [fm contentsOfDirectoryAtPath:to error:nil]) {
            NSString *p = [to stringByAppendingPathComponent:n];
            NSString *target = [fm destinationOfSymbolicLinkAtPath:p error:nil];
            if ([target.stringByDeletingLastPathComponent.lastPathComponent isEqualToString:pair[0]]) unlink(p.fileSystemRepresentation);
        }
        if ((own && own[0] == '1') || ([pair[0] isEqualToString:@"vcruntime32"] && x86 && x86[0] == '0')) continue;
        NSArray *dlls = [[fm contentsOfDirectoryAtPath:from error:nil] pathsMatchingExtensions:@[ @"dll", @"DLL" ]];
        if (dlls.count) [fm createDirectoryAtPath:to withIntermediateDirectories:YES attributes:nil error:nil];
        for (NSString *n in dlls) {
            NSString *p = [to stringByAppendingPathComponent:n];
            struct stat st;
            if (lstat(p.fileSystemRepresentation, &st) == 0) continue; /* (an installer's own copy stays) */
            linked += symlink([from stringByAppendingPathComponent:n].fileSystemRepresentation, p.fileSystemRepresentation) == 0;
        }
    }
    if (linked) ws_log("[vcredist] %u of Microsoft's C++ runtime DLLs in place of Wine's", linked);
}

/* Wine updates a prefix (its registry, mostly) when .update-timestamp isn't its
 * wine.inf's date, which changes with every install of the app: so that file
 * says "disable", but for once when this app's Wine sets prefixes up otherwise
 * than the one that made or last updated it. That start takes a minute more. */
static NSString *g_setup_pending; /* (what .madeira-setup says once wineboot is through) */
void madeira_prefix_was_set_up(const char *prefix_path)
{
    @autoreleasepool {
        if (g_setup_pending) [g_setup_pending writeToFile:[@(prefix_path) stringByAppendingPathComponent:@".madeira-setup"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        g_setup_pending = nil;
    }
}
static void madeira_update_prefix_once(NSString *prefix, BOOL made)
{
    NSString *bundled = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"Guest/setup"];
    NSString *mark = [prefix stringByAppendingPathComponent:@".madeira-setup"], *stamp = [prefix stringByAppendingPathComponent:@".update-timestamp"];
    NSString *now = [NSString stringWithContentsOfFile:bundled encoding:NSUTF8StringEncoding error:nil];
    if (!now) return;
    BOOL update = !made && ![[NSString stringWithContentsOfFile:mark encoding:NSUTF8StringEncoding error:nil] isEqualToString:now];
    [(update ? @"0\n" : @"disable\n") writeToFile:stamp atomically:YES encoding:NSUTF8StringEncoding error:nil];
    g_setup_pending = update || made ? now : nil;
    if (update) ws_log("[prefix] another Wine set this prefix up: it's updated now, which takes a minute");
}

void madeira_seed_prefix_if_needed(const char *prefix_path)
{
    if (!prefix_path) return;
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *prefix = @(prefix_path);
        [fm createDirectoryAtPath:prefix withIntermediateDirectories:YES attributes:nil error:nil];
        // (before the server starts: with no system.reg it would make an empty registry, and save that)
        BOOL made = ![fm fileExistsAtPath:[prefix stringByAppendingPathComponent:@".update-timestamp"]];
        if (made) {
            NSString *tgz = [NSBundle.mainBundle pathForResource:@"prefix-template" ofType:@"tar.gz"];
            if (!tgz || madeira_extract_prefix_tgz(tgz.UTF8String, prefix_path)) ws_log("[prefix] the template could NOT be unpacked");
            else ws_log("[prefix] new prefix from the template");
        }
        NSString *dosdev = [prefix stringByAppendingPathComponent:@"dosdevices"], *c = [dosdev stringByAppendingPathComponent:@"c:"];
        [fm createDirectoryAtPath:dosdev withIntermediateDirectories:YES attributes:nil error:nil];
        if (![[fm destinationOfSymbolicLinkAtPath:c error:nil] isEqualToString:@"../drive_c"]) {
            [fm removeItemAtPath:c error:nil];
            [fm createSymbolicLinkAtPath:c withDestinationPath:@"../drive_c" error:nil];
        }
        madeira_update_prefix_once(prefix, made);
        madeira_drop_native_links(prefix);
        madeira_ensure_folders(prefix);
        madeira_japanese_prefix(prefix);
        madeira_link_wine_mono(fm, prefix, NSBundle.mainBundle.bundlePath);
        madeira_link_wine_gecko(fm, prefix);
        madeira_link_vcruntime(fm, prefix);
    }
}

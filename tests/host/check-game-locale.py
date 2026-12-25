#!/usr/bin/env python3
"""Windows language per game (env.MADEIRA_GAME_LOCALE, docs/GAME_LANGUAGE.md).

A Chinese or Japanese game on a device set to another language ran on the wrong ANSI code page: Summer Pockets
(Siglus, Chinese edition) drew every character half a character after the last one.

Compiles the C part of WineProcessBridge.m (which locale a game gets, what it exports) and runs it; checks the font
names, the app's choice and what it is kept as, and the catalog from the sources.
"""
from pathlib import Path
import hashlib, os, re, shutil, subprocess, sys, tempfile

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / 'app/Madeira'
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


def read(name):
    return (APP / name).read_text(encoding='utf-8')


bridge = read('WineProcessBridge.m')
part = bridge[bridge.index('struct madeira_game_locale {'):bridge.index('static NSString *madeira_reg_escape(')]

HARNESS = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
static int madeira_cfg_get(const char *key, char *buf, int size)
{
    /* the config lines come in as CFG_<name> */
    char name[96];
    const char *v;
    snprintf(name, sizeof name, "CFG_%s", key + 4);
    if (!(v = getenv(name))) return 0;
    snprintf(buf, size, "%s", v);
    return 1;
}
''' + part + r'''
int main(void)
{
    const struct madeira_game_locale *l = madeira_game_locale();
    const char *lc, *lang, *nls;
    madeira_export_game_locale();
    lc = getenv("LC_ALL"); lang = getenv("LANG"); nls = getenv("MADEIRA_NLS_EXTRA");
    printf("%s %d %s %s %s", l ? l->id : "-", l ? l->code_page : 0, lc ? lc : "-", lang ? lang : "-", nls ? nls : "-");
    return 0;
}
'''
cc = os.environ.get('CC') or shutil.which('cc') or shutil.which('clang')
if not cc:
    print('SKIP: no C compiler')
else:
    with tempfile.TemporaryDirectory() as tmp:
        src, exe = Path(tmp) / 'locale.c', Path(tmp) / 'locale'
        src.write_text(HARNESS, encoding='utf-8')
        built = subprocess.run([cc, '-Wall', '-Wextra', '-Werror', '-o', str(exe), str(src)], capture_output=True, text=True)
        check(built.returncode == 0, 'the locale code compiles without warnings' + ('\n' + built.stderr if built.returncode else ''))

        def run(**env):
            if built.returncode:
                return ''
            return subprocess.run([str(exe)], env=env, capture_output=True, text=True).stdout

        for label, env, want in [
            ('nothing chosen: nothing is exported', {}, '- 0 - - -'),
            ('Simplified Chinese', {'MADEIRA_GAME_LOCALE': 'zh-CN'}, 'zh-CN 936 zh_CN.UTF-8 zh_CN.UTF-8 1'),
            ('Traditional Chinese', {'MADEIRA_GAME_LOCALE': 'zh-TW'}, 'zh-TW 950 zh_TW.UTF-8 zh_TW.UTF-8 1'),
            ('Japanese', {'MADEIRA_GAME_LOCALE': 'ja'}, 'ja 932 ja_JP.UTF-8 ja_JP.UTF-8 1'),
            ('a config line, any case', {'CFG_MADEIRA_GAME_LOCALE': 'ZH-cn'}, 'zh-CN 936 zh_CN.UTF-8 zh_CN.UTF-8 1'),
            ('the older MADEIRA_JAPANESE = 1 is ja', {'CFG_MADEIRA_JAPANESE': '1'}, 'ja 932 ja_JP.UTF-8 ja_JP.UTF-8 1'),
            ('MADEIRA_JAPANESE = 0 is nothing', {'MADEIRA_JAPANESE': '0'}, '- 0 - - -'),
            ('MADEIRA_GAME_LOCALE wins over MADEIRA_JAPANESE', {'MADEIRA_JAPANESE': '1', 'CFG_MADEIRA_GAME_LOCALE': 'zh-TW'},
             'zh-TW 950 zh_TW.UTF-8 zh_TW.UTF-8 1'),
            ('MADEIRA_GAME_LOCALE = 0 turns a madeira.cfg-wide MADEIRA_JAPANESE off',
             {'CFG_MADEIRA_JAPANESE': '1', 'MADEIRA_GAME_LOCALE': '0'}, '- 0 - - -'),
            ("the config's own LC_ALL of the same language is kept", {'MADEIRA_GAME_LOCALE': 'ja', 'LC_ALL': 'ja_JP.SJIS'},
             'ja 932 ja_JP.SJIS ja_JP.SJIS 1'),
            ('Hong Kong is kept for zh-TW', {'MADEIRA_GAME_LOCALE': 'zh-TW', 'LC_ALL': 'zh_HK.UTF-8'},
             'zh-TW 950 zh_HK.UTF-8 zh_HK.UTF-8 1'),
            ('zh_CN is not kept for zh-TW', {'MADEIRA_GAME_LOCALE': 'zh-TW', 'LC_ALL': 'zh_CN.UTF-8'},
             'zh-TW 950 zh_TW.UTF-8 zh_TW.UTF-8 1'),
            ('an LC_ALL alone is left as it is', {'LC_ALL': 'zh_CN.UTF-8'}, '- 0 zh_CN.UTF-8 - -'),
        ]:
            got = run(**env)
            check(got == want, label + ('' if got == want else f' (got {got!r}, want {want!r})'))

for page in re.findall(r'"\w[\w-]*",\s+"\w+\.UTF-8", \{[^}]*\},\s*(\d+),', part):
    check((APP / f'nls/extra/c_{page}.nls').exists(), f'nls/extra has code page {page}')

project = (ROOT / 'app/Madeira.xcodeproj/project.pbxproj').read_text(encoding='utf-8')
notices = (ROOT / 'THIRD-PARTY-NOTICES.md').read_text(encoding='utf-8')
for folder, font in sorted(set(re.findall(r'"(fonts-\w+)", "([\w-]+\.otf)"', part))):
    path = APP / folder / font
    check(path.exists() and hashlib.sha256(path.read_bytes()).hexdigest() in notices, f'{folder}/{font} is the file the notices name')
    check(any((APP / folder).glob('LICENSE-*.txt')) and f'/* {folder} in Resources */,' in project, f'{folder} has its licence and is in the app')

names = bridge[bridge.index('madeira_game_locale_font_names(const struct madeira_game_locale *l)\n{'):]
names = names[:names.index('\n}\n')]
decode = lambda s: re.sub(r'\\u([0-9A-F]{4})', lambda m: chr(int(m.group(1), 16)), s)
listed = [decode(n) for n in re.findall(r'@"([^"]+)"', names)]
for font in ['MS Gothic', 'ＭＳ ゴシック', 'メイリオ', 'SimSun', '宋体', '微软雅黑', 'PMingLiU', '新細明體', 'Microsoft JhengHei', '標楷體']:
    check(font in listed, f'{font} is mapped')
check(len(listed) == len(set(listed)) and all(len(n) < 32 for n in listed), "no name twice, all within Windows' 31 characters")
check(bridge.index('madeira_game_locale_prefix( prefix );') > 0 and bridge.count('madeira_export_game_locale();') == 1,
      'the font goes into the prefix before the wineserver starts, the locale out before Wine does')

prefs, bcd, library = read('LibraryPrefs.swift'), read('LibraryBCD.swift'), read('Library.swift')
ids = re.findall(r'^    \{ "([\w-]+)",', part, re.M)
swift = re.search(r'enum GameLocale: String, CaseIterable \{\s*case (.*)', prefs)
check(ids == ['ja', 'zh-CN', 'zh-TW'] and swift is not None and re.findall(r'= "([^"]+)"', swift.group(1)) == ids,
      'the app offers the locales WineProcessBridge.m knows')
check('[windowsPath] == true ? .japanese : nil' in prefs, 'a game with the old Japanese switch on stays Japanese')
check(prefs.count('japaneseKey, gameLocaleKey') == 2, 'the choice follows a moved or updated game')
check('out["japanese"] = true' in prefs and 'out["gameLocale"] = locale.rawValue' in prefs
      and 'switches["gameLocale"] as? String' in prefs, 'a shared setup carries it, Japanese under its old name')
back = bcd[bcd.index('static func applyGameLocale('):]
back = back[:back.index('\n    }\n')]
check(back.index('unsetenv("LC_ALL")') < back.index('setenv("MADEIRA_GAME_LOCALE"') and 'lc.hasPrefix("zh")' in back,
      "an earlier game's locale is taken back before this one's is set")
check(library.count('LibraryPrefs.GameLocale.allCases') == 2 and library.count('.padItem("gx-locale"') == 2,
      'the menu is on Fixes and on Compatibility, with a pad highlight')
catalog = read('ConfigCatalog.generated.swift')
check('key: "env.MADEIRA_GAME_LOCALE"' in catalog and 'key: "env.MADEIRA_JAPANESE"' in catalog, 'both lines are in the catalog')

sys.exit(1 if failures else 0)

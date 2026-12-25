#!/usr/bin/env python3
"""What a session is given to run (engine/host/Launch.swift), run on this Mac.

The program and its folder as the guest names them (other drives, names in
another case, no way out with ..), the desktop it is on, Windows' services,
the Japanese locale, what is refused, and that a log never shows a password.
Config files: check-cfg-game.py. Arguments: check-launch-arguments.py. Needs
macOS and swiftc.
"""
import sys
from pathlib import Path
import case_volume
import launch_harness

failures = 0
EXPLORER = 'C:\\windows\\system32\\explorer.exe'
HOME = '/home/user/.wine'


def check(cond, text, detail=None):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + text + ('' if cond or detail is None else f' ({detail!r})'))
    failures += not cond


with case_volume.folder() as tmp:
    h = launch_harness.Harness(tmp)
    for f in ('Games/Some Game/Bin/Game.exe', 'Games/Some Game/Data/x.txt', 'Games/größe/日本.exe'):
        (h.drive / f).parent.mkdir(parents=True, exist_ok=True)
        (h.drive / f).write_bytes(b'MZ')
    other = Path(tmp).resolve() / 'other drive'
    (other / 'Tool').mkdir(parents=True)
    (other / 'Tool/tool.exe').write_bytes(b'MZ')
    (h.prefix / 'dosdevices/d:').symlink_to(other)
    NAMES = ('MADEIRA_ARGS', 'MADEIRA_WORKDIR', 'MADEIRA_SCREEN_W', 'MADEIRA_SCREEN_H', 'MADEIRA_SERVICES', 'MADEIRA_JAPANESE', 'LC_ALL', 'MADEIRA_CPU_COUNT',
             'MADEIRA_DOCK_SESSION', 'MADEIRA_DOCK_INSTALLS_SESSION')

    def launch(exe, cfg=None, game=None, programs=(), **env):
        r = h.run([{'env': {**dict.fromkeys(NAMES), 'MADEIRA_EXE': exe, **env}, 'cfg': cfg, 'game': game, 'programs': list(programs)}])[0]
        return r['launch'], r

    l, _ = launch('C:\\Games\\Some Game\\Bin\\Game.exe', MADEIRA_ARGS='-a "b c"')
    check(l['argv'] == ['/opt/wine/lib/wine/x86_64-unix/wine', EXPLORER, '/desktop=Default,1280x720', 'C:\\Games\\Some Game\\Bin\\Game.exe', '-a', 'b c'], 'a program on a desktop of its own', l['argv'])
    check(l['cwd'] == HOME + '/drive_c/Games/Some Game/Bin', 'starts in its own folder', l['cwd'])
    check(l['env']['WINEPREFIX'] == HOME and l['env']['HOME'] == '/home/user', "the guest's own home and prefix")
    check(l['display'] == '1280x720' and l['cpus'] == 4, 'the default screen and processors')
    l, _ = launch('c:\\games\\SOME GAME\\bin\\GAME.EXE')
    check(l is not None and l['cwd'] == HOME + '/drive_c/Games/Some Game/Bin', 'names in another case are found', l)
    l, _ = launch('C:\\Games\\größe\\日本.exe')
    check(l is not None and l['cwd'] == HOME + '/drive_c/Games/größe', 'names outside ASCII are found', l)
    l, _ = launch('C:\\Games\\Some Game\\Bin\\Game.exe', MADEIRA_WORKDIR='C:\\Games\\some game\\data')
    check(l['cwd'] == HOME + '/drive_c/Games/Some Game/Data', "the launch's working folder", l['cwd'])
    l, _ = launch('D:\\Tool\\tool.exe')
    check(l['cwd'] == HOME + '/dosdevices/d:/Tool', 'a program on another drive', l['cwd'])
    for bad in ('C:\\Games\\Some Game\\..\\..\\..\\x', 'E:\\Nowhere', 'C:\\Games\\No Such'):
        l, _ = launch('winecfg.exe', MADEIRA_WORKDIR=bad)
        check(l['cwd'] == HOME + '/drive_c', f'a working folder that is not there or leads out ({bad}): drive C:', l['cwd'])
    l, _ = launch('winecfg.exe')
    check(l['argv'][-1] == 'C:\\windows\\system32\\winecfg.exe', "a name alone is one of Windows' own programs", l['argv'])
    l, r = launch('C:\\Games\\Some Game\\Bin\\Gone.exe')
    check(l is None and any('there is no C:\\Games' in x for x in r['log']), 'a program that is not there is refused, and said', r['log'])
    l, r = launch('winecfg.exe', MADEIRA_ARGS='"open')
    check(l is None, 'arguments that are malformed are refused')

    gl = lambda **k: launch('winecfg.exe', programs=['opengl32.dll'], **k)[0]['env'].get('WINEDLLOVERRIDES', '')
    check(gl() == 'opengl32=n,b' and launch('winecfg.exe')[0]['env'].get('WINEDLLOVERRIDES', '') == '', 'OpenGL on Direct3D 12 when the app has it', gl())
    check(gl(cfg='env.MADEIRA_OPENGL = 0\n') == '' and gl(cfg='env.WINEDLLOVERRIDES = opengl32=b\n') == 'opengl32=b', 'not when a config says otherwise')

    l, _ = launch('winecfg.exe', MADEIRA_SCREEN_W='1408', MADEIRA_SCREEN_H='648', MADEIRA_CPU_COUNT='99')
    check(l['display'] == '1408x648' and l['argv'][2] == '/desktop=Default,1408x648' and l['cpus'] == 16, "the session's screen; at most 16 processors", l)
    check(l['env'].get('WINEFEXWASM_NOSERVICES') == '1', "a program by itself goes without Windows' services")
    l, _ = launch('winecfg.exe', MADEIRA_SERVICES='1')
    check('WINEFEXWASM_NOSERVICES' not in l['env'], 'unless it asks for them')
    l, _ = launch('explorer.exe', MADEIRA_ARGS='/desktop=shell,1280x720 "C:\\Games\\Some Game\\Bin\\Game.exe" -x')
    check(l['argv'][1:] == [EXPLORER, '/desktop=shell,1280x720', 'C:\\Games\\Some Game\\Bin\\Game.exe', '-x'] and 'WINEFEXWASM_NOSERVICES' not in l['env'],
          'the Wine desktop: explorer once, with services', l['argv'])
    DOCK = '/desktop=madeira,1280x720 C:\\windows\\system32\\dockhost.exe'
    l, _ = launch('explorer.exe', MADEIRA_ARGS=DOCK, MADEIRA_DOCK_SESSION='1')
    check(l['env'].get('WINEFEXWASM_NOSERVICES') == '1' and l['tune']['thread']['unitBudget'] == 5000 and l['tune']['kernel']['pagedFramesMB'] == 96,
          "a game beside Steam's client: no services, and less kept in memory", l['tune'])
    l, _ = launch('explorer.exe', MADEIRA_ARGS=DOCK, MADEIRA_DOCK_SESSION='1', cfg='engine-tune = {"kernel":{"pagedFramesMB":160},"thread":{"threadStats":true}}\n')
    check(l['tune']['kernel'] == {'pagedFramesMB': 160, 'pagedTightMB': 700} and l['tune']['thread'] == {'unitBudget': 5000, 'threadStats': True}, 'what madeira.cfg says of the engine stands, the rest stays', l['tune'])
    l, _ = launch('explorer.exe', MADEIRA_ARGS=DOCK, MADEIRA_DOCK_SESSION='1', MADEIRA_DOCK_INSTALLS_SESSION='1')
    check('WINEFEXWASM_NOSERVICES' not in l['env'] and l['tune'] == {}, 'one-time installs: with services, tuned as ever', l['tune'])

    for how, r in (('its setting', launch('winecfg.exe', MADEIRA_JAPANESE='1')), ('madeira.cfg', launch('winecfg.exe', cfg='env.MADEIRA_JAPANESE = 1\n')),
                   ("the game's config", launch('winecfg.exe', cfg='env.MADEIRA_JAPANESE = 0\n', game='env.MADEIRA_JAPANESE = 1\n'))):
        check(r[0]['env'].get('LC_ALL') == r[0]['env']['LANG'] == 'ja_JP.UTF-8', 'Japanese locale by ' + how, r[0]['env'])
    l, _ = launch('winecfg.exe', cfg='env.MADEIRA_JAPANESE = 1\nenv.LC_ALL = ja_JP.SJIS\n')
    check(l['env']['LC_ALL'] == l['env']['LANG'] == 'ja_JP.SJIS', 'a Japanese locale the config chose is kept', l['env'])
    l, _ = launch('winecfg.exe')
    check('LC_ALL' not in l['env'] and l['env']['LANG'].endswith('.UTF-8'), "else the device's language", l['env'])

    l, r = launch('winecfg.exe', MADEIRA_ARGS='-token FAKE-SECRET --password="FAKE SECRET" -windowed')
    check(l['argv'][-4:] == ['-token', 'FAKE-SECRET', '--password=FAKE SECRET', '-windowed'], 'the program gets its arguments whole', l['argv'])
    check(not any('SECRET' in x for x in r['log']) and any('<redacted>' in x for x in r['log']) and any('-windowed' in x for x in r['log']),
          'the log has them without the token and the password', r['log'])

print('check-launch:', f'{failures} FAILED' if failures else 'OK')
sys.exit(1 if failures else 0)

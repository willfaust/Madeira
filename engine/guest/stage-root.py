#!/usr/bin/env python3
"""What the app ships of the guest: out/guest/stage/Guest (copied into the bundle).

  Guest/root     the guest's /opt/wine, /lib and /etc
  Guest/prefix   the Windows files under a new prefix (C:\\windows and what Wine
                 puts in Program Files), read-only: the guest sees them below
                 the user's own prefix (host/fs). A file Wine has in both
                 places (system32 and its own DLL directory) is stored once;
                 prefix/.madeira-aliases says where.
  Guest/id       names this set of files
  Guest/setup    names how this Wine sets up a prefix (its wine.inf, for both
                 kinds of programs): one set up otherwise is updated (WinePrefix.m)
and, with --template, app/MadeiraAppStore/prefix-template.tar.gz: what a new prefix
starts with as files of its own (the registry, the user's folders).

  engine/guest/stage-root.py [--template]

Needs build-wine.sh's install, a prefix made with it (make-prefix.sh) and,
for Direct3D, build-graphics.sh's DLLs in out/guest/graphics/{x86_64-windows,i386-windows,x86_64-unix}.
"""
import concurrent.futures, filecmp, gzip, hashlib, io, os, re, shutil, subprocess, sys, tarfile
ROOT = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..'))
G = os.environ.get('MADEIRA_GUEST_OUT', os.path.join(ROOT, 'engine/out/guest'))
L = os.environ.get('LLVM_BIN', '/opt/homebrew/opt/llvm/bin')
WINE, PREFIX, STAGE = G + '/wine-install/opt/wine', G + '/macroot/home/user/.wine-template', G + '/stage/Guest'

def is_pe(p):
    with open(p, 'rb') as f: return f.read(2) == b'MZ'
def builtin(p):
    # -> the machine of a DLL or program Wine built (the marker it knows them by), or None
    with open(p, 'rb') as f: h = f.read(4096)
    if h[:2] != b'MZ' or h[0x40:0x50] != b'Wine builtin DLL': return None
    pe = int.from_bytes(h[0x3c:0x40], 'little')
    return {0x8664: 'x86_64', 0x14c: 'i386'}.get(int.from_bytes(h[pe + 4:pe + 6], 'little'))
def is_elf(p):
    with open(p, 'rb') as f: return f.read(4) == b'\x7fELF'
def strip(p):
    # (debug information is most of what llvm-mingw's DLLs weigh; the marker Wine knows its own DLLs by stays)
    if is_pe(p) or is_elf(p): subprocess.run([L + '/llvm-strip', '--strip-debug', p], stderr=subprocess.DEVNULL)
def copy(src, dst):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copyfile(src, dst)
    shutil.copymode(src, dst)

def main():
    if os.path.isdir(STAGE): shutil.rmtree(STAGE)
    out, done = STAGE + '/root', []
    # Wine: programs, DLLs of both machines, unix libraries, NLS files and fonts
    for d, dirs, files in os.walk(WINE):
        rel = os.path.relpath(d, WINE)
        if rel.startswith(('share/man', 'share/applications')): continue
        for f in files:
            p, q = os.path.join(d, f), os.path.join(out, 'opt/wine', rel, f)
            if f.endswith('.a'): continue # (every .so stays: a DLL without its Unix half doesn't load, or crashes, and takes the program with it)
            os.makedirs(os.path.dirname(q), exist_ok=True)
            if os.path.islink(p): continue # (bin/: names for the loader, which starts by its own)
            copy(p, q)
            done.append(q)
    # Direct3D (DXMT, madeira-d3d12) in place of Wine's
    for sub, to in (('x86_64-windows', 'lib/wine/x86_64-windows'), ('i386-windows', 'lib/wine/i386-windows'), ('x86_64-unix', 'lib/wine/x86_64-unix')):
        src = f'{G}/graphics/{sub}'
        for f in sorted(os.listdir(src)) if os.path.isdir(src) else []:
            q = os.path.join(out, 'opt/wine', to, f)
            copy(os.path.join(src, f), q)
            done.append(q)
    # Direct3D 11 comes in two: d3d11-app's calls are carried out by DXMT in the
    # app, as arm64 code (engine/host/graphics), d3d11-guest is DXMT itself. Which
    # one a session has, WINEDLLPATH says (engine/host/Launch.swift). 32-bit
    # programs have the second either way.
    wine = out + '/opt/wine/lib/wine/'
    if os.path.isfile(f'{G}/graphics/stream/d3d11.dll'):
        for where, arch, p in (('app', 'x86_64', f'{G}/graphics/stream/d3d11.dll'), ('app', 'i386', wine + 'i386-windows/d3d11.dll'),
                               ('guest', 'x86_64', wine + 'x86_64-windows/d3d11.dll'), ('guest', 'i386', wine + 'i386-windows/d3d11.dll')):
            q = f'{out}/opt/wine/lib/d3d11-{where}/{arch}-windows/d3d11.dll'
            copy(p, q)
            subprocess.run([f'{G}/wine-tools/tools/winebuild/winebuild', '--builtin', q], check=True) # (Wine loads its own from there)
            done.append(q)
        for arch in ('x86_64', 'i386'):
            os.unlink(f'{wine}{arch}-windows/d3d11.dll')
        done = [p for p in done if os.path.exists(p)]
    # the C library and what Wine's unix side loads
    for f in sorted(os.listdir(G + '/sysroot/lib')):
        p = f'{G}/sysroot/lib/{f}'
        # (libx.so -> libx.so.1 -> libx.so.1.2: programs load the middle one)
        if '.so' not in f or (os.path.islink(p) and f.endswith('.so')) or re.search(r'\.so\.\d+\.\d', f): continue
        q = f'{out}/lib/{f}'
        os.makedirs(os.path.dirname(q), exist_ok=True)
        copy(p, q) # (a link's file under each name something loads it by: no links in an app's bundle)
        done.append(q)
    os.makedirs(out + '/etc/ssl/certs', exist_ok=True)
    copy(ROOT + '/app/Madeira/cacert.pem', out + '/etc/ssl/certs/ca-certificates.crt')
    open(out + '/etc/passwd', 'w').write('madeira:x:501:501:madeira:/home/user:/bin/sh\n')
    open(out + '/etc/group', 'w').write('madeira:x:501:\n')
    # the prefix's Windows files: once, if Wine's directories have them
    aliases, dirs_only = [], []
    if os.path.isdir(WINE + '/lib/wine/i386-windows'): # (wineboot makes it only when it can run 32-bit programs)
        dirs_only.append('drive_c/windows/syswow64')
        os.makedirs(STAGE + '/prefix/drive_c/windows/syswow64')
    own = {'x86_64': WINE + '/lib/wine/x86_64-windows', 'i386': WINE + '/lib/wine/i386-windows'}
    for d, dirs, files in os.walk(PREFIX + '/drive_c'):
        rel = os.path.relpath(d, PREFIX)
        if rel.startswith('drive_c/users'): continue
        os.makedirs(f'{STAGE}/prefix/{rel}', exist_ok=True)
        dirs_only.append(rel)
        for f in files:
            p = os.path.join(d, f)
            if os.path.islink(p): continue
            made = builtin(p) # (one of Wine's: as it is now, also when it was built again since the prefix was made)
            for arch, o in own.items():
                if os.path.isfile(f'{o}/{f}') and (made == arch or filecmp.cmp(p, f'{o}/{f}', shallow=False)):
                    aliases.append(f'{rel}/{f}\topt/wine/lib/wine/{arch}-windows/{f}')
                    break
            else:
                q = f'{STAGE}/prefix/{rel}/{f}'
                copy(p, q)
                done.append(q)
    # OpenGL for 64-bit programs, on Direct3D 12 (build/mesa-d3d12, if it was built)
    for f in sorted(os.listdir(G + '/opengl')) if os.path.isdir(G + '/opengl') else []:
        copy(f'{G}/opengl/{f}', f'{STAGE}/prefix/drive_c/windows/system32/{f}' if f.endswith('.dll') else f'{out}/opt/wine/share/licenses/opengl/{f}')
    # Madeira's own programs: Dock's host, and stand-ins for stores' clients (build/{madeira-dock,epic-parent,gog-galaxy-service})
    for f in sorted(os.listdir(G + '/programs')) if os.path.isdir(G + '/programs') else []:
        copy(f'{G}/programs/{f}', f'{STAGE}/prefix/drive_c/windows/system32/{f}')
    # (the prefix's file only says that there's a builtin)
    aliases = [a for a in aliases if not a.endswith('-windows/d3d11.dll')]
    aliases += [f'drive_c/windows/{d}/d3d11.dll\topt/wine/lib/d3d11-app/{a}-windows/d3d11.dll' for d, a in (('system32', 'x86_64'), ('syswow64', 'i386')) if os.path.isfile(f'{out}/opt/wine/lib/d3d11-app/{a}-windows/d3d11.dll')]
    # (a builtin DLL loads only if the prefix has a file for it: DXMT's own, 32-bit files a prefix made without them lacks)
    have = {a.split('\t')[0].lower() for a in aliases}
    for arch, sysdir in (('x86_64', 'system32'), ('i386', 'syswow64')):
        for f in sorted(os.listdir(f'{out}/opt/wine/lib/wine/{arch}-windows')):
            rel = f'drive_c/windows/{sysdir}/{f}'
            if f.endswith(('.dll', '.exe', '.drv', '.ocx', '.cpl', '.acm', '.ax', '.tlb', '.com', '.ds')) and rel.lower() not in have and not os.path.exists(f'{STAGE}/prefix/{rel}'):
                aliases.append(f'{rel}\topt/wine/lib/wine/{arch}-windows/{f}')
    open(STAGE + '/prefix/.madeira-aliases', 'w').write(''.join(sorted(a + '\n' for a in aliases)))
    with concurrent.futures.ThreadPoolExecutor(8) as ex: list(ex.map(strip, done))
    arches = [a for a in ('x86_64', 'i386') if os.path.isdir(f'{WINE}/lib/wine/{a}-windows')]
    open(STAGE + '/setup', 'w').write(hashlib.sha256(open(WINE + '/share/wine/wine.inf', 'rb').read() + ' '.join(arches).encode()).hexdigest()[:16] + '\n')
    h = hashlib.sha256()
    for d, dirs, files in os.walk(STAGE):
        dirs.sort()
        for f in sorted(files):
            p = os.path.join(d, f)
            h.update(os.path.relpath(p, STAGE).encode() + b'\0')
            h.update(os.readlink(p).encode() if os.path.islink(p) else hashlib.sha256(open(p, 'rb').read()).digest())
    open(STAGE + '/id', 'w').write(h.hexdigest()[:16] + '\n')
    if '--template' in sys.argv: template(dirs_only)
    size = lambda p: sum(os.lstat(os.path.join(d, f)).st_size for d, _, fs in os.walk(p) for f in fs) / 1e6
    print(f'{STAGE}: root {size(out):.0f} MB, prefix {size(STAGE + "/prefix"):.0f} MB, {len(aliases)} files stored once, id {h.hexdigest()[:16]}')

def template(windows_dirs):
    """Same files, same archive: no times, one owner."""
    t = io.BytesIO()
    with tarfile.open(fileobj=t, mode='w', format=tarfile.USTAR_FORMAT) as tar:
        def add(name, data=None):
            i = tarfile.TarInfo('prefix/' + name if name else 'prefix')
            i.uid = i.gid = 501
            i.mtime = 1735689600
            if data is None: i.type, i.mode = tarfile.DIRTYPE, 0o755; tar.addfile(i)
            else: i.size, i.mode = len(data), 0o644; tar.addfile(i, io.BytesIO(data))
        add('')
        dirs = set(windows_dirs)
        for d, ds, fs in os.walk(PREFIX + '/drive_c/users'): dirs.add(os.path.relpath(d, PREFIX))
        for n in ('Documents', 'Desktop', 'Downloads', 'Music', 'Pictures', 'Videos', 'Saved Games', 'AppData/Local', 'AppData/LocalLow', 'AppData/Roaming'):
            parts = ('drive_c/users/madeira/' + n).split('/')
            for k in range(3, len(parts) + 1): dirs.add('/'.join(parts[:k]))
        for d in sorted(dirs): add(d)
        for f in ('system.reg', 'user.reg', 'userdef.reg'): add(f, open(f'{PREFIX}/{f}', 'rb').read())
        # (the prefix is made for this Wine: no update when the app's files get new times)
        add('.update-timestamp', b'disable\n')
    dst = ROOT + '/app/MadeiraAppStore/prefix-template.tar.gz'
    with open(dst, 'wb') as f, gzip.GzipFile('', 'wb', 9, f, mtime=0) as z: z.write(t.getvalue())
    print(f'{dst}: {os.path.getsize(dst) / 1e3:.0f} KB')

main()

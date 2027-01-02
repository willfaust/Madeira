#!/usr/bin/env python3
"""Madeira's built-in recommended settings per game (owner's decision 2026-10-09).

Source checks (every host): the lists in app/Madeira/GameRecommendations.swift
match the working lists they were taken from (Red Dead Redemption 2's line for
line), every key that is not env.NAME is one Madeira reads (the generated
settings catalog), no list overrides Social Club's DLLs, and the app applies them where the owner asked: a game's first sight (library
start-up, saving an entry, Game details, a start) and Reset to Recommended at
the bottom of Game details. Every game's own list ends with madeira-bcd's
defaults where upstream's differ, because madeira-bcd's games ran with them: MADEIRA_FREE_DELAY_MS = 2000, MADEIRA_CTX_CPU_AREA = 2 (madeira-bcd's
fuller GetThreadContext; 1 is the control-only form) and MADEIRA_WAIT_CHILDREN = 1
(opt-in here) and MADEIRA_JIT_DUMP = 0 (here the JIT-pool dump is on by
default; madeira-bcd's is opt-in). The standard list, which every other game and
the Desktop get, has none of them (version 3): MADEIRA_FREE_DELAY_MS keeps a
released block's addresses taken, so an allocator that reserves, releases and
reserves again inside that range spins (Madeira Dock before Thumper). No list names madeira-bcd's dxgi-src.dll / d3d11-src.dll
switches (env.MADEIRA_DXGI_SRC, env.MADEIRA_D3D11_SRC): here DXMT's own dxgi.dll
and d3d11.dll carry those changes.

The Swift fixture (macOS CI) compiles the real GameRecommendations.swift and
GameRecommendationsApply.swift against small stand-ins for the app types and
checks how games are recognised (Steam games by App ID or by their folder
under steamapps\\common, every other game by its program's name, GTA V
Enhanced inside or outside a Steam library) and the first-sight, update and
reset rules, the Desktop's too. Linux hosts without Swift run the source checks; --require-swift
turns a missing compiler into a failure.
"""
from pathlib import Path
import argparse
import os
import re
import shutil
import subprocess
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument('--require-swift', action='store_true')
args = parser.parse_args()
root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
lists_src = (app / 'GameRecommendations.swift').read_text()
apply_src = (app / 'GameRecommendationsApply.swift').read_text()
library = (app / 'Library.swift').read_text()
prefs = (app / 'LibraryPrefs.swift').read_text()
content = (app / 'ContentView.swift').read_text()
profiles = (app / 'GameProfiles.swift').read_text()
catalog = (app / 'ConfigCatalog.generated.swift').read_text()
project = (root / 'app/Madeira.xcodeproj/project.pbxproj').read_text()


def block(source, start, end):
    i = source.index(start)
    return source[i:source.index(end, i) + len(end)]


# The lists, as Swift sees them: the multi-line literal loses its closing
# delimiter's indentation.
presets, newer = {}, {}
for m in re.finditer(r'static let (\w+) = GameRecommendation\(\n\s*id: "([^"]+)", title: "([^"]+)", version: (\d+),\n'
                     r'\s*config: """\n(.*?)\n( *)"""(?:,\n(.*?))?\)\n', lists_src, re.S):
    name, ident, title, version, body, indent, switches = m.groups()
    # Swift's escape for a backslash is the only one the lists use (.be\\vc_redist).
    assert '\\' not in body.replace('\\\\', ''), (ident, 'a Swift escape other than \\\\')
    body = body.replace('\\\\', '\\')
    lines = [line[len(indent):] if line.startswith(indent) else line for line in body.split('\n')]
    entry = dict(name=name, title=title, version=int(version), lines=lines, switches=' '.join((switches or '').split()))
    if ident in presets:
        # (bring-back-lists, Dec 21 2026) a newer version of a list behind its own switch keeps the list's id, so the
        # record of what was applied carries over; it is checked on its own below.
        newer.setdefault(ident, []).append(entry)
        continue
    presets[ident] = entry
# The Steam titles merged on 2026-10-26 from community tested lists (GameRecommendations.steamTitles); Dark Souls III
# has its own tested list (darkSoulsIII), which replaced the community one.
MERGED = {'enshrouded', 'teardown', 'msfs-2024', 'counter-strike-2', 'breakneck', 'spelunky-2', 'albion-online', 'hogwarts-legacy',
          'metal-gear-solid-v', 'stellar-blade-demo', 'star-wars-galactic-racer', 'minecraft-dungeons-2', 'minecraft-dungeons', 'sbox', 'plutonium', 'doom-2016', 'sonic-x-shadow-generations', 'sonic-racing-crossworlds-demo', 'pragmata', 'tunnel-escape', 'demon-slayer-hinokami', 'yakuza-kiwami-r', 'servant-of-the-lake', 'overwatch-2', 'denshattack', 'portal', 'yume-nikki', 'hades-ii', 'la-noire', 'final-fantasy-resonance-demo', 'metaphor-refantazio', 'dying-light-2', 'baldurs-gate-3',
          'no-rest-for-the-wicked', 'quaver', 'dying-light', 'beamng-drive', 'monster-hunter-stories-3-trial', 'pwaat',
          'american-truck-simulator', 'marvels-spider-man-miles-morales', 'diablo-ii-resurrected', 'clair-obscur-expedition-33', 'gtasa-de-steam', 'unrailed-2-back-on-track',
          'blazblue-entropy-effect', 'marvels-spider-man-remastered', 'marvels-spider-man-2', 'raidou-remastered', 'yakuza-like-a-dragon', 'yakuza-5-remastered',
          'batman-arkham-city-goty', 'batman-arkham-asylum', 'hollow-knight-silksong', 'terraria', 'rimworld', 'supermarket-simulator', 'mewgenics', 'trails-in-the-sky-1st-chapter', 'subnautica-2', 'rdr1-steam', 'resident-evil-requiem', 'resident-evil-requiem-demo',
          'life-is-strange-remastered', 'life-is-strange-2', 'project-zomboid', 'spiderheck', 'rounds', 'plateup',
          'final-fantasy-tactics-ivalice-chronicles', 'jetboard-joust', 'dead-as-disco', 'tung', 'sekiro-shadows-die-twice', 'stardew-valley', 'slay-the-spire-2',
          'glyphica-typing-survival', 'football-manager-27', 'the-adventures-of-elliot', 'the-escapists-2', 'aokana', 'lego-city-undercover', 'warriors-orochi-3-ultimate', 'dragon-ball-sparking-zero', 'senren-banka', 'garrys-mod', 'persona-3-reload', 'grounded', 'innerspace', 'satisfactory-steam', 'tekken-8', 'blue-prince', 'the-forest', 'steep', 'just-cause-2', 'goals', 'dotnet-large-heap', 'cyberpunk-2077', 'resident-evil-5', 'euro-truck-simulator-2', 'welcome-to-elderfield', 'dawn-of-defiance', 'shadow-of-the-tomb-raider', 'pacific-drive', 'digimon-story-time-stranger', 'the-last-of-us-part-i',
          # player-fix-lists (Dec 23 2026)
          'sons-of-the-forest', 'buckshot-roulette', 'grand-theft-auto-iii', 'dirt-town', 'rise-of-the-tomb-raider', 'just-volleyball', 'sonic-sega-all-stars-racing', 'professor-layton-new-world-of-steam', 'meccha-chameleon', 'half-sword-demo', 'iracing-arcade', 'runescape-dragonwilds', 'fnaf-remake-maps', 'cities-skylines', 'kena-bridge-of-spirits', 'magical-girl-witch-trials', 'sheepy-a-short-adventure', 'etrian-odyssey-hd', 'hi-fi-rush', 'totally-reliable-delivery-service', 'sleeping-dogs-definitive-edition', 'yandere-simulator'}
assert set(presets) == {'rdr2-steam', 'rdr2-other', 'gta5e-steam', 'gta5e-other', 'gta5l-steam', 'gta5l-other', 'gta4-steam',
                        'ghost-of-tsushima', 'god-of-war', 'horizon-zero-dawn', 'horizon-forbidden-west', 'ratchet-clank-rift-apart',
                        'crysis-remastered', 'crysis-2-remastered', 'crysis-3-remastered', 'rockstar-launcher', 'rockstar-launcher-setup',
                        'battle-net', 'battle-net-setup', 'steam-big-picture', 'rocket-league', 'dark-souls-remastered', 'dark-souls-iii', 'fallout-new-vegas', 'fallout-3', 'black-ops-1', 'black-ops-2', 'borderlands-2',
                        'standard', 'melonloader', 'avicii-invector', 'planet-crafter', 'final-fantasy-resonance', 'sonic-generations', 'detroit-become-human', 'halo-mcc', 'deep-rock-galactic',
                        'black-ops-3', 'state-of-decay-2', 'nier-automata', 'resident-evil-village', 'viewfinder', 'peak', 'ori-and-the-will-of-the-wisps', 'spaceengine', 'roblox-studio', 'forza-horizon-5', 'forza-horizon-4', 'aau-black-site', 'hollow-knight', 'library-of-ruina', 'white-knuckle', 'lunar-eclipse',
                        'f1-2020', 'cult-of-the-lamb', 'risk-of-rain-2', 'kerbal-space-program', 'far-cry-3', 'far-cry-4', 'max-payne-3', 'mighty-no-9', 'outlast', 'dmc-devil-may-cry', 'sable', 'deadlock', 'hearts-of-iron-iv', 'modern-warfare-3-2011-mp', 'persona-5-royal', 'jurassic-world-evolution-2', 'graveyard-keeper', 'riders-republic', 'trackmania', 'company-of-heroes-2', 'race-the-sun', 'haven', 'inside',
                            'resident-evil-4', 'danganronpa-v3', 'sonic-frontiers', 'songs-of-syx', 'project-diva-mega-mix', 'final-fantasy-xiii', 'control-resonant', 'nfs-underground-2', 'singularity', 'limbo', 'inzoi', 'mechwarrior-5-clans', 'dead-island-definitive'} | MERGED, \
    sorted(presets)
assert ('static let all = [rdr2Steam, rdr2Other, gta5EnhancedSteam, gta5EnhancedOther, gta5LegacySteam, gta5LegacyOther, gta4Steam,\n'
        '                      ghostOfTsushima, godOfWar, horizonZeroDawn, horizonForbiddenWest, ratchetClankRiftApart, crysisRemastered,\n'
        '                      crysis2Remastered, crysis3Remastered, rockstarLauncher, rockstarLauncherSetup, battleNet, battleNetSetup,\n'
        '                      steamBigPicture, rocketLeague,\n'
        '                      darkSoulsRemastered, darkSoulsIII, falloutNewVegas, fallout3, blackOps1, blackOps2, blackOps3, borderlands2, residentEvilRequiemV4, residentEvilRequiemV5, residentEvilRequiemV6, residentEvilRequiemV7, residentEvilRequiemV8, residentEvilRequiemV9, residentEvilRequiemV10, residentEvilRequiemV11, residentEvilRequiemDemoV2, residentEvilRequiemDemoV3, residentEvilRequiemDemoV4, residentEvilRequiemDemoV5, stateOfDecay2, nierAutomata, residentEvilVillage, viewfinder, peak, oriWillOfTheWisps, spaceEngine, robloxStudio, standard, melonLoader]\n'
        '        + steamTitles.map(\\.list)') in lists_src
# The Rockstar Games Launcher outside Steam (logs 91-93, 2026-10-28): Launcher.exe in its own folder gets the
# launcher chain's lines, its installer the standard line; both start in the Wine desktop with Windows services.
assert ('        case "launcher.exe" where Array(parts.dropLast().suffix(2)) == ["rockstar games", "launcher"]:\n'
        '            // The Rockstar Games Launcher outside Steam; another publisher\'s Launcher.exe gets nothing here.\n'
        '            return rockstarLauncher\n'
        '        case "rockstar-games-launcher.exe":\n'
        '            return rockstarLauncherSetup\n') in lists_src
for ident in ('rockstar-launcher', 'rockstar-launcher-setup'):
    assert presets[ident]['switches'].endswith('launchMode: "desktop", startServices: true'), (ident, presets[ident]['switches'])
launcher_lines = set(presets['rockstar-launcher']['lines'])
for line in ('env.MADEIRA_SC_PA_POOLS = 2', 'env.MADEIRA_X64_IMAGE_NOCOPY = 1', 'pool-low = 1', 'pool-split = 1',
             'env.MADEIRA_POOL_LOW_IMAGES = 1', 'env.MADEIRA_SPAWN_BLOCK = RockstarErrorHandler;.be\\vc_redist',
             'env.DXMT_SMALL_RINGS = Launcher.exe;SocialClubHelper.exe'):
    assert line in launcher_lines, ('rockstar-launcher', line)
assert not any(l.startswith('env.MADEIRA_SPAWN_BLOCK') for l in presets['rockstar-launcher-setup']['lines']), \
    'the installer runs its embedded vc_redist'
# [battle-net] Battle.net (version 4 from the old builds, home page at 60 FPS) and its installer: both start in the
# Wine desktop with Windows services; Battle.net.exe is a 32-bit Chromium, so none of the 64-bit Chromium lines.
assert ('        case "battle.net launcher.exe", "battle.net.exe":\n'
        '            // [battle-net] Blizzard\'s Battle.net app, wherever it was installed.\n'
        '            return battleNet\n'
        '        case "battle.net-setup.exe":\n'
        '            return MadeiraConfig.flag("MADEIRA_BATTLE_NET_SETUP_LIST") ? battleNetSetupV2 : battleNetSetup\n') in lists_src
for ident in ('battle-net', 'battle-net-setup'):
    assert presets[ident]['switches'].endswith('launchMode: "desktop", startServices: true'), (ident, presets[ident]['switches'])
bnet_lines = presets['battle-net']['lines']
# Version 5 (BattleNet Test 9, 2026-11-15): web fonts off, or its pages draw no text.
assert presets['battle-net']['version'] == 16   # v16 = v15 + Overwatch 2 subpage read guard, section mtrack, codebuf-once, stale-noexec, and debug traces off; v15 (ow2-guest-view) = v14 + two lines for Overwatch.exe alone; v14 (ow2-screen) = v13 + a 16:9 screen of 720 lines and no Direct3D 12 for Overwatch.exe; v13 (ow2-bnet-installer) = v12 + own writes for Overwatch.exe alone; v12 (volume-c-device) = v11 + the C: volume opens; v11 (ow2-multiblock-off) = v10 + multiblock off for Overwatch.exe alone + its quit trace; v10 (ow2-steam-list) = v9 + Overwatch's data-sync and fault-guard lines; v9 (bnettest20): the proven try10 config + env.MADEIRA_SHARED_SECTION_EXEC = 1 (games/battlenet/try11-ow2.txt)
# ow2-guest-view + subpage-read + section-mtrack: for Overwatch.exe alone.
for key in ('MADEIRA_VQ_GUEST_PROT', 'MADEIRA_FEX_FCW_HW', 'MADEIRA_FEX_SUBPAGE_READ', 'MADEIRA_FEX_SECTION_MTRACK'):
    assert all('env.%s = Overwatch.exe' % key in l for l in (bnet_lines, presets['overwatch-2']['lines'])), key
assert 'env.MADEIRA_ALERT_RECHECK_MS = 500' in presets['battle-net']['lines']
for line in ('pool-split = 1', 'pool-low = 1', 'env.MADEIRA_WOW_PLACEHOLDERS = 1', 'env.WINEDLLOVERRIDES = locationapi=d',
             'env.DXMT_SMALL_RINGS = Battle.net Launcher.exe;Battle.net.exe;Agent.exe;Overwatch.exe',
             'env.MADEIRA_X64_IMAGE_NOCOPY = 1', 'env.MADEIRA_POOL_BIG_MAX = 1', 'env.MADEIRA_POOL_CODE_KEEP_BIG = 0',
             'env.MADEIRA_POOL_HEAD_RESERVE_MB = 256', 'env.MADEIRA_POOL_LOW_IMAGES = 1', 'env.MADEIRA_POOL_RECYCLE_IMAGES = 1',
             'env.MADEIRA_SPAWN_BLOCK = ClientSdkFirewallHelper'):
    assert line in bnet_lines, ('battle-net', line)
# Overwatch 2's shared-section line is not proven: it stays in the Battle.net test builds only.
for line in ('env.MADEIRA_NTDLL_DATA_SYNC_RANGE = 1', 'env.MADEIRA_FAULT_GUARD_RATE = 1'):
    assert line in bnet_lines and line in presets['overwatch-2']['lines'], line
# ow2-steam-list: the Steam copy of Overwatch gets the shared-section line by itself.
assert 'env.MADEIRA_SHARED_SECTION_EXEC = 1' in presets['overwatch-2']['lines']
# ow2-multiblock-off: off for Overwatch in both lists, but never for the whole Battle.net session.
for line in ('env.FEX_MULTIBLOCK = 0', 'env.MADEIRA_X64_RWX_PLAIN = 1'):
    assert line in presets['overwatch-2']['lines'], line
assert 'env.MADEIRA_FEX_MB0_EXES = Overwatch.exe' in bnet_lines
# fex-rwx-downgrade: for Overwatch.exe alone.
assert all('env.MADEIRA_FEX_RWX_DOWNGRADE = Overwatch.exe' in l for l in (bnet_lines, presets['overwatch-2']['lines']))
# volume-c-device: Overwatch opens the C: volume, from either store.
assert 'env.MADEIRA_VOLUME_C_DEVICE = 1' in bnet_lines and 'env.MADEIRA_VOLUME_C_DEVICE = 1' in presets['overwatch-2']['lines']
assert not any(l.startswith(('env.FEX_MULTIBLOCK', 'env.MADEIRA_X64_RWX_PLAIN')) for l in bnet_lines)
assert 'env.MADEIRA_SHARED_SECTION_EXEC = 1' in bnet_lines   # bnettest20 only; the Nightly list (v8) does not have it
child = [l for l in bnet_lines if l.startswith('env.MADEIRA_CHILD_ARGS = Battle.net.exe ')]
assert len(child) == 1 and '--renderer-process-limit=2' in child[0] and '--use-angle=d3d11' in child[0] and '--jitless' not in child[0] \
    and 'MAP *.googlevideo.com ~NOTFOUND' in child[0] and '--disable-remote-fonts' in child[0] and child[0].endswith(' --disable-gpu-rasterization'), child
assert 'if let mode = rec.launchMode { entry.launchMode = mode == "desktop" ? mode : nil }' in apply_src
assert 'if let on = rec.startServices { entry.startServices = on ? true : nil }' in apply_src
# sod2-cef-layout-1: State of Decay 2's web helper only ever lived in layout 1
assert 'env.MADEIRA_SC_PA_POOLS = 1' in presets['state-of-decay-2']['lines']
assert 'env.MADEIRA_SC_PA_POOLS = 2' not in presets['state-of-decay-2']['lines']
# sod2-arial-font: its old Chromium crashes on a page with no Arial to fall back to
assert 'env.MADEIRA_ARIAL_FONT = 1' in presets['state-of-decay-2']['lines']
# sod2-small-swap (version 5): its Unreal 4.13 heap is made of 64 KB blocks, under swap's usual 4 MB floor
assert presets['state-of-decay-2']['version'] == 5
assert {'swap-mode = 2', 'env.MADEIRA_SWAP_MIN_KB = 64', 'env.MADEIRA_SWAP_SMALL_MAX = 12288'} <= set(presets['state-of-decay-2']['lines'])
# [battle-net-setup-list] the installer starts Battle.net.exe in its own session: version 3 carries every line of Battle.net's
# list, Overwatch 2's too, so a change there must be made here too.
setup2 = newer.pop('battle-net-setup')
setup2 = setup2[-1] if isinstance(setup2, list) else setup2   # re9-lists (build 231) keeps a list per id
missing = [l for l in bnet_lines if not l.startswith('#') and l not in setup2['lines']]
assert setup2['version'] == 6 and not missing, ('battle-net-setup v6 lacks', missing)
assert setup2['switches'] == presets['battle-net']['switches']
# Each list in the Steam title table is recognised once.
titles_src = block(lists_src, '    static let steamTitles: [SteamTitle] = [', '\n    ]\n')
for ident in MERGED | {'avicii-invector', 'planet-crafter', 'halo-mcc'}:
    assert titles_src.count('list: %s)' % presets[ident]['name']) == 1, ident
assert titles_src.count('list: finalFantasyResonance)') == 1
assert titles_src.count("SteamTitle(") == len(MERGED) + 50   # + Forza Horizon 4 (fh4-gamingtcui-list), + LIMBO (limbo-dx-natives), inZOI, MechWarrior 5: Clans (ue-cef-room-lists), + Singularity (physx-row-on), DmC Devil May Cry (dmc-probe-loop), + CONTROL Resonant, Need for Speed: Underground 2 (dec25-start-lists), + FINAL FANTASY XIII (duet-research), Resident Evil 4, Danganronpa V3, Sonic Frontiers, Songs of Syx, Project DIVA (duet-lists),  Haven (haven-list), Race The Sun, INSIDE (pad-xinput-hid); Company of Heroes 2 (dock-web-helper), Riders Republic, Trackmania (ubisoft-connect-games), Modern Warfare 3 Multiplayer (mw3-mp-list), Deadlock, Hearts of Iron IV (memory-kill-lists); AVICII Invector, The Planet Crafter, Halo MCC, FINAL FANTASY RESONANCE, Sonic Generations, Detroit: Become Human, Deep Rock Galactic (drg-dx11-recommended)
# pad-xinput-hid (Dec 22 2026): these games keep XInput and get the pad's HID device; no other list does.
assert sorted(i for i, p in presets.items() if 'env.MADEIRA_PAD_MODE = xinput-hid' in p['lines']) == ['inside', 'race-the-sun', 'yakuza-5-remastered']
assert 'SteamTitle(appIDs: [253030], folders: ["race the sun", "racethesun"],' in titles_src and 'SteamTitle(appIDs: [304430], folders: ["inside"],' in titles_src
# digimon-recommended (Dec 21 2026, Emrah18's tested list): the RAM it is told is raised (totalphys-raise) and mipClampBC=1 kept.
dg = presets['digimon-story-time-stranger']
for line in ('env.MADEIRA_WINE12_FIXES = 1', 'totalphys = 16384', 'avail-phys-floor-mb = 8192', 'dxmt = d3d11.mipClampBC=1', 'oversize-reserve = 1', 'pool-split = 1'):
    assert line in dg['lines'], (line, dg['lines'])
assert not any('FEX_VECTORTSOENABLED' in l for l in dg['lines'])
assert 'SteamTitle(appIDs: [1984270], folders: ["digimon story time stranger"],' in titles_src
# rocket-league-epic-list (Dec 24 2026, version 4): the swap lines only on devices under 10 GB; check-rocket-league-epic.py runs the Epic copy.
rl = presets['rocket-league']
assert rl['version'] == 5 and 'env.MADEIRA_EC_HOOK_TRACE = 0' in rl['lines'] and not any('swap' in l.lower() for l in rl['lines']), rl
# ml2021: the Big Picture entry (C:\big-picture.bat) is recognised by its batch name and gets the Steam Big Picture list
assert 'if last == "big-picture.bat" { return steamBigPicture }' in lists_src
assert 'static var bigPictureEntry: LibraryEntry' in library and 'relativePath: "big-picture.bat"' in library \
    and 'entry.bigPicture = true' in library and 'entry.launchMode = "desktop"' in library, 'the library offers the Big Picture entry (desktop-mode batch)'
assert 'if bigPicture == true { Self.writeBigPictureBatch() }' in library \
    and '-bigpicture -no-cef-sandbox" + (gpu ? "" : " -cef-disable-gpu") + " -console -nocrashmonitor"' in library \
    and 'MadeiraConfig.flag("MADEIRA_BIG_PICTURE_GPU", fallback: false)' in library, \
    'the batch (services.exe, then steam.exe -bigpicture) is written at every launch; software drawing unless env.MADEIRA_BIG_PICTURE_GPU = 1'
# ml2210 (version 3): the 32-bit web helper's crash reporter may start, no Social Club pool layout, and an
# installed 32-bit client is kept (no bootstrap update) unless env.MADEIRA_BIG_PICTURE_PIN = 0.
# ml2230 (version 4, logs 111-112): CEF's verbose log is off. Version 5 (logs 113-114): V8 is interpreted again
# (version 4's MADEIRA_JITLESS = 0 froze the UI: every store to its pool-aliased code space was emulated).
bp = presets['steam-big-picture']
# big-picture-64bit (version 7): Valve's client is 64-bit now; its web helper is a Chromium host and gets layout 2.
# lego-bp-wow-window (version 8): the session keeps its last idle 32-bit window placeholder.
assert bp['version'] == 8 and 'env.MADEIRA_WOW_PLACEHOLDER_KEEP = 1' in bp['lines'] and 'env.MADEIRA_STEAM_ALLOW_CRASHPAD = 1' in bp['lines'] and 'env.MADEIRA_SRW_HANG_KILL_S = 40' in bp['lines'] \
    and not any(l.startswith('env.MADEIRA_JITLESS') for l in bp['lines']) and 'env.MADEIRA_CEF_VERBOSE = 0' in bp['lines'] \
    and 'env.MADEIRA_SC_PA_POOLS = 2' in bp['lines'] and 'env.MADEIRA_CEF_PA_EXES = steamwebhelper.exe' in bp['lines'], bp
# ml2230: Big Picture's libraryfolders.vdf (config/ and steamapps/) gets Madeira's Steam library and the drives'
# libraries beside its own entries, before each start (env.MADEIRA_BIG_PICTURE_LIBRARIES = 0 leaves them alone).
assert 'listMadeiraLibraries(in: folder)' in library \
    and 'MadeiraConfig.flag("MADEIRA_BIG_PICTURE_LIBRARIES", fallback: true)' in library \
    and 'var libraries = [own]' in library \
    and 'for sub in ["config", "steamapps"]' in library \
    and 'try ExternalSteamLibraries.add(paths: libraries, to: existing)' in library, \
    'Big Picture lists the games Madeira installed'
# ml2240: every library Madeira's Steam list reads, including the other C: libraries the Dock client's
# libraryfolders.vdf names (env.MADEIRA_BIG_PICTURE_DOCK_LIBRARIES = 0: its own folder and the drives only).
dock = (app / 'MadeiraDock.swift').read_text()
assert 'MadeiraConfig.flag("MADEIRA_BIG_PICTURE_DOCK_LIBRARIES", fallback: true)' in library \
    and '? MadeiraDock.steamLibraries(drive: MadeiraDock.drive)' in library \
    and 'static func steamLibraries(drive: URL) -> [String] {' in dock \
    and 'let libraries = steamLibraries(drive: drive)' in dock, 'Big Picture reads the Dock\'s library list'
assert 'MadeiraConfig.flag("MADEIRA_BIG_PICTURE_PIN", fallback: true)' in library \
    and 'fm.fileExists(atPath: "\\(folder.unix)/bin/cef/cef.win7/steamwebhelper.exe")' in library \
    and '(pinned ? " -nobootstrapperupdate -skipinitialbootstrap" : "")' in library
# steam-big-picture (ml2260): Big Picture is no longer compiled out (MADEIRA_BIG_PICTURE_UI is gone). One toggle,
# Settings > Appearance > "Steam Big Picture", stored under UserDefaults "bigPictureShown", OFF by default; it shows
# both the Stores-tab button and the library card. No madeira.cfg switch.
assert 'Label("Big Picture"' not in library and 'Label("Big Picture"' not in (app / 'NewLook.swift').read_text(), \
    'no Big Picture label on the old toolbars'
assert 'static let bigPictureKey = "bigPictureShown"' in library \
    and 'UserDefaults.standard.object(forKey: bigPictureKey) as? Bool ?? false' in library \
    and 'var listedInLibrary: Bool { bigPicture != true || Self.bigPictureShown }' in library \
    and '#if MADEIRA_BIG_PICTURE_UI' not in library and 'MADEIRA_BIG_PICTURE"' not in library \
    and 'entry.desktop != true && entry.listedInLibrary' in (app / 'NewLook.swift').read_text(), \
    'Big Picture: one UserDefaults toggle, off by default, hides the card; no compile flag or madeira.cfg switch'

# madeira-bcd's defaults where upstream's differ: every game madeira-bcd ran had them,
# so every game's own list ends with them. The standard list reaches every other game
# and the Desktop, and has none of them. A list that sets one of them itself
# (Horizon Forbidden West and Rift Apart: MADEIRA_FREE_DELAY_MS = 0) leaves it out of the block.
FORK_DEFAULTS = ["# The defaults this list was tested with (upstream's differ).",
                 'env.MADEIRA_FREE_DELAY_MS = 2000', 'env.MADEIRA_CTX_CPU_AREA = 2', 'env.MADEIRA_WAIT_CHILDREN = 1',
                 'env.MADEIRA_JIT_DUMP = 0']
for ident, p in presets.items():
    # battle-net v8 is the proven try10 config as it ran: its defaults sit inside the list, with no "tested defaults" comment line.
    if ident in ('dark-souls-remastered', 'dark-souls-iii', 'battle-net'):
        p['tested'], p['fork'] = [line for line in p['lines'][2:] if not line.startswith('#')], []
        continue
    # These lists were tested without madeira-bcd's defaults.
    if ident in ('standard', 'enshrouded', 'fallout-new-vegas', 'fallout-3', 'black-ops-1', 'black-ops-2', 'borderlands-2', 'persona-3-reload', 'avicii-invector', 'planet-crafter', 'halo-mcc', 'rocket-league',
                  'satisfactory-steam', 'melonloader', 'final-fantasy-resonance', 'metaphor-refantazio', 'dying-light-2', 'baldurs-gate-3', 'blue-prince', 'the-forest', 'steep', 'resident-evil-5', 'euro-truck-simulator-2', 'welcome-to-elderfield', 'just-cause-2', 'sonic-generations', 'detroit-become-human', 'minecraft-dungeons', 'sbox', 'cyberpunk-2077', 'football-manager-27', 'batman-arkham-asylum', 'hollow-knight-silksong', 'terraria', 'rimworld', 'supermarket-simulator', 'mewgenics', 'tekken-8', 'dawn-of-defiance', 'senren-banka', 'aokana', 'lego-city-undercover', 'warriors-orochi-3-ultimate', 'dragon-ball-sparking-zero',
                  'plutonium', 'doom-2016', 'sonic-x-shadow-generations', 'sonic-racing-crossworlds-demo', 'pragmata', 'tunnel-escape', 'demon-slayer-hinokami', 'yakuza-kiwami-r', 'servant-of-the-lake',
                  'black-ops-3', 'state-of-decay-2', 'nier-automata', 'resident-evil-village', 'viewfinder', 'peak', 'ori-and-the-will-of-the-wisps', 'spaceengine', 'roblox-studio', 'forza-horizon-5', 'forza-horizon-4', 'pacific-drive', 'digimon-story-time-stranger', 'aau-black-site', 'hollow-knight', 'library-of-ruina', 'white-knuckle', 'lunar-eclipse', 'shadow-of-the-tomb-raider',
                  'f1-2020', 'cult-of-the-lamb', 'risk-of-rain-2', 'kerbal-space-program', 'far-cry-3', 'far-cry-4', 'max-payne-3', 'mighty-no-9', 'outlast', 'dmc-devil-may-cry', 'sable', 'deadlock', 'hearts-of-iron-iv', 'modern-warfare-3-2011-mp', 'persona-5-royal', 'jurassic-world-evolution-2', 'graveyard-keeper', 'riders-republic', 'trackmania', 'company-of-heroes-2', 'race-the-sun', 'haven', 'inside',
                  'sons-of-the-forest', 'buckshot-roulette', 'grand-theft-auto-iii', 'dirt-town', 'rise-of-the-tomb-raider', 'just-volleyball', 'sonic-sega-all-stars-racing', 'professor-layton-new-world-of-steam', 'meccha-chameleon', 'half-sword-demo', 'iracing-arcade', 'runescape-dragonwilds', 'fnaf-remake-maps', 'cities-skylines', 'kena-bridge-of-spirits', 'magical-girl-witch-trials', 'sheepy-a-short-adventure', 'etrian-odyssey-hd', 'hi-fi-rush', 'totally-reliable-delivery-service', 'sleeping-dogs-definitive-edition', 'yandere-simulator', 'the-last-of-us-part-i',
                  'resident-evil-4', 'danganronpa-v3', 'sonic-frontiers', 'songs-of-syx', 'project-diva-mega-mix', 'final-fantasy-xiii', 'control-resonant', 'nfs-underground-2', 'singularity', 'limbo', 'inzoi', 'mechwarrior-5-clans', 'dead-island-definitive'):
        # steep-epic-launcher-wait: Steep's own fix IS the wait-for-children rule, not the community defaults
        # daily-1220-lists: Plutonium's and Minecraft Dungeons' own fix is the wait-for-children rule too
        own_fix = {'env.MADEIRA_WAIT_CHILDREN = 1'} if ident in ('steep', 'plutonium', 'minecraft-dungeons', 'professor-layton-new-world-of-steam') else set()
        assert not (set(FORK_DEFAULTS) - own_fix) & set(p['lines']), (ident, "the standard list has none of madeira-bcd's defaults")
        p['tested'], p['fork'] = p['lines'][2:], []
        continue
    assert FORK_DEFAULTS[0] in p['lines'], (ident, "the list ends with the tested defaults")
    c = p['lines'].index(FORK_DEFAULTS[0])
    own = {line.partition(' = ')[0] for line in p['lines'][2:c]}
    tail = [FORK_DEFAULTS[0]] + [line for line in FORK_DEFAULTS[1:] if line.partition(' = ')[0] not in own]
    assert p['lines'][c:] == tail, (ident, "the list ends with the community build's defaults it does not set itself")
    p['tested'], p['fork'] = p['lines'][2:c], tail[1:]

# Just Cause 2 turns the input-desktop keep switch off (Steam code 55); no other list does (Counter-Strike 2 needs it on).
assert [i for i, p in presets.items() if any(l.startswith('env.MADEIRA_KEEP_INPUT_DESKTOP') for l in p['lines'])] == ['just-cause-2']

catalog_keys = set(re.findall(r'ConfigOption\(key: "([^"]+)"', catalog))
for ident, p in presets.items():
    assert p['version'] >= 1, ident
    assert p['lines'][0].startswith('# Madeira') and p['lines'][1].startswith('# Reset to Recommended'), ident
    seen = set()
    for line in p['tested'] + p['fork']:
        assert line == line.strip() and not line.startswith('#'), (ident, line)
        key, sep, value = line.partition(' = ')
        assert sep and key and value, (ident, line)
        assert key not in seen, (ident, 'twice', key)
        seen.add(key)
        assert key not in ('env.MADEIRA_DXGI_SRC', 'env.MADEIRA_D3D11_SRC'), (ident, 'a madeira-bcd variant DLL switch', key)
        if key.startswith('env.'):
            assert re.fullmatch(r'env\.[A-Za-z_][A-Za-z0-9_]*', key), (ident, key)
        else:
            assert key in catalog_keys, (ident, 'not a key Madeira reads', key)
        # Madeira's own settings only: no list overrides Social Club's DLLs. SocialClubHelper.exe
        # may be named as a program in a list (env.DXMT_SMALL_RINGS), never in a DLL override.
        named = line.lower()
        if key != 'env.WINEDLLOVERRIDES':
            named = named.replace('socialclubhelper.exe', '')
        assert 'socialclub' not in named and 'MADEIRA_DLL_LOCAL' not in line, (ident, line)
for ident in ('fallout-new-vegas', 'fallout-3'):
    assert presets[ident]['tested'] == presets['standard']['tested'] and presets[ident]['switches'] == 'olderNvidia: true', presets[ident]
print(f'PASS: {len(presets)} lists, two comment lines each, tested fork defaults where applicable, no key twice, '
      'every non-env key in the settings catalog, no Social Club DLL lines, no variant DLL switches')

# Red Dead Redemption 2 from Steam: the owner's list of 2026-10-09 (build 463), line for line,
# plus the lines of build 466's test (version 2), build 467's (version 3), build 470's (version 4) and
# build 472's (version 5: pool-mid), build 475's (version 6: ring-share), build 476's (version 7:
# swap-images, small DXMT rings for the launcher and Social Club, the ExecuteIndirect probe off)
# and build 480's (version 9: xinput1_4.dll loaded with the D3D12 device, the pool back to 128 MB of
# image headroom after 479's 192 starved the game's code buffer, the orphan-lock reaper stamped-only)
# and build 514's (version 10: the VC++ setup's elevated engine is not started; it crashed with a lock
# held and the first install waited forever). Without madeira-bcd's env.MADEIRA_D3D11_SRC and
# env.MADEIRA_DXGI_SRC lines: here DXMT's own d3d11.dll and dxgi.dll carry those changes.
rdr2 = '''d3d12-caps-log = 2
d3d12-shader-pack = 1
replay-split = 1
ring-share = 1
pool-low = 1
pool-mid = 1
pool-page-fit = 1
pool-split = 1
vram-mb = 2304
swap-mb = 8192
swap-mode = 2
swap-min-mb = 1
swap-images = 1
pso-warm = 2
fence-chain = 6
avail-phys = 1
indirect-fast = 1
ind-probe = 0
fullscreen-window = 1
env.WINE_D3D_CONFIG = renderer=no3d
env.FEX_VECTORTSOENABLED = 0
env.MADEIRA_BAND_CENSUS = 1
env.MADEIRA_RDR2_VA_HOLD = 1
env.MADEIRA_SWAP_RESERVE_MAX_MB = 9216
env.MADEIRA_THREAD_STACK_SPILL = 1
env.MADEIRA_SMALL_STACK_EXES = RDR2.exe
env.MADEIRA_DOCK_GAME_SCM = 1
env.MADEIRA_DOCK_KEEP_ALIVE = Launcher.exe;RDR2.exe
env.MADEIRA_DXGI_BUDGET_EVENTS = 1
env.DXMT_WSI_MONITOR_IDENTITY = 1
env.DXMT_WSI_MODE_TABLE = 1
env.DXMT_SMALL_RINGS = Launcher.exe;SocialClubHelper.exe
env.MADEIRA_EXECREQ_LEAVE = 1
env.MADEIRA_PIN_GRAPHICS_DLLS = 1
env.MADEIRA_PRELOAD_DLLS = xinput1_4.dll
env.MADEIRA_POOL_HEAD_RESERVE_MB = 128
env.MADEIRA_POOL_LOW_IMAGES = 1
env.MADEIRA_POOL_RECYCLE_IMAGES = 1
env.MADEIRA_SC_PA_POOLS = 2
env.MADEIRA_SPAWN_BLOCK = RockstarErrorHandler;.be\\vc_redist
env.MADEIRA_TOUCH_MOUSE = 1
env.MADEIRA_WOW_MIN_FREE_GB = 2
env.MADEIRA_X64_GRAPHICS_ENTRY = 1
env.MADEIRA_X64_IMAGE_NOCOPY = 1
env.WINEDLLOVERRIDES = video64=
env.MADEIRA_DEVICE_STATS = 1
env.MADEIRA_METAL_HUD_MAIN = 1
env.MADEIRA_POOL_CODE_FOREGROUND = 1
env.MADEIRA_FEX_ARENA_REAP = 1'''.split('\n')
assert presets['rdr2-steam']['tested'] == rdr2, 'the RDR2 list differs from the owner\'s'
assert presets['rdr2-steam']['version'] == 12, presets['rdr2-steam']['version']
assert presets['rdr2-steam']['switches'] == ('avx: false, nvidia: false, wineVCRT: false, fastSync: true, '
                                             'semaphoreFastPath: false, resolution: GameRecommendation.screen720, display: "fit"'), presets['rdr2-steam']['switches']
assert 'static let screen720 = "screen@720"' in lists_src and 'resolution == Self.screen720 ? "this screen\'s shape at 720 lines" : resolution' in lists_src
# Red Dead Redemption 2 outside Steam (Rockstar Games Launcher or another store; owner's request, 2026-10-12):
# derived from the Steam copy's lines without the two only Madeira Dock reads, plus the ec-hook reporter off,
# which GTA V Enhanced's list outside Steam has; the same switches. Not device-tested on its own.
rdr2_other = presets['rdr2-other']
dock_only = ['env.MADEIRA_DOCK_GAME_SCM = 1', 'env.MADEIRA_DOCK_KEEP_ALIVE = Launcher.exe;RDR2.exe']
assert all(line in rdr2 for line in dock_only), 'the Dock lines are the Steam copy\'s'
assert rdr2_other['tested'] == [line for line in rdr2 if line not in dock_only] + ['env.MADEIRA_EC_HOOK_TRACE = 0'], \
    rdr2_other['lines']
assert rdr2_other['version'] == 3 and rdr2_other['switches'] == presets['rdr2-steam']['switches'], rdr2_other
assert 'env.MADEIRA_EC_HOOK_TRACE = 0' in presets['gta5e-other']['lines']
# Every other game and the Desktop (owner's decisions, 2026-10-12): the ec-hook reporter off and,
# since version 3, nothing else (version 2 had the fork defaults); no switches.
standard = presets['standard']
assert standard['tested'] == ['env.MADEIRA_EC_HOOK_TRACE = 0'] and standard['switches'] == '' and standard['version'] == 3, standard
# Black Ops II (owner's test, 2026-10-27): the standard list it ran with, plus a 150 ms audio
# lead, which cleared Zombies' crackle. No switches.
bo2 = presets['black-ops-2']
assert bo2['tested'] == ['env.MADEIRA_AUDIO_LEAD_MS = 150', 'env.MADEIRA_EC_HOOK_TRACE = 0'] and bo2['switches'] == '' \
    and bo2['version'] == 1, bo2
assert not any(line.startswith('env.MADEIRA_AUDIO_LEAD_MS')
               for p in presets.values() if p is not bo2 for line in p['lines']), 'the 150 ms audio lead is Black Ops II\'s only'
# Borderlands 2 (owner's test, 2026-11-02): the standard list it ran with, no switches.
bl2 = presets['borderlands-2']
assert bl2['tested'] == ['env.MADEIRA_EC_HOOK_TRACE = 0'] and bl2['switches'] == '' and bl2['version'] == 1, bl2
# Batman: Arkham City (owner's test, 2026-10-31): the merged list with "Older NVIDIA card (Direct3D 9)",
# which kept BatmanAC.exe from handing over to its .NET launcher and exiting.
bac = presets['batman-arkham-city-goty']
assert bac['switches'] == 'olderNvidia: true' and bac['version'] == 2, bac
# Black Ops (owner's test, 2026-11-01): the standard list it ran with, Direct3D 9
# naming a GeForce 7900 GS (the card picked for it) and 1280x720.
bo1 = presets['black-ops-1']
assert bo1['tested'] == ['env.MADEIRA_EC_HOOK_TRACE = 0'] and bo1['switches'] == 'olderNvidia: true, resolution: "1280x720"' \
    and bo1['version'] == 1, bo1
# madeira-duo: a device that has shown two screen shapes (a foldable) stores the token, resolved at launch.
assert 'if size != GameRecommendation.screen720 { entry.resolution = size }\n' \
    '            else if ResolutionChoices.severalScreens { entry.resolution = ResolutionChoices.screen720Token }\n' \
    '            else if let lines720 = ResolutionChoices.screen720Value { entry.resolution = lines720 }' in apply_src
gta = presets['gta5e-steam']
assert 'env.MADEIRA_CHILD_ARGS = PlayGTAV.exe -nobattleye' in gta['lines']
assert 'env.MADEIRA_DOCK_KEEP_ALIVE = Launcher.exe;GTA5_Enhanced.exe' in gta['lines']
# Version 10 (log 107): 30 FPS, the menus at 40 spent the power budget before iOS clamped the cores.
assert 'semaphoreFastPath: true, fpsMode: 3' in gta['switches'] and 'nvidia: true' in gta['switches']
# Outside Steam version 9 (an Epic copy): the Steam list's lines without its Dock lines, plus SteamDeck and the
# [ec-hook] reporter off, and its switches with the copy's 1280x720; no fastsync semaphore cells.
gta_other = presets['gta5e-other']
dock_lines = {'env.MADEIRA_DOCK_GAME_SCM = 1', 'env.MADEIRA_DOCK_KEEP_ALIVE = Launcher.exe;GTA5_Enhanced.exe'}
def settings(lines):
    return {l for l in lines if not l.startswith('#')}
# Version 11 (the old line's device-tested Epic config): dxcore off (SocialClubHelper.exe crashed in DXCore.dll,
# in-game error 17), the launcher installer's VCRed\\vc_redist not started, small argument rings for the launcher.
epic_v11 = {'env.WINEDLLOVERRIDES = dxcore=;video64=', 'env.MADEIRA_SPAWN_BLOCK = RockstarErrorHandler;VCRed\\vc_redist;.be\\vc_redist',
            'env.DXMT_SMALL_RINGS = Launcher.exe;SocialClubHelper.exe',
            'env.MADEIRA_ROCKSTAR_PIPE_TIMEOUT = 1'}   # version 12: the launcher service's pipe wait (fix rockstar-pipe-timeout)
epic_steam_only = {'env.WINEDLLOVERRIDES = video64=', 'env.MADEIRA_SPAWN_BLOCK = RockstarErrorHandler;.be\\vc_redist'}
assert settings(gta_other['lines']) == ((settings(gta['lines']) - dock_lines - epic_steam_only)
                                        | {'env.SteamDeck = 1', 'env.MADEIRA_EC_HOOK_TRACE = 0'} | epic_v11), \
    sorted(settings(gta_other['lines']) ^ settings(gta['lines']))
assert 'env.MADEIRA_FASTSYNC_SEM = 1' not in gta_other['lines']
# Version 10 (ml2280): it starts in the Wine desktop, an aarch64 session, so the launcher installer's
# services.exe can run (in the game's own ARM64EC session that aarch64 program is refused).
assert gta_other['switches'] == gta['switches'].replace(
    'display: "fit"', 'resolution: "1280x720", display: "fit", launchMode: "desktop"'), gta_other['switches']
# Version 2 of both GTA lists (2026-10-12): the orphan-lock reaper's stamped mode, as RDR2 and
# Horizon Zero Dawn have. The default mode released a busy SocialClubHelper.exe lock at Story Mode.
# ml-er9 (engine review 2026-11-28): stamped is now the reaper's default (sync.c tests only for "0"),
# so the line did nothing and is gone from every list.
assert not any(line == 'env.MADEIRA_LOCK_ORPHAN = stamped' for p in presets.values() for line in p['lines']), \
    'env.MADEIRA_LOCK_ORPHAN = stamped is the default and in no list'
# Version 3 of the Steam list (build 514): the VC++ setup's elevated engine is not started, as for RDR2.
# Version 4 / 3 (2026-10-26): new pipelines are built off the render thread (pso-async).
# Version 5 / 4: compiled pipelines kept in archives of our own (pso-archive).
# Version 6 / 5 (log 97, an 8 GB phone killed at its limit with Metal at 2.1 GB): shared argument-ring
# chunks, and under 12 GB of RAM the video budget's trim starts 3584 MB below the limit.
# Versions 9 / 8 (logs 103-106): the small-device memory guard; version 8 / 7's semaphore cells and lean
# diagnostics are gone again (the game's loading stalled with them).
# Versions 11 / 13 (gta5e-cef-reap-big, Dec 21 2026): a dead SocialClubHelper.exe's 256-512 MB reserves are freed.
# Versions 12 / 14 (gta5e-trusted-hold, Dec 22 2026): the last 4 GB-aligned gigabyte is held for V8.
assert presets['gta5e-steam']['version'] == 14 and presets['gta5e-other']['version'] == 16, \
    (presets['gta5e-steam']['version'], presets['gta5e-other']['version'])
for ident in ('gta5e-steam', 'gta5e-other'):
    assert 'env.MADEIRA_CEF_REAP_BIG = 1' in presets[ident]['lines'], ident
    assert 'env.MADEIRA_SC2_TRUSTED_HOLD = 1' in presets[ident]['lines'], ident
    assert 'pso-async = 1' in presets[ident]['lines'], ident
    assert 'pso-archive = 1' in presets[ident]['lines'], ident
    assert 'ring-share = 1' in presets[ident]['lines'], ident
    assert 'smallRAMConfig: gta5EnhancedSmallRAMLines' in presets[ident]['switches'], ident
    assert not any(l.startswith('vram-trim-mb') or l.startswith('donor-pool-guard')
                   for l in presets[ident]['lines']), ident   # small devices only
    assert 'env.MADEIRA_LEAN_DIAG = 1' not in presets[ident]['lines'], ident
assert 'env.MADEIRA_FASTSYNC_SEM = 1' not in gta['lines']
# Versions 7/6 (log 98): from 3584 the budget fell below the Metal usage the game could not shed and it
# stopped streaming; the trim starts 2560 MB below the limit.
# Versions 9/8 (log 103, the phone out of RAM): critical pressure sends the 64-bit title's new memory to
# the swap file, not more donated RAM.
assert 'static let gta5EnhancedSmallRAMLines = "vram-trim-mb = 2560\\ndonor-pool-guard = 1"' in lists_src
for ident in ('rdr2-steam', 'rdr2-other', 'gta5e-steam'):
    assert 'env.MADEIRA_SPAWN_BLOCK = RockstarErrorHandler;.be\\vc_redist' in presets[ident]['lines'], ident
assert 'resolution: "1280x720"' in presets['ghost-of-tsushima']['switches'] and 'avx: true' in presets['ghost-of-tsushima']['switches']
assert 'resolution: "1920x1080"' in presets['god-of-war']['switches']
# Horizon Zero Dawn, still being brought up: build 477's test list (register spaces other than 0,
# DXGI lists the virtual monitor's own modes so the game can pick this screen's resolution, its
# window is made foreground while none is, XInput pads reach Windows.Gaming.Input, and the
# shaders the converter refuses are retried with sized ranges, remembered and replaced by
# placeholder pipelines; pipelines are warmed in the background). Version 5 (build 480): the
# orphan-lock reaper releases only locks a live thread has stamped. Version 6 (build 481): shader
# libraries only for pipelines in use, rectangle clears, the game's memory in the swap file
# (broad, from 1 MB), and no pso-warm (its queue held 24,570 pipelines when iOS closed the game).
# Version 7 (build 483): the skin-check and view-census diagnostics for its compute-skinned
# characters (missing faces, missing hair, spikes every few frames on 481, gpu-sync or not).
# Version 8 (build 484): every candidate fix at once, one line each, to be halved if it helps:
# no wave operations, raw views readable as typed, ShaderAtomic on R32 typed UAVs, and FEX's
# x86 ordering for vector, memcpy and split-lock accesses and for images with volatile metadata.
# Version 9 (build 485): none of those helped (owner, 484 test), so they are gone again;
# typed buffer views start at Apple's 16-byte boundary, and skin-check traces whole frames and
# dumps the compute skinning's data, comparing what the GPU read with what the CPU wrote.
# Version 10 (build 486): the characters came out whole on 485; typed views start exactly at
# their first element where the probe allows (plants and lighting still flickered), and the
# skinning diagnostics are gone again (view-census stays, it counts views left with an offset).
# Version 11 (build 487): nothing changed on 486 (the GPU rounds a texture buffer's start down
# to 16 bytes; walls, trees and plants vanished for single frames); typed views of upload
# memory off a 16-byte boundary read an aligned copy, a queue's wait holds until the awaited
# work is committed, and vis-trace logs every frame's draws and the culling pyramid.
# Version 12 (build 489): desc-guard logs descriptors rewritten while a batch on the GPU uses them.
# Version 13 (build 490): the readback buffers (the culling pyramid) on Metal's own memory, not the swap tier.
# Version 14 (build 491): single constant buffers of descriptor tables read when the draw is recorded.
# Version 15 (build 492): the game rendered right on 491; the list without fence-strict, static-cbv,
# readback-swap and the trace diagnostics stayed clean, and without typed-view-shadow it broke again.
# Version 16 (build 494): + quiet-log and MADEIRA_SRV_FGETPATH, for frame rate (493, 2026-10-11).
hzd = presets['horizon-zero-dawn']
assert hzd['tested'] == ['dxbc-register-spaces = 1', 'msc-unbounded-retry = 1', 'msc-fail-memo = 1',
                            'pso-placeholder = 1', 'pso-lazy-libs = 1', 'clear-rects = 1',
                            'typed-view-align = 16', 'typed-view-shadow = 1', 'view-census = 1',
                            'quiet-log = 1',
                            'swap-mb = 6144', 'swap-mode = 2', 'swap-min-mb = 1',
                            'env.DXMT_WSI_MONITOR_IDENTITY = 1', 'env.DXMT_WSI_MODE_TABLE = 1',
                            'env.MADEIRA_INPUT_FOREGROUND = 1', 'env.MADEIRA_WGI_HOST_PADS = 1',
                            'env.MADEIRA_SRV_FGETPATH = 1',
                            'env.WINEDEBUG = fixme-input'], hzd['lines']
hfw = presets['horizon-forbidden-west']
rca = presets['ratchet-clank-rift-apart']
assert not any(line.startswith('env.MADEIRA_SRV_FGETPATH')
               for p in presets.values() if p not in (hzd, hfw, rca) for line in p['lines']), \
    'the build 494 file-path switch is the two Horizon games\' and Rift Apart\'s only'
assert not any(line.startswith('quiet-log')
               for ident, p in presets.items() if p not in (hzd, hfw, rca) and ident not in MERGED for line in p['lines']), \
    'quiet-log is the two Horizon games\', Rift Apart\'s and some merged titles\' only'
assert hzd['version'] == 16 and hzd['switches'] == 'avx: false, nvidia: false, wineVCRT: false, fastSync: true, display: "fit"', hzd
assert not any(line.startswith(('d3d12-wave-ops', 'd3d12-raw-typed-views', 'typed-uav-atomic', 'ignore-volatile-metadata',
                                 'env.FEX_MEMCPYSETTSOENABLED', 'env.FEX_STRICTINPROCESSSPLITLOCKS'))
               for ident, p in presets.items() for line in p['lines']
               if not (ident in ('servant-of-the-lake', 'magical-girl-witch-trials') and line == 'ignore-volatile-metadata = 1')
               # bo3-load-crash (Dec 23 2026): tried for Black Ops III's loading crash
               and not (ident == 'black-ops-3' and line == 'env.FEX_MEMCPYSETTSOENABLED = 1')), 'the build 484 experiment is in no list'
# servant-lake-vmeta (Dec 21 2026): Servant of the Lake's own fix is ignore-volatile-metadata (its UnityPlayer.dll and
# GameAssembly.dll carry volatile metadata; player logs 215/221); Magical Girl Witch Trials' too (witch-trials-ordering). No other list may carry it.
assert presets['servant-of-the-lake']['lines'][2:] == ['env.MADEIRA_EC_HOOK_TRACE = 0', 'ignore-volatile-metadata = 1'], presets['servant-of-the-lake']['lines']
assert not any(line.startswith('clear-rects')
               for p in presets.values() if p is not hzd for line in p['lines']), 'clear-rects is Horizon Zero Dawn\'s only'
assert not any(line.startswith('pso-lazy-libs')
               for p in presets.values() if p not in (hzd, hfw, rca) for line in p['lines']), \
    'pso-lazy-libs is the two Horizon games\' and Rift Apart\'s only'
assert not any(line.startswith(('skin-check', 'skin-dump', 'fence-strict', 'vis-trace', 'readback-far', 'desc-guard', 'readback-swap',
                                 'static-cbv', 'env.FEX_VECTORTSOENABLED = 1'))
               for ident, p in presets.items() for line in p['lines']
               # bo3-load-crash (Dec 23 2026): tried for Black Ops III's loading crash
               if not (ident == 'black-ops-3' and line == 'env.FEX_VECTORTSOENABLED = 1')), 'the build 482-491 experiments are in no list'
# Ghost of Tsushima, version 2 (build 492): Horizon Zero Dawn's proven typed-view fix, with the census.
# Version 3 (build 515, the owner's working list): the ec-hook reporter off, a 4 GB swap file, and
# thread stacks that may take the kernel's pick (a thread the game could not create froze it, 15:39).
got = presets['ghost-of-tsushima']
assert got['tested'] == ['dxil-tess = 0', 'sampler-reduction = 3', 'ind-count = 6000', 'typed-view-align = 16',
                            'typed-view-shadow = 1', 'view-census = 1', 'env.MADEIRA_PAD_MODE = hid', 'swap-mb = 4096',
                            'env.MADEIRA_EC_HOOK_TRACE = 0', 'env.MADEIRA_THREAD_STACK_SPILL = 1'], got['lines']
assert got['version'] == 3, got['version']
assert got['switches'] == ('avx: true, nvidia: true, wineVCRT: false, fastSync: true, semaphoreFastPath: false, '
                           'resolution: "1280x720", display: "fit"'), got['switches']
assert not any(line.startswith(('view-census', 'typed-view-align', 'typed-view-shadow'))
               for p in presets.values() if p not in (hzd, got, hfw, presets['persona-3-reload'], presets['dragon-ball-sparking-zero'])
               for line in p['lines']), \
    'the typed-view fix is HZD\'s, GoT\'s, HFW\'s, Persona 3 Reload\'s and Sparking! ZERO\'s only'
# Horizon Forbidden West, version 5 (community builds 517-534): AVX and NVIDIA on, frees released at once,
# programs from their own image, the swap file and a 3 GB budget with events, the typed-view fix with the
# large table, float3 copies (typed-view-rgb32) and MipLevels 0 as the full chain (mip0-full).
HFW_GENERAL = ['vram-mb = 3072', 'swap-mb = 8192', 'swap-mode = 2', 'swap-min-mb = 1', 'swap-images = 1']
HFW_ENV = ['env.MADEIRA_DXGI_BUDGET_EVENTS = 1', 'env.MADEIRA_SWAP_MIN_KB = 64',
           'env.MADEIRA_SWAP_RESERVE_MAX_MB = 9216', 'env.MADEIRA_INPUT_FOREGROUND = 1',
           'env.MADEIRA_WGI_HOST_PADS = 1', 'env.MADEIRA_SRV_FGETPATH = 1',
           'env.MADEIRA_EC_HOOK_TRACE = 0', 'env.MADEIRA_FREE_DELAY_MS = 0', 'env.MADEIRA_X64_IMAGE_NOCOPY = 1',
           'env.MADEIRA_PAD_MODE = hid', 'env.MADEIRA_LEAN_DIAG = 1', 'env.WINEDEBUG = err+all,err-virtual,fixme-all']
assert hfw['tested'] == HFW_GENERAL + ['typed-view-align = 16', 'typed-view-shadow = 1', 'typed-view-rgb32 = 1',
                                       'mip0-full = 1', 'rp-carry = 1', 'quiet-log = 1', 'pso-lazy-libs = 1',
                                       'eco = 1'] + HFW_ENV, hfw['lines']
assert hfw['fork'] == ['env.MADEIRA_CTX_CPU_AREA = 2', 'env.MADEIRA_WAIT_CHILDREN = 1', 'env.MADEIRA_JIT_DUMP = 0'], hfw['fork']
assert hfw['version'] == 5 and hfw['switches'] == ('avx: true, nvidia: true, wineVCRT: false, fastSync: true, fpsMode: 3, '
                                                   'display: "fit"'), hfw
# Ratchet & Clank: Rift Apart, version 1: HFW's general lines without Decima's typed-view alignment and copies,
# rp-carry and eco. Version 2 (2026-10-26, a community last known working list, its version 6): a 2 GB budget and
# a 1 GB swap file, fence-early, the arena switches (jumbo-half, cage, alias release, VA pressure gap) and LC_ALL.
# rp-carry and eco; AVX and NVIDIA on. Seen up to its intro video on an 8 GB phone (community build 531).
RCA_ENV = HFW_ENV[:-1] + ['env.MADEIRA_JUMBO_HALF = 1', 'env.MADEIRA_CAGE_RELEASE = 1', 'env.MADEIRA_ALIAS_RELEASE = 1',
                         'env.LC_ALL = en_US.UTF-8', HFW_ENV[-1], 'env.MADEIRA_VA_PRESSURE_GAP_OK = 1']
assert rca['tested'] == ['vram-mb = 2048', 'swap-mb = 1024'] + HFW_GENERAL[2:] + [
    'typed-view-rgb32 = 1', 'mip0-full = 1', 'quiet-log = 1', 'pso-lazy-libs = 1', 'fence-early = 1'] + RCA_ENV, rca['lines']
assert rca['fork'] == hfw['fork'] and rca['version'] == 2 and rca['switches'] == hfw['switches'], rca
assert not any(line.startswith('typed-view-rgb32') for p in presets.values() if p not in (hfw, rca)
               for line in p['lines']), 'typed-view-rgb32 is HFW\'s and Rift Apart\'s only'
assert not any(line.startswith('mip0-full') for ident, p in presets.items() if p not in (hfw, rca) and ident not in MERGED
               for line in p['lines']), 'mip0-full is HFW\'s, Rift Apart\'s and some merged titles\' only'
# GTA IV, version 3: AVX pinned off (a community list for the same launcher chain).
# Version 5 (d3dx9-volume-resource): the d3dx9 3D texture calls are on.
assert 'env.MADEIRA_D3DX9_VOLUME_RESOURCE = 1' in presets['gta4-steam']['lines']
assert presets['gta4-steam']['version'] == 7 and presets['gta4-steam']['switches'] == \
    'avx: false, fastSync: true, semaphoreFastPath: true, display: "fit"', presets['gta4-steam']
# The merged lists: version 1 (Arkham City 2, with the switch the owner's test found; Counter-Strike 2 2, with
# mouse-look at the iPad screen edge, MADEIRA_POINTER_RAW_LOOK; BeamNG.drive 2, its device-tested
# single-process CEF lines), none of the community
# variant or app-side switches, and no MADEIRA_SPAWN_SWAP (its engine code is not in this tree).
for ident in MERGED:
    if ident == 'diablo-ii-resurrected':   # d2r-bundles: without it the game cannot make its Direct3D 12 device
        assert 'env.MADEIRA_D3D12_BUNDLES = 1' in presets[ident]['lines'], 'd2r-bundles: the bundles line is gone'
    p = presets[ident]
    # memory-kill-lists: Subnautica 2 version 4, Dawn of Defiance and Silksong version 2
    assert p['version'] == (3 if ident in ('minecraft-dungeons-2', 'diablo-ii-resurrected') else 2 if ident in ('inzoi', 'mechwarrior-5-clans', 'yakuza-like-a-dragon', 'yakuza-kiwami-r', 'yakuza-5-remastered') else 8 if ident == 'overwatch-2' else 2 if ident == 'satisfactory-steam' else 4 if ident == 'counter-strike-2' else 3 if ident == 'gtasa-de-steam' else 3 if ident == 'clair-obscur-expedition-33' else 4 if ident == 'rdr1-steam' else 2 if ident == 'teardown' else 5 if ident in ('project-zomboid', 'beamng-drive') else 3 if ident == 'minecraft-dungeons' else 4 if ident == 'sbox' else 2 if ident in ('fnaf-remake-maps', 'quaver', 'steep', 'pragmata', 'final-fantasy-tactics-ivalice-chronicles', 'minecraft-dungeons-2', 'sbox', 'dawn-of-defiance', 'hollow-knight-silksong', 'euro-truck-simulator-2') else 4 if ident in ('baldurs-gate-3', 'project-zomboid', 'subnautica-2') else 3 if ident in ('overwatch-2', 'rimworld', 'subnautica-2', 'resident-evil-requiem', 'counter-strike-2') else 5 if ident == 'slay-the-spire-2' else 2 if ident in ('batman-arkham-city-goty', 'diablo-ii-resurrected', 'counter-strike-2', 'metaphor-refantazio', 'goals', 'dotnet-large-heap', 'cyberpunk-2077', 'the-escapists-2', 'aokana', 'grounded', 'hades-ii', 'tekken-8', 'pacific-drive', 'clair-obscur-expedition-33') else 1), ident
    # Minecraft Dungeons needs mfplay and Sparking! ZERO needs dxva2.
    assert not any(line.startswith((() if ident in ('minecraft-dungeons', 'dragon-ball-sparking-zero') else ('env.MADEIRA_OPTIN_DLLS',)) + ('env.MADEIRA_WINTYPES', 'env.MADEIRA_D3D8 ',
                                    'env.MADEIRA_STEAM_IDENTITY', 'env.MADEIRA_MFC_DOCK', 'pool-split-retry'))
                   for line in p['lines']), (ident, p['lines'])
# mcd2-cef-space: the in-process Chromium's room; never the Chromium 128+ settings thunk (MADEIRA_CEF_CMDLINE).
for line in ('env.MADEIRA_SC_PA_POOLS = 2', 'env.MADEIRA_CEF_PA_EXES = Dungeons-Win64-Shipping.exe',
             'env.MADEIRA_SC2_PA32_ALIGN16 = 1'):
    assert line in presets['minecraft-dungeons-2']['lines'], line
assert not any('MADEIRA_CEF_CMDLINE' in line for line in presets['minecraft-dungeons-2']['lines'])
# exe-winver: the same Chromium's helper is told it runs on Windows 8, where it reserves no 32 GB blocks.
for ident in ('minecraft-dungeons-2', 'inzoi', 'mechwarrior-5-clans'):
    assert 'env.MADEIRA_EXE_WINVER = EpicWebHelper.exe=win8' in presets[ident]['lines'], ident
assert [ident for ident, p in presets.items() if any(line.startswith('env.MADEIRA_SPAWN_SWAP') for line in p['lines'])] == []
# zomboid-swap-v4 (Dec 18): Project Zomboid's world load ends at the iOS memory limit with "swap file 0 MB" (202 and
# 212 iPhone logs), so its list carries a 4 GB swap file over whole reservations; the Java and RWX lines stay.
assert {'swap-mb = 4096', 'swap-mode = 2', 'env.MADEIRA_X64_RWX_PLAIN = 1'} <= set(presets['project-zomboid']['lines']), presets['project-zomboid']['lines']
# zink-unsync-upload (Dec 22): only Project Zomboid turns Zink's application-thread texture uploads off.
assert [ident for ident, p in presets.items() if any(line.startswith('env.MADEIRA_ZINK_UNSYNC_UPLOAD') for line in p['lines'])] == ['project-zomboid']
assert 'env.MADEIRA_ZINK_UNSYNC_UPLOAD = 0' in presets['project-zomboid']['lines']
# cyberpunk-oversize-2gb: Cyberpunk 2077 is the standard line plus a 2 GB real part for its 64 GB reservation (the
# 8 GB real part of the first reports left no room for its later 4 GB one). No other list sets the size.
assert presets['cyberpunk-2077']['tested'] == ['env.MADEIRA_EC_HOOK_TRACE = 0', 'oversize-reserve = 1', 'oversize-reserve-mb = 2048',
                                                'pool-split = 1', 'pool-low = 1', 'pool-page-fit = 1', 'env.MADEIRA_POOL_LOW_IMAGES = 1',
                                                'env.MADEIRA_POOL_RECYCLE_IMAGES = 1', 'arena-mb = 4096', 'env.MADEIRA_FEX_ARENA_GROW = 1',
                                                'env.MADEIRA_JIT_POOL_AUTO = 0'] \
    and presets['cyberpunk-2077']['switches'] == '', presets['cyberpunk-2077']
assert [i for i, p in presets.items() if any(l.startswith('oversize-reserve-mb') for l in p['lines'])] == ['cyberpunk-2077']
assert ('        case "redprelauncher.exe":\n' in lists_src
        and 'return fileExists(folder + "\\\\bin\\\\x64\\\\Cyberpunk2077.exe") ? cyberpunk2077 : nil\n' in lists_src)
# child-exe-swap, arm64-tls-index-sync: the launcher's ARM64 program (build 221 iPhone logs) is replaced by the x64 one.
assert presets['beamng-drive']['tested'][-8:] == [
    'env.MADEIRA_SC_PA_POOLS = 2',
    'env.MADEIRA_CHILD_SWAP = BinArm64/BeamNG.drive.arm64.exe > Bin64/BeamNG.drive.x64.exe',
    'env.MADEIRA_ARM64_TLS_SYNC = 1', 'env.MADEIRA_AARCH64_D3DCOMPILER = 1', 'env.MADEIRA_AARCH64_D3DCOMPILER_WOW = 1',
    'env.MADEIRA_CEF_PA_EXES = BeamNG.drive.x64.exe',
    'env.MADEIRA_CHILD_ARGS = BeamNG.drive.x64.exe -gfx dx11 --single-process --js-flags=--jitless '
    '--disable-features=PartitionAllocBackupRefPtr', 'env.MADEIRA_CEF_CMDLINE = 1'], presets['beamng-drive']['lines']
# Version 5: the owner's standard memory lines (2026-12-13), and the texture clamp on devices under 10 GB.
assert presets['beamng-drive']['tested'][:6] == [
    'swap-mb = 8192', 'swap-mode = 2', 'swap-images = 1', 'env.MADEIRA_ALIAS_RELEASE = 1',
    'env.MADEIRA_SMC_HOT_PAGE = 0', 'pool-split = 1'], presets['beamng-drive']['lines']
assert ('smallRAMConfig: beamngSmallRAMLines)' in lists_src
        and 'static let beamngSmallRAMLines = "env.MADEIRA_MIP_CLAMP_AUTO = 1"' in lists_src)
print('PASS: RDR2 (Steam) is the owner\'s 463 list plus the 466, 467, 470, 472, 475, 476, 480 and 514 test lines (v10), line for line with its switches (720 lines of this screen), and outside Steam the same without the Dock lines, with the ec-hook reporter off (v1); GTA V Enhanced keeps its tested lines (the v2 stamped orphan-lock line is the default now, ml-er9) and, from Steam, the VC++ engine block (v3), GoW its tested lines; Horizon Zero Dawn has build 491\'s proven list plus build 494\'s frame-rate switches (v16), GoT the owner\'s build 515 list (v3); every other game and the Desktop the standard list (v3)')

# Crysis Remastered, version 1 (community build 528, 2026-10-13 22:08, it ran perfectly): the
# standard list's line and the fork defaults it ran with, every switch off, at Fit.
crysis = presets['crysis-remastered']
assert crysis['tested'] == ['env.MADEIRA_EC_HOOK_TRACE = 0'], crysis['lines']
assert crysis['version'] == 1 and crysis['switches'] == 'avx: false, nvidia: false, wineVCRT: false, display: "fit"', crysis
# Crysis 2 and 3 Remastered, version 1 (not yet run with them): community build 540's tries stopped with AVX off
# (Crysis 2) and in Microsoft's msvcp140 (Crysis 3), so AVX on, and Wine's C++ runtime for Crysis 3.
c = presets['crysis-2-remastered']
assert c['tested'] == ['env.MADEIRA_EC_HOOK_TRACE = 0'], c['lines']
assert c['version'] == 1 and c['switches'] == 'avx: true, nvidia: false, wineVCRT: false, display: "fit"', c
# Crysis 3 Remastered, version 2 (community builds 547/549): the game's own x64 vcruntime140.dll next to Wine's ARM64EC
# msvcp140 stopped it; env.MADEIRA_APP_DLL_SHADOW refuses that copy, and Wine's C++ runtime switch is off again.
c = presets['crysis-3-remastered']
assert c['tested'] == ['env.MADEIRA_EC_HOOK_TRACE = 0', 'env.MADEIRA_APP_DLL_SHADOW = vcruntime140.dll'], c['lines']
assert c['version'] == 2 and c['switches'] == 'avx: true, nvidia: false, wineVCRT: false, display: "fit"', c
assert not any(line.startswith('env.MADEIRA_APP_DLL_SHADOW') for p in presets.values() if p is not c for line in p['lines']), \
    'the app-local DLL shadow is Crysis 3 Remastered\'s only'
print('PASS: Crysis Remastered is the standard line with the fork defaults and every switch off (v1); Crysis 2 '
      'Remastered the same with AVX on (v1); Crysis 3 Remastered with AVX on and its own vcruntime140.dll refused (v2)')

# Recognition: Steam by App ID or steamapps\common folder; everything else by the program's name.
match = block(lists_src, 'static func match(', '\n    }\n')
assert ('rdr2AppID = 1174180, gta5EnhancedAppID = 3240220, ghostAppID = 2215430, godOfWarAppID = 1593500,\n'
        '               horizonZeroDawnAppID = 1151640, darkSoulsRemasteredAppID = 570940, darkSoulsIIIAppID = 374320,\n'
        '               crysisRemasteredAppID = 1715130, crysis2RemasteredAppID = 2096600,\n'
        '               crysis3RemasteredAppID = 2096610, horizonForbiddenWestAppID = 2420110, ratchetClankRiftApartAppID = 1895880') in lists_src
assert ('if steamAppID == horizonForbiddenWestAppID || installFolder == "horizon forbidden west complete edition" {\n'
        '                return horizonForbiddenWest\n            }') in match
assert 'case "horizonforbiddenwest.exe":\n            return horizonForbiddenWest' in match
assert ('if steamAppID == ratchetClankRiftApartAppID || installFolder == "ratchet & clank - rift apart" {\n'
        '                return ratchetClankRiftApart\n            }') in match
assert 'case "riftapart.exe":\n            return ratchetClankRiftApart' in match
assert 'if steamAppID == crysisRemasteredAppID || installFolder == "crysis remastered" { return crysisRemastered }' in match
assert 'case "crysisremastered.exe":\n            return crysisRemastered' in match
assert 'if steamAppID == crysis2RemasteredAppID || installFolder == "crysis 2 remastered" { return crysis2Remastered }' in match
assert 'if steamAppID == crysis3RemasteredAppID || installFolder == "crysis 3 remastered" { return crysis3Remastered }' in match
assert 'case "crysis2remastered.exe":\n            return crysis2Remastered' in match
assert 'case "crysis3remastered.exe":\n            return crysis3Remastered' in match
assert 'let installFolder = last == steamFolder ? steamFolder : nil' in match
assert 'installFolder == "red dead redemption 2"' in match and 'installFolder == "grand theft auto v enhanced"' in match
assert 'case "ghostoftsushima.exe":' in match and 'case "gow.exe":' in match and 'case "rdr2.exe", "playrdr2.exe":' in match
assert 'case "horizonzerodawn.exe":\n            return horizonZeroDawn' in match
assert 'if steamAppID == horizonZeroDawnAppID || installFolder == "horizon zero dawn" { return horizonZeroDawn }' in match
assert 'static let falloutNewVegasAppID = 22380, fallout3AppIDs: Set<Int> = [22300, 22370]' in lists_src
assert 'case "falloutnv.exe":\n            return falloutNewVegas' in match and 'case "fallout3.exe":\n            return fallout3' in match
# Black Ops II: campaign, Zombies and multiplayer share one folder and list.
assert 'static let blackOps2AppIDs: Set<Int> = [202970, 212910, 202990]' in lists_src
assert 'if blackOps2AppIDs.contains(steamAppID ?? 0) || installFolder == "call of duty black ops ii" { return blackOps2 }' in match
assert 'case "t6sp.exe", "t6zm.exe", "t6mp.exe":\n            return blackOps2' in match
# GoT, GoW and Horizon Zero Dawn from Steam: their App IDs, and their folders as for RDR2 and GTA V Enhanced.
assert 'installFolder == "ghost of tsushima director\'s cut"' in match and 'installFolder == "godofwar"' in match
assert 'case "playgtav.exe", "gta5_enhanced.exe":' in match and 'return inSteam ? gta5EnhancedSteam : gta5EnhancedOther' in match
assert 'return inSteam ? rdr2Steam : rdr2Other' in match
assert 'guard fileExists(folder + "\\\\GTA5_Enhanced.exe") else {' in match
# GTA V Legacy: Steam only; Enhanced (GTA5_Enhanced.exe beside the program) is checked first.
assert 'static let gta5LegacyAppID = 271590' in lists_src
assert 'if steamAppID == gta5LegacyAppID || installFolder == "grand theft auto v" { return gta5LegacySteam }' in match
assert 'guard last == "playgtav.exe" && fileExists(folder + "\\\\GTA5.exe") else { return nil }\n' \
       '                return inSteam ? gta5LegacySteam : gta5LegacyOther' in match
assert 'case "gta5.exe":\n            // GTA V Legacy\'s game program, inside or outside a Steam library.\n' \
       '            return inSteam ? gta5LegacySteam : gta5LegacyOther' in match
# Counter-Strike 2's program only in Valve's folders: CatSystem2, a visual novel engine, names its program cs2.exe too.
assert 'case "cs2.exe" where Array(parts.dropLast().suffix(3)) == ["game", "bin", "win64"]:' in match and match.count('"cs2.exe"') == 1
assert '"cs2.exe"' not in lists_src.replace(match, '')
# The merged Steam titles: by App ID or folder after the lists above, by program in the switch's default.
assert 'return steamTitles.first { title in\n' in match
assert 'default:\n            if let list = steamTitles.first(where: { $0.programs.contains(last) || (inSteam && $0.steamPrograms.contains(last)) })?.list {\n                return list\n            }' in match
# [melonloader] a MelonLoader game with no list of its own: version.dll and the MelonLoader folder beside the program.
assert 'fileExists(folder + "\\\\version.dll"), fileExists(folder + "\\\\MelonLoader") {\n                return melonLoader\n            }\n            return nil\n' in match
# GTA V Legacy (Steam) v1 (community build 547): DirectX 11, so no D3D12 lines and no DualSense mode; no vram-mb or
# swap-mb in the list; a device under 12 GB of RAM gets the 3 GB RAM swap after it.
legacy = presets['gta5l-steam']
assert legacy['version'] == 3 and legacy['title'] == 'GTA V Legacy (Steam)', legacy
assert 'env.MADEIRA_DOCK_KEEP_ALIVE = Launcher.exe;GTA5.exe' in legacy['tested']
assert 'env.MADEIRA_SPAWN_BLOCK = RockstarErrorHandler;.be\\vc_redist' in legacy['tested']
assert not any(line.startswith(('d3d12-', 'pso-warm', 'vram-mb', 'swap-mb', 'env.MADEIRA_PAD_MODE')) for line in legacy['lines']), legacy['lines']
assert legacy['switches'] == ('avx: false, nvidia: true, wineVCRT: false, fastSync: true, semaphoreFastPath: true, fpsMode: 4, '
                              'display: "fit", smallRAMConfig: smallRAMSwapLines'), legacy['switches']
assert 'static let smallRAMSwapLines = "swap-mb = 3072"' in lists_src
assert 'static var smallRAMDevice: Bool { deviceRAMBytes < 10 << 30 }' in lists_src
assert lists_src.count('smallRAMConfig: smallRAMSwapLines') == 2   # GTA V Legacy inside and outside Steam
other_legacy = presets['gta5l-other']
# Version 2: env.MADEIRA_ROCKSTAR_PIPE_TIMEOUT = 1 (fix rockstar-pipe-timeout), only outside Steam.
assert [l for l in other_legacy['tested'] if l != 'env.MADEIRA_ROCKSTAR_PIPE_TIMEOUT = 1'] == [line for line in legacy['tested'] if not line.startswith('env.MADEIRA_DOCK_')], other_legacy
assert 'env.MADEIRA_ROCKSTAR_PIPE_TIMEOUT = 1' in other_legacy['tested'], other_legacy
# Version 2 also starts in the Wine desktop (owner's Epic log, services.exe refused in the default session), as gta5e-other does.
assert other_legacy['switches'] == legacy['switches'].replace(
    'display: "fit"', 'resolution: "1280x720", display: "fit", launchMode: "desktop"') and other_legacy['version'] == 4, other_legacy

# Where the app applies them.
save = block(library, '    func save(_ entry: LibraryEntry, metadata: Bool = false) {', '\n    }\n')
assert save.index('let isNew = !next.contains { $0.id == entry.id || (entry.steamAppID != nil && $0.steamAppID == entry.steamAppID) }') \
    < save.index('GameRecommendations.prepare(&entry, new: isNew)') < save.index('persist(next, metadata:')
init = block(library, '    private init() {\n        refreshFlag()', '\n    }\n')
assert init.index('resetPhoneResolution()') < init.index('applyRecommendations()')
apply_all = block(library, '    private func applyRecommendations() {', '\n    }\n')
# The new grid writes Steam metadata results itself (applySteamMetadata); it asks for the same recommendations.
steam_apply = block(library, '    private func applySteamMetadata() {', '\n    }\n')
assert 'GameRecommendations.prepare(&fresh, new: true)' in steam_apply and 'GameRecommendations.prepare(&next[i])' in steam_apply
assert 'guard !readOnly' in apply_all and 'GameRecommendations.prepare(&next[i])' in apply_all and 'persist(next)' in apply_all
detail = block(library, 'struct LibraryDetail: View {', '\n/// madeira-bcd: a game\'s own options as the fork stores them')
assert '                migrateEntryOptions()\n                prepareRecommendation()\n                reloadBCD()\n' in detail
assert 'let isNew = !model.entries.contains { $0.id == entry.id }' in detail
assert 'if GameRecommendations.prepare(&entry, new: isNew) { model.save(entry) }' in detail
# Adding a game by hand opens its page with the entry the library stored.
assert 'model.save(entry); browser = false; selected = model.entries.first { $0.id == entry.id } ?? entry' in library
assert 'recommended = GameRecommendations.reset(&entry)' in detail
reset_section = detail[detail.index('Button("Reset to Recommended", systemImage: "arrow.counterclockwise")'):]
assert reset_section.index('Button("Reset", role: .destructive) { resetToRecommended() }') \
    < reset_section.index('Text(GameRecommendations.note(recommended, desktop: entry.desktop == true))')
assert 'GameRecommendations.question(recommended, desktop: entry.desktop == true)' in reset_section
# For every entry, the Desktop too: the section is not gated off.
# (game-actions-advanced) On the game's Advanced page (every entry has one, the Desktop too), not
# gated off; Game details itself ends with Uninstall.
advanced = detail[detail.index('@ViewBuilder private var advancedPage: some View {'):detail.index('    var body: some View {')]
assert ('// (game-actions-advanced) madeira-bcd: the setup, help and reset actions, for every entry, the Desktop too\n') in advanced
assert advanced.index('// (game-actions-advanced)') < advanced.index('Button("Reset to Recommended"')
assert 'Button("Reset to Recommended"' not in detail[detail.index('    var body: some View {'):]
# Last in the form, after the Executable section and Remove from library (the error line is
# shown with the page's other sections since the Game details pages).
assert detail.index('Button("Remove from library"') < detail.index('Button("Reset to Recommended"')
assert 'if let error { Section' in detail
# One UI (Nov 10): B on the game's page (lookBack) does nothing while the Reset question is up.
assert '!remove, !confirmReset, !confirmResetQuick, !confirmSteamUninstall else { return }' in library   # game-page-fix: its own Reset question too
launch = block(content, '    private func launchLibraryEntry(_ entry: LibraryEntry, again: Bool = false) {', '\n    }\n')
assert launch.index('if GameRecommendations.prepare(&entry, new: isNew) { library.save(entry) }') < launch.index('BCDLaunch.applyLibrary(entry)')
for name in ('GameRecommendations.swift', 'GameRecommendationsApply.swift'):
    assert project.count(f'/* {name} in Sources */') == 2, name   # PBXBuildFile and the Sources phase
    assert project.count(f'/* {name} */') == 3, name              # fileRef, PBXFileReference and the group
# The rules: first sight only for a game with nothing of its own; switches only on first sight or a reset.
due = block(apply_src, '    private static func due(', '\n    }\n')
assert due.index('guard let rec = found else { return nil }') < due.index('let text = GameProfile(windowsPath: windowsPath).text')
assert 'guard mark != stamp(rec), mark.hasSuffix("#" + fileHash(base)) else {' in due   # recommended-merge: the else branch merges the missing lines, then returns nil   # (recommended-after-get-help) compared without the additions
assert '!(base + (ownLines ?? "")).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty' in due and 'setMark("", windowsPath)' in due
# The standard list for every other game and the Desktop, and later a game's own list over it as on first sight.
fallback = block(apply_src, '    static func recommendation(windowsPath: String, steamAppID: Int?) -> GameRecommendation? {', '\n    }\n')
assert 'var base = match(windowsPath: windowsPath, steamAppID: steamAppID, fileExists: driveFileExists)' in fallback   # (remote-recs) then the remote list over it
assert 'if parts.count > 1 { base = enginePreset(windowsPath: windowsPath, fileExists: driveFileExists) ?? standard }' in fallback
assert 'return RemoteRecs.replacement(base: base, steamAppID: steamAppID) ?? base' in fallback
assert 'let fromStandard = (mark.hasPrefix(standard.id + "#") || mark.hasPrefix("engine-"))' in due
assert 'if entry.desktop == true { return standard }' in apply_src  # the Desktop's is the standard list (shared-configs: never a shared one)
assert 'if let found = due(entry.windowsPath, recommendation(for: entry), ownLines: entry.config, title: entry.title),' in apply_src
assert 'guard entry.desktop != true' not in apply_src, 'prepare takes the Desktop too'
put = block(apply_src, '    private static func put(', '\n    }\n')
assert 'guard file.text == want' in put and 'if kind != .updated && switches {' in put
assert ('if let on = rec.avx { LibraryPrefs.setAVX(on, for: windowsPath) }' in put
        and 'if let on = rec.nvidia { LibraryPrefs.setNvidia(on, for: windowsPath) }' in put
        and 'if let on = rec.olderNvidia { LibraryPrefs.setOlderNvidia(on, for: windowsPath) }' in put
        and 'if let on = rec.wineVCRT { LibraryPrefs.setWineVCRT(on, for: windowsPath) }' in put)
print('PASS: first sight in the library (start-up, save, Game details, start); Reset to Recommended last in Game details')

# [engine-presets] Engine presets are built by a function (not a static list), so they are not in `presets` above.
assert 'static func enginePreset(_ engine: Engine) -> GameRecommendation' in lists_src
assert 'guard mark == nil || mark?.hasPrefix("engine-") == true else { return nil }' in apply_src, 'only a game nothing was written for'
assert 'MadeiraConfig.flag("MADEIRA_ENGINE_PRESETS")' in apply_src and 'MadeiraConfig.flag(engine.switchName)' in apply_src
assert 'enginePreset(windowsPath: windowsPath, fileExists: driveFileExists) ?? standard' in apply_src, 'falls back to the standard list'
assert 'rec?.id.hasPrefix("engine-") == true' in apply_src, 'a shared list for the game still wins'
for key in ('env.MADEIRA_EC_HOOK_TRACE',):
    assert 'ConfigOption(key: "%s"' % key in catalog, ('engine preset key not read by Madeira', key)
for name in ('MADEIRA_ENGINE_PRESETS', 'MADEIRA_ENGINE_PRESET_'):
    assert name in lists_src + apply_src, name
print("PASS: engine presets: function-built, only for a game nothing was written for, shared lists win, switches named")
# The Swift fixture: the real files with small stand-ins for the app types they use.
stable_hash = block(prefs, '    static func stableHash(_ s: String) -> UInt64 {', '\n    }\n')
profile_text = block(profiles, '    var text: String {', '\n    }\n')
profile_parse = block(profiles, '    static func parse(_ text: String) -> [String: String] {', '\n    }\n')
stubs = r'''import Foundation
/// (ow2-launcher-card) prepare() asks this first; nothing here has that card.
enum BattleNet { static func moveOverwatchCard(_ entry: inout LibraryEntry) -> Bool { false } }

enum DisplayMode: String { case fit, fill, stretch, aspect }

// auto-lines-record: GameRecommendationsApply reads the auto-tune header (GetHelp.swift)
enum GetHelpCore { static let autoTuneHeaderPrefix = "# Auto-tune added these" }
enum GameFixToggles { static let header = "# New fix turned on from the game page: " }

enum ResolutionChoices {   // a 19.5:9 iPhone, one screen
    static var screen720Value: String? { "1568x720" }
    static var severalScreens: Bool { false }
    static let screen720Token = "screen@720"
}

final class LibraryModel {
    static let shared = LibraryModel()
    var entries: [LibraryEntry] = []
    func save(_ entry: LibraryEntry) {
        if let i = entries.firstIndex(where: { $0.windowsPath == entry.windowsPath }) { entries[i] = entry } else { entries.append(entry) }
    }
    static var drive: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["MADEIRA_TEST_DRIVE"]!, isDirectory: true) }
}

// cfg-lossy-ini-utf16: GameProfiles reads the game's config through MadeiraConfig.readText (lossy UTF-8)
enum MadeiraConfig {
    static func readText(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }
    static var off: Set<String> = []
    static func flag(_ name: String, fallback: Bool = true) -> Bool { !off.contains(name) }
}

// (shared-configs) SharedConfigs.swift has its own check (check-shared-configs.py); here only what Apply asks.
enum RecommendedMerge {   // recommended-merge: the real one (RecommendedMerge.swift) merges missing lines; its own check lives elsewhere
    static var enabled: Bool { false }
    static func correcting(_ wrong: [String], recommended: String, in text: String) -> (text: String, lines: [String]) { (text, []) }
    static func merge(_ rec: GameRecommendation, windowsPath: String, title: String, ownLines: String?, alreadyAtThisVersion: Bool, writtenVersion: Int? = nil) {}
    static func forget(windowsPath: String) {}
}
enum SharedConfigs {
    static var table: [String: GameRecommendation] = [:]
    static func recommendation(title: String) -> GameRecommendation? { table[title] }
    static func isShared(_ rec: GameRecommendation?) -> Bool { rec?.id.hasPrefix("shared-") == true }
    static var asked: [String] = []
    static func applied(title: String, windowsPath: String) { asked.append(title) }
}

// (remote-recs) RemoteRecs.swift has its own check (check-remote-recs.py); here no signed list is ever kept.
enum RemoteRecs {
    static func replacement(base: GameRecommendation?, steamAppID: Int?) -> GameRecommendation? { nil }
}

final class LogStore {
    static let shared = LogStore()
    enum Level { case info, error }
    var lines: [String] = []
    func log(_ message: String, level: Level = .info) { lines.append(message) }
}

// (218) stand-ins for the test-build-only lists in recommendation(for:)
enum TestDefaults { static let isTestBuild = false }
struct LibraryEntry {
    var epicAppName: String? = nil
    var title: String
    var windowsPath: String
    var steamAppID: Int? = nil
    var desktop: Bool? = nil
    var config: String? = nil
    var resolution = "1408x648"
    var display: String? = nil
    var fpsMode = 1
    var fastSync: Bool? = nil
    var semaphoreFastPath: Bool? = nil
    var launchMode: String? = nil
    var startServices: Bool? = nil
    var arguments: String? = nil
    var steamStart: String? = nil
    var steamProgram: String? = nil
    var steamProgramSource: String? = nil
    var steamProgramArguments: String? = nil
    var steamProgramFolder: String? = nil
    // (grounded-direct-start) stand-ins: no install folder on the host, so the program is never "on disk".
    static func hostURL(ofWindowsPath path: String) -> URL? { nil }
}
enum SteamSignIn {
    static func flag(_ name: String, default value: Bool) -> Bool { value }
}
enum SteamDirectStart {
    static let mode = "game"
    static func onDisk(_ relative: String, in root: URL, directory: Bool) -> String? { nil }
}

final class PrefStore {
    static let shared = PrefStore()
    var flags: [String: Bool] = [:]
}

enum LibraryPrefs {
''' + stable_hash + r'''
    static func avx(_ path: String) -> Bool { PrefStore.shared.flags["avx|" + path] ?? false }
    static func setAVX(_ on: Bool, for path: String) { PrefStore.shared.flags["avx|" + path] = on ? true : nil }
    static func nvidia(_ path: String) -> Bool { PrefStore.shared.flags["nvidia|" + path] ?? false }
    static func setNvidia(_ on: Bool, for path: String) { PrefStore.shared.flags["nvidia|" + path] = on ? true : nil }
    static func olderNvidia(_ path: String) -> Bool { PrefStore.shared.flags["older|" + path] ?? false }
    static func setOlderNvidia(_ on: Bool, for path: String) { PrefStore.shared.flags["older|" + path] = on ? true : nil }
    static func wineVCRT(_ path: String) -> Bool { PrefStore.shared.flags["vcrt|" + path] ?? false }
    static func setWineVCRT(_ on: Bool, for path: String) { PrefStore.shared.flags["vcrt|" + path] = on ? true : nil }
}

struct GameProfile {
    let windowsPath: String
    var url: URL? {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["MADEIRA_TEST_CONFIGS"]!, isDirectory: true)
            .appendingPathComponent(String(format: "%016llx.cfg", LibraryPrefs.stableHash(windowsPath.lowercased())))
    }
''' + profile_text + profile_parse + '}\n'

main = r'''import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { print("FAILED (main.swift line \(line)): \(what)"); exit(1) }
}

let R = GameRecommendations.self
let steam = #"C:\Program Files (x86)\Steam\steamapps\common"#

func id(_ path: String, _ app: Int? = nil, files: [String] = []) -> String {
    let have = Set(files.map { $0.lowercased() })
    return R.match(windowsPath: path, steamAppID: app, fileExists: { have.contains($0.lowercased()) })?.id ?? "none"
}

// How a game is recognised.

let ffrs = steam + #"\FINAL FANTASY RESONANCE"#
check(id(ffrs, 3259780) == "final-fantasy-resonance", "full FFRS by Steam app ID")
check(id(ffrs) == "final-fantasy-resonance", "full FFRS by install folder")
check(id(#"C:\Games\FFRS.exe"#, 3259780) == "final-fantasy-resonance", "full FFRS launcher by app ID outside its Steam folder")
check(id(#"C:\Games\FFRS-Win64-Shipping.exe"#, 3259780) == "final-fantasy-resonance", "full FFRS shipping program by app ID outside its Steam folder")
check(id(#"C:\Games\FFRS.exe"#, 4474710) == "final-fantasy-resonance-demo", "demo launcher by app ID remains separate")
check(id(ffrs + #"\FFRS.exe"#) == "final-fantasy-resonance", "full FFRS launcher")
check(id(ffrs + #"\FFRS\Binaries\Win64\FFRS-Win64-Shipping.exe"#) == "final-fantasy-resonance", "full FFRS shipping executable")
check(id(steam + #"\FINAL FANTASY RESONANCE DEMO"#, 4474710) == "final-fantasy-resonance-demo", "FFRS demo remains separate")
check(id(ffrs + #"\Engine\Extras\Redist\vc_redist.x64.exe"#) == "none", "FFRS redistributable is not the game")
check(R.finalFantasyResonance.config.split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init) == [
    "env.MADEIRA_EC_HOOK_TRACE = 0", "env.MADEIRA_X64_IMAGE_NOCOPY = 1", "pool-split = 1", "pool-low = 1"
], "FFRS uses existing separate code-buffer storage without replacing audio DLLs")
let rdr2 = steam + #"\Red Dead Redemption 2"#
check(id(#"C:\Program Files\Rockstar Games\Launcher\Launcher.exe"#) == "rockstar-launcher", "the publisher launcher in its folder")
check(id(#"C:\Games\Some Game\Launcher.exe"#) == "none", "another program called Launcher.exe")
check(id(#"C:\users\a\Downloads\Rockstar-Games-Launcher.exe"#) == "rockstar-launcher-setup", "the launcher's installer")
check(id(rdr2, 1174180) == "rdr2-steam", "RDR2 by its App ID")
check(id(rdr2) == "rdr2-steam", "RDR2 by its Steam folder")
check(id("D:\\SteamLibrary\\steamapps\\common\\Red Dead Redemption 2\\") == "rdr2-steam", "another Steam library, trailing backslash")
check(id(#"C:\Games\Red Dead Redemption 2\RDR2.exe"#) == "rdr2-other" && id(#"C:\Games\Red Dead Redemption 2\PlayRDR2.exe"#) == "rdr2-other",
      "RDR2 outside Steam: its own list")
check(id(rdr2 + #"\RDR2.exe"#) == "rdr2-steam" && id(rdr2 + #"\PlayRDR2.exe"#) == "rdr2-steam", "RDR2's programs inside Steam")
check(id(rdr2 + #"\Redistributables\vc_redist.x64.exe"#) == "none", "a redistributable in a game's Steam folder")
check(id(rdr2 + #"\start.bat"#) == "none" && id(steam + #"\Grand Theft Auto V Enhanced\launch.cmd"#) == "none",
      "a batch file inside a Steam game's folder")
let gta = steam + #"\Grand Theft Auto V Enhanced"#
check(id(gta, 3240220) == "gta5e-steam", "GTA V Enhanced by its App ID")
check(id(gta) == "gta5e-steam", "GTA V Enhanced by its Steam folder")
check(id(gta + #"\PlayGTAV.exe"#, files: [gta + #"\GTA5_Enhanced.exe"#]) == "gta5e-steam", "PlayGTAV.exe inside Steam is the Steam copy")
let renamed = steam + #"\GTAV Enhanced Copy"#
check(id(renamed + #"\PlayGTAV.exe"#, files: [renamed + #"\GTA5_Enhanced.exe"#]) == "gta5e-steam", "in any Steam library folder")
check(id(gta + #"\_CommonRedist\vc_redist.x64.exe"#, files: [gta + #"\GTA5_Enhanced.exe"#]) == "none", "not its redistributables")
let other = #"C:\Games\GTA V Enhanced"#
check(id(other + #"\PlayGTAV.exe"#, files: [other + #"\GTA5_Enhanced.exe"#]) == "gta5e-other", "PlayGTAV.exe elsewhere")
check(id(other + #"\GTA5_Enhanced.exe"#, files: [other + #"\GTA5_Enhanced.exe"#]) == "gta5e-other", "GTA5_Enhanced.exe elsewhere")
check(id(#"C:\GAMES\gta v enhanced\PLAYGTAV.EXE"#, files: [other + #"\gta5_enhanced.exe"#]) == "gta5e-other", "names in any case")
check(id("C:/Games/GTA V Enhanced/PlayGTAV.exe", files: [other + #"\GTA5_Enhanced.exe"#]) == "gta5e-other", "forward slashes")
check(id(#"C:\Games\GTA V\PlayGTAV.exe"#, files: [#"C:\Games\GTA V\GTA5.exe"#]) == "gta5l-other", "the legacy edition outside Steam")
check(id(#"C:\Games\GTA V\GTA5.exe"#) == "gta5l-other", "GTA5.exe outside Steam")
check(id(#"C:\Games\GTA V\PlayGTAV.exe"#) == "none", "PlayGTAV.exe outside Steam with neither game program beside it")
let legacy = steam + #"\Grand Theft Auto V"#
check(id(legacy, 271590) == "gta5l-steam", "GTA V Legacy by its App ID")
check(id(legacy) == "gta5l-steam", "GTA V Legacy by its Steam folder")
check(id(legacy + #"\PlayGTAV.exe"#, files: [legacy + #"\GTA5.exe"#]) == "gta5l-steam", "Legacy's PlayGTAV.exe inside Steam")
check(id(legacy + #"\GTA5.exe"#) == "gta5l-steam", "Legacy's GTA5.exe inside Steam")
check(id(legacy + #"\PlayGTAV.exe"#) == "none", "PlayGTAV.exe inside Steam with neither game program beside it")
check(id(gta + #"\PlayGTAV.exe"#, files: [gta + #"\GTA5_Enhanced.exe"#, gta + #"\GTA5.exe"#]) == "gta5e-steam",
      "GTA5_Enhanced.exe beside PlayGTAV.exe stays Enhanced, even with a GTA5.exe there")
check(id(legacy + #"\_CommonRedist\vc_redist.x64.exe"#, 271590) == "none", "not Legacy's redistributables")
let gta4 = steam + #"\Grand Theft Auto IV"#
check(id(gta4, 12210) == "gta4-steam", "GTA IV by its App ID")
let tlou = steam + #"\The Last of Us Part I"#
check(id(tlou, 1888930) == "the-last-of-us-part-i" && id(tlou) == "the-last-of-us-part-i" && id(tlou + #"\tlou-i.exe"#) == "the-last-of-us-part-i",
      "The Last of Us Part I by its App ID, folder and program")
check(id(gta4) == "gta4-steam", "GTA IV by its Steam folder")
check(id(gta4 + #"\GTAIV\PlayGTAIV.exe"#) == "gta4-steam" && id(gta4 + #"\GTAIV\GTAIV.exe"#) == "gta4-steam", "GTA IV's programs inside Steam")
check(id(#"C:\Games\GTA IV\GTAIV.exe"#) == "none", "GTA IV outside Steam has no list")
// The device's RAM: GTA V Legacy's 3 GB RAM swap only under 12 GB; every other list the same everywhere.
R.deviceRAMBytes = 11_695 << 20
let onTwelve = R.all.map { $0.fileText }
check(!R.satisfactorySteam.fileText.contains("swap-mb") && R.satisfactorySteam.fileText.hasSuffix("rp-discard = 1\n"),
      "a 12 GB phone: Satisfactory (Steam) is the tested Epic list alone")
check(!R.gta5LegacySteam.fileText.contains("swap-mb") && !R.gta5LegacySteam.fileText.contains("vram-mb"),
      "a 12 GB phone: no RAM swap in GTA V Legacy's list")
R.deviceRAMBytes = 16 << 30
check(R.all.map { $0.fileText } == onTwelve, "a 16 GB iPad: the same lists as a 12 GB phone")
R.deviceRAMBytes = 7_500 << 20
check(R.gta5LegacySteam.fileText.hasSuffix("env.MADEIRA_JIT_DUMP = 0\nswap-mb = 3072\n"),
      "an 8 GB phone: the 3 GB RAM swap after GTA V Legacy's list")
check(R.gta5LegacyOther.fileText.hasSuffix("env.MADEIRA_JIT_DUMP = 0\nswap-mb = 3072\n"),
      "an 8 GB phone: the 3 GB RAM swap after GTA V Legacy's list outside Steam too")
check(R.satisfactorySteam.fileText.hasSuffix("rp-discard = 1\nswap-mb = 8192\nswap-mode = 2\nswap-images = 1\nvram-mb = 768\nenv.MADEIRA_SWAP_MIN_KB = 64\nenv.MADEIRA_D3D12_RG32_APPLE9 = 1\nenv.MADEIRA_D3D12_CAPS_BY_FAMILY = 1\n"),
      "a 6-8 GB device: the swap file and 768 MB of video memory after Satisfactory (Steam)'s list")
// (drg-tight-memory) Deep Rock Galactic fits on an 8 GB phone with the raised memory limit: no swap there.
let drgSwap = R.deepRockGalacticSmallRAMLines.split(separator: "\n").joined(separator: "\n") + "\n"
check(R.deepRockGalactic.fileText == onTwelve[R.all.firstIndex { $0.id == "deep-rock-galactic" }!], "an 8 GB phone: Deep Rock Galactic's list as on a 12 GB phone")
R.raisedMemoryLimit = false
check(R.deepRockGalactic.fileText.hasSuffix(drgSwap), "an 8 GB phone signed without the raised limit: the small-memory lines")
R.raisedMemoryLimit = true
R.deviceRAMBytes = 5_667 << 20
check(R.deepRockGalactic.fileText.hasSuffix(drgSwap) && drgSwap.contains("swap-mb = 8192"), "a 6 GB phone: the small-memory lines")
R.deviceRAMBytes = 7_500 << 20
check(zip(R.all, onTwelve).allSatisfy { $0.0.smallRAMConfig != nil || $0.0.fileText == $0.1 },
      "every list without small-device lines is the same on an 8 GB phone")
// (phone-list-lines) iPhone-only lines: Slay the Spire 2 takes OpenGL on an iPhone, D3D12 (no argument) on an iPad.
R.deviceRAMBytes = 11_695 << 20
let onPad = R.all.map { $0.fileText }
check(R.phoneIdiom == false && !R.slayTheSpire2.fileText.contains("opengl3") && R.slayTheSpire2.programArgumentsHere == nil,
      "an iPad (and the Mac fixture): Slay the Spire 2 has no OpenGL argument")
R.phoneIdiom = true
check(R.slayTheSpire2.fileText.hasSuffix("env.MADEIRA_JIT_DUMP = 0\nenv.MADEIRA_CHILD_ARGS = SlayTheSpire2.exe --rendering-driver opengl3\n"),
      "an iPhone: Slay the Spire 2's OpenGL line after its list")
check(R.slayTheSpire2.programArgumentsHere == "--rendering-driver opengl3", "an iPhone: Slay the Spire 2's Launch arguments")
check(zip(R.all, onPad).allSatisfy { $0.0.phoneConfig != nil || $0.0.fileText == $0.1 },
      "every list without iPhone lines is the same on an iPhone")
check(zip(R.all, R.all).allSatisfy { $0.0.phoneProgramArguments != nil || $0.0.programArgumentsHere == $0.1.programArguments },
      "every list without iPhone arguments keeps its own arguments on an iPhone")
R.phoneIdiom = false
R.deviceRAMBytes = 11_695 << 20
check(id(other + #"\PlayGTAV.exe"#) == "none", "PlayGTAV.exe without GTA5_Enhanced.exe beside it")
check(id(#"C:\GhostOfTsushima\GhostOfTsushima.exe"#) == "ghost-of-tsushima", "GoT by its program")
check(id(#"E:\Some Other Folder\ghostoftsushima.EXE"#) == "ghost-of-tsushima", "GoT anywhere, in any case")
check(id(steam + #"\Ghost of Tsushima DIRECTOR'S CUT"#, 2215430) == "ghost-of-tsushima", "GoT from Steam")
check(id(steam + #"\Ghost of Tsushima DIRECTOR'S CUT"#) == "ghost-of-tsushima", "GoT by its Steam folder")
check(id(steam + #"\GodOfWar"#) == "god-of-war" && id("D:\\SteamLibrary\\steamapps\\common\\God of War") == "god-of-war",
      "GoW by its Steam folder")
check(id(steam + #"\Horizon Zero Dawn"#) == "horizon-zero-dawn", "Horizon Zero Dawn by its Steam folder")
check(id(steam + #"\Horizon Zero Dawn Remastered"#) == "none", "the remaster's Steam folder is another game")
check(id(steam + #"\Ghost"#, 1, files: [steam + #"\Ghost\GhostOfTsushima.exe"#]) == "none", "a library Steam game is its App ID or folder name")
check(id(#"C:\God of War\GoW.exe"#) == "god-of-war", "GoW by its program")
check(id(steam + #"\God of War"#, 1593500) == "god-of-war", "GoW from Steam")
check(id(#"C:\Games\God of War Ragnarok\GoWR.exe"#) == "none", "Ragnarok is another game")
check(id(#"C:\Horizon - Zero Down CE\HorizonZeroDawn.exe"#) == "horizon-zero-dawn", "Horizon Zero Dawn by its program (GOG)")
check(id(steam + #"\Horizon Zero Dawn\HorizonZeroDawn.exe"#) == "horizon-zero-dawn", "its program inside Steam")
check(id(steam + #"\Horizon Zero Dawn"#, 1151640) == "horizon-zero-dawn", "Horizon Zero Dawn from Steam")
check(id(#"C:\Games\Horizon Zero Dawn Remastered\HorizonZeroDawnRemastered.exe"#) == "none", "the remaster is another game")
let crysis = steam + #"\Crysis Remastered"#
check(id(crysis, 1715130) == "crysis-remastered", "Crysis Remastered by its App ID")
check(id(crysis) == "crysis-remastered", "Crysis Remastered by its Steam folder")
check(id(crysis + #"\Bin64\CrysisRemastered.exe"#) == "crysis-remastered", "its program inside Steam")
check(id(#"C:\Games\Crysis\Bin64\Crysis.exe"#) == "none", "the original Crysis is another game")
let hfw = steam + #"\Horizon Forbidden West Complete Edition"#
check(id(hfw, 2420110) == "horizon-forbidden-west", "Horizon Forbidden West by its App ID")
check(id(hfw) == "horizon-forbidden-west", "Horizon Forbidden West by its Steam folder")
check(id(hfw + #"\HorizonForbiddenWest.exe"#) == "horizon-forbidden-west", "its program inside Steam")
check(id(#"D:\Games\HFW\horizonforbiddenwest.EXE"#) == "horizon-forbidden-west", "its program anywhere, in any case")
check(id(hfw + #"\crs-handler.exe"#) == "none", "not its crash reporter")
let rca = steam + #"\Ratchet & Clank - Rift Apart"#
check(id(rca, 1895880) == "ratchet-clank-rift-apart", "Rift Apart by its App ID")
check(id(rca) == "ratchet-clank-rift-apart", "Rift Apart by its Steam folder")
check(id(rca + #"\RiftApart.exe"#) == "ratchet-clank-rift-apart", "its program inside Steam")
check(id(#"D:\Games\RC\RIFTAPART.exe"#) == "ratchet-clank-rift-apart", "its program anywhere, in any case")
let crysis2 = steam + #"\Crysis 2 Remastered"#, crysis3 = steam + #"\Crysis 3 Remastered"#
check(id(crysis2, 2096600) == "crysis-2-remastered" && id(crysis3, 2096610) == "crysis-3-remastered", "Crysis 2 and 3 Remastered by their App IDs")
check(id(crysis2) == "crysis-2-remastered" && id(crysis3) == "crysis-3-remastered", "by their Steam folders")
check(id(crysis2 + #"\Bin64\Crysis2Remastered.exe"#) == "crysis-2-remastered"
      && id(crysis3 + #"\Bin64\Crysis3Remastered.exe"#) == "crysis-3-remastered", "their programs inside Steam")
check(id(#"C:\Games\Crysis 2\Bin32\Crysis2.exe"#) == "none", "the original Crysis 2 is another game")
// The merged Steam titles: App ID, folder, a program anywhere, a Steam-only program only inside a library.
check(id(steam + #"\MSFS2024"#, 2537590) == "msfs-2024" && id(steam + #"\MSFS2024"#) == "msfs-2024", "a merged title by App ID and folder")
check(id(#"D:\Games\FS\FlightSimulator2024.exe"#) == "msfs-2024", "a merged title's program anywhere")
check(id(steam + #"\GTA San Andreas - The Definitive Edition\Gameface\Binaries\Win64\PlayGTASanAndreas.exe"#) == "gtasa-de-steam",
      "a Steam-only program inside Steam")
check(id(#"C:\Games\GTASA\PlayGTASanAndreas.exe"#) == "none", "a Steam-only program outside Steam")
check(id(#"C:\Project Zomboid\ProjectZomboid64.exe"#) == "project-zomboid", "Project Zomboid by its program outside Steam (zomboid-any-store)")
check(id(#"C:\XboxGames\Subnautica 2 (Game Preview)\Subnautica2.exe"#) == "subnautica-2", "Subnautica 2 from the Xbox app by its starter program (subnautica2-game-pass)")
check(id(#"C:\XboxGames\Subnautica 2 (Game Preview)\Subnautica2\Binaries\WinGDK\Subnautica2-WinGDK-Shipping.exe"#) == "subnautica-2", "Subnautica 2 from the Xbox app by its game program")
check(id(#"C:\XboxGames\Subnautica 2 (Game Preview)\Engine\Binaries\Win64\CrashReportClient.exe"#) == "none", "its crash reporter is not the game")
check(id(steam + #"\Dead as Disco"#, 3404260) == "dead-as-disco" && id(steam + #"\TUNG"#) == "tung", "App ID only, folder only")
check(id(steam + #"\Red Dead Redemption"#) == "rdr1-steam" && id(steam + #"\Red Dead Redemption 2"#) == "rdr2-steam",
      "folders match whole names")
check(id(steam + #"\Borderlands 2"#, 49520) == "borderlands-2" && id(steam + #"\Borderlands 2"#) == "borderlands-2"
      && id(steam + #"\Borderlands 2\Binaries\Win32\Borderlands2.exe"#) == "borderlands-2", "Borderlands 2 by App ID, folder and program")
check(id(steam + #"\Borderlands The Pre-Sequel"#, 261640) == "none", "the Pre-Sequel has no list")
check(id(steam + #"\Batman Arkham City GOTY"#, 200260) == "batman-arkham-city-goty"
      && id(steam + #"\Batman Arkham City"#, 57400) == "batman-arkham-city-goty"
      && id(steam + #"\Batman Arkham City GOTY\Binaries\Win32\BatmanAC.exe"#) == "batman-arkham-city-goty", "Arkham City by App ID, folder and program")
check(R.batmanArkhamCityGoty.switchSummary == "older NVIDIA card on", R.batmanArkhamCityGoty.switchSummary)
check(id(steam + #"\Call of Duty Black Ops"#, 42700) == "black-ops-1" && id(steam + #"\Call of Duty Black Ops"#) == "black-ops-1"
      && id(steam + #"\Call of Duty Black Ops\BlackOps.exe"#) == "black-ops-1", "the first Black Ops by App ID, folder and program")
check(id(steam + #"\Call of Duty Black Ops"#, 42710) == "none" && id(steam + #"\Call of Duty Black Ops\BlackOpsMP.exe"#) == "none",
      "the first Black Ops' multiplayer shares the folder and has no list")
let cs2 = steam + #"\Counter-Strike Global Offensive"#
check(id(cs2, 730) == "counter-strike-2" && id(cs2) == "counter-strike-2" && id(cs2 + #"\game\bin\win64\cs2.exe"#) == "counter-strike-2"
      && id(cs2 + #"\game\bin\win64\cs2.exe"#, 730) == "counter-strike-2" && id(#"C:\Games\CS2\game\bin\win64\cs2.exe"#) == "counter-strike-2",
      "Counter-Strike 2 by App ID, folder and program")
check(id(#"C:\Games\A Visual Novel\cs2.exe"#) == "none" && id(#"C:\cs2.exe"#) == "none" && id(steam + #"\A Visual Novel\cs2.exe"#) == "none",
      "a CatSystem2 visual novel's cs2.exe is not Counter-Strike 2")
check(id(steam + #"\The Escapists 2"#, 641990) == "the-escapists-2" && id(steam + #"\The Escapists 2\TheEscapists2.exe"#) == "the-escapists-2",
      "The Escapists 2 by App ID, folder and program")
check(id(steam + #"\Senren"#, 1144400) == "senren-banka", "Senren*Banka by App ID")
check(id(steam + #"\Aokana"#, 1044620) == "aokana" && id(steam + #"\Aokana\Aokana.exe"#) == "aokana", "Aokana by App ID, folder and program")
check(id(steam + #"\LEGO City Undercover"#, 578330) == "lego-city-undercover" && id(steam + #"\LEGO City Undercover\LEGOLCUR_DX11.exe"#) == "lego-city-undercover", "LEGO City Undercover by App ID, folder and program")
let wo3 = steam + #"\WARRIORS OROCHI 3 Ultimate"#
let wo3List = R.recommendation(windowsPath: wo3, steamAppID: 1879330)
check(GameProfile.parse(wo3List?.fileText ?? "") == [
    "env.MADEIRA_EC_HOOK_TRACE": "0", "env.MADEIRA_WG_64BIT": "1",
    "env.MADEIRA_D3D9_NV12": "1", "env.MADEIRA_DISPLAY_FOLLOW_BORDERLESS": "1"
], "WO3U opens the NV12 movie and follows its borderless window")
check(id(steam + #"\Other"#, 1879330) == "warriors-orochi-3-ultimate" && id(wo3) == "warriors-orochi-3-ultimate"
      && id(#"C:\Games\WO3U.exe"#) == "warriors-orochi-3-ultimate"
      && id(wo3 + #"\redist\setup.exe"#) == "none"
      && id(steam + #"\WARRIORS OROCHI 4\WO4.exe"#, 831560) != "warriors-orochi-3-ultimate",
      "WO3U by Steam ID, game folder and program without matching WO4 or installers")
let sparking = steam + #"\DRAGON BALL Sparking! ZERO"#
let sparkingList = R.recommendation(windowsPath: sparking, steamAppID: 1790600)
check(GameProfile.parse(sparkingList?.fileText ?? "") == [
    "env.MADEIRA_EC_HOOK_TRACE": "0", "env.MADEIRA_OPTIN_DLLS": "dxva2",
    "typed-view-shadow": "1", "typed-view-align": "4", "env.MADEIRA_D3D12_DXBC_SLOTS": "1"
], "Sparking! ZERO keeps its DLL and texture settings and uses the DXBC slots")
check(id(steam + #"\Other"#, 1790600) == "dragon-ball-sparking-zero" && id(sparking) == "dragon-ball-sparking-zero"
      && id(sparking + #"\SparkingZERO.exe"#) == "dragon-ball-sparking-zero"
      && id(#"C:\Games\SparkingZERO-Win64-Shipping.exe"#) == "dragon-ball-sparking-zero"
      && id(sparking + #"\Engine\Extras\Redist\vc_redist.x64.exe"#) == "none", "Sparking! ZERO by App ID, folder and game programs only")
check(id(steam + #"\Resident Evil 5"#) == "resident-evil-5" && id(steam + #"\Resident Evil 5\re5dx9.exe"#) == "resident-evil-5",
      "Resident Evil 5 by folder and program (no App ID)")
check(id(steam + #"\Euro Truck Simulator 2"#) == "euro-truck-simulator-2" && id(steam + #"\Euro Truck Simulator 2\bin\win_x64\eurotrucks2.exe"#) == "euro-truck-simulator-2",
      "Euro Truck Simulator 2 by folder and program (no App ID)")
check(id(steam + #"\GarrysMod"#, 4000) == "garrys-mod" && id(steam + #"\GarrysMod\bin\win64\gmod.exe"#) == "garrys-mod",
      "Garry's Mod by App ID and folder (either branch) and by its 64-bit program")
check(id(steam + #"\P5R"#, 1687950) == "persona-5-royal" && id(steam + #"\P5R\P5R.exe"#) == "persona-5-royal" && R.persona5Royal.avx == true,
      "Persona 5 Royal by App ID, folder and program, AVX on")
check(id(steam + #"\Jurassic World Evolution 2"#, 1244460) == "jurassic-world-evolution-2"
      && id(#"C:\Program Files\Epic Games\JWE2\JWE2.exe"#) == "jurassic-world-evolution-2", "Jurassic World Evolution 2 from Steam and Epic")
check(id(steam + #"\Graveyard Keeper"#, 599140) == "graveyard-keeper"
      && id(#"C:\Program Files\Epic Games\GraveyardKeepertgG6p\EOSBootstrapper.exe"#) == "graveyard-keeper"
      && id(#"C:\Program Files\Epic Games\Other\EOSBootstrapper.exe"#) != "graveyard-keeper", "Graveyard Keeper from Steam and Epic, no other Epic starter")
check(id(steam + #"\P3R"#, 2161700) == "persona-3-reload" && id(steam + #"\P3R\P3R\Binaries\Win64\P3R.exe"#) == "persona-3-reload",
      "Persona 3 Reload by App ID, folder and program")
check(id(steam + #"\AVICII"#, 986800) == "avicii-invector"
      && id(steam + #"\Avicii - Invector"#) == "avicii-invector"
      && id(#"C:\Games\AVICII Invector.exe"#) == "avicii-invector", "AVICII Invector by App ID, folder and program")
check(id(#"C:\Games\Avicii - Invector\UnityCrashHandler64.exe"#) == "none", "do not match the Unity redistributable")
check(id(#"C:\Program Files\Epic Games\InnerSpace\InnerSpace.exe"#) == "innerspace", "InnerSpace (Epic) by its program")
check(id(steam + #"\Satisfactory"#, 526870) == "satisfactory-steam" && id(steam + #"\Satisfactory"#) == "satisfactory-steam"
      && id(#"C:\Program Files\Epic Games\Satisfactory\FactoryGameEGS.exe"#) == "satisfactory-epic",   // (store-copy-lists) the copy the lines come from
      "Satisfactory by App ID and folder; the Epic copy by its program")
let pvz = #"C:\PvZ.Fusion\Game Files"#
check(id(pvz + #"\PlantsVsZombiesRH.exe"#, files: [pvz + #"\version.dll"#, pvz + #"\MelonLoader"#]) == "melonloader",
      "a MelonLoader game: version.dll and the MelonLoader folder beside the program")
check(id(pvz + #"\PlantsVsZombiesRH.exe"#, files: [pvz + #"\MelonLoader"#]) == "none"
      && id(pvz + #"\PlantsVsZombiesRH.exe"#, files: [pvz + #"\version.dll"#]) == "none", "MelonLoader needs both")
check(id(pvz + #"\UnityCrashHandler64.exe"#, files: [pvz + #"\version.dll"#, pvz + #"\MelonLoader"#]) == "none",
      "not Unity's crash handler beside a MelonLoader game")
check(id(#"C:\Program Files\Epic Games\InnerSpace\InnerSpace.exe"#,
         files: [#"C:\Program Files\Epic Games\InnerSpace\version.dll"#, #"C:\Program Files\Epic Games\InnerSpace\MelonLoader"#]) == "innerspace",
      "a game's own list wins over the MelonLoader list")
check(id(#"C:\External\PC\Professor Layton and the New World of Steam\LaytonGame.exe"#) == "professor-layton-new-world-of-steam"
      && id(#"C:\Games\X\PenguinHotel-Win64-Shipping.exe"#) == "meccha-chameleon"
      && [R.professorLaytonNewWorld, R.mecchaChameleon].allSatisfy { $0.fileText.contains("\njumbo-mb = 49152\njumbo-first = 1\narena-mb = 4096\n") },
      "ue5-48gb-lists: both games by program name, with the three lines that hold the 48 GB block")
check(id(#"C:\Program Files (x86)\Steam\steamapps\common\manosaba_game\manosaba.exe"#) == "magical-girl-witch-trials"
      && R.magicalGirlWitchTrials.fileText.contains("\nignore-volatile-metadata = 1\n"),
      "witch-trials-ordering: the game gets its list, which orders the whole image")
check(id(#"C:\Program Files (x86)\Steam\steamapps\common\Sheepy A Short Adventure\SheepyAShortAdventure.exe"#) == "sheepy-a-short-adventure"
      && R.sheepy.programArguments == "--no-sandbox", "sheepy-no-sandbox: the game starts with --no-sandbox")
check(id(#"C:\Program Files (x86)\Steam\steamapps\common\EOHD\Etrian Odyssey.exe"#) == "etrian-odyssey-hd"
      && R.etrianOdysseyHD.fileText.contains("\nenv.MADEIRA_X64_IMAGE_NOCOPY = 1\npool-split = 1\n"),
      "etrian-odyssey-list: the game gets the two lines that keep its DLLs out of the code pool")
check(id(#"C:\XboxGames\Hi-Fi RUSH\Hibiki\Binaries\WinGDK\Hi-Fi-RUSH.exe"#) == "hi-fi-rush" && R.hiFiRush.avx == true,
      "hifi-link-lists: Hi-Fi RUSH from any store starts with AVX on")
check(id(#"C:\Links Awakening DX HD v2.0.6 [Windows]\Link's Awakening DX HD v2.0.6 [DirectX 11]\Link's Awakening DX HD.exe"#) == "dotnet-large-heap",
      "hifi-link-lists: Link's Awakening DX HD gets the .NET list")
check(R.melonLoader.fileText.contains("\noversize-reserve = 1\n"), "the MelonLoader list serves large reservations in part")
check(id(#"C:\users\mobile\AppData\Local\Roblox\Versions\version-f4c79f07a7ec40d0\RobloxStudioBeta.exe"#) == "roblox-studio"
      && id(#"C:\External\RobloxStudioInstaller (1).exe"#) == "roblox-studio"
      && id(#"C:\Roblox\RobloxPlayerBeta.exe"#) == "none" && id(#"C:\Roblox\RobloxCrashHandler.exe"#) == "none",
      "Roblox Studio and its installer by program name, wherever they are; not the player or the crash handler")
check(R.robloxStudio.fileText.contains(#"env.WEBVIEW2_BROWSER_EXECUTABLE_FOLDER = C:\no-webview2"# + "\n"), "one backslash in the file")
MadeiraConfig.off = ["MADEIRA_ROBLOX_DESKTOP"]
check(id(#"C:\External\RobloxStudioInstaller.exe"#) == "none", "MADEIRA_ROBLOX_DESKTOP = 0: no list of its own")
MadeiraConfig.off = []
check(id(#"C:\Nights at Freddy Fazbear's Pizzeria\FNaF_Remake_Maps.exe"#) == "fnaf-remake-maps"
      && R.fnafRemakeMaps.fileText.contains("\nenv.MADEIRA_RAW_MOUSE_LISTED = 1\n")
      && R.all.filter { $0.fileText.contains("MADEIRA_RAW_MOUSE_LISTED") }.count == 1, "raw-mouse-listed: on for FNaF Remake Maps alone")
check(R.fnafRemakeMaps.fileText.contains("\nenv.MADEIRA_UNREAL_CLICK_TRACE = 1\n")
      && R.all.filter { $0.fileText.contains("MADEIRA_UNREAL_CLICK_TRACE") }.count == 1, "unreal-click-trace: on for FNaF Remake Maps alone")
// (dec25-start-lists, Dec 25 2026)
let resonantDemo = "C:\\Program Files (x86)\\Steam\\steamapps\\common\\CONTROL Resonant Demo\\CONTROLResonant.exe"
check(R.match(windowsPath: resonantDemo, steamAppID: nil, fileExists: { _ in false })?.id == "control-resonant" && R.controlResonant.avx == true, "dec25-start-lists: CONTROL Resonant starts with AVX on")
check(R.match(windowsPath: "C:\\Games\\NFSU2\\SPEED2.EXE", steamAppID: nil, fileExists: { _ in false })?.config.contains("env.MADEIRA_WOW_RWX_PLAIN = 1") == true, "dec25-start-lists: Underground 2 keeps its code memory plain")
check(R.quaver.config.contains("env.DOTNET_GCRegionRange = 400000000") && R.quaver.version == 2, "dec25-start-lists: Quaver asks for less address space")
check(R.steamTitles.count == 178 && R.all.count == 229, "178 titles in the Steam table, 229 lists (+ WO3U, + Sparking! ZERO, + LEGO City Undercover (lego-city-list), + Forza Horizon 4 title and list (fh4-gamingtcui-list), + Enshrouded (enshrouded-list), + Dead Island Definitive Edition (dead-island-list), + LIMBO (limbo-dx-natives), + inZOI and MechWarrior 5: Clans (ue-cef-room-lists), + RE Requiem version 11 (re9-nan-clean), + Aokana (aokana-list), + Senren*Banka (wmv-movies), + Singularity (singularity-physx), + RE Requiem version 10 (re9-barrier-split), + DmC Devil May Cry (dmc-probe-loop), + CONTROL Resonant and Need for Speed: Underground 2 (dec25-start-lists), + FNaF Remake Maps (raw-mouse-listed), + RE Requiem version 9 (re9-freezes), + Hi-Fi RUSH (hifi-link-lists), + Sheepy: A Short Adventure and Etrian Odyssey HD (sheepy-etrian-lists), + Magical Girl Witch Trials (witch-trials-ordering), + RE Requiem version 8 and the Demo version 5 (re9-wide-monitor), + Professor Layton and the New World of Steam and MECCHA CHAMELEON (ue5-48gb-lists), + Sonic & SEGA All-Stars Racing (dx-natives-from-game), + RE Requiem version 7 and the Demo version 4 (re9-lists-2), + Sleeping Dogs: Definitive Edition (sleeping-dogs-6gb), + Yakuza 5 Remastered (duet2-app-reports), + FINAL FANTASY XIII (duet-research), + the five of duet-lists, + Haven (haven-list), The Last of Us Part I (d3d12-fence1), Cities: Skylines, Kena, Totally Reliable Delivery Service, Yandere Simulator (memory-lists-2), Race The Sun and INSIDE (pad-xinput-hid), + Persona 5 Royal, Jurassic World Evolution 2, Graveyard Keeper (most-tried-lists), nine lists from players (player-fix-lists), + Company of Heroes 2 (dock-web-helper), Riders Republic, Trackmania (ubisoft-connect-games), Teardown (fexlock-walk-bound), Roblox Studio (roblox-studio-desktop), Modern Warfare 3 Multiplayer (mw3-mp-list), RE Requiem version 6 and its Demo version 3 (reserved-swap), PRAGMATA and TUNNEL ESCAPE (pool-group-lists), Deadlock, Hearts of Iron IV (memory-kill-lists), Resident Evil Village, Viewfinder, PEAK and Ori and the Will of the Wisps (bring-back-lists-2), Sonic Racing: CrossWorlds Demo (sonic-crossworlds-demo-list), RE Requiem version 5 and its Demo version 2 (re9-lists), Overwatch (ow2-steam-list), NieR:Automata (bring-back-lists rev 2), Forza Horizon 5 (forza5-list), SpaceEngine (spaceengine-list), Servant of the Lake (servant-lake-vmeta), Digimon Story Time Stranger (digimon-recommended), Pacific Drive (pacific-drive-dx11), RE Requiem version 4 and State of Decay 2 (bring-back-lists), Shadow of the Tomb Raider (sottr-recommended), Plutonium, DOOM, SONIC X SHADOW GENERATIONS, Demon Slayer, Yakuza Kiwami R (daily-1220-lists), Rocket League (rocket-league-recommended, by program name), Minecraft Dungeons (mcd-fixes), s&box (msiexec64), Mewgenics (mewgenics-recommended), Supermarket Simulator (supermarket-sim-mip-clamp), RimWorld (rimworld-arial-recommended), Terraria (terraria-rwx-plain-0), Hollow Knight: Silksong (silksong-wg64), Batman: Arkham Asylum (raw-abs-delta), Deep Rock Galactic (drg-dx11-recommended), Halo MCC, Yume Nikki, Welcome to Elderfield, Resident Evil 5, Euro Truck Simulator 2, The Planet Crafter, Football Manager 27, GOALS, Portal, .NET program, The Forest, Steep, Just Cause 2, Sonic Generations, Detroit, Hades II, L.A. Noire, Cyberpunk 2077; The Witcher 3 dropped)")
// (duet2-app-reports, Dec 23 2026)
check(R.match(windowsPath: #"C:\Program Files (x86)\Steam\steamapps\common\DIDE"#, steamAppID: nil, fileExists: { _ in false })?.id == "dead-island-definitive" && R.match(windowsPath: #"C:\Program Files (x86)\Steam\steamapps\common\Dead Island"#, steamAppID: nil, fileExists: { _ in false })?.id != "dead-island-definitive", "dead-island-list: the Definitive Edition's folder gets the list, the first game's does not")
// (yakuza-avx-box) startup.exe: "The CPU in use does not support AVX instruction sets."
check(GameRecommendations.yakuzaLikeADragon.avx == true && GameRecommendations.yakuzaKiwamiR.avx == true, "Yakuza: Like a Dragon and Kiwami R turn AVX on")
// (enshrouded-list) Vulkan only; MoltenVK: "No compatible graphics device found."
check(id(#"C:\Program Files (x86)\Steam\steamapps\common\Enshrouded\enshrouded.exe"#) == "enshrouded"
      && GameRecommendations.enshrouded.config.contains("vulkan = kosmickrisp"), "Enshrouded gets its own list with the KosmicKrisp driver")
check(id(#"C:\Program Files (x86)\Steam\steamapps\common\Yakuza 5 Remastered\Yakuza5.exe"#) == "yakuza-5-remastered", "Yakuza 5 Remastered's Steam copy gets its list")
check(id(#"C:\Games\Some Folder\re9demo.exe"#).hasPrefix("resident-evil-requiem-demo"), "the Requiem demo from any store gets the demo's list")
check(id(#"C:\Program Files (x86)\Steam\steamapps\common\Haven\Haven.exe"#) == "haven" && id(#"C:\Games\Haven\Haven.exe"#) != "haven", "haven-list: Haven's Steam copy gets its list, another folder's haven.exe does not")
// (duet-research, Dec 23 2026)
check(id(steam + #"\Some Folder"#, 292120) == "final-fantasy-xiii" && id(steam + #"\FINAL FANTASY XIII"#) == "final-fantasy-xiii"
      && id(steam + #"\FINAL FANTASY XIII\white_data\prog\win\bin\ffxiiiimg.exe"#) == "final-fantasy-xiii", "FINAL FANTASY XIII by App ID, folder and program")
check(id(steam + #"\Some Folder"#, 1912410) == "minecraft-dungeons-2"
      && id(#"C:\XboxGames\Minecraft Dungeons II\Content\Dungeons\Binaries\WinGDK\Dungeons-WinGDK-Shipping.exe"#) == "minecraft-dungeons-2"
      && id(#"C:\XboxGames\Minecraft Dungeons II\Dungeons.exe"#) == "minecraft-dungeons-2"
      && id(#"C:\XboxGames\Minecraft Dungeons\Dungeons.exe"#) != "minecraft-dungeons-2"
      && id(#"C:\XboxGames\Minecraft Dungeons\Content\Dungeons\Binaries\WinGDK\Dungeons-WinGDK-Shipping.exe"#) != "minecraft-dungeons-2",
      "Minecraft Dungeons II by App ID and its Xbox copy by folder, not the first game")
// (player-fix-lists, Dec 23 2026)
for (list, app, program) in [("sons-of-the-forest", 1326470, #"\Sons Of The Forest\SonsOfTheForest.exe"#),
                             ("buckshot-roulette", 2835570, #"\Buckshot Roulette\Buckshot Roulette_windows\Buckshot Roulette.exe"#),
                             ("grand-theft-auto-iii", 12100, #"\Grand Theft Auto 3\gta3.exe"#),
                             ("rise-of-the-tomb-raider", 391220, #"\Rise of the Tomb Raider\ROTTR.exe"#),
                             ("just-volleyball", 5037200, #"\just volleyball\volleyball.exe"#)] {
    check(id(steam + #"\Some Folder"#, app) == list && id(steam + program) == list, "\(list) by App ID and program")
}
check(id(#"C:\Games\volleyball.exe"#) == "none", "a volleyball.exe outside Steam is another game")
check(id(steam + #"\x"#, 5275590) == "dirt-town" && id(steam + #"\x"#, 2642680) == "half-sword-demo" && id(steam + #"\x"#, 3226450) == "iracing-arcade"
      && id(steam + #"\x"#, 1374490) == "runescape-dragonwilds", "Dirt Town, Half Sword Demo, iRacing Arcade and Dragonwilds by App ID")
check(id(steam + #"\PRAGMATA"#, 3357650) == "pragmata" && id(steam + #"\PRAGMATA\PRAGMATA.exe"#) == "pragmata"
      && id(steam + #"\PRAGMATA\CrashReport.exe"#, 3357650) != "pragmata"
      && ["binding-tier = 3", "fl-12-1 = 1", "tile-based = 0", "tiled-resources = 1", "typed-uav-load = 1", "pso-cached-blob = 1"]
          .allSatisfy { R.pragmata.fileText.contains("\nd3d12-" + $0 + "\n") },
      "PRAGMATA by App ID, folder and program, with RE Requiem's d3d12 lines; not its crash reporter (pool-group-lists)")
check(id(#"C:\itch\TUNNEL ESCAPE\TUNNEL ESCAPE FE.exe"#) == "tunnel-escape" && id(#"C:\Games\TE\TUNNEL ESCAPE.exe"#) == "tunnel-escape"
      && R.tunnelEscape.fileText.contains("\nenv.MADEIRA_CHROMIUM_LEAN = 1"),
      "TUNNEL ESCAPE by both program names (pool-group-lists)")
check(id(steam + #"\Overwatch"#, 2357570) == "overwatch-2" && id(#"C:\Games\Overwatch\_retail_\Overwatch.exe"#) == "overwatch-2",
      "Overwatch by its Steam id and by Overwatch.exe elsewhere")
check(id(steam + #"\Cyberpunk 2077"#, 1091500) == "cyberpunk-2077" && id(steam + #"\Cyberpunk 2077"#) == "cyberpunk-2077"
      && id(#"C:\GOG Games\Cyberpunk 2077\bin\x64\Cyberpunk2077.exe"#) == "cyberpunk-2077"
      && id(#"C:\GOG Games\Cyberpunk 2077\REDprelauncher.exe"#, files: [#"C:\GOG Games\Cyberpunk 2077\bin\x64\Cyberpunk2077.exe"#]) == "cyberpunk-2077"
      && id(#"C:\GOG Games\The Witcher 3 Wild Hunt\REDprelauncher.exe"#,
            files: [#"C:\GOG Games\The Witcher 3 Wild Hunt\bin\x64\witcher3.exe"#]) == "none",
      "Cyberpunk 2077 by App ID, folder, program and its launcher (GOG); another game's REDprelauncher gets nothing (cyberpunk-oversize-2gb)")
check(R.cyberpunk2077.fileText.contains("\noversize-reserve = 1\noversize-reserve-mb = 2048\n"),
      "Cyberpunk 2077's 64 GB reservation gets a 2 GB real part")
check(id(steam + #"\Company of Heroes 2"#, 231430) == "company-of-heroes-2" && id(steam + #"\Company of Heroes 2\RelicCoH2.exe"#) == "company-of-heroes-2"
      && R.companyOfHeroes2.config.contains("env.MADEIRA_CEF_PA_EXES = steamwebhelper.exe"),
      "Company of Heroes 2 by App ID, folder and program, with the web helper's address-space lines")
check(id(steam + #"\RidersRepublic"#, 2290180) == "riders-republic" && id(steam + #"\Trackmania"#, 2225070) == "trackmania"
      && id(steam + #"\Trackmania\Trackmania.exe"#) == "trackmania"
      && [R.ridersRepublic, R.trackmania, R.steep].allSatisfy { $0.config.contains("env.MADEIRA_CHILD_ARGS = upc.exe --in-process-gpu") },
      "Riders Republic and Trackmania by App ID, folder and program; the three Ubisoft lists carry the upc.exe switches")
check(id(#"C:\Program Files\Epic Games\Steep\steep.exe"#) == "steep" && id(steam + #"\Steep"#, 460920) == "steep"
      && R.steep.config.contains("env.MADEIRA_WAIT_CHILDREN = 1"),
      "Steep by program (Epic folder), App ID and folder; the stub's child keeps the session")
check(id(steam + #"\The Forest"#, 242760) == "the-forest" && id(steam + #"\The Forest\TheForest.exe"#) == "the-forest"
      && R.theForest.config.contains("env.WINEDLLOVERRIDES = avrt=") && R.theForest.avx != true,
      "The Forest by App ID and program; avrt.dll off in its own list")
check(id(steam + #"\The Witcher 3"#, 292030) == "standard" || id(steam + #"\The Witcher 3"#, 292030) != "witcher-3",
      "The Witcher 3 has no list of its own any more (witcher3-avx-drop: AVX did not help in any run)")
check(id(steam + #"\Just Cause 2"#, 8190) == "just-cause-2" && id(steam + #"\Just Cause 2"#) == "just-cause-2"
      && id(#"C:\Games\Just Cause 2\JustCause2.exe"#) == "just-cause-2", "Just Cause 2 by App ID, folder and program")
check(id(steam + #"\\Baldurs Gate 3"#, 1086940) == "baldurs-gate-3"
      && !R.baldursGate3.fileText.contains("MADEIRA_CEF_PA_EXES") && R.baldursGate3.fileText.contains("\nenv.MADEIRA_X64_IMAGE_NOCOPY = 1\n"), "Baldur's Gate 3 by App ID and folder; the Dock starts bin/bg3_dx11.exe, so no CEF lines (v4)")
check(id(steam + #"\Dying Light 2"#, 534380) == "dying-light-2" && id(steam + #"\Dying Light"#, 239140) == "dying-light"
      && R.dyingLight2.avx == true, "Dying Light 2 by App ID and folder, AVX on; Dying Light 1 unchanged")
check(id(steam + #"\Metaphor ReFantazio"#, 2679460) == "metaphor-refantazio" && id(steam + #"\Metaphor ReFantazio"#) == "metaphor-refantazio"
      && R.metaphorReFantazio.avx == true, "Metaphor: ReFantazio by App ID and folder, AVX on")
check(id(steam + #"\Blue Prince"#, 1569580) == "blue-prince" && id(steam + #"\Blue Prince"#) == "blue-prince"
      && R.bluePrince.avx == true, "Blue Prince by App ID and folder, AVX on")
check(id(#"C:\Games\Foo\foo.exe"#) == "none" && id(steam + #"\Portal 2"#, 620) == "none", "other games")
check(id("") == "none" && id("C:\\") == "none", "no path")
print("PASS: Steam games by App ID or steamapps\\common folder, GTA V Enhanced and RDR2 inside and outside Steam, GoT, GoW, the Horizon games, Rift Apart and the three Crysis Remastered games by their programs, GTA V Legacy outside Steam, the Steam title table, others none")

// The lists themselves.
// (bring-back-lists, Dec 21 2026) RE Requiem version 4 keeps the id of version 3 (the record of what was applied carries over),
let others = R.all.filter { !["resident-evil-requiem", "resident-evil-requiem-demo"].contains($0.id) }
check(Set(others.map(\.id)).count == others.count, "ids are unique")
check(R.all.filter { $0.id == "resident-evil-requiem" }.map(\.version).sorted() == [3, 4, 5, 6, 7, 8, 9, 10, 11], "RE Requiem has exactly versions 3 to 11")
check(R.all.filter { $0.id == "resident-evil-requiem-demo" }.map(\.version).sorted() == [1, 2, 3, 4, 5], "the Demo has exactly versions 1 to 5")
// (re9-lists, Dec 22 2026) each program gets its own newest list, by App ID and by folder.
let re9Folder = steam + #"\RESIDENT EVIL requiem BIOHAZARD requiem"#
check(R.match(windowsPath: re9Folder, steamAppID: 3764200, fileExists: { _ in false })?.version == 11
      && R.match(windowsPath: re9Folder + #"\re9.exe"#, steamAppID: nil, fileExists: { _ in false })?.version == 11
      && R.match(windowsPath: #"C:\Program Files\Epic Games\RE9\re9.exe"#, steamAppID: nil, fileExists: { _ in false })?.version == 11,
      "RE Requiem gets version 11, from any store")
let demo = R.match(windowsPath: re9Folder + " - Demo", steamAppID: 4459100, fileExists: { _ in false })
let demoExe = R.match(windowsPath: re9Folder + #" - Demo\re9demo.exe"#, steamAppID: nil, fileExists: { _ in false })
check(demo?.id == "resident-evil-requiem-demo" && demo?.version == 5 && demoExe?.version == 5, "the Demo gets its version 5")
for rec in R.all {
    check(rec.fileText.hasSuffix("\n") && !rec.fileText.hasSuffix("\n\n"), "\(rec.id): one trailing newline")
    let settingLines = rec.config.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
    check(GameProfile.parse(rec.config).count == settingLines.count, "\(rec.id): every line but the comments parses")
}
check(R.gta5EnhancedSteam.switchSummary == "AVX off, NVIDIA on, Wine's C++ runtime off, fast semaphore waits on, FPS limit 30",
      R.gta5EnhancedSteam.switchSummary)
check(R.note(R.ghostOfTsushima).contains("1280x720") && R.note(R.ghostOfTsushima).contains("fast semaphore waits off"),
      R.note(R.ghostOfTsushima))
check(R.note(R.rdr2Steam).contains("@RDR2_CONFIG_LINES@ config lines") && R.note(R.rdr2Steam).contains("this screen's shape at 720 lines") && R.note(nil).contains("no recommended settings"), R.note(R.rdr2Steam))
check(id(steam + #"\Dark Souls Remastered"#, 570940) == "dark-souls-remastered", "Dark Souls Remastered by App ID")
check(id(steam + #"\DARK SOULS III"#) == "dark-souls-iii", "Dark Souls III by folder")
check(id(#"C:\Games\DarkSoulsRemastered.exe"#) == "dark-souls-remastered", "Dark Souls Remastered by executable")
check(id(#"C:\Games\DarkSoulsIII.exe"#) == "dark-souls-iii", "Dark Souls III by executable")
// Every other game: the standard list; a path that names nothing: none.
check(R.recommendation(windowsPath: #"C:\Games\Foo\foo.exe"#, steamAppID: nil)?.id == "standard"
      && R.recommendation(windowsPath: steam + #"\Portal 2"#, steamAppID: 620)?.id == "standard", "every other game: the standard list")
check(R.recommendation(windowsPath: "", steamAppID: nil) == nil && R.recommendation(windowsPath: "C:\\", steamAppID: nil) == nil,
      "a path that names nothing has none")
// (bcd-lists) BCD's tested lists (GameRecommendations.bcdTitles): a game none of Madeira's own lists names gets
// BCD's, by App ID, by folder and by program; Madeira's own lists still win; ids are unique across both.
check(id(steam + #"\Megabonk"#, 3405340) == "port-megabonk" && id(steam + #"\Megabonk"#) == "port-megabonk"
      && id(#"C:\Games\Megabonk\Megabonk.exe"#) == "port-megabonk", "a BCD list by App ID, by folder and by program")
check(id(#"C:\Games\TOEM\TOEM.exe"#) == "port-toem", "a BCD list for a game outside Steam")
check(R.recommendation(windowsPath: steam + #"\Hades"#, steamAppID: 1145360)?.id == "port-hades", "a BCD list over the standard list")
// (ported-lists) held rules get no list: Balatro's is in skip-ids.txt (Madeira has it ready as a remote list).
check(id(steam + #"\Balatro"#, 2379780) == "none", "a held BCD rule gives no list (the standard list stays)")
check(R.isPorted(R.match(windowsPath: steam + #"\Hades"#, steamAppID: 1145360, fileExists: { _ in false })) && !R.isPorted(R.standard),
      "ported lists are told apart by their id")
check(id(steam + #"\DARK SOULS III"#) == "dark-souls-iii" && id(steam + #"\Hollow Knight"#, 367520) == "hollow-knight",
      "Madeira's own lists still win")
let bcdIDs = R.bcdTitles.map(\.list.id)
check(bcdIDs.count >= 30 && Set(bcdIDs).count == bcdIDs.count && bcdIDs.allSatisfy { $0.hasPrefix(R.portedPrefix) }
      && Set(bcdIDs).isDisjoint(with: Set(R.all.map(\.id))), "BCD's ids are unique and none is Madeira's")
let standardLines = GameProfile.parse(R.standard.config).count
check(standardLines == 1 && R.note(R.standard).contains("standard settings: 1 config line (")
      && R.question(R.standard).contains("standard settings"), R.note(R.standard))
check(R.note(R.standard, desktop: true).hasPrefix("Madeira recommends its standard settings for the Desktop: 1 config line (")
      && R.question(R.standard, desktop: true).contains("the Desktop's config"), R.note(R.standard, desktop: true))

// First sight, the player's changes, newer lists and Reset to Recommended.
let key = "madeira.recommended.applied"
UserDefaults.standard.removeObject(forKey: key)
func mark(_ path: String) -> String? { (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[path.lowercased()] }
func file(_ path: String) -> String { GameProfile(windowsPath: path).text }

var red = LibraryEntry(title: "Red Dead Redemption 2", windowsPath: rdr2, steamAppID: 1174180)
red.display = "fill"
red.fpsMode = 2
LibraryPrefs.setNvidia(true, for: rdr2)
// A game already in the library: the config file only; its fields and switches are the player's.
check(!R.prepare(&red), "first sight of a library entry changes none of its fields")
check(file(rdr2) == R.rdr2Steam.fileText, "first sight writes the list")
check(red.display == "fill" && red.fpsMode == 2 && LibraryPrefs.nvidia(rdr2), "a library entry keeps its fields and switches")
check(mark(rdr2)?.hasPrefix("rdr2-steam#\(R.rdr2Steam.version)#") == true, "what was written is recorded")
// A game new to the library takes the whole list.
UserDefaults.standard.removeObject(forKey: key)
GameProfile(windowsPath: rdr2).text = ""
red = LibraryEntry(title: "Red Dead Redemption 2", windowsPath: rdr2, steamAppID: 1174180)
red.display = "fill"
check(R.prepare(&red, new: true), "first sight of a new entry takes the entry's fields")
check(file(rdr2) == R.rdr2Steam.fileText, "first sight writes the list")
check(red.fastSync == true && red.semaphoreFastPath == false && red.display == nil && red.fpsMode == 1, "first sight's entry fields")
check(red.resolution == "1568x720", "this screen's shape at 720 lines")
check(!LibraryPrefs.avx(rdr2) && !LibraryPrefs.nvidia(rdr2) && !LibraryPrefs.wineVCRT(rdr2), "first sight's switches")
check(mark(rdr2)?.hasPrefix("rdr2-steam#\(R.rdr2Steam.version)#") == true, "what was written is recorded")
check(!R.prepare(&red) && file(rdr2) == R.rdr2Steam.fileText, "once")
GameProfile(windowsPath: rdr2).text = R.rdr2Steam.fileText + "fence-chain = 1\n"
check(!R.prepare(&red) && file(rdr2).hasSuffix("fence-chain = 1\n"), "a changed config is the player's")
GameProfile(windowsPath: rdr2).text = ""
check(!R.prepare(&red) && file(rdr2).isEmpty, "an emptied config stays empty")
red.fpsMode = 2
LibraryPrefs.setNvidia(true, for: rdr2)
check(R.reset(&red)?.id == "rdr2-steam" && file(rdr2) == R.rdr2Steam.fileText, "Reset writes the list again")
check(!LibraryPrefs.nvidia(rdr2) && red.fpsMode == 2, "Reset writes the list's switches and leaves the rest")
// A list Madeira wrote that nobody changed follows a newer version: the config file only.
let older = "# an older list\nvram-mb = 2048\n"
GameProfile(windowsPath: rdr2).text = older
var marks = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
marks[rdr2.lowercased()] = "rdr2-steam#0#" + String(LibraryPrefs.stableHash(older), radix: 16)
UserDefaults.standard.set(marks, forKey: key)
LibraryPrefs.setAVX(true, for: rdr2)
check(!R.prepare(&red) && file(rdr2) == R.rdr2Steam.fileText, "an untouched older list is updated")
check(LibraryPrefs.avx(rdr2) && !R.prepare(&red), "an update leaves the switches, once")
// An unchanged ported Sparking! ZERO profile gets the new line on upgrade.
var sparkingEntry = LibraryEntry(title: "DRAGON BALL: Sparking! ZERO", windowsPath: sparking, steamAppID: 1790600)
let portedSparking = "env.MADEIRA_EC_HOOK_TRACE = 0\nenv.MADEIRA_OPTIN_DLLS = dxva2\ntyped-view-shadow = 1\ntyped-view-align = 4\n"
GameProfile(windowsPath: sparking).text = portedSparking
marks[sparking.lowercased()] = "port-dragon-ball-sparking-zero#2#" + String(LibraryPrefs.stableHash(portedSparking), radix: 16)
UserDefaults.standard.set(marks, forKey: key)
check(!R.prepare(&sparkingEntry) && file(sparking) == sparkingList?.fileText, "Sparking! ZERO upgrades the old ported list")
// WO3U was on the standard profile with Get Help's 64-bit decoder enabled.
var wo3Entry = LibraryEntry(title: "WO3U", windowsPath: wo3, steamAppID: 1879330)
let decoder = "\n# Get Help added these on Nov 15. Undo: Game details > Advanced > Undo Get Help\nenv.MADEIRA_WG_64BIT = 1\n"
GameProfile(windowsPath: wo3).text = R.standard.fileText + decoder
marks[wo3.lowercased()] = "standard#\(R.standard.version)#" + String(LibraryPrefs.stableHash(R.standard.fileText), radix: 16)
UserDefaults.standard.set(marks, forKey: key)
check(!R.prepare(&wo3Entry) && file(wo3) == R.warriorsOrochi3Ultimate.fileText + decoder
      && !R.prepare(&wo3Entry) && file(wo3) == R.warriorsOrochi3Ultimate.fileText + decoder,
      "WO3U upgrades the standard list once and keeps Get Help's lines")
// (recommended-after-get-help) Get Help's and Madeira's own lines at the end do not stop the list.
let gh = "\n# Get Help added these on Nov 15. Undo: Game details > Advanced > Undo Get Help\npool-split = 1\n"
GameProfile(windowsPath: rdr2).text = older + gh
marks = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
marks[rdr2.lowercased()] = "rdr2-steam#0#" + String(LibraryPrefs.stableHash(older), radix: 16)
UserDefaults.standard.set(marks, forKey: key)
check(!R.prepare(&red) && file(rdr2) == R.rdr2Steam.fileText + gh, "an untouched older list with Get Help's lines below it is updated, the lines kept")
GameProfile(windowsPath: rdr2).text = older.replacingOccurrences(of: "2048", with: "4096") + gh
marks[rdr2.lowercased()] = "rdr2-steam#0#" + String(LibraryPrefs.stableHash(older), radix: 16)
UserDefaults.standard.set(marks, forKey: key)
check(!R.prepare(&red) && file(rdr2) == older.replacingOccurrences(of: "2048", with: "4096") + gh, "a line the player changed above the additions keeps the config")
GameProfile(windowsPath: rdr2).text = gh
marks[rdr2.lowercased()] = ""
UserDefaults.standard.set(marks, forKey: key)
check(!R.prepare(&red) && file(rdr2) == R.rdr2Steam.fileText + gh, "a config kept at first sight that holds only Get Help's lines gets the list above them")
GameProfile(windowsPath: rdr2).text = ""
marks[rdr2.lowercased()] = ""
UserDefaults.standard.set(marks, forKey: key)
check(!R.prepare(&red) && file(rdr2).isEmpty, "a config the player emptied stays empty")
// Put RDR2 back as the checks above left it: the list written, and recorded as written by Madeira.
GameProfile(windowsPath: rdr2).text = R.rdr2Steam.fileText
marks[rdr2.lowercased()] = "rdr2-steam#\(R.rdr2Steam.version)#" + String(LibraryPrefs.stableHash(R.rdr2Steam.fileText), radix: 16)
UserDefaults.standard.set(marks, forKey: key)
print("PASS: first sight writes the list and its switches once; changed or emptied configs stay; Reset writes it again; untouched lists follow newer versions, Get Help's lines kept")

var gtaEntry = LibraryEntry(title: "GTA V Enhanced", windowsPath: gta, steamAppID: 3240220)
GameProfile(windowsPath: gta).text = "vram-mb = 4096\n"
check(!R.prepare(&gtaEntry) && file(gta) == "vram-mb = 4096\n" && mark(gta) == "" && gtaEntry.fpsMode == 1, "a config of its own stays")
GameProfile(windowsPath: gta).text = ""
check(!R.prepare(&gtaEntry) && file(gta).isEmpty, "and is not filled in later")
check(R.reset(&gtaEntry)?.id == "gta5e-steam" && file(gta) == R.gta5EnhancedSteam.fileText, "GTA V Enhanced Reset")
check(gtaEntry.fpsMode == 3 && gtaEntry.semaphoreFastPath == true && LibraryPrefs.nvidia(gta) && !LibraryPrefs.avx(gta), "its switches")
let gowExe = #"C:\Games\God of War\GoW.exe"#
var gow = LibraryEntry(title: "God of War", windowsPath: gowExe)
gow.config = "dxmt = d3d11.mipClampBC=1"
check(!R.prepare(&gow) && file(gowExe).isEmpty && mark(gowExe) == "", "lines in upstream's config field are the game's own")
check(R.reset(&gow)?.id == "god-of-war" && gow.resolution == "1920x1080" && gow.config == nil, "God of War Reset")
let deskExe = #"C:\windows\system32\explorer.exe"#
var desk = LibraryEntry(title: "Desktop", windowsPath: deskExe)
desk.desktop = true
check(R.recommendation(for: desk)?.id == "standard", "the Desktop: the standard list")
desk.resolution = "1280x720"
check(!R.prepare(&desk) && file(deskExe) == R.standard.fileText && mark(deskExe)?.hasPrefix("standard#\(R.standard.version)#") == true
      && desk.resolution == "1280x720" && !LibraryPrefs.avx(deskExe), "the Desktop's first sight: the standard list, its own fields")
check(!R.prepare(&desk), "once")
GameProfile(windowsPath: deskExe).text = "fence-chain = 6\n"
check(!R.prepare(&desk) && file(deskExe) == "fence-chain = 6\n", "a changed Desktop config is the player's")
check(R.reset(&desk)?.id == "standard" && file(deskExe) == R.standard.fileText, "the Desktop's Reset writes the standard list")
let fooExe = #"C:\Games\Foo\foo.exe"#
var foo = LibraryEntry(title: "Foo", windowsPath: fooExe)
GameProfile(windowsPath: fooExe).text = "fence-chain = 6\n"
check(!R.prepare(&foo) && file(fooExe) == "fence-chain = 6\n" && mark(fooExe) == "", "a game without a list keeps a config of its own")
check(R.reset(&foo)?.id == "standard" && file(fooExe) == R.standard.fileText, "its Reset writes the standard list")
let barExe = #"C:\Games\Bar\bar.exe"#
var bar = LibraryEntry(title: "Bar", windowsPath: barExe)
check(R.prepare(&bar, new: true) && file(barExe) == R.standard.fileText && bar.resolution == "1408x648" && bar.fpsMode == 1
      && !LibraryPrefs.avx(barExe) && mark(barExe)?.hasPrefix("standard#\(R.standard.version)#") == true,
      "first sight of a new game without a list: the standard list, no switches")
// An untouched standard list gives way to the game's own list later, as on first sight: the config
// file for a game already in the library, the switches and fields too for a new entry.
let laterExe = #"C:\Later\GoW.exe"#
GameProfile(windowsPath: laterExe).text = R.standard.fileText
marks = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
marks[laterExe.lowercased()] = "standard#\(R.standard.version)#" + String(LibraryPrefs.stableHash(R.standard.fileText), radix: 16)
UserDefaults.standard.set(marks, forKey: key)
var later = LibraryEntry(title: "God of War", windowsPath: laterExe)
later.resolution = "1280x720"
LibraryPrefs.setAVX(true, for: laterExe)
check(!R.prepare(&later) && file(laterExe) == R.godOfWar.fileText && later.resolution == "1280x720"
      && LibraryPrefs.avx(laterExe), "an untouched standard list gives way to the game's list; a library entry keeps its fields")
GameProfile(windowsPath: laterExe).text = R.standard.fileText
marks = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
marks[laterExe.lowercased()] = "standard#\(R.standard.version)#" + String(LibraryPrefs.stableHash(R.standard.fileText), radix: 16)
UserDefaults.standard.set(marks, forKey: key)
check(R.prepare(&later, new: true) && file(laterExe) == R.godOfWar.fileText && later.resolution == "1920x1080"
      && !LibraryPrefs.avx(laterExe), "for a new entry, switches and fields too")
print("PASS: own configs (the file or upstream's field) stay until Reset; Reset writes every switch of the list; no list of its own, and the Desktop: the standard list")

// A program outside Steam: drive_c looked up; a list written for an entry since removed.
let drive = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MADEIRA_TEST_DRIVE"]!, isDirectory: true)
let folder = drive.appendingPathComponent("Games/GTA V Enhanced", isDirectory: true)
try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
check(FileManager.default.createFile(atPath: folder.appendingPathComponent("gta5_enhanced.EXE").path, contents: Data()), "fixture")
let play = #"C:\Games\GTA V Enhanced\PlayGTAV.exe"#
check(R.recommendation(windowsPath: play, steamAppID: nil)?.id == "gta5e-other", "drive_c is looked up in any case")
check(R.recommendation(windowsPath: #"C:\Games\GTA V\PlayGTAV.exe"#, steamAppID: nil)?.id == "standard", "a missing game file: the standard list")
// [engine-presets] A new game with no list of its own whose folder shows an engine gets that engine's preset.
let unityFolder = drive.appendingPathComponent("Games/UnityGame", isDirectory: true)
try! FileManager.default.createDirectory(at: unityFolder, withIntermediateDirectories: true)
check(FileManager.default.createFile(atPath: unityFolder.appendingPathComponent("UnityPlayer.dll").path, contents: Data()), "fixture")
let unityExe = #"C:\Games\UnityGame\game.exe"#
check(R.recommendation(windowsPath: unityExe, steamAppID: nil)?.id == "engine-unity", "a Unity folder with no list: the Unity preset")
check(R.recommendation(windowsPath: #"C:\Games\UnityGame\UnityCrashHandler64.exe"#, steamAppID: nil)?.id == "standard", "Unity's crash handler: the standard list")
check(R.recommendation(windowsPath: #"C:\Games\UnityGame\unins000.exe"#, steamAppID: nil)?.id == "standard", "an uninstaller: the standard list")
var unity = LibraryEntry(title: "Unity Game", windowsPath: unityExe)
check(R.prepare(&unity, new: true) && file(unityExe) == R.enginePreset(.unity).fileText
      && file(unityExe).contains("env.MADEIRA_EC_HOOK_TRACE = 0")
      && mark(unityExe)?.hasPrefix("engine-unity#\(R.standard.version)#") == true && unity.resolution == "1408x648" && !LibraryPrefs.avx(unityExe),
      "first sight of a new Unity game: the Unity preset, no switches")
check(R.recommendation(for: unity)?.id == "engine-unity", "an engine preset written stays the game's recommendation")
let oldUnity = #"C:\Games\UnityGame\old.exe"#
marks = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
marks[oldUnity.lowercased()] = "standard#\(R.standard.version)#" + String(LibraryPrefs.stableHash(R.standard.fileText), radix: 16)
UserDefaults.standard.set(marks, forKey: key)
check(R.recommendation(windowsPath: oldUnity, steamAppID: nil)?.id == "standard", "a game the standard list was written for keeps it")
let ownUnity = #"C:\Games\UnityGame\own.exe"#
GameProfile(windowsPath: ownUnity).text = "fence-chain = 6\n"
var ownUnityEntry = LibraryEntry(title: "Own Unity", windowsPath: ownUnity)
check(!R.prepare(&ownUnityEntry) && file(ownUnity) == "fence-chain = 6\n" && mark(ownUnity) == "", "a Unity game with a config of its own keeps it")
MadeiraConfig.off = ["MADEIRA_ENGINE_PRESET_UNITY"]
check(R.recommendation(windowsPath: #"C:\Games\UnityGame\new.exe"#, steamAppID: nil)?.id == "standard", "the Unity off switch: the standard list")
_ = R.prepare(&unity)
check(file(unityExe) == R.standard.fileText && mark(unityExe)?.hasPrefix("standard#") == true, "off: a config still as the preset wrote it goes back to the standard list")
MadeiraConfig.off = ["MADEIRA_ENGINE_PRESETS"]
check(R.recommendation(windowsPath: #"C:\Games\UnityGame\new.exe"#, steamAppID: nil)?.id == "standard", "the master off switch: the standard list")
MadeiraConfig.off = []
check(R.engine(windowsPath: #"C:\Games\UnityGame"#, fileExists: R.driveFileExists) == .unity, "a Steam-style install folder is looked at itself")
check(R.engine(windowsPath: #"C:\Games\GTA V\PlayGTAV.exe"#, fileExists: { $0.hasSuffix("\\jre\\bin\\server\\jvm.dll") }) == .jvm, "a bundled Java runtime shows the JVM")
check(R.engine(windowsPath: #"C:\Games\X\x.exe"#, fileExists: { $0.hasSuffix("\\coreclr.dll") }) == .dotnet, ".NET's runtime shows .NET")
check(R.enginePreset(.jvm).config.contains("env.MADEIRA_EC_HOOK_TRACE = 0") && R.enginePreset(.jvm).id == "engine-jvm", "Java: the standard line")
print("PASS: engine presets: a new game with no list shows its engine's preset; a marked game, a config of its own, a list of its own and the off switches are left alone")
var removed = LibraryEntry(title: "GTA V Enhanced", windowsPath: play)
check(R.prepare(&removed, new: true) && file(play) == R.gta5EnhancedOther.fileText && LibraryPrefs.nvidia(play)
      && removed.resolution == "1280x720", "first sight of a new program outside Steam")
var playEntry = LibraryEntry(title: "GTA V Enhanced", windowsPath: play)
check(!R.prepare(&playEntry), "another entry for the same program sees it was written")
check(R.prepare(&playEntry, new: true) && playEntry.resolution == "1280x720" && playEntry.fastSync == true,
      "an entry new to the library takes the fields of a list written before")
var page = LibraryEntry(title: "Red Dead Redemption 2", windowsPath: rdr2, steamAppID: 1174180)
page.display = "fill"
check(R.prepare(&page, new: true) && page.display == nil && page.fastSync == true && file(rdr2) == R.rdr2Steam.fileText,
      "a Steam game's first page made before the library stored its entry")
let gotSteam = steam + #"\Ghost of Tsushima DIRECTOR'S CUT"#
let olderGoT = "# an older list\nswap-mb = 2048\n"
GameProfile(windowsPath: gotSteam).text = olderGoT
marks = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
marks[gotSteam.lowercased()] = "ghost-of-tsushima#0#" + String(LibraryPrefs.stableHash(olderGoT), radix: 16)
UserDefaults.standard.set(marks, forKey: key)
var gotEntry = LibraryEntry(title: "Ghost of Tsushima", windowsPath: gotSteam, steamAppID: 2215430)
check(R.prepare(&gotEntry, new: true) && file(gotSteam) == R.ghostOfTsushima.fileText && gotEntry.resolution == "1280x720",
      "a new entry whose untouched older list is updated takes the list's fields too")
let ownExe = #"C:\Games\Ghost Own\GhostOfTsushima.exe"#
GameProfile(windowsPath: ownExe).text = "dxil-tess = 1\n"
var own = LibraryEntry(title: "Ghost of Tsushima", windowsPath: ownExe)
check(!R.prepare(&own, new: true) && mark(ownExe) == "" && own.resolution == "1408x648" && !LibraryPrefs.avx(ownExe),
      "a config of its own stays its own for a new entry too")
let got = #"C:\GoT\GhostOfTsushima.exe"#
var gotOwn = LibraryEntry(title: "Ghost of Tsushima", windowsPath: got)
check(R.prepare(&gotOwn, new: true) && LibraryPrefs.avx(got) && LibraryPrefs.nvidia(got) && gotOwn.resolution == "1280x720", "GoT by its program")
check(LogStore.shared.lines.contains { $0.hasPrefix("[recommended] Red Dead Redemption 2: rdr2-steam v\(R.rdr2Steam.version) written (first sight)") }, "log line")
// (shared-configs) A game with only the standard list takes its approved shared list; its own list wins.
let sharedExe = #"C:\Games\Shared Game\SharedGame.exe"#
SharedConfigs.table["Shared Game"] = GameRecommendation(id: "shared-shared-game", title: "Shared Game", version: 1,
                                                        config: R.standard.config + "\npool = 512")
var shared = LibraryEntry(title: "Shared Game", windowsPath: sharedExe)
check(R.recommendation(for: shared)?.id == "shared-shared-game", "a game with only the standard list takes its shared list")
_ = R.prepare(&shared, new: true)
check(file(sharedExe).contains("pool = 512") && file(sharedExe).contains("MADEIRA_EC_HOOK_TRACE"), "shared list written on first sight, standard lines kept")
check(R.note(R.recommendation(for: shared)).hasPrefix("Settings other players said work"), "note names shared settings")
check(SharedConfigs.asked == ["Shared Game"], "a shared list written by itself asks Keep or Undo")
let undoExe = #"C:\Games\Undo Game\UndoGame.exe"#
SharedConfigs.table["Undo Game"] = GameRecommendation(id: "shared-undo-game", title: "Undo Game", version: 1,
                                                      config: R.standard.config + "\npool = 128")
var undo = LibraryEntry(title: "Undo Game", windowsPath: undoExe)
_ = R.prepare(&undo, new: true)
R.undoShared(windowsPath: undoExe, title: "Undo Game")
_ = R.prepare(&undo)
check(file(undoExe) == R.standard.fileText && mark(undoExe) == "", "Undo puts the standard list back, and the shared list is not written again")
_ = R.reset(&undo)
check(file(undoExe).contains("pool = 128") && SharedConfigs.asked == ["Shared Game", "Undo Game"], "Reset to Recommended brings it back without asking")
SharedConfigs.table["Shared Game"] = nil
_ = R.prepare(&shared)
check(file(sharedExe) == R.standard.fileText, "a pulled shared list goes back to the standard list in an unchanged config")
let changedExe = #"C:\Games\Changed Game\ChangedGame.exe"#
SharedConfigs.table["Changed Game"] = GameRecommendation(id: "shared-changed-game", title: "Changed Game", version: 1,
                                                         config: R.standard.config + "\npool = 256")
var changed = LibraryEntry(title: "Changed Game", windowsPath: changedExe)
_ = R.prepare(&changed, new: true)
GameProfile(windowsPath: changedExe).text = file(changedExe) + "dxil-tess = 1\n"
SharedConfigs.table["Changed Game"] = nil
_ = R.prepare(&changed)
check(file(changedExe).contains("dxil-tess = 1") && file(changedExe).contains("pool = 256"), "a config the player changed is never rewritten")
SharedConfigs.table["Red Dead Redemption 2"] = GameRecommendation(id: "shared-red-dead-redemption-2", title: "x", version: 1, config: "pool = 1")
let rdrOwn = LibraryEntry(title: "Red Dead Redemption 2", windowsPath: #"C:\Program Files (x86)\Steam\steamapps\common\Red Dead Redemption 2"#, steamAppID: R.rdr2AppID)
check(R.recommendation(for: rdrOwn)?.id == "rdr2-steam", "a game's own list wins over a shared one")
SharedConfigs.table = [:]

UserDefaults.standard.removeObject(forKey: key)
print("PASS: drive_c is looked up for a program's list; a new entry takes the fields of a list written for its path before")
'''

with tempfile.TemporaryDirectory(prefix='madeira-recommended-') as directory:
    temporary = Path(directory)
    compiler = shutil.which('swiftc')
    if compiler:
        (temporary / 'Stubs.swift').write_text(stubs)
        # the RDR2 list's config lines (its two comment lines are not config)
        rdr2_config_lines = sum(1 for line in presets['rdr2-steam']['lines']
                                if line.strip() and not line.strip().startswith('#'))
        (temporary / 'main.swift').write_text(main.replace('@RDR2_CONFIG_LINES@', str(rdr2_config_lines)))
        (temporary / 'drive').mkdir()
        (temporary / 'configs').mkdir()
        binary = temporary / 'recommended'
        subprocess.run([compiler, str(app / 'GameRecommendations.swift'), str(app / 'GameRecommendationsApply.swift'),
                        str(temporary / 'Stubs.swift'), str(temporary / 'main.swift'), '-o', str(binary)], check=True)
        env = dict(os.environ, MADEIRA_TEST_DRIVE=str(temporary / 'drive'), MADEIRA_TEST_CONFIGS=str(temporary / 'configs'))
        subprocess.run([str(binary)], check=True, env=env)
    elif args.require_swift:
        raise SystemExit('Swift compiler required for the recommended-settings fixture')
    else:
        print('SKIP: Swift compiler unavailable locally; macOS CI must run this check with --require-swift')

# (bring-back-lists, Dec 21 2026) Lists brought back from the owner's last runs that drew frames, behind one switch.
assert set(newer) == {'resident-evil-requiem', 'resident-evil-requiem-demo'}, sorted(newer)
v4, v5, v6, v7, v8, v9, v10, v11 = newer['resident-evil-requiem']
assert v4['name'] == 'residentEvilRequiemV4' and v4['version'] > presets['resident-evil-requiem']['version'], v4
for rec in (v4, presets['state-of-decay-2']):
    tail = [l for l in rec['lines'] if l and not l.startswith('#')]
    assert 'env.MADEIRA_EC_HOOK_TRACE = 0' in tail, rec['name']
    assert not any('TRACE = 1' in l or 'GUEST_REGMEM' in l or 'DISKCACHE' in l for l in tail), rec['name']
assert tail[-1] == 'env.MADEIRA_CHILD_ARGS = UnrealCEFSubProcess.exe --js-flags=--jitless', tail
nier = [l for l in presets['nier-automata']['lines'] if l and not l.startswith('#')]
assert nier == ['env.MADEIRA_EC_HOOK_TRACE = 0', 'swap-mb = 4096', 'swap-mode = 2'], nier
assert 'isFolder || last == "nierautomata.exe" { return nierAutomata }' in lists_src
# (bring-back-lists-2, Dec 22 2026)
for ident, want in (('resident-evil-village', ['env.MADEIRA_X64_IMAGE_NOCOPY = 1', 'env.MADEIRA_WG_64BIT = 1', 'pool-split = 1']),
                    ('viewfinder', nier[1:]), ('peak', nier[1:] + ['env.MADEIRA_MZ_VIEW_CHECK = 1']),
                    ('ori-and-the-will-of-the-wisps', nier[1:] + ['env.MADEIRA_MIP_CLAMP_AUTO = 1', 'dxmt = d3d11.mipClampAutoMB=4096'])):
    got = [l for l in presets[ident]['lines'] if l and not l.startswith('#')]
    if 'swap-mb = 4096' in want: want = ['env.MADEIRA_MEM_BREAKDOWN = 1'] + want   # log only: what fills memory
    assert got == ['env.MADEIRA_EC_HOOK_TRACE = 0'] + want, (ident, got)
for line in ('isFolder || last == "re8.exe" { return residentEvilVillage }', 'last == "viewfinder.exe" { return viewfinder }',
             'isFolder || last == "peak.exe" { return peak }', 'isFolder || last == "oriwotw.exe" { return oriWillOfTheWisps }'):
    assert lists_src.count(line) == 1, line
print('PASS: bring-back-lists-2: Resident Evil Village, Viewfinder, PEAK, Ori and the Will of the Wisps')
assert 'if MadeiraConfig.flag("MADEIRA_BRING_BACK_LISTS") {' in lists_src
assert 'isFolder || last == "re9.exe" { return residentEvilRequiemV4 }' in lists_src
assert 'last == "stateofdecay2-win64-shipping.exe"' in lists_src
# (re9-lists, Dec 22 2026) version 5 = version 4 plus AVX, the game's image in the swap file and two log-only lines; the
# Demo's version 2 has the same lines but the ones about the full game's fixed address (exe-window-mb, pool*).
def settings(rec):
    return [l for l in rec['lines'] if l and not l.startswith('#')]
RE9_NEW = {'env.MADEIRA_FEX_AVX = 1', 'swap-images = 1', 'env.MADEIRA_WARMER_SWEEP_CYCLES = 30', 'env.MADEIRA_DXGI_VMI_TRACE = 1'}
assert v5['name'] == 'residentEvilRequiemV5' and v5['version'] == 5 and v4['version'] == 4
assert set(settings(v5)) - set(settings(v4)) == RE9_NEW and not set(settings(v4)) - set(settings(v5))
demo2, demo3, demo4, demo5 = newer['resident-evil-requiem-demo']
assert demo2['name'] == 'residentEvilRequiemDemoV2' and demo2['version'] == 2 > presets['resident-evil-requiem-demo']['version']
assert set(settings(presets['resident-evil-requiem-demo'])) <= set(settings(demo2))
assert set(settings(demo2)) == {l for l in settings(v5) if not l.startswith(('exe-window-mb', 'pool'))}
for rec in (v5, v6, v7, v8, demo2, demo3, demo4, demo5):
    keys = [l.partition(' = ')[0] for l in settings(rec)]
    assert len(keys) == len(set(keys)), rec['name']
    for key in keys:
        assert key.startswith('env.') or key in catalog_keys, (rec['name'], key)
assert 'if MadeiraConfig.flag("MADEIRA_RE9_LISTS") {' in lists_src and 'env.MADEIRA_RE9_LISTS' in catalog_keys
assert 'isFolder || last == "re9.exe" { return reservedSwap ? residentEvilRequiemV6 : residentEvilRequiemV5 }' in lists_src
assert 'isFolder || last == "re9demo.exe" { return reservedSwap ? residentEvilRequiemDemoV3 : residentEvilRequiemDemoV2 }' in lists_src
# (reserved-swap, Dec 22 2026) version 6 and the Demo's version 3 add exactly d3d12-reserved-swap = 1.
for new, old, name, version in ((v6, v5, 'residentEvilRequiemV6', 6), (demo3, demo2, 'residentEvilRequiemDemoV3', 3)):
    assert new['name'] == name and new['version'] == version, new
    assert set(settings(new)) - set(settings(old)) == {'d3d12-reserved-swap = 1'} and not set(settings(old)) - set(settings(new)), name
assert 'let reservedSwap = MadeiraConfig.flag("MADEIRA_RE9_RESERVED_SWAP")' in lists_src and 'env.MADEIRA_RE9_RESERVED_SWAP' in catalog_keys
# (re9-lists-2, Dec 24 2026) version 7 and the Demo's version 4 add exactly the culling wait fix, behind their own switch.
for new, old, name, version in ((v7, v6, 'residentEvilRequiemV7', 7), (demo4, demo3, 'residentEvilRequiemDemoV4', 4)):
    assert new['name'] == name and new['version'] == version, new
    assert set(settings(new)) - set(settings(old)) == {'env.MADEIRA_D3D12_PERSISTENT_CULL_FIX = 1'} and not set(settings(old)) - set(settings(new)), name
assert 'if MadeiraConfig.flag("MADEIRA_RE9_LISTS_2") {' in lists_src and 'env.MADEIRA_RE9_LISTS_2' in catalog_keys
print('PASS: re9-lists-2: RE Requiem v7 and the Demo v4 behind MADEIRA_RE9_LISTS_2')
# (re9-wide-monitor, Dec 24 2026) version 8 and the Demo's version 5 add exactly the 16:9 start, behind their own switch.
for new, old, name, version in ((v8, v7, 'residentEvilRequiemV8', 8), (demo5, demo4, 'residentEvilRequiemDemoV5', 5)):
    assert new['name'] == name and new['version'] == version, new
    assert set(settings(new)) - set(settings(old)) == {'env.MADEIRA_WIDE_MONITOR = 1'} and not set(settings(old)) - set(settings(new)), name
assert 'let wideMonitor = MadeiraConfig.flag("MADEIRA_RE9_LISTS_3")' in lists_src and 'env.MADEIRA_RE9_LISTS_3' in catalog_keys
# (re9-freezes, Dec 24 2026) version 9 of the full game adds exactly three lines, behind their own switch; the Demo stays at 5.
assert v9['name'] == 'residentEvilRequiemV9' and v9['version'] == 9, v9
assert set(settings(v9)) - set(settings(v8)) == {'pool-low-margin = 64', 'env.MADEIRA_X64_RWX_PLAIN = 1', 'env.MADEIRA_FEX_KUSER_INLINE = 2'} \
    and not set(settings(v8)) - set(settings(v9)), 'residentEvilRequiemV9'
assert 'MadeiraConfig.flag("MADEIRA_RE9_LISTS_4") ? v9 : residentEvilRequiemV8' in lists_src and 'env.MADEIRA_RE9_LISTS_4' in catalog_keys
print('PASS: re9-freezes: RE Requiem v9 behind MADEIRA_RE9_LISTS_4')
# (re9-barrier-split, Dec 25 2026) version 10 of the full game adds exactly barrier-render = 2, behind its own switch.
assert v10['name'] == 'residentEvilRequiemV10' and v10['version'] == 10, v10
assert set(settings(v10)) - set(settings(v9)) == {'barrier-render = 2'} and not set(settings(v9)) - set(settings(v10)), 'residentEvilRequiemV10'
assert 'MadeiraConfig.flag("MADEIRA_RE9_LISTS_5") ? v10 : residentEvilRequiemV9' in lists_src and 'env.MADEIRA_RE9_LISTS_5' in catalog_keys
print('PASS: re9-barrier-split: RE Requiem v10 behind MADEIRA_RE9_LISTS_5')
# (re9-nan-clean, Dec 25 2026) version 11 of the full game adds exactly the nan-clean line, behind its own switch.
assert v11['name'] == 'residentEvilRequiemV11' and v11['version'] == 11, v11
assert set(settings(v11)) - set(settings(v10)) == {'nan-clean = InjectShadedVolumeDataCS,IntegrateCS,IndirectIlluminationCS,CSTAA,CSCombine'} and not set(settings(v10)) - set(settings(v11))
assert 'MadeiraConfig.flag("MADEIRA_RE9_LISTS_6") ? residentEvilRequiemV11 : residentEvilRequiemV10' in lists_src and 'env.MADEIRA_RE9_LISTS_6' in catalog_keys
print('PASS: re9-nan-clean: RE Requiem v11 behind MADEIRA_RE9_LISTS_6')
print('PASS: re9-wide-monitor: RE Requiem v8 and the Demo v5 behind MADEIRA_RE9_LISTS_3')
print('PASS: reserved-swap: RE Requiem v6 and the Demo v3 behind MADEIRA_RE9_RESERVED_SWAP')
print('PASS: re9-lists: RE Requiem v5 and the Demo v2 behind MADEIRA_RE9_LISTS')
print('PASS: bring-back lists: RE Requiem v4, State of Decay 2 and NieR:Automata behind MADEIRA_BRING_BACK_LISTS')

# player-fix-lists (Dec 23 2026): the lines players posted, nothing else.
PLAYER_LISTS = {
    'sons-of-the-forest': (['swap-mb = 8192', 'swap-mode = 2', 'swap-min-mb = 1', 'swap-images = 1'], ''),
    'buckshot-roulette': (['env.MADEIRA_CHILD_ARGS = "Buckshot Roulette.exe" --rendering-driver opengl3'], 'programArguments: "--rendering-driver opengl3"'),
    'grand-theft-auto-iii': (['env.FEX_X87REDUCEDPRECISION = 0'], ''),
    'dirt-town': (['dxbc-register-spaces = 1'], 'avx: true'),
    'rise-of-the-tomb-raider': ([r'env.MADEIRA_REG_SEED = HKCU\Software\Crystal Dynamics\Rise of the Tomb Raider\Graphics\EnableDX12=dword:0'], 'nvidia: true'),
    'just-volleyball': (['vulkan = moltenvk', 'env.MADEIRA_PAD_MODE = xinput', 'env.MADEIRA_CHILD_ARGS = volleyball.exe --rendering-driver vulkan'], 'programArguments: "--rendering-driver vulkan"'),
    'half-sword-demo': (['swap-mb = 4096', 'swap-mode = 2', 'dxmt = d3d11.mipClampBC=1'], ''),
    'iracing-arcade': (['d3d9 = wined3d', 'pool = 896', 'pool-split = 1', 'env.MADEIRA_X64_IMAGE_NOCOPY = 1', 'env.MADEIRA_REAL_SUSPEND = 0'], ''),
    'runescape-dragonwilds': (['dxil-dual-source = 1', 'swap-mb = 8192', 'swap-mode = 2', 'swap-min-mb = 1', 'swap-images = 1', 'vram-mb = 2048'], ''),
}
for ident, (lines, switches) in PLAYER_LISTS.items():
    p = presets[ident]
    assert p['lines'][2:] == ['env.MADEIRA_EC_HOOK_TRACE = 0'] + lines and p['switches'] == switches, (ident, p)
print('PASS: player-fix-lists: nine lists, each exactly the lines its player posted')

# memory-lists-2 (Dec 23 2026): games whose logs end at the memory limit.
_swap, _clamp = ['swap-mb = 8192', 'swap-mode = 2'], ['env.MADEIRA_MIP_CLAMP_AUTO = 1', 'dxmt = d3d11.mipClampAutoMB=4096']
for ident, lines in {'cities-skylines': _swap + _clamp, 'kena-bridge-of-spirits': _swap + ['swap-min-mb = 1'],
                     'totally-reliable-delivery-service': _swap + ['env.MADEIRA_DXMT_BC_ASTC = 1', 'env.MADEIRA_DXMT_ASTC_CLAMP = 2'], 'yandere-simulator': _swap + _clamp}.items():
    assert presets[ident]['lines'][2:] == ['env.MADEIRA_EC_HOOK_TRACE = 0', 'env.MADEIRA_MEM_BREAKDOWN = 1'] + lines, (ident, presets[ident])
assert presets['state-of-decay-2']['version'] == 5 and set(_swap) <= set(presets['state-of-decay-2']['lines'])
assert presets['ori-and-the-will-of-the-wisps']['version'] == 2
# sleeping-dogs-6gb (Dec 24 2026): the memory lines only where apps get about 4 GB.
sd = presets['sleeping-dogs-definitive-edition']
assert sd['lines'][2:] == ['env.MADEIRA_EC_HOOK_TRACE = 0'], sd
assert 'SteamTitle(appIDs: [307690], folders: ["sleepingdogsdefinitiveedition"]' in titles_src
print('PASS: memory-lists-2: four new lists, State of Decay 2 v5, Ori v2')

# halo-first-start (Dec 26 2026): the sign-in browser of Halo MCC needs the room from the first start.
halo = presets['halo-mcc']
assert halo['version'] == 2 and settings(halo) == ['env.MADEIRA_EC_HOOK_TRACE = 0', 'env.STEAM_COMPAT_APP_ID = 976730', 'pool-split = 1',
                                                   'env.MADEIRA_X64_IMAGE_NOCOPY = 1'], halo
print('PASS: halo-first-start: Halo MCC v2 keeps DLL copies out of the pool from the first start')

# pacific-drive-dx11 (Dec 21 2026): -dx11 reaches the game both ways: Launch arguments (a start without Steam's client)
# and env.MADEIRA_CHILD_ARGS (a Madeira Dock start through Steam's client).
pd = presets['pacific-drive']
assert pd['switches'] == 'programArguments: "-dx11"', pd['switches']
assert 'env.MADEIRA_CHILD_ARGS = PenDriverPro-Win64-Shipping.exe -dx11' in pd['lines'], pd['lines']
assert pd['version'] == 2 and 'env.MADEIRA_PS_PAIR_TYPES = 1' in pd['lines'], pd
assert 'SteamTitle(appIDs: [1458140], folders: [],' in titles_src


# duet-research (Dec 23 2026)
assert 'totalphys = 8192' in presets['roblox-studio']['lines'] and presets['roblox-studio']['version'] == 4 \
    and 'env.MADEIRA_DESKTOP_FIT = 0' in presets['roblox-studio']['lines'] \
    and 'env.MIMALLOC_ARENA_RESERVE = 65536' in presets['roblox-studio']['lines']
assert {'env.MADEIRA_FEX_AVX = 1', 'env.MADEIRA_GUEST_MACHINE_X64 = 1', 'vulkan = kosmickrisp', 'env.DOTNET_EnableWriteXorExecute = 0'} <= set(presets['sbox']['lines'])
assert presets['final-fantasy-xiii']['lines'][2:] == ['env.MADEIRA_EC_HOOK_TRACE = 0', 'env.WINE_D3D_CONFIG = renderer=no3d,VideoMemorySize=4096']
print('PASS: duet-research: Roblox Studio v2, s&box v4, FINAL FANTASY XIII, Minecraft Dungeons II matching')

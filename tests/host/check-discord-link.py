#!/usr/bin/env python3
# Host check for discord-link (Settings > Link Discord). Run from the repo root.
import re, sys
from targets import main_project
bad = 0
def check(c, m):
    global bad
    print(('ok   ' if c else 'FAIL ') + m); bad += (not c)
read = lambda p: open(p, encoding='utf-8').read()
v, app, look = read('app/Madeira/DiscordLink.swift'), read('app/Madeira/MadeiraApp.swift'), read('app/Madeira/NewLook.swift')
pbx, plist = main_project(read('app/Madeira.xcodeproj/project.pbxproj')), read('app/Madeira/Info.plist')
check('MadeiraConfig.flag("MADEIRA_DISCORD_LINK")' in v, 'off switch env.MADEIRA_DISCORD_LINK = 0')
check('if DiscordLink.enabled { DiscordLinkSection() }' in look, 'Settings row')
check(app.index('DiscordLink.shared.handle(url)') < app.index('ShortcutRouter.shared.handle(url)'), 'the way back is read before the play addresses')
scheme = re.search(r'static let scheme = "(\w+)"', v).group(1)
check(f'<string>{scheme}</string>' in plist, 'the way back uses a scheme the app has')
check(pbx.count('DiscordLink.swift') == 6 and pbx.count('D15C0001') == 2 and pbx.count('D15C0002') == 3, 'in the Xcode project')
check('url.host == "discord.com"' in v, "only Discord's own page is opened")
logs = re.findall(r'LogStore\.shared\.log\((.*)', v)
check(logs and not any(re.search(r'\bname\b|username|ticket|installID', l.split('   //')[0]) for l in logs), 'the log never gets the name or the ticket')
check(not re.search(r'client_secret|access_token|password\s*=', v), 'no secret or token in the app')
alert = v[v.index('L("Link Discord?")'):v.index('} footer:')]
check('Discord username' in alert and 'show them who you are' in alert and 'Discord ID' in alert, 'the player is told before signing in')
sys.exit(1 if bad else 0)

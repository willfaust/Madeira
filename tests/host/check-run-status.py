#!/usr/bin/env python3
"""Host check for run-badge-grid fix1: the "Does it run?" data and "Why this rating" stay honest.

Usage: python3 tests/host/check-run-status.py [repo root]   (no Swift typecheck here)

1. Every key in app/Madeira/run-status.json names the game it is filed under: each steam:<id> is
   the title Steam's store gives that id (looked up Nov 22 2026, store.steampowered.com/api/appdetails),
   each title: key is the game's own title, no key is filed under two games.
2. Every game rated runsWithFixes has fix lines the app can show: Madeira's own list for it
   (GameRecommendations.swift: its Steam id, or a program name for a copy from another store) or
   hand lines in the data. RunStatus.swift never says "None for this game" beside Runs with fixes.
3. "latest: X" is not baked into the data: the app says it with its own build (runningBuild).
4. The pill is a Button with a 44 pt area, Y on the game page opens the sheet, VoiceOver says
   "<tier>. Why this rating", and the cover's long-press menu keeps its tier row.
5. run-status.json is what scripts/make-run-status.py writes from scripts/run-results.txt.
"""
import json, os, re, subprocess, sys, tempfile

root = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "..", ".."))
fails = 0


def ok(cond, msg):
    global fails
    print(("PASS " if cond else "FAIL ") + msg)
    fails += (not cond)


def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8") as f:
        return f.read()


# Steam store names (Nov 22 2026) for every steam: key, shortened to the title the data uses.
STEAM = {
    251570: "7 Days to Die", 107410: "Arma 3", 2141730: "Backrooms: Escape Together",
    200260: "Batman: Arkham City GOTY", 284160: "BeamNG.drive", 2406770: "Bodycam", 49520: "Borderlands 2",
    291550: "Brawlhalla", 2835570: "Buckshot Roulette", 42700: "Call of Duty: Black Ops",
    202970: "Call of Duty: Black Ops II", 212910: "Call of Duty: Black Ops II - Zombies",
    311210: "Call of Duty: Black Ops III", 10180: "Call of Duty: Modern Warfare 2 (2009)",
    231430: "Company of Heroes 2", 548430: "Deep Rock Galactic", 1671210: "DELTARUNE",
    1222140: "Detroit: Become Human", 1239080: "Door Kickers 2", 2135150: "Elin", 427520: "Factorio",
    22380: "Fallout: New Vegas", 3551340: "Football Manager 26", 3194360: "Formula Legends", 4000: "Garry's Mod",
    962130: "Grounded", 1030300: "Hollow Knight: Silksong", 1092790: "Inscryption", 8190: "Just Cause 2",
    2552450: "Kingdom Hearts III", 32440: "LEGO Star Wars: The Complete Saga", 1966720: "Lethal Company",
    860510: "Little Nightmares II", 2357570: "Overwatch 2", 1113000: "Persona 4 Golden", 108600: "Project Zomboid",
    1196590: "Resident Evil Village", 294100: "RimWorld", 632360: "Risk of Rain 2",
    1295660: "Sid Meier's Civilization VII", 2868840: "Slay the Spire 2", 413150: "Stardew Valley",
    1962700: "Subnautica 2", 440: "Team Fortress 2", 1167630: "Teardown", 105600: "Terraria",
    641990: "The Escapists 2", 391540: "Undertale", 1574820: "Until Then",
    # Dec 23 2026 (compatibility page): name matched in the public Steam app list, or found in our own logs and pages.
    977950: "A Dance of Fire and Ice", 253230: "A Hat in Time", 1055540: "A Short Hike",
    3607440: "A.A.U. Black Site", 1671480: "ABRISS - build to destroy",
    2401970: "Ace Attorney Investigations Collection", 502500: "Ace Combat 7: Skies Unknown",
    221380: "Age of Empires II HD", 933110: "Age of Empires III: Definitive Edition",
    266840: "Age of Mythology: Extended Edition", 563560: "Alien Swarm: Reactive Drop",
    214490: "Alien: Isolation", 3730: "Aliens versus Predator Classic 2000", 673130: "Amid Evil",
    945360: "Among Us", 1158370: "Aragami 2", 15100: "Assassin's Creed", 1718570: "ASTLIBRA Revision",
    655350: "Astro Duel 2", 361420: "Astroneer", 2379780: "Balatro", 1275890: "Baldi's Basics Plus",
    1086940: "Baldur's Gate 3", 2062430: "BALL x PIT", 35140: "Batman: Arkham Asylum GOTY Edition",
    209000: "Batman: Arkham Origins", 451020: "Battle Chasers: Nightwar", 238460: "BattleBlock Theater",
    346010: "Besiege", 7670: "BioShock", 409710: "BioShock Remastered", 1071870: "Biped", 960090: "Bloons TD 6",
    499180: "Braid, Anniversary Edition", 4249150: "Breath of Fire IV", 552100: "Brick Rigs",
    1942280: "Brotato", 1286560: "BROTHER!!! - Hardcore Platformer", 209160: "Call of Duty: Ghosts",
    42680: "Call of Duty: Modern Warfare 3 (2011)", 10090: "Call of Duty: World at War",
    1515950: "Capcom Arcade Stadium", 635260: "CarX Drift Racing Online", 204360: "Castle Crashers",
    4576490: "Casualties: Unknown", 4380490: "Cat Mail Co.", 333640: "Caves of Qud", 504230: "Celeste",
    3809440: "Cheese Rolling", 255710: "Cities: Skylines", 949230: "Cities: Skylines II",
    1903340: "Clair Obscur: Expedition 33", 2281730: "Combat Master", 1621690: "Core Keeper",
    730: "Counter-Strike 2", 1458100: "Cozy Grove", 731490: "Crash Bandicoot N. Sane Trilogy",
    1608070: "CRISIS CORE -FINAL FANTASY VII- REUNION", 247080: "Crypt of the NecroDancer",
    1313140: "Cult of the Lamb", 268910: "Cuphead", 1123770: "Curse of the Dead Gods",
    1091500: "Cyberpunk 2077", 567640: "Danganronpa V3: Killing Harmony", 374320: "DARK SOULS III",
    388410: "Darksiders II Deathinitive Edition", 1868140: "Dave the Diver", 2059530: "Dawn of Defiance",
    3404260: "Dead as Disco", 588650: "Dead Cells", 1693980: "Dead Space (2023)", 1422450: "Deadlock",
    1490890: "Demon Slayer -Kimetsu no Yaiba- The Hinokami Chronicles", 2524850: "Denshattack!",
    238010: "Deus Ex: Human Revolution - Director's Cut", 329050: "Devil May Cry 4 Special Edition",
    601150: "Devil May Cry 5", 631510: "Devil May Cry HD Collection", 1984270: "Digimon Story Time Stranger",
    632470: "Disco Elysium", 541670: "Disney Infinity 3.0: Gold Edition", 216260: "Don Bradman Cricket 14",
    379720: "DOOM (2016)", 2280: "DOOM + DOOM II", 782330: "DOOM Eternal", 360740: "Downwell",
    4027450: "Dragon Quest Heroes: Torneko's Mystery Dungeon -Classic HD-",
    2701660: "DRAGON QUEST III HD-2D Remake", 1562430: "DREDGE", 975370: "Dwarf Fortress",
    239140: "Dying Light", 1120810: "Eastern Exorcist", 1324780: "Easy Red 2", 1245620: "ELDEN RING",
    1654660: "En Garde!", 227300: "Euro Truck Simulator 2", 377160: "Fallout 4", 19900: "Far Cry 2",
    220240: "Far Cry 3", 609320: "FAR: Lone Sails", 787860: "Farming Simulator 19",
    2506160: "Fears to Fathom - Ironbark Lookout", 224760: "FEZ", 2142790: "Fields of Mistria",
    3259780: "FINAL FANTASY RESONANCE", 1004640: "FINAL FANTASY TACTICS - The Ivalice Chronicles",
    359870: "FINAL FANTASY X/X-2 HD Remaster", 292120: "FINAL FANTASY XIII",
    388090: "Five Nights at Freddy's 4", 2990: "FlatOut 2", 4530370: "Football Manager 27",
    527230: "For The King", 1551360: "Forza Horizon 5", 1920430: "FUMES", 851890: "Gal*Gun 2",
    322170: "Geometry Dash", 240720: "Getting Over It with Bennett Foddy", 5064170: "Go Next!",
    12100: "Grand Theft Auto III", 12210: "Grand Theft Auto IV: The Complete Edition",
    3240220: "Grand Theft Auto V Enhanced", 12110: "Grand Theft Auto: Vice City", 599140: "Graveyard Keeper",
    396900: "GRIP: Combat Racing", 1145360: "Hades", 70: "Half-Life", 220: "Half-Life 2",
    459220: "Halo Wars: Definitive Edition", 976730: "Halo: The Master Chief Collection", 1796470: "Haste",
    1761390: "Hatsune Miku: Project DIVA Mega Mix+", 394360: "Hearts of Iron IV", 394510: "Helldivers",
    1321680: "Hello Neighbor 2", 6900: "Hitman: Codename 47", 367520: "Hollow Knight",
    274170: "Hotline Miami 2: Wrong Number", 4001890: "How to Fish", 1876590: "I Am Your Beast",
    627270: "Injustice 2", 304430: "INSIDE", 3226450: "iRacing Arcade", 4172730: "Joker on the Spring",
    648350: "Jurassic World Evolution", 1244460: "Jurassic World Evolution 2", 3068300: "Katawa Shoujo",
    1954200: "Kena: Bridge of Spirits", 233860: "Kenshi", 220200: "Kerbal Space Program", 550: "Left 4 Dead 2",
    21000: "LEGO Batman", 2215200: "LEGO Batman: Legacy of the Dark Knight", 249130: "LEGO MARVEL Super Heroes",
    261180: "Lethal League", 335670: "LISA: The Painful - Definitive Edition",
    1460490: "Majikoi! Love Me Seriously!", 1445790: "Make Way", 473950: "Manifold Garden",
    1817070: "Marvel's Spider-Man Remastered", 204100: "Max Payne 3", 4704690: "MECCHA CHAMELEON",
    363440: "Mega Man Legacy Collection", 3405340: "Megabonk", 287390: "Metro: Last Light Redux",
    686060: "Mewgenics", 1875580: "Mina the Hollower", 1672970: "Minecraft Dungeons",
    3241760: "Mirai's Midnight Stream", 17410: "Mirror's Edge", 2527500: "MiSide", 1110910: "Mortal Shell",
    2416450: "MOUSE: P.I. For Hire", 1625450: "Muck", 675010: "MudRunner",
    495140: "NARUTO: Ultimate Ninja STORM", 1533420: "Neon White", 524220: "NieR:Automata",
    481510: "Night in the Woods", 1809540: "Nine Sols", 881100: "Noita", 3510740: "Normal Golf Game",
    2168680: "Nuclear Option", 1971650: "OCTOPATH TRAVELER II", 1880620: "Once Upon a KATAMARI",
    3905010: "ONE PIECE: Grand Gourmet", 1057090: "Ori and the Will of the Wisps", 753640: "Outer Wilds",
    238320: "Outlast", 2929250: "Over the Hill", 728880: "Overcooked! 2", 1458140: "Pacific Drive",
    1623730: "Palworld", 2694490: "Path of Exile 2", 3527290: "PEAK", 1118200: "People Playground",
    2161700: "Persona 3 Reload", 1687950: "Persona 5 Royal", 739630: "Phasmophobia",
    3897800: "Poker Night at the Inventory", 405640: "Pony Island", 400: "Portal", 620: "Portal 2",
    1210320: "Potion Craft: Alchemist Simulator", 3357650: "PRAGMATA", 10150: "Prototype",
    115320: "Prototype 2", 880940: "Pummel Party", 1259790: "Puyo Puyo Tetris 2", 2059170: "Quasimorph",
    3241660: "R.E.P.O.", 253030: "Race The Sun", 648800: "Raft", 312520: "Rain World", 242550: "Rayman Legends",
    1174180: "Red Dead Redemption 2", 1280770: "Redmatch 2", 1663850: "REPLACED", 304240: "Resident Evil (HD)",
    339340: "Resident Evil 0", 2050650: "Resident Evil 4", 21690: "Resident Evil 5", 221040: "Resident Evil 6",
    3764200: "Resident Evil Requiem", 2763740: "Revolution Idle", 2290180: "Riders Republic",
    391220: "Rise of the Tomb Raider", 252950: "Rocket League",
    1368820: "RollerCoaster Tycoon 3: Complete Edition", 1374490: "RuneScape: Dragonwilds", 590830: "s&box",
    1546860: "Saiko no Sutoka", 4818880: "Sakura no Uta -To Dance Over the Cherry Blossoms-",
    1144400: "Senren*Banka", 1044620: "Aokana - Four Rhythms Across the Blue", 897220: "Summer Pockets",
    421120: "Samorost 3", 3164500: "Schedule I", 1244090: "Sea of Stars", 269770: "Secrets of Grindea",
    41000: "Serious Sam HD: The First Encounter", 3636770: "Servant of the Lake",
    750920: "Shadow of the Tomb Raider", 764300: "Shantae: Half-Genie Hero Ultimate Edition",
    3722330: "Shift At Midnight", 250760: "Shovel Knight: Treasure Trove", 19000: "Silent Hill: Homecoming",
    1147560: "Skul: The Hero Slayer", 307690: "Sleeping Dogs: Definitive Edition", 433340: "Slime Rancher",
    1657630: "Slime Rancher 2", 1893810: "Solium Infernum", 1162750: "Songs of Syx", 329440: "Sonic Lost World",
    584400: "Sonic Mania", 203650: "Sonic the Hedgehog 4: Episode II", 2513280: "SONIC X SHADOW GENERATIONS",
    1326470: "Sons Of The Forest", 213670: "South Park: The Stick of Truth", 314650: "SpaceEngine",
    207140: "SpeedRunners", 3183760: "SpeedRunners 2: King of Speed", 418530: "Spelunky 2",
    3748520: "Sprawl Zero", 6060: "STAR WARS Battlefront II (2005)",
    32370: "STAR WARS: Knights of the Old Republic", 495420: "State of Decay 2", 460920: "Steep",
    3489700: "Stellar Blade", 674940: "Stick Fight: The Game", 2508780: "STORY OF SEASONS: Grand Bazaar",
    1332010: "Stray", 512900: "Streets of Rogue", 232890: "Stronghold Crusader 2", 2318570: "Super Crane Bug",
    798510: "SUPER DRAGON BALL HEROES WORLD MISSION", 221640: "Super Hexagon", 732430: "Superflight",
    322500: "SUPERHOT", 2709570: "Supermarket Together", 626690: "Sword Art Online: Fatal Bullet",
    581630: "Sword With Sauce", 1778820: "TEKKEN 8", 250900: "The Binding of Isaac: Rebirth",
    22330: "The Elder Scrolls IV: Oblivion Game of the Year Edition (2009)",
    489830: "The Elder Scrolls V: Skyrim Special Edition", 1730590: "The Entropy Centre", 242760: "The Forest",
    1089980: "The Henry Stickmin Collection", 397460: "The Jackbox Party Pack 2", 1017180: "The Long Drive",
    1703340: "The Stanley Parable: Ultra Deluxe", 20920: "The Witcher 2: Assassins of Kings Enhanced Edition",
    20900: "The Witcher: Enhanced Edition", 250320: "The Wolf Among Us",
    3884860: "The Wolf Among Us Remastered", 2133760: "Tiny Bookshop",
    13570: "Tom Clancy's Splinter Cell: Chaos Theory", 203160: "Tomb Raider GOTY Edition (2013)",
    1011670: "Totally Reliable Delivery Service", 1100150: "Touhou 11: Subterranean Animism",
    1420810: "Touhou 9: Phantasmagoria of Flower View", 2225070: "Trackmania",
    11020: "TrackMania Nations Forever", 553420: "TUNIC", 1205450: "Turnip Boy Commits Tax Evasion",
    1147860: "UFO 50", 386940: "Ultimate Chicken Horse", 45760: "Ultra Street Fighter IV", 1229490: "ULTRAKILL",
    230290: "Universe Sandbox", 2172010: "Until Dawn", 1382070: "Viewfinder", 70300: "VVVVVV",
    3169520: "Warhammer 40,000: Space Marine - Master Crafted Edition", 1296830: "Warm Snow",
    1527950: "Wartales", 243470: "Watch_Dogs", 2052410: "WITCH ON THE HOLY NIGHT",
    612880: "Wolfenstein II: The New Colossus", 1206560: "WorldBox - God Simulator", 3717330: "Yakuza Kiwami",
    3717340: "Yakuza Kiwami 2", 2163330: "Yet Another Zombie Survivors", 2212330: "Your Only Move Is HUSTLE",
    # daily run Dec 23 2026
    813230: "ANIMAL WELL", 289650: "Assassin's Creed Unity", 805550: "Assetto Corsa Competizione", 460790: "Bayonetta",
    223710: "Cry of Fear", 495280: "Disgaea 2 PC", 65800: "Dungeon Defenders", 311690: "Enter the Gungeon",
    1959390: "Fear the Spotlight", 1173770: "FINAL FANTASY", 595520: "FINAL FANTASY XII THE ZODIAC AGE",
    3874000: "Fortune Seller", 1062140: "Garden Story", 219990: "Grim Dawn", 70100: "Hacker Evolution",
    1145350: "Hades II", 553850: "HELLDIVERS 2", 1373880: "Hello Neighbor 2 Alpha 1",
    1092730: "Hello Neighbor Alpha 3", 1096710: "Hello Neighbor Alpha 4", 1817230: "Hi-Fi RUSH",
    477160: "Human Fall Flat", 347000: "InnerSpace", 5037200: "just volleyball",
    2552430: "KINGDOM HEARTS -HD 1.5+2.5 ReMIX-", 1745510: "Lunacid", 2767030: "Marvel Rivals",
    2537590: "Microsoft Flight Simulator 2024", 1912410: "Minecraft Dungeons II",
    2350790: "Moonlighter 2: The Endless Vault", 1222680: "Need for Speed Heat", 3480: "Peggle Deluxe",
    593600: "PixARK", 3384600: "Professor Layton and the New World of Steam", 1799840: "Queen's Domain",
    2138720: "REMATCH", 418370: "Resident Evil 7 Biohazard", 206420: "Saints Row IV: Re-Elected",
    55230: "Saints Row: The Third", 2333000: "Silver Pines", 3354750: "skate.", 34190: "Sonic & SEGA All-Stars Racing",
    1237320: "Sonic Frontiers", 2486820: "Sonic Racing: CrossWorlds", 239350: "Spelunky",
    573090: "Stormworks: Build and Rescue", 264710: "Subnautica", 690040: "SUPERHOT: MIND CONTROL DELETE",
    389730: "TEKKEN 7", 4066520: "Trust Your Gut", 3699590: "Well Dweller", 378360: "Ymir",
}

# Title keys that are another store's name for the game (Steam's store now calls it "Overwatch®" too).
TITLE_ALIASES = {"title:overwatch": "Overwatch 2"}


def own_title(key, title):
    return TITLE_ALIASES.get(key) == title or key[6:] == re.sub(r"\s*\((epic|gog|steam)\)$", "", title.lower())


data = json.loads(read("app/Madeira/run-status.json"))
games = data["games"]

# 1. keys name their game
owner = {}
for g in games:
    for k in g["keys"]:
        if k in owner:
            ok(False, f"key {k} is filed under {owner[k]!r} and {g['title']!r}")
        owner.setdefault(k, g["title"])
        if k.startswith("steam:"):
            want = STEAM.get(int(k[6:]))
            if want is None:
                ok(False, f"{k} ({g['title']}): add its Steam store name to STEAM in this check")
            elif want != g["title"]:
                ok(False, f"{k} is {want!r} on Steam, but run-status.json files it under {g['title']!r}")
        elif k.startswith("title:"):
            if not own_title(k, g["title"]):
                ok(False, f"{k} is not the title of {g['title']!r}")
steam_keys = [k for g in games for k in g["keys"] if k.startswith("steam:")]
ok(all(STEAM.get(int(k[6:])) == owner[k] for k in steam_keys),
   f"all {len(steam_keys)} steam keys map to their Steam title")
ok(len(owner) == sum(len(g["keys"]) for g in games), "no key is filed under two games")
ok(all(own_title(k, owner[k]) for k in owner if k.startswith("title:")),
   "every title key is its game's own title")
re_v = next((g for g in games if "steam:1196590" in g["keys"]), None)
ok(re_v is not None and re_v["title"] == "Resident Evil Village"
   and "MADEIRA_WG_64BIT" in json.dumps(re_v), "steam:1196590 = Resident Evil Village, the only game with the WG_64BIT row")
ok(sum("MADEIRA_WG_64BIT" in json.dumps(g) for g in games) == 1, "MADEIRA_WG_64BIT shows under one game only")

# 2. Runs with fixes has lines to show
recs = read("app/Madeira/GameRecommendations.swift")
rec_ids, rec_programs = set(), set()
for m in re.finditer(r"SteamTitle\(appIDs:\s*\[([\d,\s]*)\],\s*folders:[^\n]*\n\s*programs:\s*\[([^\]]*)\]", recs):
    ids = {int(x) for x in re.findall(r"\d+", m.group(1))}
    rec_ids |= ids
    if m.group(2).strip():
        rec_programs |= ids
for m in re.finditer(r"\b\w+AppIDs?\b[^=\n]*=\s*(\[[\d,\s]+\]|\d+)", recs):
    rec_ids |= {int(x) for x in re.findall(r"\d+", m.group(1))}
ok(len(rec_ids) > 50, f"read {len(rec_ids)} Steam ids with a list of their own from GameRecommendations.swift")
for g in games:
    if not any(r["tier"] == "runsWithFixes" for r in g["results"]):
        continue
    hand = g.get("handLines") or []
    for k in g["keys"]:
        if k.startswith("steam:"):
            covered = bool(hand) or int(k[6:]) in rec_ids
            why = "hand lines" if hand else "Madeira's list"
        else:
            # A copy from another store: its program must be in a list, or the lines are by hand.
            ids = [int(x[6:]) for x in g["keys"] if x.startswith("steam:")]
            covered = bool(hand) or any(i in rec_programs for i in ids)
            why = "hand lines" if hand else "a list's program"
        ok(covered, f"{g['title']} ({k}) is Runs with fixes and shows {why if covered else 'NO fix lines'}")
rs = read("app/Madeira/RunStatus.swift")
m = re.search(r"private func fixLines\(_ status: RunStatus\) -> String \{(.*?)\n    \}", rs, re.S)
body = m.group(1) if m else ""
ok('L("None for this game")' in body and re.search(r'status\.tier == \.runsWithFixes \? L\("Not in the app yet[^"]*"\) : L\("None for this game"\)', body),
   'fixLines says "None for this game" only when the tier is not Runs with fixes')
ok('L("Add by hand: %@")' in body and "byHand" in body, 'fixLines shows "Add by hand: <line>"')

# 3. latest comes from the running app
ok("latest:" not in json.dumps(data) and all("retestReason" not in g for g in games), "run-status.json has no baked-in latest: build")
ok(all(g.get("retestBuild") for g in games if g.get("retest")), "every Retest game names the build it was tested on")
ok("static let runningBuild" in rs and "BuildStamp.text" in rs, "runningBuild is read from the app's own build stamp")
ok(re.search(r"latest: %@\). Retest suggested\.\"\),\s*\n\s*status\.game\?\.retestBuild[^\n]*runningBuild\)", rs) is not None,
   "the Retest words fill latest with runningBuild")
ok("retestReason ??" not in rs, "the sheet no longer reads a stored retestReason")

# 4. tap target, Y, VoiceOver, long-press menu
pill = re.search(r"struct RunStatusPill: View \{(.*?)\n\}", rs, re.S).group(1)
ok("Button(action: why)" in pill and ".frame(minWidth: 44, minHeight: 44)\n            .contentShape(Rectangle())" in pill,
   "the pill is a Button with a 44 pt area")
ok('.accessibilityLabel((stopped ? L("Stopped last time") : status.tier.word) + ". " + L("Why this rating"))' in pill,
   'VoiceOver label is "<tier>. Why this rating" ("Stopped last time. Why this rating" after a stop, badge-after-stop)')
ok(".padItem(padID, when: pad, capsule: true, press: why)" in pill, "A on the highlighted pill opens the sheet")
lib = read("app/Madeira/Library.swift")
ok(".padLayerAlt(RunBadge.enabled && entry.desktop != true ? { runWhy = true } : nil)" in lib, "Y on the game page opens the sheet")
# stock-apple-stage3: the same sheet with env.MADEIRA_WHY_PAGE = 0, else a pushed page, both from the page's entry.
ok(".sheet(isPresented: StockApple.whyPage ? .constant(false) : $runWhy) { RunStatusWhySheet(entry: entry) }" in lib
   and ".navigationDestination(isPresented: StockApple.whyPage ? $runWhy : .constant(false)) { RunStatusWhyPage(entry: entry, overArt: homeLook) }" in lib,
   "the sheet (or the stage-3 page) is built from the page's own entry")
ok(lib.count("RunStatusPill(entry: entry") == 3, "all three game-page layouts have the pill")
ok('RunStatusPill(entry: game.entry, padID: "gr-run-status") { RunBadge.autoWhy = game.entry.id; open(game.entry) }' in rs,
   "the iPad header pill opens that game's page and its sheet")
ok("Button { RunBadge.autoWhy = game.entry.id; open(game.entry) } label: {\n                    Label(status.tier.word" in rs,
   "the cover's long-press menu keeps its tier row")
ok("Text(entry.title).font(.headline)" in rs, "the sheet names its game")

# 5. data matches the generator
with tempfile.TemporaryDirectory() as tmp:
    out = os.path.join(tmp, "run-status.json")
    r = subprocess.run([sys.executable, os.path.join(root, "scripts/make-run-status.py"), "--newest", data["newestBuild"],
                        "--core-changed", data["newestBuild"], "--out", out], capture_output=True, text=True)
    same = r.returncode == 0 and json.load(open(out))["games"] == games
    ok(same, "run-status.json matches make-run-status.py output for run-results.txt" + ("" if r.returncode == 0 else ": " + r.stderr.strip()))

# 6. builds rank by build number, whichever way they are named (0.2.N, then "0.3.M (N)"; 0.3.4 is 304)
with tempfile.TemporaryDirectory() as tmp:
    def generate(newest, core, *builds):
        rows, out = os.path.join(tmp, "rows.txt"), os.path.join(tmp, "out.json")
        with open(rows, "w", encoding="utf-8") as f:
            f.write("".join(f"title:g{i} | G{i} | iPhone | runsWell | {b} | Ran | test | - | -\n" for i, b in enumerate(builds)))
        r = subprocess.run([sys.executable, os.path.join(root, "scripts/make-run-status.py"), "--results", rows,
                            "--newest", newest, "--core-changed", core, "--out", out], capture_output=True, text=True)
        return [g["retest"] for g in json.load(open(out))["games"]] if r.returncode == 0 else r.stderr
    names = ("0.2.235", "0.2.236", "0.3.3", "0.3.4 (304)", "304", "0.3.9 (309)", "Wave 5", "public 0.2.0")
    ok(generate("0.3.4 (304)", "0.2.236", *names) == [True, False, False, False, False, False, True, True]
       and generate("304", "0.3.4 (304)", *names) == [True, True, True, False, False, False, True, True],
       "0.2.N, 0.3.M (N) and a bare N rank by build number")
    ok("needs its build number" in str(generate("0.4.0", "304", "304")) and "needs its build number" in str(generate("304", "304", "0.4.0"))
       and generate("0.3.5", "0.3.5", "0.3.4", "0.3.5", "304", "305") == [True, False, True, False]
       and "is build 304" in str(generate("0.3.4 (237)", "304", "304")) and "is build 305" in str(generate("0.3.5 (238)", "304", "304")), "a new name with no build number, or the wrong one, is refused")

# 7. one failed run never replaces a good result (compat-keep-good)
with tempfile.TemporaryDirectory() as tmp:
    def shows(*rows, **more):
        path, out = os.path.join(tmp, "rows.txt"), os.path.join(tmp, "out.json")
        with open(path, "w", encoding="utf-8") as f:
            f.write("".join(f"title:g | G | {r} | - | -\n" for r in rows) + "".join(l + "\n" for l in more.get("lines", ())))
        r = subprocess.run([sys.executable, os.path.join(root, "scripts/make-run-status.py"), "--results", path,
                            "--newest", "315", "--core-changed", "315", "--out", out], capture_output=True, text=True)
        if r.returncode: return r.stderr
        made = json.load(open(out))
        return [x["tier"] for x in made["games"][0]["results"]] + ([made["logsThrough"]] if "logsThrough" in made else [])
    good, bad = "iPhone | runsWell | 0.2.224 | Ran | daily/a", "iPhone | doesntRun | 0.3.4 (304) | Nothing drawn | daily/b"
    line = "confirmed | title:g | iPhone | 0.3.4 (304) | 3 failed starts | library/x"
    ok(shows(good, bad) == ["runsWell"] and shows(good, bad, bad.replace("304", "305").replace("0.3.4", "0.3.5")) == ["runsWell"], "a failed run after a good one is left out")
    ok(shows(good.replace("iPhone", "unknown"), bad) == ["runsWell"], "also when the good one names no device")
    ok(shows(good, bad, lines=[line]) == ["runsWell", "doesntRun"], "it shows once a confirmed line says more runs failed")
    ok(shows(bad) == ["doesntRun"] and shows(good.replace("iPhone", "iPad"), bad) == ["runsWell", "doesntRun"]
       and shows(good, bad.replace("daily/b", "games/x.md")) == ["runsWell", "doesntRun"], "with no good result on that device, or when a person judged it, it shows")
    ok("no failed result" in str(shows(good, lines=[line])) and "lines are" in str(shows(good, lines=["logs-through | soon"]))
       and shows(good, lines=["logs-through | 2026-12-26T14:35Z"]) == ["runsWell", "2026-12-26T14:35Z"], "confirmed and logs-through lines are checked")

print(f"{fails} failed")
sys.exit(1 if fails else 0)

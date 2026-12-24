#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""A cover that arrives is drawn by every card that waits for it (app/Madeira/LibraryCoverCache.swift).

The cache's own load, waiting list, landing and withdraw code and the card's own closures are cut out of the source
and run with small stand-ins for the decoder, the screen and the image type.

A1  a not-downloaded Steam game's card asks for the "|spot" variant, but a landed cover is announced by the game's
    key: the card never drew it and stayed blank until it was scrolled away and back.
A2  a card that goes away takes its request back, also when the page opened over it waits for the same cover: the
    page kept an empty frame.
off env.MADEIRA_HUNT_COVER_LAND = 0 behaves as before.
"""
from pathlib import Path
import re, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'app/Madeira/LibraryCoverCache.swift').read_text(encoding='utf-8')


def block(text, header, optional=False):
    if optional and header not in text:
        return ''
    start = text.index(header)
    brace = text.index('{', start)
    end, depth = brace + 1, 1
    while depth:
        depth += (text[end] == '{') - (text[end] == '}')
        end += 1
    return text[start:end] + '\n'


view = source[source.index('struct LibraryCachedArtwork: View {'):]
view = view[:view.index('\n}\n')]


def closure(name):
    """The real body of one of the card's modifiers."""
    at = view.index(name)
    text = block(view[at:], name)
    body = text[text.index('{') + 1:text.rindex('}')]
    return re.sub(r'^\s*(_, _|_, now|key) in ', '', body)


parts = ''.join(block(source, h) for h in [
    '    struct Source: Hashable {', '    private enum Lane {', '    @MainActor private final class Job {',
    '    func image(for source: Source', '    func bestResident(', '    func withdraw(',
    '    private func load(', '    private func promote(', '    private func cancel(_ job: Job)',
    '    private func landed(', '    private func store(', '    private func dropResident(', '    private func name(',
    '    private func notify(', '    private func flush()'])
if '    func watch(_ key' in source:
    parts += '    private var watching: [String: Int] = [:]\n' + block(source, '    func watch(_ key')
card = block(view, '    private func refresh(').replace('private func', 'func')
card += block(view, '    private func lands(', True) + block(view, '    private func watch(', True)

swift = '''import Foundation
struct UIImage { var name: String; var scale: Double = 1; var size: (width: Double, height: Double) = (1, 1) }
enum MadeiraConfig { static func flag(_ name: String, fallback: Bool = true) -> Bool {
    ProcessInfo.processInfo.environment[name].map { $0 != "0" } ?? fallback } }
final class URLSessionDataTask { var priority: Float = 0; func cancel() {} }
final class Updates { var cards: [(String) -> Void] = []; func send(_ key: String) { for card in cards { card(key) } } }
final class Batches { func send(_ keys: Set<String>) {} }
enum LibraryGridNextFrame { static func run(_ action: @escaping @Sendable () -> Void) { action() } }
''' + block(source, 'enum CoverLand {', True) + '''
@MainActor final class LibraryCoverCache {
    static let shared = LibraryCoverCache()
    let updates = Updates(), batches = Batches()
    private final class Box { let image: UIImage; init(_ image: UIImage) { self.image = image } }
    private let memory = NSCache<NSString, Box>()
    private var sizes: [String: Set<Int>] = [:], inFlight: Set<String> = [], failed: [String: Date] = [:]
    private var loading: [String: Job] = [:], origin: [String: String] = [:], landedKeys = Set<String>(), flushScheduled = false
    private var waiting: [String: [(Source, Int, Operation.QueuePriority)]] = [:]
    private var netPending: [Job] = []
    static let retryAfter = 60.0
    static func bucket(_ pixels: Int) -> Int { pixels }
    func keepAtLeast(cards: Int, pixelWidth: Int) {}
    private func reconsider(_ source: Source) {}
    private func releaseSlot(_ job: Job) {}
    private func enqueue(_ job: Job) { started.append(job) }
    // The decoder's queue: a load waits here until the test lets it land.
    private var started: [Job] = []
    func landAll() { while !started.isEmpty { let job = started.removeFirst()
        if !job.cancelled { landed(job, image: UIImage(name: job.source.variant), from: "a") } } }
''' + parts + '''}
@MainActor final class Card {
    let source: LibraryCoverCache.Source?
    var image: UIImage?, shownKey: String?, watched: String?
    let pixels = 480
    init(_ source: LibraryCoverCache.Source?) { self.source = source
        LibraryCoverCache.shared.updates.cards.append { key in MainActor.assumeIsolated { self.landed(key) } } }
    func appear() { ''' + closure('.onAppear {') + ''' }
    func disappear() { ''' + closure('.onDisappear {') + ''' }
    func landed(_ key: String) { ''' + closure('.onReceive(LibraryCoverCache.shared.updates) {') + ''' }
''' + card + '''}
func art(_ key: String, spot: Bool = false) -> LibraryCoverCache.Source {
    var source = LibraryCoverCache.Source(key: key, urls: [URL(string: "https://example.invalid/a.jpg")!]); source.spot = spot; return source }
func say(_ name: String, _ ok: Bool) { print("\\(ok ? "PASS" : "FAIL") \\(name)") }

@MainActor func run() {
let cache = LibraryCoverCache.shared
let missing = Card(art("steam-10", spot: true)); missing.appear(); cache.landAll()
say("A1 not-downloaded game's cover is drawn when it lands", missing.image?.name == "steam-10|spot")
let plain = Card(art("steam-11")); plain.appear(); cache.landAll()
say("   a plain cover still is", plain.image?.name == "steam-11")

let card = Card(art("steam-20")), page = Card(art("steam-20"))
card.appear(); page.appear(); card.disappear(); cache.landAll()
say("A2 the page over the card gets the cover", page.image?.name == "steam-20")
let left = Card(art("steam-30")); left.appear(); left.disappear(); cache.landAll()
say("   a card scrolled away with no other view still withdraws", left.image == nil && cache.image(for: art("steam-30"), pixelWidth: 480) == nil)
}
MainActor.assumeIsolated { run() }
'''

failed = False
with tempfile.TemporaryDirectory(prefix='hunt-cover-land-') as folder:
    main, program = Path(folder) / 'main.swift', Path(folder) / 'run'
    main.write_text(swift, encoding='utf-8')
    subprocess.run(['swiftc', '-swift-version', '5', '-suppress-warnings', str(main), '-o', str(program)], check=True)
    out = subprocess.run([str(program)], check=True, capture_output=True, text=True).stdout
    print(out, end='')
    failed = 'FAIL' in out
    off = subprocess.run([str(program)], check=True, capture_output=True, text=True, env={'MADEIRA_HUNT_COVER_LAND': '0'}).stdout
    same = off.count('FAIL A1') == 1 and off.count('FAIL A2') == 1 and off.count('PASS') == 2
    print(('PASS' if same else 'FAIL') + ' off: the switch brings the old behaviour back')
    failed |= not same
print('FAIL' if failed else 'PASS')
sys.exit(1 if failed else 0)

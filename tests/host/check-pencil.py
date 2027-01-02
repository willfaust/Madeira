#!/usr/bin/env python3
"""The Apple Pencil's action names and touch rules (app/Madeira/ContentView.swift), compiled with swiftc."""
from pathlib import Path
import importlib.util, os, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'app/Madeira/ContentView.swift').read_text()
pure = src.split('// MARK: - Pure Pencil rules', 1)[1].split('// MARK: - The game view', 1)[0]
hooks = (root / 'app/Madeira/SavesAndShortcuts.swift').read_text()
keys = 'private static let keyCodes' + hooks.split('private static let keyCodes', 1)[1].split('/// key <name>', 1)[0]
spec = importlib.util.spec_from_file_location('gen', root / 'build/tools/gen-config-catalog.py')
gen = importlib.util.module_from_spec(spec); spec.loader.exec_module(gen)
catalog = (root / 'app/Madeira/ConfigCatalog.generated.swift').read_text()
for key in ('pencil-press', 'pencil-long-press', 'pencil-squeeze'):
    assert f'key: "{key}"' in catalog, key
names = ', '.join(f'"{v}"' for v, _ in gen.PENCIL_ACTIONS)
stub = '''
enum ControlAction: Equatable { case mouseLeft, mouseRight, mouseMiddle, scrollUp, scrollDown, keyboardToggle, key(Int32) }
enum Keys { %s }
''' % keys
tests = '''
func parse(_ s: String?) -> PencilAction? { PencilAction(s, key: Keys.vk) }
for name in [%s] { precondition(parse(name) != nil, "every choice in the settings is understood: \\(name)") }
precondition(parse(nil) == nil && parse("") == nil && parse("nonsense") == nil, "anything else is the default")
precondition(parse("left") == .input(.key(0x25)) && parse("mouse-left") == .input(.mouseLeft) && parse("E") == .input(.key(0x45)))

let a = CGPoint(x: 100, y: 100), near = CGPoint(x: 105, y: 100), far = CGPoint(x: 140, y: 100)
var c = PencilContact(hasLong: false)
precondition(c.began(at: a) == [.move(a), .press], "the button goes down at once, at the tip")
precondition(c.moved(to: near) == [.move(near)], "a drag has no slop")
precondition(c.heldStill() == [] && c.ended(at: far) == [.move(far), .release], "let go where the tip lifted")

c = PencilContact(hasLong: true)
precondition(c.began(at: a) == [.move(a)] && c.moved(to: near) == [])
precondition(c.moved(to: far) == [.press, .move(far)], "a drag starts where the tip came down")
precondition(c.heldStill() == [] && c.ended(at: far) == [.move(far), .release], "no long press during a drag")

c = PencilContact(hasLong: true); _ = c.began(at: a)
precondition(c.heldStill() == [.longPress] && c.moved(to: far) == [.move(far)] && c.ended(at: far) == [.move(far), .longRelease])
c = PencilContact(hasLong: true); _ = c.began(at: a)
precondition(c.ended(at: a) == [.press, .release], "a tap")

c = PencilContact(hasLong: true); _ = c.began(at: a); precondition(c.cancelled() == [], "taken away before anything was pressed")
c = PencilContact(hasLong: false); _ = c.began(at: a); precondition(c.cancelled() == [.release] && c.cancelled() == [], "released once")
c = PencilContact(hasLong: true); _ = c.began(at: a); _ = c.heldStill(); precondition(c.cancelled() == [.longRelease])
print("PASS: Apple Pencil actions and touches")
''' % names
with tempfile.TemporaryDirectory(prefix='madeira-pencil-') as tmp:
    main, exe = Path(tmp) / 'main.swift', Path(tmp) / 'check'
    main.write_text('import Foundation\n' + stub + pure + tests)
    subprocess.run([os.environ.get('SWIFTC', 'swiftc'), str(main), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)

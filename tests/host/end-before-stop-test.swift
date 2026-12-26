// Host test for end-before-stop (LogTrail.childEndedFirst): a game that ended with an error before the player tapped Quit game
// or Stop counts as a stop by itself. Report rows are in madeira_child_report's format (process_ios.c). Built by check-end-before-stop.py.
import Foundation
let G = "C:\\Program Files (x86)\\Steam\\steamapps\\common\\"
let dock = "E\t0\t0\t3.0\t20.0\tC:\\Program Files (x86)\\Steam\\dockhost.exe\nR\t0\t30.0\tC:\\windows\\system32\\explorer.exe\n"
var bad = 0
func check(_ what: String, _ report: String, _ folder: String, tapAgo: Double, _ want: String?) {
    let got = T.childEndedFirst(report: dock + report, windowsPath: G + folder, within: 60, tapAgo: tapAgo)
    let text = got.map { "\($0.name) \($0.ago)" }
    print((text == want ? "ok   " : "FAIL ") + what + " -> " + (text ?? "nil")); if text != want { bad += 1 }
}
let control = "E\t0\tc000001d\t12.0\t0.5\t" + G + "CONTROL Resonant Demo\\CONTROLResonant.exe\n"
check("CONTROL Resonant Demo, 306: crashed after 0.5 s, Stop tapped later", control, "CONTROL Resonant Demo", tapAgo: 1, "controlresonant.exe 12.0")
let meccha = "E\t0\t2329\t9.0\t8.9\t" + G + "MECCHA CHAMELEON\\PenguinHotel.exe\n"
check("MECCHA CHAMELEON, 236: exit 9001, then Quit game", meccha, "MECCHA CHAMELEON", tapAgo: 2, "penguinhotel.exe 9.0")
check("the game ends because of Quit game", "E\t0\tc0000409\t1.0\t300\t" + G + "Spider\\Spider-Man.exe\n", "Spider", tapAgo: 2, nil)
check("a first program failed, the game itself still ran at the tap",
      "E\t0\tffffffff\t50.0\t0.4\t" + G + "CP\\pre.exe\nR\t0\t49\t" + G + "CP\\bin\\game.exe\n", "CP", tapAgo: 1, nil)
check("the same, the game ended with 0 after the tap",
      "E\t0\tffffffff\t50.0\t0.4\t" + G + "CP\\pre.exe\nE\t0\t0\t0.5\t49\t" + G + "CP\\bin\\game.exe\n", "CP", tapAgo: 1, nil)
check("the game crashed under a launcher that runs on",
      "R\t0\t60\t" + G + "CP\\REDprelauncher.exe\nE\t0\tc0000005\t30.0\t5.0\t" + G + "CP\\bin\\game.exe\n", "CP", tapAgo: 1, "game.exe 30.0")
check("the game runs from another folder (EA app)", "E\t0\t1\t50.0\t2\t" + G + "NFS\\start.exe\nR\t0\t40\tC:\\Program Files\\EA Games\\NFS\\nfs.exe\n",
      "NFS", tapAgo: 1, nil)
check("a normal quit", "E\t0\t0\t1.0\t300\t" + G + "NFS\\nfs.exe\n", "NFS", tapAgo: 2, nil)
check("an earlier run's crash", "E\t0\tc0000005\t400.0\t9.0\t" + G + "NFS\\nfs.exe\n", "NFS", tapAgo: 1, nil)
exit(bad == 0 ? 0 : 1)

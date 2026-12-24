// The size of the display that an app gets for the VM's window (mac/Desk.swift).
import CoreGraphics
import Darwin

@main enum DeskTest {
    static func main() {
        var failed = false
        func expect(_ what: String, _ size: CGSize, _ density: UInt32, _ wanted: CGSize) {
            let got = Desk.fitting(size, density)
            print(got == wanted ? "ok   \(what)" : "FAIL \(what): wanted \(wanted), got \(got)")
            if got != wanted { failed = true }
        }
        expect("a window on a 6K screen at scale 1 keeps its size", CGSize(width: 6016, height: 3384), 1, CGSize(width: 6016, height: 3384))
        expect("the same window at scale 2 too", CGSize(width: 3008, height: 1692), 2, CGSize(width: 3008, height: 1692))
        expect("no display has more than 7678 x 4800 pixels at scale 1", CGSize(width: 9000, height: 5000), 1, CGSize(width: 7678, height: 4800))
        expect("nor at scale 2", CGSize(width: 4500, height: 2500), 2, CGSize(width: 3839, height: 2400))
        exit(failed ? 1 : 0)
    }
}

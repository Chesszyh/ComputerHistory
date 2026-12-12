import CoreGraphics

struct WindowCandidate {
    let id: CGWindowID
    let pid: Int32?
    let layer: Int
    let frame: CGRect
    let title: String?

    static func validFrame(_ frame: CGRect) -> Bool {
        frame.size.width > 0 && frame.size.height > 0
            && [frame.minX, frame.minY, frame.maxX, frame.maxY].allSatisfy(\.isFinite)
    }

    static func match(in candidates: [Self], pid: Int32, windowID: UInt32? = nil,
                      frame: CGRect?, title: () -> String?) -> UInt32? {
        let eligible = candidates.filter { $0.pid == pid && $0.layer == 0 && $0.id > 0 && validFrame($0.frame) }
        if let windowID { return eligible.first { $0.id == windowID }?.id }
        guard let frame, validFrame(frame) else { return nil }
        // AX and the window server can round frame edges differently across displays.
        let matches = eligible.filter {
            abs($0.frame.minX - frame.minX) <= 2 && abs($0.frame.minY - frame.minY) <= 2
                && abs($0.frame.maxX - frame.maxX) <= 2 && abs($0.frame.maxY - frame.maxY) <= 2
        }
        if matches.count == 1 { return matches[0].id }
        guard matches.count > 1, let title = title(), !title.isEmpty else { return nil }
        let titled = matches.filter { $0.title == title }
        return titled.count == 1 ? titled[0].id : nil
    }
}

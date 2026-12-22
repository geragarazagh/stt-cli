// Which recording a cancel key stops when more than one app records at once (STT's dictation and Pixlift's screen
// recording both cancel on ⌘Esc): the one started last; the next press, the one before. The same file is in STT
// (mac/order.swift) and Pixlift (order.swift), windowed and CLI editions alike; another recording app joins by copying it.
//
// Each app says on a distributed notification (Foundation's public channel between processes; no file, nothing left
// behind) when its recording starts, with the start time and the cancel key it listens to, and when it ends. Nothing
// is asked at launch: a recording made before an app ran is always older than that app's own. A press is acted on
// only by the recording whose cancel key it is and which started last among the live ones with that key; the rest let
// it pass (STT's event tap hands it on) or ignore it (Pixlift's Carbon key). With one app installed nothing is heard
// from another, and every press is its own, as before.

import Foundation
import Darwin

final class RecordingOrder: @unchecked Sendable {   // `mine` and `others` guarded by `lock`: STT reads them on its tap thread
    static let shared = RecordingOrder()

    private struct Entry: Equatable { var started: Double; var key: Int; var mods: Int }
    private static let changed = Notification.Name("com.geragaraza.recording.changed")
    private let lock = NSLock()
    private var mine: Entry?
    private var others: [Int32: Entry] = [:]   // by process id
    private var listening = false
    private var observers: [NSObjectProtocol] = []   // kept for the app's life, as the shared instance is
    private let pid = ProcessInfo.processInfo.processIdentifier

    /// Starts hearing the other apps. Once, at launch.
    func listen() {
        lock.lock()
        let first = !listening
        listening = true
        lock.unlock()
        guard first else { return }
        let c = DistributedNotificationCenter.default()
        let o = c.addObserver(forName: Self.changed, object: nil, queue: .main) { [weak self] n in self?.heard(n) }
        lock.lock()
        observers = [o]
        lock.unlock()
    }

    /// This app's recording runs, cancelled by key + mods (Carbon key code and modifiers), or has ended (nil). Called
    /// again during the same recording (the cancel key changed), it keeps the start time.
    func set(cancelKey: (key: Int, mods: Int)?) {
        lock.lock()
        let old = mine
        if let k = cancelKey {
            mine = Entry(started: old?.started ?? Date().timeIntervalSince1970, key: k.key, mods: k.mods)
        } else {
            mine = nil
        }
        let new = mine
        lock.unlock()
        if new != old { announce(new) }
    }

    /// Whether a press of key + mods is this app's to act on: no live recording of another app with the same cancel key
    /// started after this app's own. Safe on any thread.
    func isLatest(key: Int, mods: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let m = mine else { return true }
        for (p, e) in others where e.key == key && e.mods == mods && (e.started, p) > (m.started, pid) {
            // An app that crashed while recording never said it ended: a dead process does not count.
            if kill(p, 0) == 0 || errno == EPERM { return false }
            others[p] = nil
        }
        return true
    }

    private func announce(_ e: Entry?) {
        let info: [String: Any] = e.map { ["started": $0.started, "key": $0.key, "mods": $0.mods] } ?? ["started": 0.0]
        DistributedNotificationCenter.default().postNotificationName(Self.changed, object: String(pid), userInfo: info, deliverImmediately: true)
    }

    private func heard(_ n: Notification) {
        guard let s = n.object as? String, let p = Int32(s), p > 1, p != pid else { return }   // 0 and 1 are never a recording app, and always alive
        let i = n.userInfo
        lock.lock()
        if let started = (i?["started"] as? NSNumber)?.doubleValue, started > 0,
           started < Date().timeIntervalSince1970 + 2,   // a start to come would own the cancel key for ever
           let key = (i?["key"] as? NSNumber)?.intValue, let mods = (i?["mods"] as? NSNumber)?.intValue {
            others[p] = Entry(started: started, key: key, mods: mods)
        } else {
            others[p] = nil
        }
        lock.unlock()
    }
}

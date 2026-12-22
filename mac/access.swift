// access.swift: Accessibility allowed while the app runs (Retyper's file, 2026-12-22, without its window).
// - Taken away: entry.swift, watchTrust.
// - Given: on macOS 27 a running process keeps the answer it got first, AXIsProcessTrusted stays false after the grant, and
//   only a process started later sees it (measured on 27.2, 2026-11-15). After it was taken away and given back the process
//   may say yes and still get no tap (27.2, 2026-12-22). So what counts is whether the tap is on; while it is off a fresh copy
//   of the app is asked (--has-access), and once it says yes this one starts itself again.

import AppKit
import ApplicationServices

@MainActor final class Access {
    static let shared = Access()
    static let changed = Notification.Name("com.apple.accessibility.api")
    private var asking = false
    private var until = Date.distantPast
    static let restarted = "restartedForAccess"   // when; taken away once the keys are heard
    var needed: () -> Bool = { true }   // the tap is off

    /// Something says that the permission changed: looked at for a minute, since the answer may lag behind the news.
    func changedNow() { until = max(until, Date().addingTimeInterval(60)) }

    /// macOS's own question, which leads to Privacy & Security; asked again whenever the window is opened without the grant.
    func ask() {
        guard !AXIsProcessTrusted() else { return }
        until = Date().addingTimeInterval(600)
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    /// Looks whether it was allowed meanwhile: for ten minutes after the question and a minute after any news. Not twice in ten minutes: should a fresh copy and a restarted one ever disagree, this would
    /// start itself again for good.
    func look() {
        guard !asking, needed(), Date() < until,
              Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: Self.restarted) > 600, let exe = Bundle.main.executableURL else { return }
        asking = true
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = exe; p.arguments = ["--has-access"]; p.environment = [:]
            let yes = (try? p.run()) != nil && { p.waitUntilExit(); return p.terminationStatus == 0 }()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.asking = false
                    if yes && self.needed() { self.restart() }
                }
            }
        }
    }

    // `open` waits for this process to be gone: two copies would both hold the keys.
    private func restart() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while /bin/kill -0 $0 2>/dev/null; do /bin/sleep 0.1; done; exec /usr/bin/open -g \"$@\"", "\(getpid())", Bundle.main.bundlePath]
            + ["--args", "--background"]
        p.environment = [:]
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.restarted)
        guard (try? p.run()) != nil else { return }
        NSApp.terminate(nil)
    }
}

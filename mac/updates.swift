// Updates through Sparkle (sparkle-project.org), silent: the CLI edition has no window to ask in, so a found update is
// downloaded and installed by itself and STT restarts from the new bundle. Nothing is ever shown.
//
// - Once a day the app reads the feed named in Info.plist (SUFeedURL): appcast.xml attached to the newest GitHub
//   release of stt-cli. Nothing about the Mac is sent. SUAutomaticallyUpdate and SUAllowsAutomaticUpdates are on in
//   Info.plist (never written to the settings, which the windowed STT shares through the same bundle id), so Sparkle
//   downloads a found update in the background and offers it through updater(_:willInstallUpdateOnQuit:...), where it
//   is installed at once rather than at a quit that a background app never sees.
// - The user driver is Sparkle's interface, implemented here as no interface: every question is answered «install»,
//   every notice is dropped, except that a check asked by `stt-cli update` sends its steps back to the command.
// - The feed and the disk image are signed with an EdDSA key (SUPublicEDKey), and Sparkle checks that the new app
//   carries the same Developer ID signature, so a changed file on the way is refused.
// - STT restarts only when idle: a found update waits while a recording, a recognition, a model download or a model
//   load runs (checked every 5 s), since a restart then would lose the person's words.
// - Nothing is left behind: URLSessionConfiguration.default is swapped for the ephemeral one before Sparkle starts
//   (Sparkle's default keeps ~/Library/Caches/<id> and HTTPStorages/<id>), and its emptied working folders go at the
//   next launch (the windowed STT's updates.swift, where this was measured).

import AppKit
import Sparkle

extension URLSessionConfiguration {
    @objc fileprivate class func memoryOnly() -> URLSessionConfiguration { .ephemeral }
}

@MainActor final class Updates: NSObject, SPUUpdaterDelegate, SPUUserDriver {
    static let shared = Updates()
    private var updater: SPUUpdater!
    private var asked = false   // the running check was asked by stt-cli update, which waits for its replies
    private var found: String?  // the version that check found
    private var idle: () -> Bool = { true }

    func start(idle: @escaping () -> Bool) {
        self.idle = idle
        let c: AnyClass = URLSessionConfiguration.self
        if let a = class_getClassMethod(c, NSSelectorFromString("defaultSessionConfiguration")),
           let b = class_getClassMethod(c, #selector(URLSessionConfiguration.memoryOnly)) { method_exchangeImplementations(a, b) }
        Self.removeEmptyLeftovers()
        // «Skip This Version» of the windowed STT lies in the settings both editions share, and their numbers differ: a version
        // skipped there would silence every update here up to that number.
        for k in ["SUSkippedVersion", "SUSkippedMajorVersion", "SUSkippedMajorSubreleaseVersion"] { UserDefaults.standard.removeObject(forKey: k) }
        updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        do { try updater.start() } catch { updater = nil; FileHandle.standardError.write(Data("STT: updates off: \(error)\n".utf8)) }
        DistributedNotificationCenter.default().addObserver(forName: sttUpdateRequest, object: nil, queue: .main) { [weak self] n in
            guard let id = n.userInfo?["id"] as? String, !id.isEmpty else { return }   // an anonymous request is not answered
            MainActor.assumeIsolated { self?.checkAsked(id) }
        }
    }

    private static func removeEmptyLeftovers() {
        let fm = FileManager.default
        guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first, let id = Bundle.main.bundleIdentifier else { return }
        let mine = caches.appendingPathComponent(id), sparkle = mine.appendingPathComponent("org.sparkle-project.Sparkle")
        let files = (fm.enumerator(at: sparkle, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL] ?? [])
            .contains { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        if !files { try? fm.removeItem(at: sparkle) }
        if (try? fm.contentsOfDirectory(atPath: mine.path))?.isEmpty == true { try? fm.removeItem(at: mine) }
    }

    // stt-cli repeats its request until it hears a reply; the repeats carry the same id and are one request. Every reply
    // carries the id of the request it answers, so a command hears only its own (two at once, or a stray poster).
    private var lastRequest: String?
    private var askedID: String?

    private func checkAsked(_ id: String) {
        guard id != lastRequest else { return }
        lastRequest = id
        // Refused with its own id: the command whose check is running goes on hearing its replies.
        guard updater != nil else { return post("Updates are off (Sparkle did not start).", "error", id) }
        guard updater.canCheckForUpdates else { return post("An update is already being checked or installed; try again in a minute.", "error", id) }
        asked = true
        askedID = id
        updater.checkForUpdates()
    }

    // state: progress (more follows), current, installing, error.
    private func reply(_ message: String, _ state: String, version: String? = nil) {
        guard asked, let id = askedID else { return }
        if state != "progress" && state != "installing" { asked = false }
        post(message, state, id, version: version)
    }

    private func post(_ message: String, _ state: String, _ id: String, version: String? = nil) {
        var info: [String: String] = ["message": message, "state": state, "id": id]
        if let version { info["version"] = version }
        DistributedNotificationCenter.default().postNotificationName(sttUpdateReply, object: nil, userInfo: info, deliverImmediately: true)
    }

    // MARK: SPUUpdaterDelegate

    // A silently downloaded update would wait for the app to quit; a background app never quits, so it goes in now.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let install = immediateInstallHandler
        MainActor.assumeIsolated { whenIdle(install) }
        return true
    }

    // Not in the middle of a dictation: the install quits STT.
    private func whenIdle(_ install: @escaping () -> Void) {
        if idle() { install(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            MainActor.assumeIsolated { self?.whenIdle(install) }
        }
    }

    // MARK: SPUUserDriver: no interface

    nonisolated func show(_ request: SPUUpdatePermissionRequest) async -> SUUpdatePermissionResponse {
        SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false)
    }

    nonisolated func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        MainActor.assumeIsolated { reply("Checking for updates…", "progress") }
    }

    nonisolated func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState) async -> SPUUserUpdateChoice {
        if appcastItem.isInformationOnlyUpdate {
            await MainActor.run { reply("STT \(appcastItem.displayVersionString) is only described, not downloadable.", "error") }
            return .dismiss
        }
        await MainActor.run {
            found = appcastItem.displayVersionString
            reply("Found STT \(appcastItem.displayVersionString); downloading…", "progress")
        }
        return .install
    }

    nonisolated func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    nonisolated func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    nonisolated func showUpdateNotFoundWithError(_ error: any Error) async {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        // Sparkle also comes here when there is a newer one this Mac cannot run; its raw value: systemIsTooOld is 3.
        let tooOld = ((error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)?.intValue == 3
        await MainActor.run { reply(tooOld ? "A newer STT needs a newer macOS; STT \(current) is the last for this one." : "STT \(current) is the newest version.", "current") }
    }

    nonisolated func showUpdaterError(_ error: any Error) async {
        await MainActor.run { reply("Update failed: \(error.localizedDescription)", "error") }
    }

    nonisolated func showDownloadInitiated(cancellation: @escaping () -> Void) {}
    nonisolated func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    nonisolated func showDownloadDidReceiveData(ofLength length: UInt64) {}
    nonisolated func showDownloadDidStartExtractingUpdate() {}
    nonisolated func showExtractionReceivedProgress(_ progress: Double) {}

    nonisolated func showReadyToInstallAndRelaunch() async -> SPUUserUpdateChoice {
        await MainActor.run { reply("Installing STT \(found ?? "update"); it restarts by itself.", "installing", version: found ?? "new") }
        // Asked for by stt-cli update, still not in the middle of a dictation.
        while !(await MainActor.run { idle() }) { try? await Task.sleep(nanoseconds: 5_000_000_000) }
        return .install
    }

    nonisolated func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {}
    nonisolated func showUpdateInstalledAndRelaunched(_ relaunched: Bool) async {}
    nonisolated func showUpdateInFocus() {}
    nonisolated func dismissUpdateInstallation() {}
}

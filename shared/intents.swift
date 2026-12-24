// Shortcuts actions: Record, Start Recording, Stop Recording, Transcribe File, Get Last Dictation.
// - Record is a press of STT's key: it starts a recording, or stops the one going and gives its text.
// - Start and Stop act exactly as the app's key does: the same recording, paste and clipboard, the same switches. Stop
//   also hands the text to the shortcut, so it can go on to other actions.
// - Transcribe File gives the shortcut the file's text and nothing else: no .txt beside it (a shortcut's file is often a
//   copy with no folder of its own) and no clipboard; the shortcut decides where the text goes.
// - The app behind them is whatever sets `host` at launch.
// - Shortcuts finds these through Metadata.appintents, which `build` makes with Xcode's
//   appintentsmetadataprocessor from the compiler's constant values (what Xcode does for an app; swiftc alone leaves the
//   actions invisible).

import AppIntents
import Foundation

// What the actions need from the app. nil from start: recording.
@MainActor protocol RecordingHost: AnyObject {
    func startFromOutside() -> LocalizedStringResource?
    func stopFromOutside() async -> String
    var isRecording: Bool { get }
    var isStopping: Bool { get }
    var isMakingText: Bool { get }
    var lastLost: Bool { get }
    func transcribeForShortcut(_ url: URL) async -> Result<String, Error>
}

@MainActor weak var host: RecordingHost?

struct STTError: Error, CustomLocalizedStringResourceConvertible {
    let localizedStringResource: LocalizedStringResource
}

struct Record: AppIntent {
    static let title: LocalizedStringResource = "Record"
    static let description = IntentDescription("Starts a recording, or stops it and gives its text, as a press of the key of STT does.")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let app = host else { throw STTError(localizedStringResource: "STT is not ready yet.") }
        if app.isRecording {
            return .result(value: await app.stopFromOutside())
        }
        if let problem = app.startFromOutside() { throw STTError(localizedStringResource: problem) }
        return .result(value: "")
    }
}

struct StartRecording: AppIntent {
    static let title: LocalizedStringResource = "Start Recording"
    static let description = IntentDescription("Starts a recording, as the key of STT does.")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult {
        guard let app = host else { throw STTError(localizedStringResource: "STT is not ready yet.") }
        // The third of a second in which the recording before this one ends: it was answered as if this one had begun.
        while app.isStopping { try await Task.sleep(nanoseconds: 50_000_000) }
        if let problem = app.startFromOutside() { throw STTError(localizedStringResource: problem) }
        return .result()
    }
}

struct StopRecording: AppIntent {
    static let title: LocalizedStringResource = "Stop Recording"
    static let description = IntentDescription("Stops the recording and gives its text, which is also pasted as by the key of STT.")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let app = host else { return .result(value: "") }
        return .result(value: await app.stopFromOutside())
    }
}

// The way back to a text that landed in the wrong window or whose place on the clipboard was taken; with a key of its own in
// Shortcuts it needs no setting here.
struct LastDictation: AppIntent {
    static let title: LocalizedStringResource = "Get Last Dictation"
    static let description = IntentDescription("Gives the text of the newest dictation in the history.")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        // The text still being made is the newest: the one before it was given in its place.
        while host?.isMakingText == true { try await Task.sleep(nanoseconds: 100_000_000) }
        if host?.lastLost == true { throw STTError(localizedStringResource: "The text of the last dictation is not in the history.") }
        return .result(value: History.shared.all().first { !($0.text ?? "").isEmpty }?.text ?? "")
    }
}

struct TranscribeFile: AppIntent {
    static let title: LocalizedStringResource = "Transcribe File"
    static let description = IntentDescription("Turns speech in an audio or video file into text.")
    static let openAppWhenRun = false

    @Parameter(title: "File", supportedTypeIdentifiers: ["public.audio", "public.movie"])
    var file: IntentFile

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let app = host else { throw STTError(localizedStringResource: "STT is not ready yet.") }
        // AVFoundation reads from a file, and the shortcut's file may exist only as data: a copy in the app's temporary
        // folder, under the file's own extension (the reader goes by it), removed straight after.
        // Letters and digits only: the name comes from wherever the shortcut got the file (security pass 2026-11-10).
        let given = file.fileURL?.pathExtension ?? file.filename.split(separator: ".").last.map(String.init) ?? ""
        let ext = given.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) && (1...8).contains(given.count) ? given : "m4a"
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        let file = file
        do { try await Task.detached { try file.data.write(to: copy) }.value }   // not on the main thread: a film is gigabytes, and the key waited
        catch { throw STTError(localizedStringResource: "\(error.localizedDescription)") }
        defer { try? FileManager.default.removeItem(at: copy) }
        switch await app.transcribeForShortcut(copy) {
        case .success(let text): return .result(value: text)
        case .failure(Failure.noSound): throw STTError(localizedStringResource: "Can’t read sound from this file")
        case .failure(Failure.noModel): throw STTError(localizedStringResource: "No model chosen")
        case .failure(let error): throw STTError(localizedStringResource: "\(error.localizedDescription)")
        }
    }
}

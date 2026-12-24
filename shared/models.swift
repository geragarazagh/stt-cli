// Models offered, where they are kept, the window's words (L), and reading sound out of a file.

import AVFoundation
import Foundation

// The interface is in English only (2026-11-15; ru and uk from 2026-11-08 to then): L() returns its English key.
// Wording of macOS's own terms (Open at Login, Quit, Privacy & Security) is copied from its .loctable files.
func L(_ s: String) -> String { NSLocalizedString(s, comment: "") }

struct ASRModel {
    let id: String, title: String, languages: [String], file: String, revision: String, sha256: String, size: Int64
    // Offered no longer, but whoever has the file goes on using it: it stays in the list while it is on the Mac.
    var old = false
    // A revision that is a whole address is where the file lies when handy-computer has no conversion of the model.
    var url: URL { URL(string: revision.hasPrefix("https://") ? revision : "https://huggingface.co/handy-computer/\(id)-gguf/resolve/\(revision)/\(file)")! }
    var path: URL { modelsFolder.appendingPathComponent(file) }
    var isHere: Bool { FileManager.default.fileExists(atPath: path.path) }
}

func sizeText(_ bytes: Int64) -> String {
    (bytes / 1_000_000).formatted(.number.locale(Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en"))) + " " + L("MB")
}

// The best model of each maker for dictation, named in plain words, biggest first: what a person
// sees is the name, the size and whether it is here. Language codes are the models' own general.languages.
var models: [ASRModel] { allModels.filter { !$0.old || $0.isHere } }

private let whisperLanguages = "af am ar as az ba be bg bn bo br bs ca cs cy da de el en es et eu fa fi fo fr gl gu haw ha he hi hr ht hu hy id is it ja jw ka kk km kn ko la lb ln lo lt lv mg mi mk ml mn mr ms mt my ne nl nn no oc pa pl ps pt ro ru sa sd si sk sl sn so sq sr su sv sw ta te tg th tk tl tr tt uk ur uz vi yi yo yue zh".split(separator: " ").map(String.init)

let allModels: [ASRModel] = [
    // OpenAI's large-v3-turbo trained further by TheStage AI: the same size and speed, and on the author's 202 dictations 12 to 16 %
    // fewer wrong words by two independent references (2026-12-22). Converted from their checkpoint of 2026-11-19 with
    // transcribe.cpp's own tools, Q8_0, as handy-computer does.
    ASRModel(id: "thewhisper-large-v3-turbo", title: "TheWhisper",
             languages: whisperLanguages,
             file: "thewhisper-large-v3-turbo-1119-Q8_0.gguf",
             revision: "https://github.com/geragarazagh/stt/releases/download/models/thewhisper-large-v3-turbo-1119-Q8_0.gguf",
             sha256: "d0dff8e4b79276027fc4aa1336c10c83b416ab476d5567e48c2343e6da82af69", size: 886385120),
    ASRModel(id: "whisper-large-v3-turbo", title: "Whisper",
             languages: whisperLanguages,
             file: "whisper-large-v3-turbo-Q8_0.gguf",
             revision: "5eaf945c7978e564bae5b28a5b1639dd93c2bfb1",
             sha256: "b2e30cc286bc9f3aba4db9099fc7403543497c05ce7100d0d83091ddfd25a183", size: 886381760, old: true),
    ASRModel(id: "parakeet-ultra", title: "Parakeet",
             languages: [],   // it takes a language hint and ignores it: wrong hints changed nothing in 5 of 5 tests, it always detects
             file: "parakeet-ultra-Q8_0.gguf",
             revision: "39eeb55181f0d354fd934f06e92fd8d5037fed8e",
             sha256: "007a59761e9258779f189df396b50d12b83bb5b79e66df4b955c230d2f2a0a59", size: 740363168),
]

// A model by its id or the name in the list. «whisper» was the name of the main model until 2026-12-22 and stands in people's
// scripts: with the old file gone it means the one that took its place.
func modelNamed(_ name: String) -> ASRModel? {
    let n = name.lowercased()
    return models.first { $0.id.lowercased() == n || $0.title.lowercased() == n } ?? (n == "whisper" ? models.first : nil)
}

// ~/Library/Application Support/STT/models: plain files, easy to find and to delete by hand. It appears only with the first
// download and goes with the last delete. The name comes from the bundle so a test build keeps to its own folder.
// The bundle is found from the executable's real path (STT.app/Contents/MacOS/STT, three levels down), so
// stt-cli run through a Homebrew symlink still reads the app's own folder.
let appFolder: URL = {
    // executableURL, not argv[0]: run by name from PATH (the Homebrew symlink) argv[0] is the bare name, and the bundle
    // three levels above it is the current folder's, not the app's (measured 2026-11-23: version 0, settings unread).
    let real = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    let bundle = Bundle(url: real.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) ?? .main
    let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "STT"
    return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(name, isDirectory: true)
}()
let modelsFolder = appFolder.appendingPathComponent("models", isDirectory: true)

// Models the app no longer offers, deleted at launch so their gigabytes don't stay where the window can't reach them;
// a person who had one chosen gets the first model still here, or none (the window then offers a download).
// Qwen3-ASR-1.7B, offered 0.1-0.11: dropped 2026-11-24 after the model research of that day: worst of the offered models on
// his 202 dictations (10.8 % of words wrong against Whisper's 7.5, no ё, a third fewer commas, 31 clips with three or more
// words wrong running against 14), no Ukrainian (42 % on FLEURS uk), 2.2 GB and 11x real time.
let retiredModels = [(id: "Qwen3-ASR-1.7B", file: "Qwen3-ASR-1.7B-Q8_0.gguf")]
func removeRetiredModels() {
    for r in retiredModels {
        try? FileManager.default.removeItem(at: modelsFolder.appendingPathComponent(r.file))
        try? FileManager.default.removeItem(at: modelsFolder.appendingPathComponent(r.file + ".part"))
        if UserDefaults.standard.string(forKey: "model") == r.id {
            if let next = models.first(where: \.isHere) { UserDefaults.standard.set(next.id, forKey: "model") }
            else { UserDefaults.standard.removeObject(forKey: "model") }
        }
    }
}

// Any file AVFoundation can open, video included: the first audio track as 16 kHz mono.
func readMedia(_ url: URL) throws -> [Float] {
    // A movie can be only a pointer to sound elsewhere, on the network too: nothing outside the file itself is opened.
    let asset = AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    guard let track = asset.tracks(withMediaType: .audio).first else { throw Failure.noSound }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
    ])
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? Failure.noSound }
    var samples: [Float] = []
    while let buffer = output.copyNextSampleBuffer() {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
        // A video whose sound begins after its picture: silence up to there, or every subtitle would come that much too early.
        let at = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        if samples.isEmpty, at.isFinite, at > 0, at < 86400 { samples = [Float](repeating: 0, count: Int(at * 16000)) }
        let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
        let start = samples.count
        samples.append(contentsOf: repeatElement(0, count: count))
        samples.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: $0.baseAddress! + start * MemoryLayout<Float>.size) }
    }
    if reader.status == .failed { throw reader.error ?? Failure.noSound }
    for i in samples.indices where !samples[i].isFinite { samples[i] = 0 }   // one broken sample makes the engine refuse it all
    return samples
}


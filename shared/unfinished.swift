// The sound of a dictation that has no text yet, on disk: a crash or a forced quit in the middle of a long one
// lost every word of it, since it lay only in memory until the text was made. So the recording is written down as it goes,
// every 2 seconds, into Application Support/STT/Unfinished, and the file goes the moment the text is in the history (or was
// withheld, cancelled or found empty). What is found there at a launch had no such end: it is put into Recently Deleted
// with its sound, as a cancelled dictation is (history.swift, addCancelled), and transcribed from there.
// - Nothing is written with history off.
// - In a call only the microphone is written: the other side is mixed in at the stop (call.swift), and a crash loses it.
// - A power cut can cost the last seconds: they are handed to the drive at every write, and what it still held is gone.
// - 16-bit mono at 16 kHz, no header: 2 MB a minute, and a file cut anywhere is still sound up to there.
// - The file is locked while its app lives, so a second copy of STT does not take another's running dictation for a lost one.

import Foundation

let unfinishedFolder = appFolder.appendingPathComponent("Unfinished", isDirectory: true)

final class Unfinished: @unchecked Sendable {   // everything but `url` is touched only on `queue`
    let url = unfinishedFolder.appendingPathComponent(UUID().uuidString + ".pcm")
    private let queue = DispatchQueue(label: "com.geragaraza.stt.unfinished", qos: .utility)
    private var fd: Int32 = -1

    deinit { if fd >= 0 { close(fd) } }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { _ = self.write(samples, to: self.url) }
    }

    // The whole recording as it ended: in a call the other side has been mixed in, which was not in what was written so far.
    // Written beside the old copy and put in its place, so there is one whole copy at every moment.
    func replace(_ samples: [Float]) {
        queue.async {
            let old = self.fd, new = self.url.appendingPathExtension("new"), marked = old >= 0 && fgetxattr(old, Self.mark, nil, 0, 0, 0) >= 0
            self.fd = -1
            if self.write(samples, to: new), rename(new.path, self.url.path) == 0 {
                if marked { _ = fsetxattr(self.fd, Self.mark, "1", 1, 0, 0) }
                if old >= 0 { close(old) }
            } else {
                if self.fd >= 0 { unlink(new.path); close(self.fd) }
                self.fd = old
            }
        }
    }

    // Said over a password field: it is found again without being written out as text (history.swift, takeUnfinished).
    private static let mark = "com.geragaraza.stt.withheld"
    func withheld(_ on: Bool) {
        queue.async {
            guard self.fd >= 0 else { return }
            if on { _ = fsetxattr(self.fd, Self.mark, "1", 1, 0, 0) } else { fremovexattr(self.fd, Self.mark, 0) }
        }
    }

    func discard() {
        queue.async {
            guard self.fd >= 0 else { return }
            unlink(self.url.path)
            close(self.fd); self.fd = -1
            rmdir(unfinishedFolder.path)   // only when nothing else is in it
        }
    }

    /// Until everything asked for so far is on disk (the tests, and a quit).
    func settle() { queue.sync {} }

    private func write(_ samples: [Float], to url: URL) -> Bool {
        if fd < 0 {
            try? FileManager.default.createDirectory(at: unfinishedFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return false }
            flock(fd, LOCK_EX | LOCK_NB)
        }
        let whole = samples.map { Int16(max(-1, min(1, $0.isFinite ? $0 : 0)) * 32767).littleEndian }
        let all = whole.withUnsafeBytes { raw -> Bool in
            var at = 0
            while at < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + at, raw.count - at)
                if n <= 0 {   // a full disk: what is there is there, to a whole sample, or all that comes after would be noise
                    let end = lseek(fd, 0, SEEK_END) & ~1
                    ftruncate(fd, end); lseek(fd, end, SEEK_SET)
                    return false
                }
                at += n
            }
            return true
        }
        fsync(fd)
        return all
    }

    // What an earlier run left: each file's sound and when it was last written. The caller removes a file once it is kept.
    static func left() -> [(url: URL, samples: [Float], at: Date, withheld: Bool)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: unfinishedFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        // A call's whole recording that a crash caught before it took its place (replace): the microphone's copy is still there.
        for u in files where u.pathExtension == "new" {
            let fd = open(u.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { unlink(u.path) }
            close(fd)
        }
        return files.filter { $0.pathExtension == "pcm" }.compactMap { u in
            let fd = open(u.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }   // another copy's, still being said
            guard let d = try? Data(contentsOf: u) else { return nil }
            let samples = d.withUnsafeBytes { raw in
                (0..<raw.count / 2).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 }
            }
            let at = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            return (u, samples, at, fgetxattr(fd, mark, nil, 0, 0, 0) >= 0)
        }
    }

    static func remove(_ u: URL) { unlink(u.path); rmdir(unfinishedFolder.path) }
}

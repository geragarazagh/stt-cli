// History (brief C of stt-iphone.md; why and how in stt.md, «Decisions», History bullets): every dictation, once
// transcribed, becomes one record; its audio lies beside it as a plain .m4a. Everything in one folder,
// Application Support/STT/History: History.sqlite (Core Data, with its -wal and -shm), <uuid>.m4a and keep (settleKeep). Nothing elsewhere.
// - Core Data, not SwiftData: the Mac app runs on macOS 13, SwiftData needs 14. The model is built in code, so the Mac's
//   plain swiftc build needs no compiled .momd.
// - Ready for brief F (texts through CloudKit, Apple's NSPersistentCloudKitContainer) without a migration: every
//   attribute optional or with a default, no unique constraints, no relations. Audio never syncs: a record whose file
//   is on another device simply has no audioURL.
// - The folder appears with the first record and nothing is created before (a person who never dictates gets nothing).
// - Keep: all, the last N, N days (30 by default, his word 2026-11-11: «как у всех стандартных приложений, месяц»), or
//   never (no history at all); each Mac has its own. What the setting no longer allows is erased
//   outright: the person chose the period.
// - Delete moves a record to Recently Deleted for 30 days, as Voice Memos does (his choice 2026-11-11); Recover brings
//   it back; Delete Forever, Delete All and the 30 days erase the row and its audio together. Purging runs after every
//   new record and at launch.
// - The schema is final before anyone keeps a history: the model is built in code, so a later attribute needs the old
//   model kept beside the new one and a mapping (Core Data cannot infer a migration from a model it can't find).
import CoreData
import AVFoundation
import SQLite3

let historyFolder = appFolder.appendingPathComponent("History", isDirectory: true)

@objc(Recording) final class Recording: NSManagedObject, Identifiable {
    @NSManaged var id: UUID?
    @NSManaged var created: Date?
    @NSManaged var duration: Double      // seconds of speech recorded
    @NSManaged var text: String?
    @NSManaged var model: String?        // the model's id that made the text
    @NSManaged var language: String?     // what the person had chosen, nil = Automatic
    @NSManaged var audio: String?        // file name in historyFolder, nil once the audio is gone
    @NSManaged var edited: Date?         // last edit of the text by hand; brief F's merge uses it
    @NSManaged var removed: Date?        // in Recently Deleted since then; nil = in the list («deleted» is NSManagedObject's own)

    // Cancelled, cut off or failed before it was transcribed: sound, and no text yet.
    var notTranscribed: Bool { text == nil && audio != nil }   // an emptied text is the person's own

    // The audio, if this device has it.
    // Only a name of the form <uuid>.m4a counts: the row may come from elsewhere one day (brief F syncs rows), and a
    // name with a slash or «..» must never point outside the folder that erase() deletes from.
    var audioURL: URL? {
        guard let audio, audio.hasSuffix(".m4a"), UUID(uuidString: String(audio.dropLast(4))) != nil else { return nil }
        let u = historyFolder.appendingPathComponent(audio)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }
}

// How much history a person keeps. Stored as a short string under the key `historyKeep`, on this Mac only.
enum Keep: Equatable {
    case all, last(Int), days(Int), never
    static let key = "historyKeep"   // nosemgrep (the name of a settings key, not a secret)
    static let standard = Keep.days(30)   // the default for new people (his answer 2026-11-11 ~16:30)
    static let trashDays = 30.0           // Recently Deleted, as Voice Memos

    init(_ s: String?) {
        let p = (s ?? "").split(separator: ":")
        switch (p.first, p.count > 1 ? Int(p[1]) : nil) {
        case ("all", _): self = .all
        case ("never", _): self = .never
        case ("last", let n?) where n > 0: self = .last(n)
        case ("days", let n?) where n > 0: self = .days(n)
        default: self = Keep.standard
        }
    }
    var string: String {
        switch self { case .all: "all"; case .never: "never"; case .last(let n): "last:\(n)"; case .days(let n): "days:\(n)" }
    }
}

// The keep menu both apps show, one scale in one order (0.3, his look at 0.2 (3): «шкала, понятная и одинаковая на
// Mac и iPhone»; his choice of variant A 2026-11-12 15:49 over B, the scale and his own «Last N», and C, one switch).
// Apple's own lists, read from iOS 27.2 and macOS 27: Messages «Keep Messages» 30 Days, 1 Year, Forever; Voice Memos
// «Clear Deleted» Immediately, After 1 Day, After 7 Days, After 30 Days, Never; Safari «Remove history items» after
// one day … one year, Manually. Always time, short to long, the open end last, never a number typed in and never a
// count beside periods. A «Last N» set before 0.3 stays as it is and is shown with its number until changed.
enum KeepMenu {
    static let scale: [(Keep, String)] = [(.never, "Don’t Keep"), (.days(1), "1 Day"), (.days(7), "7 Days"), (.days(30), "30 Days"),
                                          (.days(365), "1 Year"), (.all, "Forever")]
}

@MainActor final class History {
    static let shared = History()

    private var container: NSPersistentContainer?
    var context: NSManagedObjectContext? { open(create: false)?.viewContext }

    static let model: NSManagedObjectModel = {
        let e = NSEntityDescription()
        e.name = "Recording"; e.managedObjectClassName = "Recording"
        func a(_ name: String, _ type: NSAttributeType, optional: Bool = true, def: Any? = nil) -> NSAttributeDescription {
            let x = NSAttributeDescription(); x.name = name; x.attributeType = type; x.isOptional = optional
            x.defaultValue = def; return x
        }
        e.properties = [a("id", .UUIDAttributeType), a("created", .dateAttributeType),
                        a("duration", .doubleAttributeType, optional: false, def: 0.0), a("text", .stringAttributeType),
                        a("model", .stringAttributeType), a("language", .stringAttributeType),
                        a("audio", .stringAttributeType), a("edited", .dateAttributeType), a("removed", .dateAttributeType)]
        let m = NSManagedObjectModel(); m.entities = [e]; return m
    }()

    // The store, opened on first need; with create false a person without history gets no folder.
    private func open(create: Bool) -> NSPersistentContainer? {
        if let container { return container }
        let url = historyFolder.appendingPathComponent("History.sqlite")
        guard create || FileManager.default.fileExists(atPath: url.path) else { return nil }
        do { try FileManager.default.createDirectory(at: historyFolder, withIntermediateDirectories: true) } catch { return nil }
        let c = NSPersistentContainer(name: "History", managedObjectModel: History.model)
        let d = NSPersistentStoreDescription(url: url)
        d.shouldAddStoreAsynchronously = false
        // Delete Forever: SQLite otherwise only marks the space free, and the words stay readable in the file.
        d.setValue("ON" as NSString, forPragmaNamed: "secure_delete")
        c.persistentStoreDescriptions = [d]
        var failed: Error?
        c.loadPersistentStores { _, e in failed = e }
        if let failed { NSLog("STT history: %@", failed.localizedDescription); return nil }
        c.viewContext.automaticallyMergesChangesFromParent = true
        container = c
        return c
    }

    var keep: Keep { Keep(Store.shared.object(Keep.key) as? String) }

    private init() { settleKeep() }

    // The period lies beside the history too. Lost with the settings (moved to another Mac without them, `defaults delete`), it
    // fell back to 30 days, and the next launch erased for good what a person had chosen to keep longer: it is taken back
    // from here. Before anything is purged; a value this version does not know counts as lost.
    private let keepCopy = historyFolder.appendingPathComponent("keep")
    private func settleKeep() {
        func known(_ s: String?) -> String? { s.flatMap { Keep($0).string == $0 ? $0 : nil } }
        let copy = known(try? String(contentsOf: keepCopy, encoding: .utf8))
        if let set = known(Store.shared.object(Keep.key) as? String) {
            if set != copy, FileManager.default.fileExists(atPath: historyFolder.path) { try? Data(set.utf8).write(to: keepCopy, options: .atomic) }
        } else if let copy { Store.shared.set(copy, Keep.key) }
    }

    // The list, newest first.
    func all() -> [Recording] { fetch("removed == nil", "created") }
    // Recently Deleted, the last deleted first.
    func trash() -> [Recording] { fetch("removed != nil", "removed") }
    private func fetch(_ predicate: String?, _ key: String) -> [Recording] {
        guard let ctx = context else { return [] }
        let r = NSFetchRequest<Recording>(entityName: "Recording")
        if let predicate { r.predicate = NSPredicate(format: predicate) }
        r.sortDescriptors = [NSSortDescriptor(key: key, ascending: false)]
        return (try? ctx.fetch(r)) ?? []
    }

    // Days left before Recently Deleted erases a record.
    nonisolated static func daysLeft(_ r: Recording) -> Int {
        let gone = (r.removed ?? Date()).addingTimeInterval(Keep.trashDays * 86400)
        return max(0, Int(ceil(gone.timeIntervalSinceNow / 86400)))
    }

    // A finished dictation. samples: 16 kHz mono, as the engine got them; kept as AAC in .m4a (about 0.25 MB a minute).
    @discardableResult
    func add(text: String, samples: [Float], model: String, language: String?) -> Recording? {
        guard keep != .never, !text.isEmpty, open(create: true) != nil else { return nil }
        let id = UUID()
        return insert(id, saved: writeAudio(samples, to: historyFolder.appendingPathComponent(id.uuidString + ".m4a")), at: Date(),
                      text: text, samples: samples, model: model, language: language)
    }

    // The same with the sound encoded off the main thread: a dictation of some minutes held it for as long as the encoding
    // took, and the ⌘V of its own text, due 60 ms after delivery, waited behind it. `done` on the main thread.
    func add(text: String, samples: [Float], model: String, language: String?, done: @escaping @MainActor (Recording?) -> Void) {
        guard keep != .never, !text.isEmpty, open(create: true) != nil else { done(nil); return }
        // Its time is now, not when the encoding ends: a short one after a long one would stand before it.
        let id = UUID(), url = historyFolder.appendingPathComponent(id.uuidString + ".m4a"), at = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            let saved = writeAudio(samples, to: url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { done(self.insert(id, saved: saved, at: at, text: text, samples: samples, model: model, language: language)) }
            }
        }
    }

    private func insert(_ id: UUID, saved: Bool, at: Date, text: String, samples: [Float], model: String, language: String?) -> Recording? {
        let name = id.uuidString + ".m4a"
        guard let ctx = open(create: true)?.viewContext else { return nil }
        let r = Recording(context: ctx)
        r.id = id; r.created = at; r.duration = Double(samples.count) / 16000
        r.text = text; r.model = model; r.language = language; r.audio = nil
        // The folder may have gone while it was encoded (the last recording erased): then there is no sound to name.
        if saved, FileManager.default.fileExists(atPath: historyFolder.appendingPathComponent(name).path) { r.audio = name }
        // Without its row (a full disk, a damaged store) the sound would lie there where nothing shows or erases it.
        guard save() else { try? FileManager.default.removeItem(at: historyFolder.appendingPathComponent(name)); return nil }
        purge()
        return r
    }

    // A cancelled dictation goes where everything deleted goes, Recently Deleted, with its sound, and its text once it is read
    // (entry.swift, cancel): Cancel was the one delete with no way back, and its key is one press. Left alone, it is erased with the rest. Under a second there is nothing to miss; with history off nothing is kept, as ever.
    static func keepsCancelled(samples: Int, keep: Keep) -> Bool { keep != .never && samples >= 16000 }

    @discardableResult
    func addCancelled(samples: [Float], model: String, language: String?, said: Date = Date()) -> Recording? {
        guard History.keepsCancelled(samples: samples.count, keep: keep), let ctx = open(create: true)?.viewContext else { return nil }
        let id = UUID(), name = id.uuidString + ".m4a"
        // Without its sound the row would be empty for ever.
        guard writeAudio(samples, to: historyFolder.appendingPathComponent(name)) else { tidy(); return nil }
        let r = Recording(context: ctx), now = Date()
        r.id = id; r.created = said; r.removed = now; r.duration = Double(samples.count) / 16000
        r.model = model; r.language = language; r.audio = name
        guard save() else { try? FileManager.default.removeItem(at: historyFolder.appendingPathComponent(name)); return nil }
        purge()
        return r
    }

    // At launch: dictations an earlier run did not live to finish (unfinished.swift) go to Recently Deleted. The app then
    // transcribes them (rescued), and with a text they are in the list; but not a cancelled one the history could not take then.
    func takeUnfinished(model: String, language: String?) -> [Recording] {
        var taken: [Recording] = []
        for (url, samples, at, cancelled) in Unfinished.left() {
            let kept = addCancelled(samples: samples, model: model, language: language, said: at)
            if let kept, !cancelled { taken.append(kept) }
            // Too short to miss or history off: nothing to wait for. Not kept for another reason: tried again at the next launch.
            if kept != nil || !keeps(samples) { Unfinished.remove(url) }
        }
        return taken
    }

    // Those whose text is still to be made, the ones an earlier launch did not get to included: it ended before a model was there, or
    // in the middle of the reading. Each is tried twice at most (trying): one that brings the engine down would do so for good, and
    // the first end may have been a power cut's.
    private nonisolated static let waitingKey = "rescue", waitingLock = NSLock()   // nosemgrep (the name of a settings key, not a secret). ids; «!» after one that was begun
    private nonisolated static func waiting(_ change: (inout [String]) -> Void) {
        waitingLock.lock(); defer { waitingLock.unlock() }
        var ids = UserDefaults.standard.stringArray(forKey: waitingKey) ?? []
        change(&ids)
        if ids.isEmpty { UserDefaults.standard.removeObject(forKey: waitingKey) } else { UserDefaults.standard.set(ids, forKey: waitingKey) }   // nosemgrep (ids of recordings, not a secret)
    }
    nonisolated static func trying(_ id: String) {
        waiting { ids in
            let second = ids.contains(id + "!")
            ids.removeAll { $0 == id || $0 == id + "!" }
            if !second { ids.append(id + "!") }
        }
    }
    /// Its reading was not to blame for the end: it counts as not begun.
    nonisolated static func tryLater(_ id: String) { waiting { $0.removeAll { $0 == id || $0 == id + "!" }; $0.append(id) } }
    nonisolated static func tried(_ id: String) { waiting { $0.removeAll { $0 == id || $0 == id + "!" } } }
    func waitingForText(_ taken: [Recording]) -> [Recording] {
        var rs: [Recording] = []
        guard context != nil else { return rs }   // a store that does not open says nothing of who waits
        History.waiting { ids in
            let all = ids + taken.compactMap { $0.id?.uuidString }
            rs = trash().filter { r in r.notTranscribed && all.contains { $0.hasPrefix(r.id?.uuidString ?? "-") } }
            ids = all.filter { id in rs.contains { id.hasPrefix($0.id?.uuidString ?? "-") } }
        }
        return rs
    }

    // The text of a rescued one: out of Recently Deleted, into the list, at the time it was said.
    // false: it was erased, or already has a text, while it was being read.
    func rescued(_ r: Recording, text: String, model: String?) -> Bool {
        guard r.managedObjectContext != nil, !r.isDeleted, r.text == nil else { return false }
        r.text = text; r.model = model
        return recover([r])
    }

    // The copy on disk of a dictation that got no text goes once its sound is in the history or was never to be kept. The
    // history could not take it (a full disk, a damaged store): it stays for the next launch.
    func settle(_ copy: Unfinished?, _ samples: [Float], kept: Recording?) { if kept != nil || !keeps(samples) { copy?.discard() } }
    private func keeps(_ samples: [Float]) -> Bool { History.keepsCancelled(samples: samples.count, keep: keep) }

    // Each answers whether it is written: a store that takes nothing has already put everything back (save).
    @discardableResult func edit(_ r: Recording, text: String) -> Bool {
        guard r.text != text else { return true }
        r.text = text; r.edited = Date(); return save()
    }

    // Read again, by `model`. Its period goes on counting from when the person last had it in hand, a recovery included: not
    // from the reading.
    @discardableResult func reread(_ r: Recording, text: String?, model: String?) -> Bool {
        r.text = text; r.model = model; return save()
    }

    // To Recently Deleted: nothing is lost yet, so nothing is asked (Voice Memos asks nothing either).
    @discardableResult func delete(_ rs: [Recording]) -> Bool {
        let now = Date()
        for r in rs { r.removed = now }
        return save()
    }

    @discardableResult func recover(_ rs: [Recording]) -> Bool {
        for r in rs { r.removed = nil; r.edited = Date() }   // its time in the list starts again (since), or the next purge would erase it
        return save()
    }

    // At launch: a sound whose row a crash kept from being written, or whose row went and it did not, lay in the folder where
    // nothing showed or erased it. It goes to Recently Deleted, where it can be heard, taken back, and is erased in its time;
    // not erased here, since a history lost or put back from a backup would have its sound erased with it. How many: the app says
    // so, for the 30 days are all the time there is to take them back.
    func takeStrays() -> Int {
        guard keep != .never, let ctx = context, let rows = try? ctx.fetch(NSFetchRequest<Recording>(entityName: "Recording")) else { return 0 }
        let known = Set(rows.compactMap(\.audio)), hourAgo = Date().addingTimeInterval(-3600)
        let files = (try? FileManager.default.contentsOfDirectory(at: historyFolder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        var found = 0
        for u in files where u.pathExtension == "m4a" && !known.contains(u.lastPathComponent) {
            guard let id = UUID(uuidString: u.deletingPathExtension().lastPathComponent),
                  let made = (try? u.resourceValues(forKeys: [.creationDateKey]))?.creationDate, made < hourAgo,   // not one being written now
                  let f = try? AVAudioFile(forReading: u), f.length > 0 else { continue }
            let r = Recording(context: ctx)
            r.id = id; r.created = made; r.removed = Date(); r.audio = u.lastPathComponent
            r.duration = Double(f.length) / f.processingFormat.sampleRate
            found += 1
        }
        return save() ? found : 0
    }

    // For ever: the rows and their audio; the caller has asked the person once.
    @discardableResult func erase(_ rs: [Recording]) -> Bool {
        guard let ctx = context else { return false }
        let sounds = rs.compactMap(\.audioURL)
        rs.forEach(ctx.delete)
        guard save() else { return false }   // the texts are still there, and so is their sound
        for u in sounds { try? FileManager.default.removeItem(at: u) }
        emptyLog()
        tidy()
        return true
    }

    // The words erased are still in SQLite's log beside the database until it is written over: it is folded in and cut to nothing.
    private func emptyLog() {
        var db: OpaquePointer?
        if sqlite3_open_v2(historyFolder.appendingPathComponent("History.sqlite").path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK {
            sqlite3_busy_timeout(db, 500)
            sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
        }
        sqlite3_close(db)
    }

    // What a period counts from: the last thing the person did with the recording (made it, changed it, took it back).
    private func since(_ r: Recording) -> Date { max(r.created ?? .distantPast, r.edited ?? .distantPast) }
    // Beyond the newest N, except what was taken back or changed in the last 30 days.
    private func beyond(_ rs: [Recording], _ n: Int) -> [Recording] {
        rs.dropFirst(n).filter { ($0.edited ?? .distantPast) < Date().addingTimeInterval(-Keep.trashDays * 86400) }
    }

    // A clock set wrong, far ahead, makes everything old at once, and the next dictation erased the whole history. So a purge that finds
    // more than a day gone by since the last one erases nothing for an hour, in which macOS puts such a clock right; the hourly one
    // goes by it then. After a day without STT the hour is waited too.
    private static let purgedKey = "purgedAt", heldKey = "purgeHeld"   // nosemgrep (the names of settings keys, not secrets)
    // Kept in the settings, or one who opens STT for less than an hour at a time would never have a purge again.
    private func clockHolds() -> Bool {
        let d = UserDefaults.standard, now = Date()
        if let last = d.object(forKey: Self.purgedKey) as? Date, now.timeIntervalSince(last) > 86400 {
            guard let since = d.object(forKey: Self.heldKey) as? Date, since <= now else { d.set(now, forKey: Self.heldKey); return false }
            guard now.timeIntervalSince(since) >= 3500 else { return false }
        }
        d.removeObject(forKey: Self.heldKey)
        d.set(now, forKey: Self.purgedKey)
        return true
    }

    // Recently Deleted older than 30 days goes; then Keep: never empties everything, last N keeps the newest N, days N
    // keeps what is younger.
    // `now`: the person has just chosen the period.
    func purge(now: Bool = false) {
        settleKeep()
        let holds = clockHolds()
        guard now || keep == .never || holds else { return }
        let old = Date().addingTimeInterval(-Keep.trashDays * 86400)
        let expired = trash().filter { ($0.removed ?? .distantPast) < old }
        if holds, !expired.isEmpty { erase(expired) }
        let rs = all()
        switch keep {
        case .all: break
        case .never: if !rs.isEmpty || !trash().isEmpty { erase(rs + trash()) }
        case .last(let n):
            let gone = beyond(rs, n)
            if !gone.isEmpty { erase(gone) }
        case .days(let n):
            let edge = Date().addingTimeInterval(-Double(n) * 86400)
            let gone = rs.filter { since($0) < edge }
            if !gone.isEmpty { erase(gone) }
        }
    }

    // How many recordings a new keep setting would erase (the person is asked once with this number).
    func wouldErase(_ k: Keep) -> Int {
        let rs = all()
        switch k {
        case .all: return 0
        case .never: return rs.count + trash().count
        case .last(let n): return beyond(rs, n).count
        case .days(let n): return rs.filter { since($0) < Date().addingTimeInterval(-Double(n) * 86400) }.count
        }
    }

    // With no record left the folder goes too, as the models folder does with the last model.
    private func tidy() {
        // Counted with a call that can fail: a store that could not be read is not an empty one.
        guard let c = container, (try? c.viewContext.count(for: NSFetchRequest<Recording>(entityName: "Recording"))) == 0 else { return }
        for s in c.persistentStoreCoordinator.persistentStores { try? c.persistentStoreCoordinator.remove(s) }
        container = nil
        try? FileManager.default.removeItem(at: historyFolder)
    }

    @discardableResult private func save() -> Bool {
        guard let ctx = context, ctx.hasChanges else { return true }
        do { try ctx.save(); return true } catch { NSLog("STT history: %@", error.localizedDescription); ctx.rollback(); return false }
    }
}

// AAC, mono, 16 kHz, 32 kbit/s: speech stays clear and a minute costs about a quarter of a megabyte.
func writeAudio(_ samples: [Float], to url: URL) -> Bool {
    guard !samples.isEmpty,
          let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
          let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count)) else { return false }
    buf.frameLength = buf.frameCapacity
    samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
                                   AVEncoderBitRateKey: 32000]
    do {
        let f = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try f.write(from: buf)
        return true
    } catch { try? FileManager.default.removeItem(at: url); return false }
}

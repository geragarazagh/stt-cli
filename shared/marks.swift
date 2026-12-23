// A dictation made for a language model to read (Ambo): the same text, with what plain text loses. Three marks of speech:
//   [1:47]   at the start of a line: the person was silent for a while before it, and went on at this second
//   {голос}  the second model heard this where the first wrote something else in sense, or nothing at all
// Whisper gives neither: its word times are unsupported in transcribe.cpp and it names no doubt (measured 2026-12-22).
// Parakeet gives word times and reads a dictation in a tenth of Whisper's time, so it serves for both: its times place the
// pauses, and where the two differ in sense is where a word may be wrong. Whisper's text is never changed.
//   {–}      the second model heard nothing where this word (or the few before the mark) stands
// And one that Ambo asks for and names itself: [+1], where the first file added while the person spoke was added.
//
// Most differences are of spelling, not of hearing, and are left out: hyphens, ё, case, an ending, a name Whisper wrote in
// Latin letters (it has the dictionary in its prompt, Parakeet has none). Of a day of real dictations (54 marks, 2026-12-23)
// three quarters still told the model nothing («ну {но}», «чистовик {частовик}») and only broke the reading, so a mark
// stays where the sense may turn on it: see `tells`.

import Foundation

struct TimedWord { let start: Double, end: Double, text: String }

/// A silence this long is a break in the thought; shorter ones are breath and search for a word. On 16 minutes of real
/// dictations 1.5 s gives about one a minute, 1 s twice as many, most of them inside a phrase.
let markedPause = 1.5

/// `doubts`: `second` is another model's reading; otherwise the same one's, and only its times are used. `written` puts a
/// name heard into the person's own spelling (the dictionary's replacements). `added`: the seconds at which files came.
func marked(_ text: String, second: [TimedWord], doubts: Bool = true, added: [Double] = [], known: (String) -> Bool? = { _ in nil }, written: (String) -> String = { $0 }) -> String {
    // Compared by bare words, a hyphenated one in its parts («какой-то» and «какой то» are the same speech).
    struct Part { let bare: String, word: Int }
    func parts(_ words: [String]) -> [Part] {
        words.enumerated().flatMap { i, w in
            w.split(whereSeparator: { "-–—".contains($0) }).compactMap { p in
                let b = String(p.lowercased().replacingOccurrences(of: "ё", with: "е").filter { $0.isLetter || $0.isNumber })
                return b.isEmpty ? nil : Part(bare: b, word: i)
            }
        }
    }
    let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
    let a = parts(words), b = parts(second.map(\.text))
    guard !a.isEmpty, !b.isEmpty else { return text }

    let cyrillic = words.filter { !$0.contains(where: \.isLatin) }.count * 2 > words.count

    // Which part of the first is which part of the second.
    var gone = Set<Int>(), new = Set<Int>()
    for c in b.map(\.bare).difference(from: a.map(\.bare)) {
        switch c {
        case .remove(let i, _, _): gone.insert(i)
        case .insert(let i, _, _): new.insert(i)
        }
    }
    var before: [Int: [String]] = [:]   // marks that stand before a word
    var after: [Int: [String]] = [:]
    var i = 0, j = 0
    var firstOf: [Int: Int] = [:]       // a word of the second > the first word of the text at or after it
    while i < a.count || j < b.count {
        let i0 = i, j0 = j
        while i < a.count, gone.contains(i) { i += 1 }
        while j < b.count, new.contains(j) { j += 1 }
        if i > i0 || j > j0 {
            for k in j0..<j where firstOf[b[k].word] == nil { firstOf[b[k].word] = i0 < a.count ? a[i0].word : words.count }
            let mine = a[i0..<i].map(\.bare), other = b[j0..<j].map(\.bare)
            // A word said twice running and written once is no other word.
            let near = [i0 > 0 ? a[i0 - 1].bare : "", i < a.count ? a[i].bare : ""]
            // Words the second model did not hear at all: Whisper fills a silence with a line out of films («Подписывайтесь!»).
            if doubts, j == j0, i > i0, !mine.allSatisfy(little.contains), !mine.allSatisfy(near.contains), invented(Array(mine), in: cyrillic, known) {
                after[a[i - 1].word, default: []].append("{–}")
            }
            if doubts, j > j0, !(mine.isEmpty && other.allSatisfy(near.contains)), differs(mine, other, latin: a[i0..<i].contains { words[$0.word].contains(where: \.isLatin) }), tells(Array(mine), Array(other), known) {
                var heard: [String] = [], last = -1
                for k in j0..<j where b[k].word != last { last = b[k].word; heard.append(second[last].text.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))) }
                // Braces and line breaks are the marks' own.
                let mark = "{" + printable(written(heard.joined(separator: " "))).filter { !"{}".contains($0) } + "}"
                if i > i0 { after[a[i - 1].word, default: []].append(mark) }
                else if i0 > 0 { after[a[i0 - 1].word, default: []].append(mark) }
                else { before[0, default: []].append(mark) }
            }
        }
        if i < a.count, j < b.count {
            if firstOf[b[j].word] == nil { firstOf[b[j].word] = a[i].word }
            i += 1; j += 1
        }
    }
    var lines: [Int: Double] = [:]
    for k in second.indices.dropFirst() where second[k].start - second[k - 1].end >= markedPause {
        if let w = firstOf[k], w > 0, w < words.count, lines[w] == nil { lines[w] = second[k].start }
    }
    // Before the first word begun after it: the one being said when the file came was begun without it.
    for (n, at) in added.enumerated() {
        let w = second.indices.first { second[$0].start >= at && firstOf[$0] != nil }.flatMap { firstOf[$0] } ?? words.count
        if w > 0 { after[w - 1, default: []].append("[+\(n + 1)]") } else { before[0, default: []].append("[+\(n + 1)]") }
    }
    guard !lines.isEmpty || !before.isEmpty || !after.isEmpty else { return text }
    var out = ""
    for (n, w) in words.enumerated() {
        if let t = lines[n] { out += "\n[\(Int(t) / 60):" + String(format: "%02d", Int(t) % 60) + "] " } else if n > 0 { out += " " }
        for m in before[n] ?? [] { out += m + " " }
        out += w
        for m in after[n] ?? [] { out += " " + m }
    }
    return out
}

// Sounds and little words both models drop or add at will: they carry nothing.
private let little: Set<String> = ["и", "а", "ну", "вот", "да", "э", "ээ", "эм", "мм", "там", "то", "же", "в", "с", "у", "і", "та", "uh", "um", "a", "the", "and"]

/// Whether two readings of one place differ in what was said, not in how it is spelled.
private func differs(_ mine: [String], _ other: [String], latin: Bool) -> Bool {
    let x = mine.joined(), y = other.joined()
    if x == y || latin { return false }
    if mine.allSatisfy(little.contains), other.allSatisfy(little.contains) { return false }
    if x.allSatisfy(\.isNumber) && !x.isEmpty || y.allSatisfy(\.isNumber) { return false }   // «два» and «2»
    let one = { (s: String) in s.replacingOccurrences(of: "э", with: "е") }                 // «стек» and «стэк»
    if one(x) == one(y) || mine.count == 1 && other.count == 1 && (x + "о" == y || y + "о" == x) { return false }   // «в» and «во»
    // One word against one word with another ending: «напоминание» and «напоминания».
    if mine.count == 1, other.count == 1 {
        let same = zip(x, y).prefix { $0 == $1 }.count
        if same >= 3, max(x.count, y.count) - same <= 2 { return false }
    }
    return true
}

/// Whether the other reading is worth the model's look. Not when it is a word no dictionary has where the first is whole
/// («чистовик», «частовик»), not a short word for a short one («ну», «но»), not another form of the same («сказанного», «сказано»).
private func tells(_ mine: [String], _ other: [String], _ known: (String) -> Bool?) -> Bool {
    if mine.allSatisfy({ $0.count <= 3 }), other.allSatisfy({ $0.count <= 3 }) { return false }
    if mine.count == 1, other.count == 1, zip(mine[0], other[0]).prefix(while: { $0 == $1 }).count >= 5 { return false }
    func whole(_ w: String) -> Bool { w.count <= 3 || known(w) != false }
    return !(!mine.isEmpty && mine.allSatisfy(whole) && !other.allSatisfy(whole))
}

/// Words only the first model has: its own invention is a phrase, or an English word in Russian speech («Yeah.»); a single
/// word is one the second model missed.
private func invented(_ mine: [String], in cyrillic: Bool, _ known: (String) -> Bool?) -> Bool {
    if mine.filter({ !little.contains($0) }).count >= 2 { return true }
    return cyrillic && mine.contains { $0.contains(where: \.isLatin) && known($0) == true }
}

private extension Character {
    var isLatin: Bool { unicodeScalars.first.map { (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value) } ?? false }
}

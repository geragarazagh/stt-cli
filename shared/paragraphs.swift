// A file's text in paragraphs: an hour of an interview or a lecture came as one line without an end. Only the text of a
// file is set so, never a dictation, which goes where the person writes and is theirs to break.
// Nothing said is changed: a break replaces the space between two sentences, and that is all.
// - Where the speaker was silent for 2 s or more between two sentences (the cues' own times).
// - Where a paragraph has grown past 700 characters with no such pause, at the next end of a sentence: Whisper often
//   gives one cue for a piece of 30 s, and a pause inside it is not seen.
import Foundation

let paragraphPause = 2.0, paragraphLength = 700

func paragraphs(_ text: String, _ cues: [Cue]) -> String {
    let chars = Array(text)
    var breaks = Set<Int>()   // indices of the spaces that become a break
    // Each cue after a pause is looked for from where the last one was found, by its first words. The text is cleaned as a
    // whole and the cues one by one, so a cue may differ a little: one that isn't found breaks nothing.
    var from = 0
    for (i, cue) in cues.enumerated() {
        let start = Array(cue.text.prefix(24))
        guard let at = find(start, in: chars, from: from, within: 2000) else { continue }
        if i > 0, cue.start - cues[i - 1].end >= paragraphPause, at > 0, endsSentence(chars, at - 1) { breaks.insert(at - 1) }
        from = at + max(1, cue.text.count * 3 / 4)
    }
    var last = 0
    for i in chars.indices where chars[i] == " " {
        if breaks.contains(i) { last = i }
        else if i - last > paragraphLength, endsSentence(chars, i) { breaks.insert(i); last = i }
    }
    // A last line of a word or two is not a paragraph.
    if let b = breaks.max(), chars.count - b < 40, !cues.isEmpty { breaks.remove(b) }
    var out = ""
    for i in chars.indices { if breaks.contains(i) { out += "\n\n" } else { out.append(chars[i]) } }
    return out
}

// Whether the space at i stands between two sentences: a full stop, question or exclamation mark before it (perhaps with a
// closing quote or bracket), a capital, a digit, a dash or an opening quote after it. The word before a full stop has at
// least three letters and is no title, so «Mr. Smith», «т. д. Потом» and «J. S. Bach» stay whole; a missed break costs nothing.
private func endsSentence(_ c: [Character], _ i: Int) -> Bool {
    guard c.indices.contains(i), c[i] == " ", i > 0, i + 1 < c.count else { return false }
    let next = c[i + 1]
    guard next.isUppercase || next.isNumber || "«“\"„—–¿¡".contains(next) else { return false }
    var j = i - 1
    while j > 0, "»”\")’".contains(c[j]) { j -= 1 }
    if "?!…".contains(c[j]) { return true }
    guard c[j] == ".", j > 0 else { return false }
    var k = j - 1
    while k >= 0, c[k].isLetter || c[k].isNumber { k -= 1 }
    let word = String(c[(k + 1)..<j])
    if word.allSatisfy(\.isNumber) { return word.count >= 3 }   // «в 1908. Потом», not «5. Пункт»
    return word.count >= 3 && !["mrs", "prof", "etc", "проф", "акад", "стр", "рис", "tel", "vgl", "bzw", "sig", "sra", "dra"].contains(word.lowercased())
}

private func find(_ what: [Character], in c: [Character], from: Int, within: Int) -> Int? {
    guard !what.isEmpty, from + what.count <= c.count else { return nil }
    let low = what.map { $0.lowercased() }
    for i in from...min(from + within, c.count - what.count) where c[i].lowercased() == low[0] {
        if (1..<low.count).allSatisfy({ c[i + $0].lowercased() == low[$0] }) { return i }
    }
    return nil
}

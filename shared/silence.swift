// A microphone that gives nothing: another app holds it, its input volume is at zero, the MacBook's lid is shut, a virtual
// device plays nothing. The recording runs, the orange dot is on, and all that is said is lost: with no speech there is no
// text, and nothing said so. A live microphone in a quiet room is never this still: its own noise is tens of decibels
// above. Measured on the author's Mac (2026-12-09): a microphone silenced by a call gives -89...-92 dBFS, or exact zeros,
// or no sound at all.
import Foundation

enum Listening { case waiting, heard, nothing }

// Told from the loudest tenth of a second so far. One tenth above the floor and the microphone lives, for good; nothing
// after `patience` seconds (some devices need a second or two to begin) and it is dead. One that lived and went still later
// (the mute button of a headset, the lid shut) is told by `still`: a person's pause has the microphone's own noise in it.
struct SilenceWatch {
    static let floor: Float = -85        // dBFS, a tenth's mean power
    static let patience = 3.0            // seconds
    private(set) var state = Listening.waiting
    private var read = 0                 // samples looked at, in whole tenths
    static let gone = 20.0               // seconds with nothing at all: longer than any device takes to settle
    private var loud = 0, seen = 0       // the end of the last tenth above the floor, and of the tenths looked at for it

    // Seconds since the microphone last gave anything.
    mutating func still(_ samples: [Float]) -> Double {
        let tenth = 1600
        while seen + tenth <= samples.count {
            if Self.above(samples, seen, tenth) { loud = seen + tenth }
            seen += tenth
        }
        return Double(samples.count - loud) / 16000
    }
    // The microphone was opened anew: what came before is not its silence.
    mutating func begin(at n: Int) { loud = n; seen = n }

    // Two seconds in all of something 12 dB and more over the quiet of these samples: a voice, however low, and not a door or a
    // cough. The quiet is the lower fifth of the tenths, and exact zeros are no quiet to measure from.
    static func speech(in samples: ArraySlice<Float>) -> Bool {
        let tenth = 1600
        var db: [Float] = []
        var i = samples.startIndex
        while i + tenth <= samples.endIndex {
            var sum: Float = 0
            for x in samples[i..<(i + tenth)] { sum += x * x }
            db.append(max(10 * log10(max(sum / Float(tenth), 1e-12)), floor))
            i += tenth
        }
        guard !db.isEmpty else { return false }
        let quiet = db.sorted()[db.count / 5]
        return db.filter { $0 > quiet + 12 }.count >= 20
    }

    private static func above(_ samples: [Float], _ from: Int, _ count: Int) -> Bool {
        var sum: Float = 0
        for x in samples[from..<(from + count)] { sum += x * x }
        return 10 * log10(max(sum / Float(count), 1e-12)) > floor
    }

    // All the samples so far (16 kHz), and the seconds since the recording began: they differ when no sound comes at all.
    mutating func look(_ samples: [Float], seconds: Double) -> Listening {
        guard state == .waiting else { return state }
        let tenth = 1600
        while read + tenth <= samples.count {
            read += tenth
            if Self.above(samples, read - tenth, tenth) { state = .heard; return state }
        }
        if seconds >= SilenceWatch.patience { state = .nothing }
        return state
    }
}

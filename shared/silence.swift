// A microphone that gives nothing: another app holds it, its input volume is at zero, the MacBook's lid is shut, a virtual
// device plays nothing. The recording runs, the orange dot is on, and all that is said is lost: with no speech there is no
// text, and nothing said so. A live microphone in a quiet room is never this still: its own noise is tens of decibels
// above. Measured on the author's Mac (2026-12-09): a microphone silenced by a call gives -89...-92 dBFS, or exact zeros,
// or no sound at all.
import Foundation

enum Listening { case waiting, heard, nothing }

// Told from the loudest tenth of a second so far. One tenth above the floor and the microphone lives, for good; nothing
// after `patience` seconds (some devices need a second or two to begin) and it is dead.
struct SilenceWatch {
    static let floor: Float = -85        // dBFS, a tenth's mean power
    static let patience = 3.0            // seconds
    private(set) var state = Listening.waiting
    private var read = 0                 // samples looked at, in whole tenths

    // All the samples so far (16 kHz), and the seconds since the recording began: they differ when no sound comes at all.
    mutating func look(_ samples: [Float], seconds: Double) -> Listening {
        guard state == .waiting else { return state }
        let tenth = 1600
        while read + tenth <= samples.count {
            var sum: Float = 0
            for x in samples[read..<(read + tenth)] { sum += x * x }
            read += tenth
            if 10 * log10(max(sum / Float(tenth), 1e-12)) > SilenceWatch.floor { state = .heard; return state }
        }
        if seconds >= SilenceWatch.patience { state = .nothing }
        return state
    }
}

import Foundation

struct EncodedBitrateWindow {
    let start: Double
    let duration: Double
    private var bits = 0.0
    private var covered = 0.0
    init(start: Double, duration: Double) { self.start = start; self.duration = duration }
    mutating func append(bytes: Int, time: Double, duration sampleDuration: Double) {
        guard bytes >= 0, time.isFinite, sampleDuration.isFinite, sampleDuration > 0 else { return }
        let overlap = max(0, min(start + duration, time + sampleDuration) - max(start, time))
        bits += Double(bytes) * 8 * overlap / sampleDuration; covered += overlap
    }
    var kilobitsPerSecond: Double? { covered > 0 ? bits / covered / 1000 : nil }
}

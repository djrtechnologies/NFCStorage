import Foundation

struct MusicAudioQuality: Equatable {
    let codec: String
    let sampleRate: Double?
    let bitsPerSample: Int?
    init(codec: String, sampleRate: Double?, bitsPerSample: Int? = nil) {
        self.codec = codec
        self.bitsPerSample = bitsPerSample.flatMap { (1...64).contains($0) ? $0 : nil }
        self.sampleRate = sampleRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }
    var isLossless: Bool { ["FLAC", "ALAC", "PCM"].contains(codec.uppercased()) }
    var details: String? {
        guard isLossless else { return nil }
        return ["Lossless", sampleRate.map(Self.kilohertz), bitsPerSample.map { "\($0)-bit" }].compactMap { $0 }.joined(separator: " · ")
    }
    var label: String? { details.map { "\(codec) · \($0)" } }
    static func fullCodecName(_ codec: String) -> String {
        switch codec.uppercased() {
        case "AAC": "Advanced Audio Coding"
        case "HE-AAC": "High-Efficiency Advanced Audio Coding"
        case "HE-AAC V2": "High-Efficiency Advanced Audio Coding v2"
        case "ALAC": "Apple Lossless Audio Codec"
        case "FLAC": "Free Lossless Audio Codec"
        case "MP3": "MPEG Audio Layer III"
        case "MP2": "MPEG Audio Layer II"
        case "PCM", "LPCM": "Linear Pulse-Code Modulation"
        case "AC-3", "AC3": "Dolby Digital (AC-3)"
        case "E-AC-3", "EAC3": "Dolby Digital Plus (Enhanced AC-3)"
        case "VORBIS": "Vorbis"
        case "OPUS": "Opus"
        default: codec
        }
    }
    static func kilohertz(_ rate: Double) -> String {
        let value = rate / 1000
        return (value.rounded() == value ? String(format: "%.0f", value) : String(format: "%.3f", value).replacingOccurrences(of: "0+$", with: "", options: .regularExpression)) + " kHz"
    }
}

import AVFoundation
import AudioToolbox
import Foundation

actor MusicBitrateProbe {
    struct Format: Sendable {
        let codec: String
        let sampleRate: Double
        let channels: Int
        let bitsPerSample: Int?
        let formatID: String
        let framesPerPacket: UInt32
        let estimatedKbps: Double?
    }
    private let asset: AVURLAsset
    private var track: AVAssetTrack?
    private var description: Format?
    private let url: URL
    private let reader: HTTPRangeReader
    private var sampleTable: MusicSampleTable?
    private var flac: LocalAudioPacketProbe?
    private var checkedPacketSource = false
    init(url: URL, asset: AVURLAsset? = nil) {
        self.url = url
        self.asset = asset ?? AVURLAsset(url: url)
        reader = HTTPRangeReader(url: url, chunkSize: 256 * 1024, cacheBudget: 1024 * 1024, diskCapacity: 0)
    }
    func format() async throws -> Format {
        if let description { return description }
        if url.pathExtension.lowercased() == "flac" {
            return try await flacFormat()
        }
        let track: AVAssetTrack
        let asbd: AudioStreamBasicDescription
        do {
            guard let source = try await asset.loadTracks(withMediaType: .audio).first,
                  let format = try await source.load(.formatDescriptions).first,
                  let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else {
                throw PlaybackError.noSupportedTracks
            }
            track = source
            asbd = stream
        } catch where !(error is CancellationError) {
            if let header = try? await reader.read(offset: 0, count: 4), header.elementsEqual("fLaC".utf8) {
                return try await flacFormat()
            }
            throw error
        }
        self.track = track
        let codec: String
        switch asbd.mFormatID {
        case kAudioFormatMPEG4AAC: codec = "AAC"
        case kAudioFormatMPEG4AAC_HE: codec = "HE-AAC"
        case kAudioFormatMPEG4AAC_HE_V2: codec = "HE-AAC v2"
        case kAudioFormatAppleLossless: codec = "ALAC"
        case kAudioFormatFLAC: codec = "FLAC"
        case kAudioFormatMPEGLayer3: codec = "MP3"
        case kAudioFormatMPEGLayer2: codec = "MP2"
        case kAudioFormatLinearPCM: codec = "PCM"
        case kAudioFormatOpus: codec = "Opus"
        case kAudioFormatAC3: codec = "AC-3"
        case kAudioFormatEnhancedAC3: codec = "E-AC-3"
        default:
            let bytes = (0..<4).reversed().map { UInt8(truncatingIfNeeded: asbd.mFormatID >> ($0 * 8)) }
            codec = String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "Audio"
        }
        var bits: Int? = asbd.mBitsPerChannel > 0 ? Int(asbd.mBitsPerChannel) : nil
        if codec == "ALAC", bits == nil {
            switch asbd.mFormatFlags {
            case kAppleLosslessFormatFlag_16BitSourceData: bits = 16
            case kAppleLosslessFormatFlag_20BitSourceData: bits = 20
            case kAppleLosslessFormatFlag_24BitSourceData: bits = 24
            case kAppleLosslessFormatFlag_32BitSourceData: bits = 32
            default: break
            }
        }
        if codec == "FLAC", bits == nil { bits = await flacBitDepth() }
        let bytes = (0..<4).reversed().map { UInt8(truncatingIfNeeded: asbd.mFormatID >> ($0 * 8)) }
        let formatID = bytes.allSatisfy { (32...126).contains($0) }
            ? String(decoding: bytes, as: UTF8.self) : String(format: "0x%08X", asbd.mFormatID)
        let rate = (try? await track.load(.estimatedDataRate)).map { Double($0) / 1_000 }
        let info = Format(codec: codec, sampleRate: asbd.mSampleRate, channels: Int(asbd.mChannelsPerFrame), bitsPerSample: bits,
                          formatID: formatID, framesPerPacket: asbd.mFramesPerPacket,
                          estimatedKbps: rate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
        description = info; return info
    }

    private func flacFormat() async throws -> Format {
        let audio = try await LocalAudioPacketProbe.open(url)
        guard audio.format.codecID == kAudioFormatFLAC else {
            await audio.source.stop()
            throw PlaybackError.noSupportedTracks
        }
        var bits = audio.format.bitsPerSample
        if bits == nil { bits = await flacBitDepth() }
        try Task.checkCancellation()
        flac = audio.source
        let info = Format(codec: "FLAC", sampleRate: audio.format.rate, channels: audio.format.channels,
                          bitsPerSample: bits, formatID: "flac", framesPerPacket: audio.format.framesPerPacket,
                          estimatedKbps: nil)
        description = info
        return info
    }

    private func flacBitDepth() async -> Int? {
        guard let header = try? await reader.read(offset: 0, count: 42),
              header.count >= 42, header.prefix(4).elementsEqual("fLaC".utf8), header[4] & 0x7f == 0 else { return nil }
        return Int((header[20] & 1) << 4 | header[21] >> 4) + 1
    }

    func sample(at position: Double, window: Double = 2) async throws -> Double? {
        let info = try await format()
        guard position.isFinite, window.isFinite, window > 0 else { return nil }
        if let flac { return try await flac.packetBitrate(at: max(0, position), window: window) }
        guard let track else { return nil }
        if info.codec == "PCM", let bits = info.bitsPerSample {
            return info.sampleRate * Double(info.channels * bits) / 1000
        }
        if !checkedPacketSource {
            do {
                let header = try await reader.read(offset: 0, count: 16)
                if info.codec == "FLAC", header.prefix(4).elementsEqual("fLaC".utf8) {
                    _ = try await flacFormat()
                } else if ["mp4", "m4a", "m4b", "mov"].contains(url.pathExtension.lowercased())
                            || header.dropFirst(4).prefix(4) == Data("ftyp".utf8) {
                    sampleTable = try await MusicSampleTable.load(reader: reader)
                }
            } catch where error is CancellationError { throw CancellationError() }
            catch { /* Use native packet reading as a fallback. */ }
            checkedPacketSource = true
        }
        if let flac { return try await flac.packetBitrate(at: max(0, position), window: window) }
        if let sampleTable { return sampleTable.bitrate(at: position, window: window) }
        let start = max(0, position)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000), duration: CMTime(seconds: window, preferredTimescale: 48_000))
        guard reader.startReading() else { throw reader.error ?? PlaybackError.noSupportedTracks }
        defer { reader.cancelReading() }
        var measurement = EncodedBitrateWindow(start: start, duration: window)
        for _ in 0..<20_000 {
            try Task.checkCancellation()
            guard let sample = output.copyNextSampleBuffer() else { break }
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            measurement.append(bytes: CMSampleBufferGetTotalSampleSize(sample), time: CMSampleBufferGetPresentationTimeStamp(sample).seconds, duration: CMSampleBufferGetDuration(sample).seconds)
        }
        if reader.status == .failed { throw reader.error ?? PlaybackError.noSupportedTracks }
        return measurement.kilobitsPerSecond
    }
}

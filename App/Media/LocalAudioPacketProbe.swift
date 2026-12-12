import AVFoundation
import AudioToolbox
import Foundation

actor LocalAudioPacketProbe {
    struct Format: Sendable {
        let frames: Int64
        let rate: Double
        let channels: Int
        let codecID: AudioFormatID
        let framesPerPacket: UInt32
        let bitsPerSample: Int?
        var duration: Double { Double(frames) / rate }
    }

    private var file:AudioFileID?
    private var decoder:ExtAudioFileRef?
    private var description:CMAudioFormatDescription?
    private var format:Format?
    private var closed=false
    static func open(_ url:URL) async throws -> (source:LocalAudioPacketProbe,format:Format) {
        let source=LocalAudioPacketProbe()
        let format=try await source.openFile(url)
        return (source,format)
    }
    private func check(_ status:OSStatus) throws {
        guard status==noErr else { throw PlaybackError.nativeDecoder("audio packet reader",status) }
    }
    private func perform<T>(_ operation:() throws -> T) rethrows -> T { try operation() }
    func stop() { closed=true;if let decoder { ExtAudioFileDispose(decoder) };decoder=nil }
    deinit { if let decoder { ExtAudioFileDispose(decoder) } }
    private func openFile(_ url: URL) throws -> Format {
        try check(ExtAudioFileOpenURL(url as CFURL, &decoder))
        guard let decoder else { throw PlaybackError.noSupportedTracks }
        var original = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: original))
        try check(ExtAudioFileGetProperty(decoder, kExtAudioFileProperty_FileDataFormat, &size, &original))
        var frames: Int64 = 0
        size = UInt32(MemoryLayout.size(ofValue: frames))
        try check(ExtAudioFileGetProperty(decoder, kExtAudioFileProperty_FileLengthFrames, &size, &frames))
        guard frames > 0, original.mSampleRate.isFinite, (8_000...384_000).contains(original.mSampleRate),
              (1...2).contains(original.mChannelsPerFrame),
              let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: original.mSampleRate,
                                      channels: original.mChannelsPerFrame, interleaved: true) else {
            throw PlaybackError.noSupportedTracks
        }
        let result = Format(frames: frames, rate: original.mSampleRate, channels: Int(original.mChannelsPerFrame),
                            codecID: original.mFormatID, framesPerPacket: original.mFramesPerPacket,
                            bitsPerSample: original.mBitsPerChannel > 0 ? Int(original.mBitsPerChannel) : nil)
        var client = pcm.streamDescription.pointee
        try check(ExtAudioFileSetProperty(decoder, kExtAudioFileProperty_ClientDataFormat,
                                          UInt32(MemoryLayout.size(ofValue: client)), &client))
        description = pcm.formatDescription
        format = result
        return result
    }

    func packetBitrate(at position: Double, window: Double) async throws -> Double? {
        try perform {
            guard let decoder = self.decoder, let format = self.format, !self.closed,
                  position.isFinite, window.isFinite, window > 0, position < format.duration else { return nil }
            var source = self.file
            if source == nil {
                var size = UInt32(MemoryLayout.size(ofValue: source))
                try self.check(ExtAudioFileGetProperty(decoder, kExtAudioFileProperty_AudioFile, &size, &source))
            }
            guard let source else { return nil }
            let start = Int64(max(0, position * format.rate))
            let end = min(format.duration, position + window) * format.rate
            var index = AudioFramePacketTranslation(mFrame: start, mPacket: 0, mFrameOffsetInPacket: 0)
            var size = UInt32(MemoryLayout.size(ofValue: index))
            try self.check(AudioFileGetProperty(source, kAudioFilePropertyFrameToPacket, &size, &index))
            var packet = index.mPacket
            var frame = start - Int64(index.mFrameOffsetInPacket)
            var upperBound: UInt32 = 0
            size = UInt32(MemoryLayout<UInt32>.size)
            try self.check(AudioFileGetProperty(source, kAudioFilePropertyPacketSizeUpperBound, &size, &upperBound))
            guard (1...1_048_576).contains(upperBound) else { return nil }
            let capacity = min(32, 1_048_576 / Int(upperBound))
            var buffer = Data(count: capacity * Int(upperBound))
            var packets = [AudioStreamPacketDescription](repeating: .init(), count: capacity)
            var bitrate = EncodedBitrateWindow(start: position, duration: window)
            while Double(frame) < end {
                var count = UInt32(capacity)
                var bytes = UInt32(buffer.count)
                let status = buffer.withUnsafeMutableBytes {
                    AudioFileReadPacketData(source, false, &bytes, &packets, packet, &count, $0.baseAddress!)
                }
                if status != kAudioFileEndOfFileError { try self.check(status) }
                if count == 0 { break }
                for info in packets.prefix(Int(count)) {
                    let frames = info.mVariableFramesInPacket > 0 ? info.mVariableFramesInPacket : format.framesPerPacket
                    let nextFrame: Int64
                    if frames > 0 {
                        nextFrame = min(format.frames, frame + Int64(frames))
                    } else {
                        var next = AudioFramePacketTranslation(mFrame: 0, mPacket: packet + 1, mFrameOffsetInPacket: 0)
                        var size = UInt32(MemoryLayout.size(ofValue: next))
                        let translated = AudioFileGetProperty(source, kAudioFilePropertyPacketToFrame, &size, &next)
                        nextFrame = translated == kAudioFileEndOfFileError ? format.frames : min(format.frames, next.mFrame)
                        if translated != kAudioFileEndOfFileError { try self.check(translated) }
                    }
                    guard nextFrame > frame else { return bitrate.kilobitsPerSecond }
                    bitrate.append(bytes: Int(info.mDataByteSize), time: Double(frame) / format.rate,
                                   duration: Double(nextFrame - frame) / format.rate)
                    frame = nextFrame
                    packet += 1
                    if Double(frame) >= end { break }
                }
            }
            return bitrate.kilobitsPerSecond
        }
    }

}

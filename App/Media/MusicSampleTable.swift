import Foundation

struct MusicSampleTable: Sendable {
    private struct Box { let type: String; let payload: Data }
    private struct Run: Sendable { let firstSample: Int; let count: Int; let delta: Int; let firstTick: Int64 }
    private let timescale: Double
    private let shift: Double
    private let fixedSize: Int
    private let sampleCount: Int
    private let sizes: Data
    private let runs: [Run]

    static func load(reader: HTTPRangeReader) async throws -> MusicSampleTable {
        var offset = 0
        for _ in 0..<512 {
            let header = try await reader.read(offset: offset, count: 16)
            guard header.count >= 8 else { throw PlaybackError.malformedContainer("truncated audio container") }
            let type = String(decoding: header[4..<8], as: UTF8.self)
            var size = UInt64(u32(header, 0)), prefix = 8
            if size == 1 { guard header.count >= 16 else { throw PlaybackError.malformedContainer("audio box header") }; size = u64(header, 8); prefix = 16 }
            if size == 0 { guard let length = await reader.length else { throw PlaybackError.rangeUnavailable }; size = UInt64(length - offset) }
            guard size >= prefix, size <= Int.max - offset else { throw PlaybackError.malformedContainer("audio box size") }
            if type == "moov" {
                guard size <= 16 * 1_048_576 else { throw PlaybackError.unsupportedContainer("audio sample index larger than 16 MiB") }
                let data = try await reader.read(offset: offset + prefix, count: Int(size) - prefix)
                return try parse(data)
            }
            offset += Int(size)
        }
        throw PlaybackError.unsupportedContainer("audio sample index unavailable")
    }
    private static func boxes(_ data: Data) throws -> [Box] {
        var offset = 0, output: [Box] = []
        while offset < data.count {
            guard data.count - offset >= 8 else { throw PlaybackError.malformedContainer("audio metadata box") }
            let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
            var size = UInt64(u32(data, offset)), prefix = 8
            if size == 1 { guard data.count - offset >= 16 else { throw PlaybackError.malformedContainer("audio metadata header") }; size = u64(data, offset + 8); prefix = 16 }
            if size == 0 { size = UInt64(data.count - offset) }
            guard size >= prefix, size <= data.count - offset else { throw PlaybackError.malformedContainer("audio metadata size") }
            output.append(Box(type: type, payload: data.subdata(in: (offset + prefix)..<(offset + Int(size))))); offset += Int(size)
        }
        return output
    }
    static func parse(_ data: Data) throws -> MusicSampleTable {
        let root = try boxes(data)
        for trak in root where trak.type == "trak" {
            let children = try boxes(trak.payload)
            guard let mdia = children.first(where: { $0.type == "mdia" }) else { continue }
            let media = try boxes(mdia.payload)
            guard let handler = media.first(where: { $0.type == "hdlr" })?.payload, handler.count >= 12,
                  String(decoding: handler[8..<12], as: UTF8.self) == "soun",
                  let header = media.first(where: { $0.type == "mdhd" })?.payload, header.count >= 24,
                  let minf = media.first(where: { $0.type == "minf" }), let stbl = try boxes(minf.payload).first(where: { $0.type == "stbl" }) else { continue }
            let scaleOffset = header[0] == 1 ? 20 : 12
            guard header.count >= scaleOffset + 4 else { throw PlaybackError.malformedContainer("audio timescale") }
            let scale = Double(u32(header, scaleOffset))
            let tables = try boxes(stbl.payload)
            guard scale > 0, let stsz = tables.first(where: { $0.type == "stsz" })?.payload, stsz.count >= 12,
                  let stts = tables.first(where: { $0.type == "stts" })?.payload, stts.count >= 8 else { throw PlaybackError.unsupportedContainer("audio sample size/timing tables unavailable") }
            let size = Int(u32(stsz,4)), count = Int(u32(stsz,8)), entryCount = Int(u32(stts,4))
            guard count > 0, count <= 100_000_000, entryCount <= (stts.count - 8) / 8,
                  size > 0 || count <= (stsz.count - 12) / 4 else { throw PlaybackError.malformedContainer("audio sample counts") }
            var runs: [Run] = [], sample = 0, tick: Int64 = 0
            for entry in 0..<entryCount {
                let n = Int(u32(stts,8 + entry * 8)), delta = Int(u32(stts,12 + entry * 8))
                let (span, overflow) = Int64(n).multipliedReportingOverflow(by: Int64(delta))
                guard n > 0, delta > 0, !overflow, span <= Int64.max - tick, n <= count - sample else { throw PlaybackError.malformedContainer("audio sample timing") }
                runs.append(Run(firstSample: sample, count: n, delta: delta, firstTick: tick)); sample += n; tick += span
            }
            guard sample == count else { throw PlaybackError.malformedContainer("incomplete audio timing") }
            var shift = 0.0
            if let edits = children.first(where: { $0.type == "edts" }), let list = try boxes(edits.payload).first(where: { $0.type == "elst" })?.payload, list.count >= 20, u32(list,4) > 0 {
                if list[0] == 1, list.count >= 28 { let value = Int64(bitPattern: u64(list,16)); if value >= 0 { shift = Double(value) / scale } }
                else if list[0] == 0 { let value = Int32(bitPattern: u32(list,12)); if value >= 0 { shift = Double(value) / scale } }
            }
            return MusicSampleTable(timescale: scale, shift: shift, fixedSize: size, sampleCount: count,
                sizes: size == 0 ? stsz.subdata(in: 12..<(12 + count * 4)) : Data(), runs: runs)
        }
        throw PlaybackError.noSupportedTracks
    }
    func bitrate(at time: Double, window length: Double = 2) -> Double? {
        guard time.isFinite, time >= 0, length.isFinite, length > 0 else { return nil }
        let start = time + shift, end = start + length
        var window = EncodedBitrateWindow(start: start, duration: length)
        for run in runs {
            let first = Double(run.firstTick) / timescale, duration = Double(run.delta) / timescale
            if first >= end { break }
            if first + Double(run.count) * duration <= start { continue }
            if fixedSize > 0 { return Double(fixedSize) * 8 / duration / 1000 }
            let lower = Int(max(0, min(Double(run.count), floor((start - first) / duration))))
            let upper = Int(max(Double(lower), min(Double(run.count), ceil((end - first) / duration))))
            guard upper - lower <= 200_000 else { return nil }
            for sample in lower..<upper {
                let index = run.firstSample + sample
                guard index < sampleCount else { return nil }
                window.append(bytes: Int(Self.u32(sizes,index * 4)), time: first + Double(sample) * duration, duration: duration)
            }
        }
        return window.kilobitsPerSecond
    }
    private static func u32(_ d: Data, _ p: Int) -> UInt32 { d[p..<(p + 4)].reduce(0) { ($0 << 8) | UInt32($1) } }
    private static func u64(_ d: Data, _ p: Int) -> UInt64 { d[p..<(p + 8)].reduce(0) { ($0 << 8) | UInt64($1) } }
}

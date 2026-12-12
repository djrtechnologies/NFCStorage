import Foundation

// Inspect headers only; sharing does not decode the file.
enum ExternalMedia {
    static let extensions: Set<String> = ["ecdc", "av2", "ivf", "obu"]
    private static let av2Entries: Set<String> = ["av02", "av2E", "av2e"]

    static func shouldShare(_ url: URL) throws -> Bool {
        let ext = url.pathExtension.lowercased()
        if extensions.contains(ext) { return true }
        guard ["mp4", "m4v", "mov"].contains(ext) else { return false }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        var remainingBoxes = 100_000
        return try containsAV2(file, start: 0, end: length, depth: 0, remaining: &remainingBoxes)
    }

    private static func read(_ file: FileHandle, at: UInt64, count: Int) throws -> Data {
        try file.seek(toOffset: at)
        guard let data = try file.read(upToCount: count), data.count == count else { throw InvalidContainer() }
        return data
    }
    private static func uint(_ data: Data) -> UInt64 {
        data.reduce(0) { ($0 << 8) | UInt64($1) }
    }
    private static func containsAV2(_ file: FileHandle, start: UInt64, end: UInt64,
                                    depth: Int, remaining: inout Int, descriptions: Bool = false) throws -> Bool {
        guard depth <= 6 else { throw InvalidContainer() }
        var offset = start
        while offset < end {
            guard remaining > 0, end - offset >= 8 else { throw InvalidContainer() }
            remaining -= 1
            let header = try read(file, at: offset, count: 8)
            let short = uint(header.prefix(4))
            let type = String(decoding: header.suffix(4), as: UTF8.self)
            let headerSize: UInt64 = short == 1 ? 16 : 8
            guard end - offset >= headerSize else { throw InvalidContainer() }
            let size = short == 1 ? try uint(read(file, at: offset + 8, count: 8)) : short == 0 ? end - offset : short
            guard size >= headerSize, size <= end - offset else { throw InvalidContainer() }
            let payload = offset + headerSize, boxEnd = offset + size
            if descriptions {
                if av2Entries.contains(type) { return true }
            } else if ["moov", "trak", "mdia", "minf", "stbl"].contains(type) {
                if try containsAV2(file, start: payload, end: boxEnd, depth: depth + 1, remaining: &remaining) { return true }
            } else if type == "stsd" {
                guard boxEnd - payload >= 8 else { throw InvalidContainer() }
                let info = try read(file, at: payload, count: 8)
                let count = uint(info.suffix(4))
                guard count <= UInt64(remaining), count <= (boxEnd - payload - 8) / 8 else { throw InvalidContainer() }
                if try containsAV2(file, start: payload + 8, end: boxEnd, depth: depth + 1,
                                   remaining: &remaining, descriptions: true) { return true }
            }
            offset = boxEnd
        }
        return false
    }

    private struct InvalidContainer: LocalizedError {
        var errorDescription: String? { "This video file’s container is incomplete or damaged. You can still export it using Save to Files." }
    }
}

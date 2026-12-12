import Foundation

actor HTTPRangeReader {
    static let maximumRead = 262_144
    let length: Int?
    private let data: Data
    private var stopped = false
    init(url: URL, chunkSize: Int = 0, cacheBudget: Int = 0, diskCapacity: Int = 0) {
        data = url.isFileURL ? ((try? Data(contentsOf: url, options: .mappedIfSafe)) ?? Data()) : Data()
        length = data.count
    }
    func read(offset: Int, count: Int) throws -> Data {
        try Task.checkCancellation()
        guard !stopped, offset >= 0, count >= 0, count <= Self.maximumRead, offset <= data.count else { throw PlaybackError.malformedContainer("invalid local media range") }
        return data.subdata(in: offset..<min(data.count,offset+count))
    }
    func cancel() { stopped = true }
}

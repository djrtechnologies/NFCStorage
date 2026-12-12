import Foundation
import CryptoKit

public enum StorageError: LocalizedError, Equatable {
    case transferSizeUnsupported, invalidFormat, damagedFile, noSpace, nameExists, invalidName, invalidMove, wrongCard, interrupted, unsupported, pendingTransfer, changedCard, metadataFull
    public var errorDescription: String? {
        switch self {
        case .transferSizeUnsupported: "This transfer size isn’t supported. Retry using smaller chunks."
        case .invalidFormat: "This card’s directory could not be read safely."
        case .damagedFile: "The file did not pass verification. Scan the card again before using its files."
        case .noSpace: "There isn’t enough available space. Replacing a file needs room for both copies until verification finishes."
        case .nameExists: "An item with that name already exists. Choose Replace Files to replace existing files."
        case .invalidName: "Use a name without slashes, control characters, or more than 120 UTF-8 bytes."
        case .invalidMove: "A folder can’t be moved into itself or one of its subfolders."
        case .wrongCard: "This is a different card. Scan the original card to continue."
        case .interrupted: "The connection ended. Scan the same card to continue."
        case .unsupported: "This card isn’t ready for NFC Storage."
        case .pendingTransfer: "This card has an unfinished transfer. Resume it on the original iPhone, or explicitly discard the unfinished transfer."
        case .changedCard: "The card changed since it was scanned. Scan again before making changes."
        case .metadataFull: "The card’s directory is full. Use fewer items or shorter names."
        }
    }
}

public struct FileEntry: Codable, Identifiable, Equatable, Sendable {
    public var id: UInt16
    public var parent: UInt16
    public var name: String
    public var isDirectory: Bool
    public var size: Int
    public var modified: UInt32
    public var digest: Data
    public var blocks: [UInt16]
    public init(id: UInt16, parent: UInt16 = 0, name: String, isDirectory: Bool = false, size: Int = 0, modified: UInt32 = UInt32(Date().timeIntervalSince1970), digest: Data = Data(), blocks: [UInt16] = []) {
        self.id = id; self.parent = parent; self.name = name; self.isDirectory = isDirectory; self.size = size; self.modified = modified; self.digest = digest; self.blocks = blocks
    }
    public static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 120,
              !name.contains("/"), !name.contains("\\"), !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw StorageError.invalidName }
    }
}

public struct Directory: Codable, Equatable, Sendable {
    public var generation: UInt16
    public var entries: [FileEntry]
    public init(generation: UInt16 = 0, entries: [FileEntry] = []) { self.generation = generation; self.entries = entries }
    public func children(of parent: UInt16) -> [FileEntry] {
        entries.filter { $0.parent == parent }.sorted { a, b in a.isDirectory != b.isDirectory ? a.isDirectory : a.name.localizedStandardCompare(b.name) == .orderedAscending }
    }
    public func validate(totalBlocks: Int? = nil, dataStartBlock:Int=32) throws {
        guard entries.count <= 128, Set(entries.map(\.id)).count == entries.count, !entries.contains(where: { $0.id == 0 }) else { throw StorageError.invalidFormat }
        var occupied = Set<UInt16>(), names = Set<String>()
        for entry in entries {
            try FileEntry.validateName(entry.name)
            let key = "\(entry.parent)/\(entry.name.precomposedStringWithCanonicalMapping.lowercased())"
            guard names.insert(key).inserted, entry.size >= 0, entry.size <= 262_144 else { throw StorageError.invalidFormat }
            if entry.isDirectory {
                guard entry.size == 0, entry.blocks.isEmpty, entry.digest.isEmpty else { throw StorageError.invalidFormat }
            } else {
                guard entry.digest.count == 32 else { throw StorageError.invalidFormat }
                if let totalBlocks {
                    guard entry.blocks.count == (entry.size + 255) / 256 else { throw StorageError.invalidFormat }
                    for block in entry.blocks {
                        guard Int(block) >= dataStartBlock, Int(block) < totalBlocks, occupied.insert(block).inserted else { throw StorageError.invalidFormat }
                    }
                } else { guard entry.blocks.isEmpty else { throw StorageError.invalidFormat } }
            }
            var parent = entry.parent, ancestors: Set<UInt16> = [entry.id]
            while parent != 0 {
                guard ancestors.insert(parent).inserted, let folder = entries.first(where: { $0.id == parent }), folder.isDirectory else { throw StorageError.invalidFormat }
                parent = folder.parent
            }
        }
    }
    public func nextID() throws -> UInt16 {
        for id in UInt16(1)...UInt16.max where !entries.contains(where: { $0.id == id }) { return id }
        throw StorageError.metadataFull
    }
    public mutating func remove(_ id: UInt16) {
        var removed: Set<UInt16> = [id]
        while true {
            let next = Set(entries.filter { removed.contains($0.parent) }.map(\.id)).union(removed)
            if next == removed { break }; removed = next
        }
        entries.removeAll { removed.contains($0.id) }
    }
    public mutating func move(_ id: UInt16, to parent: UInt16, name: String? = nil) throws {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw StorageError.invalidFormat }
        var copy = self
        copy.entries[index].parent = parent
        if let name { try FileEntry.validateName(name); copy.entries[index].name = name }
        do { try copy.validate(totalBlocks: entries.contains(where: { !$0.blocks.isEmpty }) ? 1024 : nil,dataStartBlock:entries.flatMap(\.blocks).contains(where:{$0<32}) ? 16 : 32) }
        catch { throw StorageError.invalidMove }
        self = copy
    }
}

public enum Hash {
    public static func sha256(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
    public static func sha256(file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty { hash.update(data: chunk) }
        return Data(hash.finalize())
    }
}

struct BinaryReader {
    let data: Data
    var at = 0
    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, at <= data.count - count else { throw StorageError.invalidFormat }
        defer { at += count }; return data.subdata(in: at..<at+count)
    }
    mutating func number(_ count: Int) throws -> Int { try take(count).reduce(0) { $0 << 8 | Int($1) } }
}
extension Data {
    mutating func number(_ number: Int, bytes: Int) { for shift in stride(from: (bytes-1)*8, through: 0, by: -8) { append(UInt8(truncatingIfNeeded: number >> shift)) } }
}

public enum Manifest {
    public static func encode(_ directory: Directory, totalBlocks: Int,dataStartBlock:Int=32,metadataLimit:Int=4096) throws -> Data {
        try directory.validate(totalBlocks: totalBlocks,dataStartBlock:dataStartBlock)
        var data = Data((dataStartBlock==16 ? "NFS2" : "NFS1").utf8)
        data.number(Int(directory.generation), bytes: 2); data.number(directory.entries.count, bytes: 2)
        for e in directory.entries.sorted(by: { $0.id < $1.id }) {
            data.number(Int(e.id), bytes: 2); data.number(Int(e.parent), bytes: 2)
            data.append(e.isDirectory ? 1 : 0); data.append(UInt8(e.name.utf8.count))
            data.number(Int(e.modified), bytes: 4); data.number(e.size, bytes: 4); data.number(e.blocks.count, bytes: 2)
            data.append(contentsOf: e.name.utf8)
            if !e.isDirectory { data.append(e.digest) }
            for block in e.blocks { data.number(Int(block), bytes: 2) }
        }
        guard data.count <= metadataLimit else { throw StorageError.metadataFull }; return data
    }
    public static func decode(_ data: Data, totalBlocks: Int,dataStartBlock:Int=32) throws -> Directory {
        var r = BinaryReader(data: data)
        guard try r.take(4) == Data((dataStartBlock==16 ? "NFS2" : "NFS1").utf8) else { throw StorageError.invalidFormat }
        var directory = Directory(generation: UInt16(try r.number(2)))
        let count = try r.number(2); guard count <= 128 else { throw StorageError.invalidFormat }
        for _ in 0..<count {
            let id = UInt16(try r.number(2)), parent = UInt16(try r.number(2)), flags = try r.number(1), nameLength = try r.number(1)
            guard flags <= 1 else { throw StorageError.invalidFormat }
            let modified = UInt32(try r.number(4)), size = try r.number(4), blockCount = try r.number(2)
            guard blockCount <= totalBlocks, let name = String(data: try r.take(nameLength), encoding: .utf8) else { throw StorageError.invalidFormat }
            let digest = flags == 0 ? try r.take(32) : Data()
            var blocks: [UInt16] = []; for _ in 0..<blockCount { blocks.append(UInt16(try r.number(2))) }
            directory.entries.append(.init(id: id, parent: parent, name: name, isDirectory: flags == 1, size: size, modified: modified, digest: digest, blocks: blocks))
        }
        guard r.at == data.count else { throw StorageError.invalidFormat }
        try directory.validate(totalBlocks: totalBlocks,dataStartBlock:dataStartBlock); return directory
    }
    public static func bitmap(_ directory: Directory) -> Data {
        var bits = Data(repeating: 0, count: 128)
        for b in directory.entries.flatMap(\.blocks) { bits[Int(b) / 8] |= 1 << (Int(b) % 8) }
        return bits
    }
}

public enum TagArchive {
    public static let recordType = Data("dylanross.dev:nfc-storage".utf8)
    public static func encode(_ directory: Directory, contents: [UInt16: Data]) throws -> Data {
        try directory.validate()
        var data = Data("NFT1".utf8); data.number(directory.entries.count, bytes: 1)
        for e in directory.entries.sorted(by: { $0.id < $1.id }) {
            data.number(Int(e.id), bytes: 2); data.number(Int(e.parent), bytes: 2)
            data.append(e.isDirectory ? 1 : 0); data.append(UInt8(e.name.utf8.count)); data.number(e.size, bytes: 2)
            data.append(contentsOf: e.name.utf8)
            if !e.isDirectory {
                guard e.size <= 65535 else { throw StorageError.noSpace }
                guard let content = contents[e.id], content.count == e.size, Hash.sha256(content) == e.digest else { throw StorageError.damagedFile }
                data.append(e.digest); data.append(content)
            }
        }
        return data
    }
    public static func decode(_ data: Data) throws -> (Directory, [UInt16: Data]) {
        var r = BinaryReader(data: data)
        guard try r.take(4) == Data("NFT1".utf8) else { throw StorageError.invalidFormat }
        let count = try r.number(1); guard count <= 128 else { throw StorageError.invalidFormat }
        var dir = Directory(), contents: [UInt16: Data] = [:]
        for _ in 0..<count {
            let id = UInt16(try r.number(2)), parent = UInt16(try r.number(2)), flags = try r.number(1), n = try r.number(1), size = try r.number(2)
            guard flags <= 1, let name = String(data: try r.take(n), encoding: .utf8) else { throw StorageError.invalidFormat }
            let digest = flags == 0 ? try r.take(32) : Data()
            if flags == 0 {
                let bytes = try r.take(size); guard Hash.sha256(bytes) == digest else { throw StorageError.damagedFile }; contents[id] = bytes
            }
            dir.entries.append(.init(id: id, parent: parent, name: name, isDirectory: flags == 1, size: size, modified: 0, digest: digest))
        }
        guard r.at == data.count else { throw StorageError.invalidFormat }; try dir.validate(); return (dir, contents)
    }
}

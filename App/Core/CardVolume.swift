import Foundation

public struct CardInfo: Sendable {
    public let protocolVersion:Int
    public var dataStartBlock:Int { protocolVersion==2 ? 16 : 32 }
    public var metadataLimit:Int { protocolVersion==2 ? 2048 : 4096 }
    public let totalBlocks: Int
    public let generation: UInt16
    public let activeLength: Int
    public let stagedLength: Int
    public let activeHash: Data
    public let stagedHash: Data
    public let cardID: Data
    public var hasStaging: Bool { stagedLength > 0 }
    public var capacity: Int { (totalBlocks - dataStartBlock) * 256 }
    public init(data: Data) throws {
        var r = BinaryReader(data: data)
        guard try r.take(4) == Data("NFC1".utf8) else { throw StorageError.unsupported }
        protocolVersion=try r.number(1);guard protocolVersion==1 || protocolVersion==2 else { throw StorageError.unsupported }
        totalBlocks = try r.number(2); generation = UInt16(try r.number(2)); activeLength = try r.number(2); stagedLength = try r.number(2)
        activeHash = try r.take(32); stagedHash = try r.take(32); cardID = try r.take(16)
        guard r.at == data.count, (dataStartBlock+1...1024).contains(totalBlocks), activeLength <= metadataLimit, stagedLength <= metadataLimit else { throw StorageError.invalidFormat }
    }
}

public protocol CardWire {
    func command(_ instruction: UInt8, p1: UInt8, p2: UInt8, data: Data, responseLength: Int) async throws -> Data
}
extension CardWire {
    public func command(_ instruction: UInt8, data: Data = Data(), responseLength: Int = 0) async throws -> Data {
        try await command(instruction, p1: 0, p2: 0, data: data, responseLength: responseLength)
    }
}

public struct IncomingFile: Codable, Sendable {
    public var name: String
    public var bytes: Data
    public init(name: String, bytes: Data) { self.name = name; self.bytes = bytes }
}
public struct TransferPlan: Codable, Sendable {
    public let cardID: Data
    public let baseHash: Data
    public let directory: Directory
    public let manifest: Data
    public let uploads: [UInt16: Data]
    public var dataStartBlock:Int { manifest.prefix(4)==Data("NFS2".utf8) ? 16 : 32 }
    public var token: Data { Hash.sha256(manifest) }
    public var byteCount: Int { uploads.values.reduce(0) { $0 + $1.count } }
    public init(cardID: Data, baseHash: Data, original: Directory, updated: Directory, incoming: [IncomingFile], parent: UInt16, replacing: Bool, totalBlocks: Int,dataStartBlock:Int=32,metadataLimit:Int=4096) throws {
        guard original.generation < UInt16.max else { throw StorageError.metadataFull }
        var next = updated
        next.generation = original.generation + 1
        let occupied = Set(original.entries.flatMap(\.blocks))
        var free = (dataStartBlock..<totalBlocks).map(UInt16.init).filter { !occupied.contains($0) }
        var uploads: [UInt16: Data] = [:]
        for file in incoming {
            try FileEntry.validateName(file.name)
            if let conflict = next.entries.first(where: { $0.parent == parent && $0.name.precomposedStringWithCanonicalMapping.lowercased() == file.name.precomposedStringWithCanonicalMapping.lowercased() }) {
                guard replacing, !conflict.isDirectory else { throw StorageError.nameExists }; next.remove(conflict.id)
            }
            let blockCount = (file.bytes.count + 255) / 256
            guard blockCount <= free.count else { throw StorageError.noSpace }
            let id = try next.nextID(), blocks = Array(free.prefix(blockCount)); free.removeFirst(blockCount)
            next.entries.append(.init(id: id, parent: parent, name: file.name, size: file.bytes.count, digest: Hash.sha256(file.bytes), blocks: blocks))
            uploads[id] = file.bytes
        }
        self.cardID = cardID; self.baseHash = baseHash; self.directory = next
        manifest = try Manifest.encode(next, totalBlocks: totalBlocks,dataStartBlock:dataStartBlock,metadataLimit:metadataLimit); self.uploads = uploads
    }
}

public struct TransferProgress: Sendable {
    public enum Phase: String, Sendable { case reading = "Reading", writing = "Writing", verifying = "Verifying", finishing = "Finishing", installing = "Installing", initializing = "Initializing", removing = "Removing applications" }
    public var phase: Phase
    public var completed: Int
    public var total: Int
    public var bytesPerSecond: Double
    public init(phase: Phase, completed: Int, total: Int, bytesPerSecond: Double = 0) { self.phase = phase; self.completed = completed; self.total = total; self.bytesPerSecond = bytesPerSecond }
}

public struct CardVolume {
    public let wire: any CardWire
    public init(wire: any CardWire) { self.wire = wire }
    public func info() async throws -> CardInfo { try CardInfo(data: await wire.command(0x10, responseLength: 93)) }
    public func mount(_ info: CardInfo) async throws -> Directory {
        if info.activeLength == 0 { return Directory(generation: info.generation) }
        let bytes = try await metadata(length: info.activeLength, staged: false)
        guard Hash.sha256(bytes) == info.activeHash else { throw StorageError.damagedFile }
        let directory = try Manifest.decode(bytes, totalBlocks: info.totalBlocks,dataStartBlock:info.dataStartBlock)
        guard directory.generation == info.generation else { throw StorageError.invalidFormat }; return directory
    }
    public func transferCapabilities() async throws -> CardTransferCapabilities {
        do { return try CardTransferCapabilities(data:await wire.command(0x13,responseLength:10)) }
        catch StorageError.unsupported { return .legacy }
    }
    public func metadata(length:Int,staged:Bool,capabilities:CardTransferCapabilities?=nil) async throws -> Data {
        var profile:CardTransferCapabilities
        if let capabilities { profile=capabilities } else { profile=try await transferCapabilities() }
        var data=Data()
        while data.count<length {
            let offset=data.count,count=min(profile.bulk ? profile.readLimit : 224,length-offset)
            do {
                let chunk=try await wire.command(0x11,p1:staged ? 1 : 0,p2:0,data:Data([UInt8(offset>>8),UInt8(offset&255)]),responseLength:count)
                guard chunk.count==count else { throw StorageError.invalidFormat };data.append(chunk)
            } catch StorageError.transferSizeUnsupported { guard profile.bulk,profile.reduceRead() else { throw StorageError.transferSizeUnsupported } }
        }
        return data
    }
    private func readPart(_ entry:FileEntry,position:Int,profile:inout CardTransferCapabilities) async throws -> Data {
        while true {
            let chunk=try CardTransferChunk(entry:entry,position:position,limit:profile.readLimit,bulk:profile.bulk)
            do {
                let bytes=try await wire.command(profile.bulk ? 0x14 : 0x12,data:chunk.address,responseLength:chunk.count)
                guard bytes.count==chunk.count else { throw StorageError.invalidFormat };return bytes
            } catch StorageError.transferSizeUnsupported { guard profile.bulk,profile.reduceRead() else { throw StorageError.transferSizeUnsupported } }
        }
    }
    private func writePart(_ entry:FileEntry,content:Data,position:Int,profile:inout CardTransferCapabilities) async throws -> Int {
        while true {
            let chunk=try CardTransferChunk(entry:entry,position:position,limit:profile.writeLimit,bulk:profile.bulk)
            var payload=chunk.address;payload.append(content.subdata(in:position..<position+chunk.count))
            do { _=try await wire.command(profile.bulk ? 0x25 : 0x22,data:payload);return chunk.count }
            catch StorageError.transferSizeUnsupported { guard profile.bulk,profile.reduceWrite() else { throw StorageError.transferSizeUnsupported } }
        }
    }
    public func read(_ entry: FileEntry, startingWith prefix:Data=Data(), savePartial:((Data) async throws -> Void)?=nil, progress: ((Int) -> Void)? = nil) async throws -> Data {
        guard !entry.isDirectory,entry.size>=0,prefix.count<=entry.size,entry.blocks.count==(entry.size+255)/256 else { throw StorageError.invalidFormat }
        var profile=try await transferCapabilities()
        var bytes=prefix,lastReported=ProcessInfo.processInfo.systemUptime,lastSaved=ProcessInfo.processInfo.systemUptime
        progress?(bytes.count)
        do {
            while bytes.count<entry.size {
                try Task.checkCancellation()
                let part=try await readPart(entry,position:bytes.count,profile:&profile)
                bytes.append(part)
                let now=ProcessInfo.processInfo.systemUptime
                if now-lastSaved>=0.5 { try await savePartial?(bytes);lastSaved=now }
                if now-lastReported>=0.25 || bytes.count==entry.size { progress?(bytes.count);lastReported=now }
            }
            guard Hash.sha256(bytes)==entry.digest else {
                bytes=Data();try await savePartial?(bytes);throw StorageError.damagedFile
            }
            try await savePartial?(bytes)
            return bytes
        } catch {
            try? await savePartial?(bytes)
            throw error
        }
    }
    public func discardStaging() async throws { _ = try await wire.command(0x24) }
    public func apply(_ plan: TransferPlan, checkpoint:TransferCheckpoint?=nil, saveCheckpoint:((TransferCheckpoint) async throws -> Void)?=nil, progress: @escaping (TransferProgress) -> Void) async throws {
        let info = try await info()
        guard info.cardID == plan.cardID else { throw StorageError.wrongCard }
        if info.activeHash == plan.token { return }
        guard info.activeHash == plan.baseHash, info.generation < UInt16.max, info.generation + 1 == plan.directory.generation else { throw StorageError.changedCard }
        guard !info.hasStaging || info.stagedHash == plan.token else { throw StorageError.pendingTransfer }
        guard plan.dataStartBlock==info.dataStartBlock,plan.manifest.count<=info.metadataLimit else { throw StorageError.invalidFormat }
        try plan.directory.validate(totalBlocks: info.totalBlocks,dataStartBlock:info.dataStartBlock)
        for entry in plan.directory.entries {
            if let source=plan.uploads[entry.id] { guard source.count==entry.size,Hash.sha256(source)==entry.digest else { throw StorageError.damagedFile } }
        }
        var profile=try await transferCapabilities()
        var journal = info.hasStaging && checkpoint?.matches(plan)==true ? checkpoint! : TransferCheckpoint(plan:plan)
        if journal.writtenBytes != plan.byteCount { journal.readback=[:] }
        var gate=TransferProgressGate(),lastSaved=ProcessInfo.processInfo.systemUptime
        func emit(_ value:TransferProgress,force:Bool=false) {
            if gate.accepts(value,at:ProcessInfo.processInfo.systemUptime,force:force) { progress(value) }
        }
        func persist(force:Bool=false) async throws {
            let now=ProcessInfo.processInfo.systemUptime
            if force || now-lastSaved>=0.5 { try await saveCheckpoint?(journal);lastSaved=now }
        }
        do {
            var begin=plan.token
            begin.number(plan.manifest.count,bytes:2);begin.number(Int(info.generation),bytes:2);begin.append(Manifest.bitmap(plan.directory))
            _ = try await wire.command(0x20,data:begin)
            let start=ProcessInfo.processInfo.systemUptime,total=plan.byteCount
            let resumeAt=journal.writtenBytes
            var comparePrefix=info.hasStaging && resumeAt==0,position=0,transferred=0
            emit(.init(phase:.writing,completed:resumeAt,total:total),force:true)
            for entry in plan.directory.entries.sorted(by:{$0.id<$1.id}) {
                guard let content=plan.uploads[entry.id] else { continue }
                var fileOffset=max(0,min(content.count,resumeAt-position))
                while fileOffset<content.count {
                    try Task.checkCancellation()
                    var matched=0
                    if comparePrefix {
                        var comparison=profile;comparison.readLimit=min(profile.readLimit,profile.writeLimit)
                        let previous=try await readPart(entry,position:fileOffset,profile:&comparison)
                        profile.readLimit=min(profile.readLimit,comparison.readLimit)
                        if previous==content.subdata(in:fileOffset..<fileOffset+previous.count) { matched=previous.count }
                        else { comparePrefix=false }
                    }
                    let count:Int
                    if matched>0 { count=matched }
                    else { count=try await writePart(entry,content:content,position:fileOffset,profile:&profile);transferred+=count }
                    fileOffset+=count;journal.writtenBytes=position+fileOffset
                    try await persist()
                    let elapsed=max(0.001,ProcessInfo.processInfo.systemUptime-start)
                    emit(.init(phase:.writing,completed:journal.writtenBytes,total:total,bytesPerSecond:Double(transferred)/elapsed))
                }
                position+=content.count
            }
            journal.writtenBytes=total;try await persist(force:true)
            emit(.init(phase:.writing,completed:total,total:total),force:true)
            var offset=0
            while offset<plan.manifest.count {
                try Task.checkCancellation()
                let count=min(profile.bulk ? profile.writeLimit : 220,plan.manifest.count-offset)
                var payload=Data([UInt8(offset>>8),UInt8(offset&255)]);payload.append(plan.manifest.subdata(in:offset..<offset+count))
                do { _=try await wire.command(profile.bulk ? 0x26 : 0x21,data:payload);offset+=count }
                catch StorageError.transferSizeUnsupported { guard profile.bulk,profile.reduceWrite() else { throw StorageError.transferSizeUnsupported } }
            }
            guard try await metadata(length:plan.manifest.count,staged:true,capabilities:profile)==plan.manifest else { throw StorageError.damagedFile }
            let verifyTotal=plan.directory.entries.reduce(0){$0+$1.size},verifyStart=ProcessInfo.processInfo.systemUptime
            var completed=0,readThisSession=0
            for entry in plan.directory.entries where !entry.isDirectory {
                var bytes=journal.readback[entry.id] ?? Data()
                guard bytes.count<=entry.size else { throw StorageError.invalidFormat }
                emit(.init(phase:.verifying,completed:completed+bytes.count,total:verifyTotal))
                while bytes.count<entry.size {
                    try Task.checkCancellation()
                    let chunk=try await readPart(entry,position:bytes.count,profile:&profile),count=chunk.count
                    bytes.append(chunk);readThisSession+=count;journal.readback[entry.id]=bytes
                    try await persist()
                    emit(.init(phase:.verifying,completed:completed+bytes.count,total:verifyTotal,bytesPerSecond:Double(readThisSession)/max(0.001,ProcessInfo.processInfo.systemUptime-verifyStart)))
                }
                guard Hash.sha256(bytes)==entry.digest else {
                    journal.writtenBytes=0;journal.readback=[:];try await persist(force:true)
                    throw StorageError.damagedFile
                }
                journal.readback[entry.id]=bytes;completed+=entry.size
            }
            try await persist(force:true);try Task.checkCancellation()
            emit(.init(phase:.finishing,completed:total,total:total),force:true)
            _ = try await wire.command(0x23,data:plan.token)
            guard try await self.info().activeHash==plan.token else { throw StorageError.damagedFile }
        } catch {
            try? await persist(force:true)
            throw error
        }
    }
}

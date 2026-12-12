import XCTest
@testable import NFCStorageCore

final class FilesystemTests: XCTestCase {
    func testManifestRoundTripAndUnicodePaths() throws {
        let bytes = Data("hello".utf8)
        let directory = Directory(generation: 3, entries: [.init(id: 1, name: "Documents", isDirectory: true), .init(id: 2, parent: 1, name: "café.txt", size: 5, digest: Hash.sha256(bytes), blocks: [32])])
        XCTAssertEqual(try Manifest.decode(Manifest.encode(directory, totalBlocks: 64), totalBlocks: 64), directory)
    }
    func testRejectsDuplicateBlocksCyclesAndTraversal() throws {
        let digest = Hash.sha256(Data([1]))
        var d = Directory(entries: [.init(id: 1, name: "a", size: 1, digest: digest, blocks: [32]), .init(id: 2, name: "b", size: 1, digest: digest, blocks: [32])])
        XCTAssertThrowsError(try d.validate(totalBlocks: 64))
        d = Directory(entries: [.init(id: 1, parent: 2, name: "a", isDirectory: true), .init(id: 2, parent: 1, name: "b", isDirectory: true)])
        XCTAssertThrowsError(try d.validate())
        for name in ["../file", "a/b", "", ".", "..", "a\\b", "a\n"] { XCTAssertThrowsError(try FileEntry.validateName(name)) }
    }
    func testTagArchiveIntegrityAndAllTruncations() throws {
        let file = Data([0,1,2,3,255]), directory = Directory(entries: [.init(id: 1, name: "x.bin", size: 5, modified: 0, digest: Hash.sha256(file))])
        let data = try TagArchive.encode(directory, contents: [1:file])
        XCTAssertEqual(try TagArchive.decode(data).0, directory)
        XCTAssertEqual(try TagArchive.decode(data).1[1], file)
        for n in 0..<data.count { XCTAssertThrowsError(try TagArchive.decode(Data(data.prefix(n)))) }
        var corrupted = data; corrupted[corrupted.count-1] ^= 1
        XCTAssertThrowsError(try TagArchive.decode(corrupted))
    }
    func testReplacementNeverReusesLiveBlocksAndDeletionReclaims() throws {
        let old = Data(repeating: 1, count: 512)
        let original = Directory(entries: [.init(id: 1, name: "a", size: 512, digest: Hash.sha256(old), blocks: [32,33])])
        let incoming = [IncomingFile(name: "a", bytes: Data(repeating: 2,count: 512))]
        XCTAssertThrowsError(try TransferPlan(cardID: Data(), baseHash: Data(), original: original, updated: original, incoming: incoming, parent: 0, replacing: false, totalBlocks: 36))
        let replacement = try TransferPlan(cardID: Data(), baseHash: Data(), original: original, updated: original, incoming: incoming, parent: 0, replacing: true, totalBlocks: 36)
        XCTAssertEqual(replacement.directory.entries[0].blocks,[34,35])
        XCTAssertThrowsError(try TransferPlan(cardID: Data(), baseHash: Data(), original: original, updated: original, incoming: incoming, parent: 0, replacing: true, totalBlocks: 35))
        var removed = original; removed.remove(1)
        let deletion = try TransferPlan(cardID: Data(), baseHash: Data(), original: original, updated: removed, incoming: [], parent: 0, replacing: false, totalBlocks: 36)
        XCTAssertEqual(Manifest.bitmap(deletion.directory), Data(repeating: 0,count:128))
        let reuse = try TransferPlan(cardID: Data(), baseHash: Data(), original: deletion.directory, updated: deletion.directory, incoming: incoming, parent: 0, replacing: false, totalBlocks: 36)
        XCTAssertEqual(reuse.directory.entries[0].blocks,[32,33])
    }
    func testMalformedManifestsFailWithoutTrapping() throws {
        let d = Directory(entries: [.init(id: 1, name: "file", size: 2,digest: Hash.sha256(Data([1,2])),blocks:[32])])
        let bytes = try Manifest.encode(d,totalBlocks:64)
        for n in 0..<bytes.count { XCTAssertThrowsError(try Manifest.decode(Data(bytes.prefix(n)),totalBlocks:64)) }
        var seed: UInt64 = 7
        for _ in 0..<1000 {
            seed = seed &* 6364136223846793005 &+ 1
            var mutated = bytes; let at = Int(seed % UInt64(bytes.count)); mutated[at] ^= UInt8(truncatingIfNeeded: seed>>8) | 1
            _ = try? Manifest.decode(mutated,totalBlocks:64)
        }
    }
}

final class TestWire: CardWire {
    var totalBlocks = 64
    var instructions:[UInt8]=[]
    var active = Data(), staged = Data(), activeHash = Data(repeating:0,count:32), stageHash = Data(repeating:0,count:32)
    var bitmap = Data(repeating:0,count:128), stageBitmap = Data(repeating:0,count:128)
    var blocks = [UInt16:Data](), generation = 0, staging = false, calls = 0, failAt: Int?, loseCommitResponse = false, corruptRead = false
    let identity = Data(repeating:9,count:16)
    func command(_ instruction: UInt8,p1: UInt8,p2: UInt8,data: Data,responseLength: Int) async throws -> Data {
        instructions.append(instruction)
        calls += 1; if calls == failAt { throw StorageError.interrupted }
        switch instruction {
        case 0x10:
            var d = Data("NFC1".utf8); d.append(1); d.number(totalBlocks,bytes:2); d.number(generation,bytes:2); d.number(active.count,bytes:2); d.number(staging ? staged.count : 0,bytes:2); d.append(activeHash); d.append(staging ? stageHash : Data(repeating:0,count:32)); d.append(identity); return d
        case 0x11:
            let offset = Int(data[0])*256+Int(data[1]), source = p1 == 0 ? active : staged
            return source.subdata(in:offset..<offset+responseLength)
        case 0x12:
            let block = UInt16(data[0])*256+UInt16(data[1]), offset = Int(data[2]); var result = (blocks[block] ?? Data(repeating:0,count:256)).subdata(in:offset..<offset+responseLength)
            if corruptRead, bitmap[Int(block)/8] & (1 << (Int(block)%8)) == 0 { result[0] ^= 1 }
            return result
        case 0x20:
            let token = Data(data.prefix(32)); if staging { guard token == stageHash else { throw StorageError.pendingTransfer }; return Data() }
            guard Int(data[34])*256+Int(data[35]) == generation else { throw StorageError.changedCard }
            stageHash=token; staged=Data(repeating:0,count:Int(data[32])*256+Int(data[33])); stageBitmap=Data(data.suffix(128)); staging=true
        case 0x21:
            let offset=Int(data[0])*256+Int(data[1]); staged.replaceSubrange(offset..<offset+data.count-2,with:data.dropFirst(2))
        case 0x22:
            let block=UInt16(data[0])*256+UInt16(data[1]),offset=Int(data[2])
            guard staging, bitmap[Int(block)/8] & (1 << (Int(block)%8)) == 0 else { throw StorageError.damagedFile }
            var b=blocks[block] ?? Data(repeating:0,count:256); b.replaceSubrange(offset..<offset+data.count-3,with:data.dropFirst(3)); blocks[block]=b
        case 0x23:
            guard staging, Hash.sha256(staged)==stageHash, data==stageHash else { throw StorageError.damagedFile }
            active=staged; activeHash=stageHash; bitmap=stageBitmap; generation += 1; staging=false
            if loseCommitResponse { loseCommitResponse=false; throw StorageError.interrupted }
        case 0x24: staging=false
        default: throw StorageError.unsupported
        }
        return Data()
    }
}
final class TransferTests: XCTestCase {
    func makePlan(_ wire: TestWire) throws -> TransferPlan {
        try TransferPlan(cardID: wire.identity,baseHash:wire.activeHash,original:Directory(),updated:Directory(),incoming:[.init(name:"data.bin",bytes:Data((0..<800).map { UInt8(truncatingIfNeeded:$0) }))],parent:0,replacing:false,totalBlocks:64)
    }
    func testEveryCommandInterruptionResumes() async throws {
        let reference=TestWire(), plan=try makePlan(reference); try await CardVolume(wire:reference).apply(plan) {_ in}
        for failure in 1...reference.calls {
            let wire=TestWire(), volume=CardVolume(wire:wire); wire.failAt=failure
            do { try await volume.apply(plan) {_ in} } catch { XCTAssertEqual(error as? StorageError,.interrupted) }
            if wire.activeHash != plan.token { XCTAssertTrue(wire.active.isEmpty) }
            wire.failAt=nil
            try await volume.apply(plan) {_ in}
            let info=try await volume.info(), directory=try await volume.mount(info)
            XCTAssertEqual(directory,plan.directory)
            let content=try await volume.read(directory.entries[0]); XCTAssertEqual(content,plan.uploads[directory.entries[0].id])
        }
    }
    func testOver200KBAcrossBanksResumesAndReadsBackExactly() async throws {
        let wire=TestWire();wire.totalBlocks=896
        let volume=CardVolume(wire:wire),payload=Data((0..<205_101).map{UInt8(truncatingIfNeeded:$0)})
        let plan=try TransferPlan(cardID:wire.identity,baseHash:wire.activeHash,original:Directory(),updated:Directory(),incoming:[.init(name:"large.bin",bytes:payload)],parent:0,replacing:false,totalBlocks:wire.totalBlocks)
        wire.failAt=501
        do {try await volume.apply(plan){_ in};XCTFail("Expected injected interruption")}catch{XCTAssertEqual(error as? StorageError,.interrupted)}
        XCTAssertTrue(wire.active.isEmpty,"An interrupted large write cannot publish a partial file")
        wire.failAt=nil;try await volume.apply(plan){_ in}
        let info=try await volume.info(),directory=try await volume.mount(info)
        let file=try XCTUnwrap(directory.entries.first)
        XCTAssertGreaterThan(Set(file.blocks.map{Int($0)/16}).count,48)
        let readback=try await volume.read(file)
        XCTAssertEqual(readback,payload)
        XCTAssertEqual(Hash.sha256(readback),Hash.sha256(payload))
    }
    func testLostCommitResponseIsIdempotent() async throws {
        let wire=TestWire(), plan=try makePlan(wire), volume=CardVolume(wire:wire); wire.loseCommitResponse=true
        do { try await volume.apply(plan) {_ in}; XCTFail() } catch {}
        try await volume.apply(plan) {_ in}; XCTAssertEqual(wire.generation,1)
    }
    func testBadReadbackNeverCommits() async throws {
        let wire=TestWire(), plan=try makePlan(wire), volume=CardVolume(wire:wire); wire.corruptRead=true
        do { try await volume.apply(plan) {_ in}; XCTFail() } catch { XCTAssertEqual(error as? StorageError,.damagedFile) }
        XCTAssertTrue(wire.active.isEmpty); XCTAssertEqual(wire.generation,0)
    }
}

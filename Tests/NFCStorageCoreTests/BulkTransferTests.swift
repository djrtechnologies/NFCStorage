import XCTest
@testable import NFCStorageCore

private final class BulkWire:CardWire {
    let card=TestWire()
    var readLimit=4096,writeLimit=4096,budget:Int?,calls=0
    var commands:[UInt8]=[]
    var payloadReads=0,payloadWrites=0,corrupt=false
    init() { card.totalBlocks=864 }
    func command(_ ins:UInt8,p1:UInt8,p2:UInt8,data:Data,responseLength:Int) async throws -> Data {
        if let budget,calls>=budget { throw TransferPause.sessionLimit };calls+=1;commands.append(ins)
        switch ins {
        case 0x10:
            var info=try await card.command(ins,p1:p1,p2:p2,data:data,responseLength:responseLength);info[4]=2;return info
        case 0x13:return Data([78,70,66,50,1,16,0,16,0,1])
        case 0x11:
            if responseLength>readLimit { throw StorageError.transferSizeUnsupported }
            return try await card.command(ins,p1:p1,p2:p2,data:data,responseLength:responseLength)
        case 0x14,0x25:
            let block=Int(data[0])*256+Int(data[1]),offset=Int(data[2]),count=ins==0x14 ? responseLength : data.count-3
            guard count<=(ins==0x14 ? readLimit : writeLimit) else { throw StorageError.transferSizeUnsupported }
            guard block>=16,block<card.totalBlocks,count>0,(block%16)*256+offset+count<=4096 else { throw StorageError.invalidFormat }
            if ins==0x25 {
                guard card.staging else { throw StorageError.pendingTransfer }
                for target in block...(block+(offset+count-1)/256) {
                    guard card.bitmap[target/8] & (1<<(target%8))==0,card.stageBitmap[target/8] & (1<<(target%8)) != 0 else { throw StorageError.damagedFile }
                }
            }
            var result=Data()
            for i in 0..<count {
                let address=block*256+offset+i,key=UInt16(address/256),within=address%256
                if ins==0x14 { result.append((card.blocks[key] ?? Data(repeating:0,count:256))[within]) }
                else { var bytes=card.blocks[key] ?? Data(repeating:0,count:256);bytes[within]=data[3+i];card.blocks[key]=bytes }
            }
            if ins==0x14 { payloadReads+=1;if corrupt { result[0] ^= 1 } } else { payloadWrites+=1 }
            return result
        case 0x26:
            guard data.count-2<=writeLimit else { throw StorageError.transferSizeUnsupported }
            return try await card.command(0x21,p1:p1,p2:p2,data:data,responseLength:responseLength)
        default:return try await card.command(ins,p1:p1,p2:p2,data:data,responseLength:responseLength)
        }
    }
}
final class BulkTransferTests:XCTestCase {
    private func plan(_ wire:BulkWire,size:Int=210_000) throws -> TransferPlan {
        try TransferPlan(cardID:wire.card.identity,baseHash:wire.card.activeHash,original:Directory(),updated:Directory(),incoming:[.init(name:"video.zip",bytes:Data((0..<size).map{UInt8(truncatingIfNeeded:$0*17)}))],parent:0,replacing:false,totalBlocks:wire.card.totalBlocks,dataStartBlock:16,metadataLimit:2048)
    }
    func test210KBUses52BulkWritesAnd52VerificationReads() async throws {
        let wire=BulkWire(),p=try plan(wire),volume=CardVolume(wire:wire)
        try await volume.apply(p){_ in}
        XCTAssertEqual(wire.payloadWrites,52);XCTAssertEqual(wire.payloadReads,52)
        let info=try await volume.info();XCTAssertEqual(info.dataStartBlock,16);XCTAssertEqual(info.capacity,217_088)
        let directory=try await volume.mount(info);XCTAssertEqual(directory,p.directory)
        let read=try await volume.read(directory.entries[0]);XCTAssertEqual(read,p.uploads[directory.entries[0].id])
        XCTAssertEqual(wire.payloadReads,104)
    }
    func testTransportDownshiftsWithoutSkippingBytes() async throws {
        let wire=BulkWire();wire.readLimit=1024;wire.writeLimit=512
        let p=try plan(wire)
        try await CardVolume(wire:wire).apply(p){_ in}
        XCTAssertEqual(wire.payloadWrites,411);XCTAssertEqual(wire.payloadReads,206)
        let result=try await CardVolume(wire:wire).read(p.directory.entries[0]);XCTAssertEqual(result,p.uploads[p.directory.entries[0].id])
    }
    func testInterrupted210KBWriteAndReadResumeAtDifferentChunkSizes() async throws {
        let wire=BulkWire(),p=try plan(wire)
        var checkpoint:TransferCheckpoint?
        wire.budget=17
        do { try await CardVolume(wire:wire).apply(p,saveCheckpoint:{checkpoint=$0}){_ in};XCTFail() } catch is TransferPause {}
        XCTAssertTrue(wire.card.active.isEmpty)
        let saved=try XCTUnwrap(checkpoint);XCTAssertGreaterThan(saved.writtenBytes,0)
        wire.budget=nil;wire.readLimit=1024;wire.writeLimit=512
        try await CardVolume(wire:wire).apply(p,checkpoint:saved,saveCheckpoint:{checkpoint=$0}){_ in}
        let entry=p.directory.entries[0]
        var partial=Data();wire.calls=0;wire.budget=15
        do { _=try await CardVolume(wire:wire).read(entry,savePartial:{partial=$0});XCTFail() } catch is TransferPause {}
        XCTAssertGreaterThan(partial.count,0)
        wire.budget=nil;wire.readLimit=4096
        let data=try await CardVolume(wire:wire).read(entry,startingWith:partial)
        XCTAssertEqual(data,p.uploads[entry.id])
    }
    func testPartialAcknowledgedChunkAndCorruptionNeverCommit() async throws {
        let wire=BulkWire(),p=try plan(wire,size:10_001)
        wire.corrupt=true
        do { try await CardVolume(wire:wire).apply(p){_ in};XCTFail() } catch { XCTAssertEqual(error as? StorageError,.damagedFile) }
        XCTAssertTrue(wire.card.active.isEmpty)
        wire.corrupt=false
        let saved=TransferCheckpoint(plan:p,writtenBytes:220)
        try await CardVolume(wire:wire).apply(p,checkpoint:saved){_ in}
        XCTAssertEqual(wire.card.activeHash,p.token)
    }
    func testPlannerStopsAtGapsBanksAndPartialEnd() throws {
        let entry=FileEntry(id:1,name:"a",size:6*256-7,digest:Data(repeating:0,count:32),blocks:[30,31,32,35,36,37])
        XCTAssertEqual(try CardTransferChunk(entry:entry,position:0,limit:4096,bulk:true).count,512)
        XCTAssertEqual(try CardTransferChunk(entry:entry,position:512,limit:4096,bulk:true).count,256)
        XCTAssertEqual(try CardTransferChunk(entry:entry,position:768,limit:4096,bulk:true).count,761)
        XCTAssertEqual(try CardTransferChunk(entry:entry,position:769,limit:4096,bulk:true).offset,1)
    }
    func testNewMetadataLimitAndReservedBlockProtection() throws {
        let entry=FileEntry(id:1,name:"a",size:1,digest:Hash.sha256(Data([1])),blocks:[15])
        XCTAssertThrowsError(try Manifest.encode(Directory(entries:[entry]),totalBlocks:864,dataStartBlock:16,metadataLimit:2048))
        let wire=BulkWire();XCTAssertNoThrow(try plan(wire))
        wire.card.totalBlocks=832 // 208,896 bytes after the 4 KB directory reserve.
        XCTAssertThrowsError(try plan(wire))
    }
}

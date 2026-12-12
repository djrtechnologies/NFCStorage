import XCTest
@testable import NFCStorageCore

private final class SessionBudgetWire:CardWire {
    let card:TestWire
    var remaining:Int
    init(_ card:TestWire,commands:Int) { self.card=card;remaining=commands }
    func command(_ instruction:UInt8,p1:UInt8,p2:UInt8,data:Data,responseLength:Int) async throws -> Data {
        guard remaining>0 else { throw TransferPause.sessionLimit }
        remaining-=1
        return try await card.command(instruction,p1:p1,p2:p2,data:data,responseLength:responseLength)
    }
}
final class CheckpointTests:XCTestCase {
    private func plan(_ card:TestWire,size:Int) throws -> TransferPlan {
        try TransferPlan(cardID:card.identity,baseHash:card.activeHash,original:Directory(),updated:Directory(),incoming:[.init(name:"archive.zip",bytes:Data((0..<size).map{UInt8(truncatingIfNeeded:$0)}))],parent:0,replacing:false,totalBlocks:card.totalBlocks)
    }
    func testFreshWriteDoesNotReadTargetUntilVerification() async throws {
        let card=TestWire(),p=try plan(card,size:800)
        try await CardVolume(wire:card).apply(p){_ in}
        let firstRead=try XCTUnwrap(card.instructions.firstIndex(of:0x12))
        let metadataRead=try XCTUnwrap(card.instructions.firstIndex(of:0x11))
        XCTAssertGreaterThan(firstRead,metadataRead,"Fresh writes must not issue read-before-write APDUs")
    }
    func testLargeWriteAndVerificationAdvanceAcrossShortSessionsAndAppRelaunch() async throws {
        let card=TestWire();card.totalBlocks=896
        let p=try plan(card,size:178_460)
        var journal:TransferCheckpoint?,pauses=0,verificationPauses=0,lastWritten=0,lastReadback=0
        for _ in 0..<50 {
            let volume=CardVolume(wire:SessionBudgetWire(card,commands:180))
            do {
                try await volume.apply(p,checkpoint:journal,saveCheckpoint:{journal=$0}){_ in}
                break
            } catch is TransferPause {
                pauses+=1
                let saved=try XCTUnwrap(journal)
                XCTAssertGreaterThanOrEqual(saved.writtenBytes,lastWritten)
                let readback=saved.readback.values.reduce(0){$0+$1.count}
                if readback>0 { verificationPauses+=1;XCTAssertGreaterThan(readback,lastReadback) }
                lastWritten=saved.writtenBytes;lastReadback=readback
                XCTAssertTrue(card.active.isEmpty,"No partial archive may become committed")
                journal=try JSONDecoder().decode(TransferCheckpoint.self,from:JSONEncoder().encode(saved))
            }
        }
        XCTAssertGreaterThan(pauses,2);XCTAssertGreaterThan(verificationPauses,1)
        XCTAssertEqual(card.activeHash,p.token)
        let volume=CardVolume(wire:card),directory=try await volume.mount(volume.info())
        let file=try XCTUnwrap(directory.entries.first)
        let readback=try await volume.read(file)
        XCTAssertEqual(readback,p.uploads[file.id])
    }
    func testLegacyPendingTransferWithoutCheckpointResumes() async throws {
        let card=TestWire();card.totalBlocks=896
        let p=try plan(card,size:178_460),volume=CardVolume(wire:card)
        card.failAt=501
        do {try await volume.apply(p){_ in};XCTFail()}catch{}
        card.failAt=nil
        var journal:TransferCheckpoint?
        try await volume.apply(p,saveCheckpoint:{journal=$0}){_ in}
        XCTAssertEqual(card.activeHash,p.token)
        XCTAssertEqual(journal?.writtenBytes,p.byteCount)
    }
    func testCheckpointFromDifferentTransferIsNotTrusted() async throws {
        let card=TestWire(),p=try plan(card,size:600)
        let other=try plan(card,size:800)
        let stale=TransferCheckpoint(plan:other,writtenBytes:other.byteCount,readback:[1:Data(repeating:0,count:800)])
        try await CardVolume(wire:card).apply(p,checkpoint:stale){_ in}
        XCTAssertEqual(card.activeHash,p.token)
        XCTAssertGreaterThan(card.instructions.filter{$0==0x22}.count,0)
    }
    func testProgressFloodIsBoundedAtTheSource() {
        var gate=TransferProgressGate(interval:0.25),accepted=0
        for i in 0...4000 {
            if gate.accepts(.init(phase:.writing,completed:i,total:4000),at:Double(i)*17/4000) {accepted+=1}
        }
        XCTAssertLessThanOrEqual(accepted,70)
        XCTAssertTrue(gate.accepts(.init(phase:.verifying,completed:0,total:4000),at:17))
    }
}

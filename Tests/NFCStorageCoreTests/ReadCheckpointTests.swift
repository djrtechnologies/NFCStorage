import XCTest
@testable import NFCStorageCore

private final class ReadBudgetWire:CardWire {
    let card:TestWire
    var remaining:Int
    init(_ card:TestWire,commands:Int) { self.card=card;remaining=commands }
    func command(_ instruction:UInt8,p1:UInt8,p2:UInt8,data:Data,responseLength:Int) async throws -> Data {
        guard remaining>0 else { throw TransferPause.sessionLimit }
        remaining-=1
        return try await card.command(instruction,p1:p1,p2:p2,data:data,responseLength:responseLength)
    }
}
final class ReadCheckpointTests:XCTestCase {
    private func fixture(size:Int) async throws -> (TestWire,FileEntry,Data) {
        let card=TestWire();card.totalBlocks=896
        let data=Data((0..<size).map{UInt8(truncatingIfNeeded:$0)})
        let plan=try TransferPlan(cardID:card.identity,baseHash:card.activeHash,original:Directory(),updated:Directory(),incoming:[.init(name:"archive.zip",bytes:data)],parent:0,replacing:false,totalBlocks:card.totalBlocks)
        try await CardVolume(wire:card).apply(plan){_ in}
        return (card,try XCTUnwrap(plan.directory.entries.first),data)
    }
    func testLargeReadResumesAcrossDisconnectionsAndRelaunchWithoutRereadingPrefix() async throws {
        let (card,entry,data)=try await fixture(size:178_460)
        var journal=ReadCheckpoint(cardID:"card",manifestHash:card.activeHash,entry:entry)
        var pauses=0,lastCount=0,finished:Data?
        card.instructions=[]
        for _ in 0..<30 {
            do {
                finished=try await CardVolume(wire:ReadBudgetWire(card,commands:151)).read(entry,startingWith:journal.bytes,savePartial:{journal.bytes=$0})
                break
            } catch is TransferPause {
                pauses+=1
                XCTAssertGreaterThan(journal.bytes.count,lastCount);lastCount=journal.bytes.count
                journal=try JSONDecoder().decode(ReadCheckpoint.self,from:JSONEncoder().encode(journal))
                XCTAssertTrue(journal.matches(cardID:"card",manifestHash:card.activeHash,entry:entry))
            }
        }
        XCTAssertGreaterThan(pauses,2);XCTAssertEqual(finished,data)
        XCTAssertEqual(card.instructions.filter{$0==0x12}.count,((data.count/256)*2)+(data.count%256+223)/224,"Successful read chunks must not be fetched again")
        XCTAssertFalse(card.instructions.contains(0x22),"Reading never writes the card")
    }
    func testWrongIdentityDirectoryOrFileCannotReuseCheckpoint() async throws {
        let (card,entry,data)=try await fixture(size:777)
        let journal=ReadCheckpoint(cardID:"card",manifestHash:card.activeHash,entry:entry,bytes:Data(data.prefix(224)))
        XCTAssertFalse(journal.matches(cardID:"other",manifestHash:card.activeHash,entry:entry))
        XCTAssertFalse(journal.matches(cardID:"card",manifestHash:Data(repeating:0,count:32),entry:entry))
        var changed=entry;changed.name="changed.zip"
        XCTAssertFalse(journal.matches(cardID:"card",manifestHash:card.activeHash,entry:changed))
    }
    func testCorruptPartialNeverReturnsFileAndClearsRecoveryBytes() async throws {
        let (card,entry,_)=try await fixture(size:777)
        var saved=Data(repeating:0xff,count:123)
        do {
            _=try await CardVolume(wire:card).read(entry,startingWith:saved,savePartial:{saved=$0})
            XCTFail("Corrupt prefix must fail SHA-256")
        } catch { XCTAssertEqual(error as? StorageError,.damagedFile) }
        XCTAssertTrue(saved.isEmpty)
    }
    func testPartialOffsetsAndCompletedPrefix() async throws {
        let (card,entry,data)=try await fixture(size:777)
        for offset in [1,123,224,255,256,257,776,777] {
            let result=try await CardVolume(wire:card).read(entry,startingWith:Data(data.prefix(offset)))
            XCTAssertEqual(result,data)
        }
    }
}

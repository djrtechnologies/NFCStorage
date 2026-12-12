import XCTest
@testable import NFCStorageCore

final class RecoveryStatusTests:XCTestCase {
    private func plan() throws -> TransferPlan {
        try TransferPlan(cardID:Data(repeating:1,count:16),baseHash:Data(repeating:0,count:32),original:Directory(),updated:Directory(),incoming:[.init(name:"archive.zip",bytes:Data(repeating:42,count:178_460))],parent:0,replacing:false,totalBlocks:896)
    }
    func testWrittenArchiveWithPartialReadbackIsVerificationPending() throws {
        let plan=try plan(),id=try XCTUnwrap(plan.directory.entries.first?.id)
        let checkpoint=TransferCheckpoint(plan:plan,writtenBytes:178_460,readback:[id:Data(repeating:42,count:50_688)])
        let status=TransferRecoveryStatus(plan:plan,checkpoint:checkpoint)
        XCTAssertEqual(status.phase,.verifying)
        XCTAssertEqual(status.writtenBytes,178_460)
        XCTAssertEqual(status.verifiedBytes,50_688)
        XCTAssertEqual(status.verificationTotal,178_460)
        let relaunched=try JSONDecoder().decode(TransferCheckpoint.self,from:JSONEncoder().encode(checkpoint))
        XCTAssertEqual(TransferRecoveryStatus(plan:plan,checkpoint:relaunched),status)
    }
    func testWritingAndMissingCheckpointAreNotCalledVerified() throws {
        let plan=try plan()
        XCTAssertEqual(TransferRecoveryStatus(plan:plan,checkpoint:nil).phase,.transfer)
        XCTAssertEqual(TransferRecoveryStatus(plan:plan,checkpoint:.init(plan:plan,writtenBytes:69_000)).phase,.writing)
    }
    func testReadbackCompletionStillRequiresFinalCommit() throws {
        let plan=try plan(),id=try XCTUnwrap(plan.directory.entries.first?.id)
        let status=TransferRecoveryStatus(plan:plan,checkpoint:.init(plan:plan,writtenBytes:plan.byteCount,readback:[id:Data(repeating:42,count:plan.byteCount)]))
        XCTAssertEqual(status.phase,.verifying,"Byte counts alone cannot mark a transfer complete before SHA-256 and commit")
    }
}

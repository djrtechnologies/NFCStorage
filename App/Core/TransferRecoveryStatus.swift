import Foundation

public struct TransferRecoveryStatus: Equatable, Sendable {
    public enum Phase: Sendable { case transfer, writing, verifying }
    public let phase:Phase
    public let writtenBytes:Int
    public let writeTotal:Int
    public let verifiedBytes:Int
    public let verificationTotal:Int
    public init(plan:TransferPlan,checkpoint:TransferCheckpoint?) {
        writeTotal=plan.byteCount
        verificationTotal=plan.directory.entries.reduce(0){$0+$1.size}
        guard let checkpoint,checkpoint.matches(plan) else {
            phase = .transfer;writtenBytes=0;verifiedBytes=0;return
        }
        writtenBytes=checkpoint.writtenBytes
        verifiedBytes=writtenBytes==writeTotal ? plan.directory.entries.reduce(0) { sum,entry in
            sum+min(entry.size,checkpoint.readback[entry.id]?.count ?? 0)
        } : 0
        phase=writtenBytes<writeTotal ? .writing : .verifying
    }
}

import Foundation

public enum TransferPause: LocalizedError {
    case sessionLimit
    public var errorDescription:String? { "Progress saved. Scan the same card to continue the transfer." }
}

public struct TransferCheckpoint: Codable, Sendable {
    public let cardID:Data
    public let token:Data
    public var writtenBytes:Int
    public var readback:[UInt16:Data]
    public init(plan:TransferPlan,writtenBytes:Int=0,readback:[UInt16:Data]=[:]) {
        self.cardID=plan.cardID;self.token=plan.token;self.writtenBytes=writtenBytes;self.readback=readback
    }
    public func matches(_ plan:TransferPlan)->Bool {
        cardID==plan.cardID && token==plan.token && (0...plan.byteCount).contains(writtenBytes)
    }
}

struct TransferProgressGate {
    let interval:TimeInterval
    private var lastTime:TimeInterval?
    private var lastPhase:TransferProgress.Phase?
    private var lastCompleted:Int?
    init(interval:TimeInterval=0.25) { self.interval=interval }
    mutating func accepts(_ value:TransferProgress,at time:TimeInterval,force:Bool=false)->Bool {
        let changedPhase=value.phase != lastPhase
        let final=value.completed==value.total && value.completed != lastCompleted
        guard force || changedPhase || final || (lastTime.map({time-$0>=interval}) ?? true) else { return false }
        lastTime=time;lastPhase=value.phase;lastCompleted=value.completed;return true
    }
}

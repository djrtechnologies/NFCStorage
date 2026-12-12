import Foundation

public struct ReadCheckpoint:Codable,Sendable {
    public let cardID:String
    public let manifestHash:Data
    public let entry:FileEntry
    public var bytes:Data
    public init(cardID:String,manifestHash:Data,entry:FileEntry,bytes:Data=Data()) {
        self.cardID=cardID;self.manifestHash=manifestHash;self.entry=entry;self.bytes=bytes
    }
    public func matches(cardID:String,manifestHash:Data,entry:FileEntry)->Bool {
        self.cardID==cardID && self.manifestHash==manifestHash && self.entry==entry && bytes.count<=entry.size
    }
}

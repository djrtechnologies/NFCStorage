import Foundation

public struct CardTransferCapabilities:Equatable,Sendable {
    public var bulk:Bool
    public var readLimit:Int
    public var writeLimit:Int
    public static let legacy=CardTransferCapabilities(bulk:false,readLimit:224,writeLimit:220)
    public init(bulk:Bool,readLimit:Int,writeLimit:Int) { self.bulk=bulk;self.readLimit=readLimit;self.writeLimit=writeLimit }
    public init(data:Data) throws {
        guard data.count==10,Data(data.prefix(4))==Data("NFB2".utf8),data[4]==1,data[9]==1 else { throw StorageError.invalidFormat }
        let read=Int(data[5])*256+Int(data[6]),write=Int(data[7])*256+Int(data[8])
        guard (256...4096).contains(read),(256...4096).contains(write) else { throw StorageError.invalidFormat }
        self.init(bulk:true,readLimit:read,writeLimit:write)
    }
    mutating func reduceRead()->Bool { guard readLimit>128 else { return false };readLimit=Self.smaller(readLimit);return true }
    mutating func reduceWrite()->Bool { guard writeLimit>128 else { return false };writeLimit=Self.smaller(writeLimit);return true }
    private static func smaller(_ size:Int)->Int { [4096,2048,1024,512,256,128].first(where:{$0<size}) ?? 128 }
}

struct CardTransferChunk {
    let block:UInt16
    let offset:Int
    let count:Int
    init(entry:FileEntry,position:Int,limit:Int,bulk:Bool) throws {
        guard position>=0,position<entry.size,entry.blocks.count==(entry.size+255)/256,limit>0 else { throw StorageError.invalidFormat }
        let index=position/256,offset=position%256,block=entry.blocks[index]
        guard block>=(bulk ? 16 : 32),block<1024 else { throw StorageError.invalidFormat }
        var extent=256-offset
        if bulk {
            var next=index+1
            while next<entry.blocks.count,entry.blocks[next]==entry.blocks[next-1]+1,Int(entry.blocks[next])/16==Int(block)/16 {
                extent+=256;next+=1
            }
        }
        self.block=block;self.offset=offset;self.count=min(limit,extent,entry.size-position)
    }
    var address:Data { Data([UInt8(block>>8),UInt8(block&255),UInt8(offset)]) }
}

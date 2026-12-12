import Foundation
import zlib

public enum ZIPError: LocalizedError {
    case invalid, compressed, encrypted, damaged
    public var errorDescription: String? {
        switch self {
        case .invalid: "This ZIP archive couldn’t be opened."
        case .compressed: "This ZIP uses a compression method that isn’t supported."
        case .encrypted: "Password-protected ZIP archives aren’t supported."
        case .damaged: "This item didn’t pass the ZIP integrity check."
        }
    }
}
public struct ZIPItem: Identifiable, Sendable {
    public var id: String { path }
    public let path: String
    public let isDirectory: Bool
    public let size: Int
    let packedSize: Int
    let method: UInt16
    let offset: Int
    let crc: UInt32
    public var name: String { path.split(separator:"/").last.map(String.init) ?? path }
}
public struct ZIPArchive: Identifiable, Sendable {
    public let id = UUID()
    public let name: String
    public let items: [ZIPItem]
    private let bytes: Data
    public init(data: Data, name: String) throws {
        guard data.count >= 22, data.count <= 262_144 else { throw ZIPError.invalid }
        func u(_ at: Int,_ n: Int) throws -> UInt32 {
            guard at >= 0, at <= data.count-n, (1...4).contains(n) else { throw ZIPError.invalid }
            return (0..<n).reduce(0) { $0 | UInt32(data[at+$1]) << ($1*8) }
        }
        var end: Int?
        for p in stride(from:data.count-22,through:max(0,data.count-65557),by:-1) {
            if try u(p,4)==0x06054B50, p+22+Int(try u(p+20,2))==data.count { end=p;break }
        }
        guard let end, try u(end+4,2)==0, try u(end+6,2)==0, try u(end+8,2)==u(end+10,2) else { throw ZIPError.invalid }
        let count=Int(try u(end+10,2)), centralSize=Int(try u(end+12,4)), central=Int(try u(end+16,4))
        guard count<=4096,central<=end,centralSize==end-central else { throw ZIPError.invalid }
        var at=central, entries:[ZIPItem]=[], paths=Set<String>(), folders=Set<String>(), expandedTotal=0
        for _ in 0..<count {
            guard try u(at,4)==0x02014B50,at<=end-46 else { throw ZIPError.invalid }
            let flags=try u(at+8,2),method=try u(at+10,2),crc=try u(at+16,4),packed=Int(try u(at+20,4)),size=Int(try u(at+24,4))
            guard flags&1==0 else { throw ZIPError.encrypted }
            guard method==0 || method==8 else { throw ZIPError.compressed }
            guard method != 0 || packed==size, size<=64*1024*1024, expandedTotal<=128*1024*1024-size else { throw ZIPError.invalid }
            expandedTotal+=size
            let names=Int(try u(at+28,2)),extra=Int(try u(at+30,2)),comment=Int(try u(at+32,2)),local=Int(try u(at+42,4))
            guard names>0,names<=2048,at+46+names+extra+comment<=end,try u(at+34,2)==0 else { throw ZIPError.invalid }
            let raw=data.subdata(in:at+46..<at+46+names)
            guard let path=String(data:raw,encoding:.utf8) ?? (flags&0x800==0 ? String(data:raw,encoding:.isoLatin1) : nil), !path.hasPrefix("/"),!path.contains("\\"),!path.contains(":"),!path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw ZIPError.invalid }
            let components=path.split(separator:"/",omittingEmptySubsequences:false), isFolder=path.hasSuffix("/")
            let parts=isFolder ? Array(components.dropLast()) : components
            guard !parts.isEmpty,!parts.contains(where: { $0.isEmpty || $0=="." || $0==".." }),paths.insert(path).inserted else { throw ZIPError.invalid }
            guard local<=central-30,try u(local,4)==0x04034B50,try u(local+8,2)==method,try u(local+6,2)&1==0 else { throw ZIPError.invalid }
            let localNames=Int(try u(local+26,2)),localExtra=Int(try u(local+28,2)),offset=local+30+localNames+localExtra
            guard localNames==names,local+30+localNames<=central,data.subdata(in:local+30..<local+30+localNames)==raw,offset<=central,packed<=central-offset, !isFolder || size==0 else { throw ZIPError.invalid }
            entries.append(.init(path:path,isDirectory:isFolder,size:size,packedSize:packed,method:UInt16(method),offset:offset,crc:crc))
            if parts.count>1 { for n in 1..<parts.count { folders.insert(parts.prefix(n).joined(separator:"/")+"/") } }
            at+=46+names+extra+comment
        }
        guard at==end else { throw ZIPError.invalid }
        for folder in folders where !paths.contains(folder) { entries.append(.init(path:folder,isDirectory:true,size:0,packedSize:0,method:0,offset:0,crc:0)) }
        let filePaths=Set(entries.filter { !$0.isDirectory }.map(\.path))
        guard !entries.contains(where: { $0.isDirectory && filePaths.contains(String($0.path.dropLast())) }) else { throw ZIPError.invalid }
        self.bytes=data;self.name=name;self.items=entries
    }
    public func children(of folder: String = "") -> [ZIPItem] {
        items.filter { item in
            guard item.path.hasPrefix(folder),item.path != folder else { return false }
            let rest=String(item.path.dropFirst(folder.count)),name=item.isDirectory ? String(rest.dropLast()) : rest
            return !name.contains("/")
        }.sorted { a,b in a.isDirectory != b.isDirectory ? a.isDirectory : a.name.localizedStandardCompare(b.name) == .orderedAscending }
    }
    public func contents(of item: ZIPItem) throws -> Data {
        guard !item.isDirectory,let stored=items.first(where:{$0.path==item.path}),stored.offset>=0,stored.offset<=bytes.count-stored.packedSize else { throw ZIPError.invalid }
        let packed=bytes.subdata(in:stored.offset..<stored.offset+stored.packedSize)
        let data:Data
        if stored.method==0 { data=packed }
        else { data=try Self.inflate(packed,expandedSize:stored.size) }
        guard data.count==stored.size,Self.crc32(data)==stored.crc else { throw ZIPError.damaged };return data
    }
    private static func inflate(_ packed:Data,expandedSize:Int) throws -> Data {
        guard expandedSize>=0,expandedSize<=64*1024*1024 else { throw ZIPError.invalid }
        var stream=z_stream()
        guard inflateInit2_(&stream,-MAX_WBITS,ZLIB_VERSION,Int32(MemoryLayout<z_stream>.size))==Z_OK else { throw ZIPError.damaged }
        defer { inflateEnd(&stream) }
        var output=Data(repeating:0,count:max(1,expandedSize+1))
        let capacity=output.count
        let status=packed.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { target in
                stream.next_in=UnsafeMutablePointer(mutating:source.bindMemory(to:Bytef.self).baseAddress)
                stream.avail_in=uInt(packed.count)
                stream.next_out=target.bindMemory(to:Bytef.self).baseAddress
                stream.avail_out=uInt(capacity)
                return zlib.inflate(&stream,Z_FINISH)
            }
        }
        guard status==Z_STREAM_END,stream.total_in==packed.count,stream.total_out==expandedSize else { throw ZIPError.damaged }
        output.count=expandedSize;return output
    }

    public func validateContents() throws { for item in items where !item.isDirectory { _ = try contents(of:item) } }
    public static func crc32(_ data: Data) -> UInt32 {
        var crc=UInt32.max
        for byte in data { crc ^= UInt32(byte);for _ in 0..<8 { crc = (crc>>1) ^ (crc&1 == 0 ? 0 : 0xEDB88320) } }
        return ~crc
    }
}

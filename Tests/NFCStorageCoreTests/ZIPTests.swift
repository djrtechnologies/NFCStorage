import XCTest
@testable import NFCStorageCore
private extension Data {
    mutating func little(_ value: UInt32,_ count: Int) { for shift in 0..<count { append(UInt8(truncatingIfNeeded:value >> (shift*8))) } }
}
private func storedZIP(_ files: [(String,Data)], method: UInt32 = 0, flags: UInt32 = 0) -> Data {
    var output=Data(),central=Data()
    for (name,bytes) in files {
        let text=Data(name.utf8),offset=output.count,crc=ZIPArchive.crc32(bytes)
        output.little(0x04034B50,4);output.little(20,2);output.little(flags,2);output.little(method,2);output.little(0,4);output.little(crc,4);output.little(UInt32(bytes.count),4);output.little(UInt32(bytes.count),4);output.little(UInt32(text.count),2);output.little(0,2);output.append(text);output.append(bytes)
        central.little(0x02014B50,4);central.little(20,2);central.little(20,2);central.little(flags,2);central.little(method,2);central.little(0,4);central.little(crc,4);central.little(UInt32(bytes.count),4);central.little(UInt32(bytes.count),4);central.little(UInt32(text.count),2);central.little(0,2);central.little(0,2);central.little(0,2);central.little(0,2);central.little(0,4);central.little(UInt32(offset),4);central.append(text)
    }
    let offset=output.count;output.append(central);output.little(0x06054B50,4);output.little(0,2);output.little(0,2);output.little(UInt32(files.count),2);output.little(UInt32(files.count),2);output.little(UInt32(central.count),4);output.little(UInt32(offset),4);output.little(0,2);return output
}
final class ZIPTests: XCTestCase {
    func testStoredArchiveFoldersAndExactBytes() throws {
        let zip=try ZIPArchive(data:storedZIP([("Music/song.ecdc",Data([1,2,3])),("Docs/Empty/",Data()),("hello.txt",Data("hello".utf8))]),name:"files.zip")
        XCTAssertEqual(zip.children().map(\.name),["Docs","Music","hello.txt"])
        let file=try XCTUnwrap(zip.children(of:"Music/").first)
        XCTAssertEqual(try zip.contents(of:file),Data([1,2,3]));try zip.validateContents()
    }
    func testUnsafePathsCompressionEncryptionAndCRC() throws {
        for name in ["../bad","/bad","a/../bad","a\\b","a//b","a:b","."] { XCTAssertThrowsError(try ZIPArchive(data:storedZIP([(name,Data([1]))]),name:"bad.zip")) }
        XCTAssertThrowsError(try ZIPArchive(data:storedZIP([("a",Data([1]))],method:99),name:"unsupported.zip"))
        XCTAssertThrowsError(try ZIPArchive(data:storedZIP([("a",Data([1]))],flags:1),name:"encrypted.zip"))
        var damaged=storedZIP([("a",Data([1,2,3]))]);damaged[31]^=1
        let archive=try ZIPArchive(data:damaged,name:"damaged.zip")
        XCTAssertThrowsError(try archive.validateContents())
        XCTAssertThrowsError(try ZIPArchive(data:storedZIP([("a",Data()),("a",Data())]),name:"duplicate.zip"))
        XCTAssertThrowsError(try ZIPArchive(data:storedZIP([("a",Data()),("a/b",Data())]),name:"conflict.zip"))
    }
    func testDeflatedArchiveFolderNavigationAndExactExtraction() throws {
        let data=try XCTUnwrap(Data(base64Encoded:"UEsDBBQAAAAIAHujil0AAAAAAgAAAAAAAAAGAAAATXVzaWMvAwBQSwMEFAAAAAgAe6OKXaPXqO8/AAAA4BUAABAAAABNdXNpYy9yZWFkbWUudHh07cmxDYAgEADA3il+HTtrOyNvKCAY2D9xDYu79mq2NuKZo8cV9+jvzLWyxLkfW3XOOeecc84555xzzjn32/sAUEsDBBQAAAAIAHujil0AAAAAAgAAAAAAAAAOAAAARG9jcy9lbXB0eS50eHQDAFBLAwQUAAAACAB7o4pdtUKtmAcAAAAFAAAACQAAAGhlbGxvLnR4dEtOTDu8EgBQSwECFAMUAAAACAB7o4pdAAAAAAIAAAAAAAAABgAAAAAAAAAAABAA/UEAAAAATXVzaWMvUEsBAhQDFAAAAAgAe6OKXaPXqO8/AAAA4BUAABAAAAAAAAAAAAAAAIABJgAAAE11c2ljL3JlYWRtZS50eHRQSwECFAMUAAAACAB7o4pdAAAAAAIAAAAAAAAADgAAAAAAAAAAAAAAgAGTAAAARG9jcy9lbXB0eS50eHRQSwECFAMUAAAACAB7o4pdtUKtmAcAAAAFAAAACQAAAAAAAAAAAAAAgAHBAAAAaGVsbG8udHh0UEsFBgAAAAAEAAQA5QAAAO8AAAAAAA=="))
        let zip=try ZIPArchive(data:data,name:"compressed.zip")
        try zip.validateContents()
        XCTAssertEqual(zip.children().map(\.name),["Docs","Music","hello.txt"])
        let nested=try XCTUnwrap(zip.children(of:"Music/").first)
        XCTAssertEqual(try zip.contents(of:nested),Data(String(repeating:"hello from a compressed ZIP\n",count:200).utf8))
        let empty=try XCTUnwrap(zip.children(of:"Docs/").first)
        XCTAssertEqual(try zip.contents(of:empty),Data())
        var damaged=data
        damaged[nested.offset+2]^=0x40
        let corrupt=try ZIPArchive(data:damaged,name:"bad.zip")
        XCTAssertThrowsError(try corrupt.validateContents())
    }
    func testTruncatedArchiveAndEmptyArchive() throws {
        let data=storedZIP([("nested/file",Data([1,2,3]))])
        for count in 0..<data.count { XCTAssertThrowsError(try ZIPArchive(data:Data(data.prefix(count)),name:"cut.zip")) }
        XCTAssertTrue(try ZIPArchive(data:storedZIP([]),name:"empty.zip").items.isEmpty)
    }
}

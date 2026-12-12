import XCTest
@testable import NFCStorageCore

private func unhex(_ text: String) -> Data { let a=Array(text);return Data(stride(from:0,to:a.count,by:2).map { UInt8(String(a[$0...$0+1]),radix:16)! }) }
final class SCP02Tests: XCTestCase {
    func testDefaultKeySessionAndChainedMACVector() throws {
        let response=Data(repeating:0,count:10)+unhex("00021234A0A1A2A3A4A5D1E5B45BA6055E55")
        var channel=try SCP02(hostChallenge:unhex("0102030405060708"),initializeResponse:response)
        XCTAssertEqual(channel.sessionENC,unhex("46D3493F928897B5C27A514E1FD787D9"))
        XCTAssertEqual(channel.sessionMAC,unhex("DB089822DAC8F7208CBC65C061239FF9"))
        XCTAssertEqual(channel.hostCryptogram,unhex("1E4249E52475E31D"))
        XCTAssertEqual(try channel.externalAuthenticate(),unhex("84820100101E4249E52475E31DF5FD06667396C825"))
        XCTAssertEqual(try channel.wrap(instruction:0xF2,p1:0x20,p2:2,data:unhex("4F09F04E464353544F5245")),unhex("84F22002134F09F04E464353544F5245897C026B07C4EB15"))
    }
    func testWrongKeyAndMalformedResponsesNeverAuthenticate() throws {
        let response=Data(repeating:0,count:10)+unhex("00021234A0A1A2A3A4A5D1E5B45BA6055E55")
        XCTAssertThrowsError(try SCP02(hostChallenge:unhex("0102030405060708"),initializeResponse:response,key:Data(repeating:0,count:16)))
        for count in 0..<response.count { XCTAssertThrowsError(try SCP02(hostChallenge:Data(repeating:1,count:8),initializeResponse:Data(response.prefix(count)))) }
    }
}

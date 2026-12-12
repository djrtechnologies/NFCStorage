import Foundation
import CommonCrypto

public enum ProvisioningError: LocalizedError {
    case invalidResponse, keyMismatch, cryptoFailure, oversizedCommand
    public var errorDescription: String? {
        switch self {
        case .invalidResponse: "The card returned an unsupported initialization response."
        case .keyMismatch: "The card didn’t validate with the configured management key. Installation stopped before authentication."
        case .cryptoFailure: "The installation session couldn’t be prepared."
        case .oversizedCommand: "The installation command exceeds the card’s supported size."
        }
    }
}

public struct SCP02 {
    public static let defaultKey = Data((0x40...0x4F).map(UInt8.init))
    public let sessionENC: Data
    public let sessionMAC: Data
    public let hostCryptogram: Data
    private var previousMAC: Data?
    public init(hostChallenge: Data, initializeResponse: Data, key: Data = defaultKey) throws {
        guard hostChallenge.count == 8, initializeResponse.count == 28, initializeResponse[11] == 2, key.count == 16 else { throw ProvisioningError.invalidResponse }
        let sequence = initializeResponse.subdata(in: 12..<14)
        sessionENC = try Self.derive(key: key, constant: 0x0182, sequence: sequence)
        sessionMAC = try Self.derive(key: key, constant: 0x0101, sequence: sequence)
        let challenge = initializeResponse.subdata(in: 12..<20)
        let expected = try Self.cryptogram(key: sessionENC, data: hostChallenge+challenge)
        guard Self.equal(expected, initializeResponse.subdata(in: 20..<28)) else { throw ProvisioningError.keyMismatch }
        hostCryptogram = try Self.cryptogram(key: sessionENC, data: challenge+hostChallenge)
    }
    public mutating func externalAuthenticate() throws -> Data {
        try wrap(instruction: 0x82, p1: 1, p2: 0, data: hostCryptogram)
    }
    public mutating func wrap(instruction: UInt8, p1: UInt8 = 0, p2: UInt8 = 0, data: Data) throws -> Data {
        guard data.count <= 239 else { throw ProvisioningError.oversizedCommand }
        let header = Data([0x84, instruction, p1, p2, UInt8(data.count+8)])
        let iv: Data
        if let previousMAC { iv = try Self.des(previousMAC, key: Data(sessionMAC.prefix(8)), ecb: true) }
        else { iv = Data(repeating: 0, count: 8) }
        let mac = try Self.retailMAC(header+data, key: sessionMAC, iv: iv)
        previousMAC = mac
        return header+data+mac
    }
    static func equal(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }; var difference: UInt8 = 0
        for (x,y) in zip(a,b) { difference |= x^y }; return difference == 0
    }
    public static func derive(key: Data, constant: UInt16, sequence: Data) throws -> Data {
        guard sequence.count == 2 else { throw ProvisioningError.invalidResponse }
        var input = Data([UInt8(constant >> 8), UInt8(constant & 255)]); input.append(sequence); input.append(Data(repeating:0,count:12))
        return try tripleDES(input, key: key)
    }
    public static func cryptogram(key: Data, data: Data) throws -> Data { Data(try tripleDES(padded(data), key: key).suffix(8)) }
    public static func retailMAC(_ data: Data, key: Data, iv: Data = Data(repeating: 0,count:8)) throws -> Data {
        guard key.count == 16 else { throw ProvisioningError.cryptoFailure }
        let cbc = try des(padded(data), key: Data(key.prefix(8)), iv: iv)
        let intermediate = try des(Data(cbc.suffix(8)), key: Data(key.suffix(8)), ecb: true, decrypt: true)
        return try des(intermediate, key: Data(key.prefix(8)), ecb: true)
    }
    static func padded(_ data: Data) -> Data { var d=data;d.append(0x80);while d.count%8 != 0 { d.append(0) };return d }
    static func tripleDES(_ data: Data, key: Data) throws -> Data {
        guard key.count == 16 else { throw ProvisioningError.cryptoFailure }
        return try crypt(data, key: key+key.prefix(8), algorithm: CCAlgorithm(kCCAlgorithm3DES), iv: Data(repeating:0,count:8), ecb: false, decrypt: false)
    }
    static func des(_ data: Data, key: Data, iv: Data = Data(repeating:0,count:8), ecb: Bool = false, decrypt: Bool = false) throws -> Data {
        try crypt(data, key: key, algorithm: CCAlgorithm(kCCAlgorithmDES), iv: iv, ecb: ecb, decrypt: decrypt)
    }
    static func crypt(_ data: Data, key: Data, algorithm: CCAlgorithm, iv: Data, ecb: Bool, decrypt: Bool) throws -> Data {
        guard !data.isEmpty, data.count%8 == 0, iv.count == 8 else { throw ProvisioningError.cryptoFailure }
        var output=Data(repeating:0,count:data.count+8), moved=0
        let capacity=output.count
        let status=output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in key.withUnsafeBytes { keyBytes in iv.withUnsafeBytes { ivBytes in
                CCCrypt(CCOperation(decrypt ? kCCDecrypt : kCCEncrypt),algorithm,CCOptions(ecb ? kCCOptionECBMode : 0),keyBytes.baseAddress,key.count,ivBytes.baseAddress,input.baseAddress,data.count,out.baseAddress,capacity,&moved)
            } } }
        }
        guard status == kCCSuccess else { throw ProvisioningError.cryptoFailure }; output.count=moved;return output
    }
}

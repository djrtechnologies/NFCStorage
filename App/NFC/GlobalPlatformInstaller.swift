#if os(iOS)
import Foundation
import CoreNFC
import Security
import NFCStorageCore

struct GPISOTransport: GPWire {
    let tag: NFCISO7816Tag
    func exchange(_ bytes: Data) async throws -> GPResponse {
        guard bytes.count>=5 else { throw ProvisioningError.invalidResponse }
        let payload: Data, le: Int
        if bytes.count==5 { payload=Data();le=bytes[4]==0 ? 256 : Int(bytes[4]) }
        else {
            let length=Int(bytes[4]);guard length>0,bytes.count==length+6 else { throw ProvisioningError.invalidResponse }
            payload=bytes.subdata(in:5..<5+length);le=bytes.last==0 ? 256 : Int(bytes.last!)
        }
        let apdu=NFCISO7816APDU(instructionClass:bytes[0],instructionCode:bytes[1],p1Parameter:bytes[2],p2Parameter:bytes[3],data:payload,expectedResponseLength:le)
        return try await withCheckedThrowingContinuation { continuation in
            tag.sendCommand(apdu:apdu) { data,sw1,sw2,error in
                if let error { continuation.resume(throwing:error) }
                else { continuation.resume(returning:.init(data:data,status:UInt16(sw1)<<8|UInt16(sw2))) }
            }
        }
    }
}

public struct CardSetupLog {
    public static var url: URL { FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("NFCStorage/card-setup.log") }
    private static let lock=NSLock()
    public static func begin() { lock.lock();defer{lock.unlock()};try? FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true);try? Data().write(to:url,options:.atomic) }
    public static func append(_ text: String) {
        lock.lock();defer{lock.unlock()}
        let line=Data("\(Date()) | \(text)\n".utf8)
        if let file=try? FileHandle(forWritingTo:url) { defer{try? file.close()};_ = try? file.seekToEnd();try? file.write(contentsOf:line) }
    }
}

public struct GlobalPlatformInstaller {
    public static func client(tag: NFCISO7816Tag, key: Data) async throws -> GPClient {
        var random=[UInt8](repeating:0,count:8)
        guard SecRandomCopyBytes(kSecRandomDefault,random.count,&random)==errSecSuccess else { throw ProvisioningError.cryptoFailure }
        let client=GPClient(wire:GPISOTransport(tag:tag),trace:CardSetupLog.append)
        try await client.open(hostChallenge:Data(random),key:key)
        return client
    }
    public static func bundledLoad(bundle:Bundle = .main) throws -> Data {
        guard let url=bundle.url(forResource:"NFCStorage",withExtension:"load") else { throw NFCFailure.message("The bundled storage application is missing.") }
        return try Data(contentsOf:url)
    }
    public static func selectStorage(tag: NFCISO7816Tag) async throws -> ConnectedCard {
        let select=NFCISO7816APDU(instructionClass:0,instructionCode:0xA4,p1Parameter:4,p2Parameter:0,data:GPClient.appletAID,expectedResponseLength:256)
        _ = try await ISOCardWire.send(tag,select)
        return try await ConnectedCard.open(.iso7816(tag),storageSelected:true)
    }
}
#endif

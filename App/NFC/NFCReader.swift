#if os(iOS)
import Foundation
import CoreNFC
import NFCStorageCore

public struct NFCCardSnapshot: Codable, Identifiable {
    // Tested: JCOP J3R452 read/write; NTAG216 blank-card reads (888 raw bytes).
    public enum Kind: String, Codable { case javaCard = "Storage Card", ntag216 = "NTAG216", ndef = "NDEF Card" }
    public var id: String
    public var name: String
    public var kind: Kind
    public var directory: Directory
    public var capacity: Int
    public var used: Int
    public var writable: Bool
    public var fingerprint: Data
    public var cardID: Data?
    public var totalBlocks: Int?
    public var dataStartBlock:Int? = nil
    public var pending = false
    public var foreign = false
    public var scanned = Date()
    public var available: Int { max(0, capacity-used) }
}

public enum NFCFailure: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

public final class NFCReader: NSObject, NFCTagReaderSessionDelegate {
    public override init() { super.init() }
    public static let appletAID = GPClient.appletAID
    private var session:NFCTagReaderSession?
    private var work:((ConnectedCard) async throws -> Void)?
    private var continuation:CheckedContinuation<Void,Error>?
    private var task:Task<Void,Never>?
    private var detecting=false,managementSession=false,resumableTransfer=false,invalidating=false
    private var outcome:Result<Void,Error>?
    private var deadline:TimeInterval?
    private var nextSessionAt:TimeInterval = 0

    @MainActor public func scan(management:Bool=false,resumableTransfer:Bool=false,message:String="Hold your iPhone near the card.",work:@escaping(ConnectedCard) async throws -> Void) async throws {
        guard NFCTagReaderSession.readingAvailable else { throw NFCFailure.message("NFC scanning requires a compatible iPhone. It isn’t available in the simulator.") }
        guard session==nil else { throw NFCFailure.message("Finish the current scan first.") }
        let delay=nextSessionAt-ProcessInfo.processInfo.systemUptime
        if delay>0 { try await Task.sleep(for:.milliseconds(Int(delay*1000)+1)) }
        try Task.checkCancellation()
        guard session==nil else { throw NFCFailure.message("Finish the current scan first.") }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation=continuation;self.work=work;detecting=false;managementSession=management
                self.resumableTransfer=resumableTransfer;outcome=nil;invalidating=false
                deadline=resumableTransfer ? ProcessInfo.processInfo.systemUptime+45 : nil
                session=NFCTagReaderSession(pollingOption:[.iso14443],delegate:self,queue:.main)
                session?.alertMessage=message;session?.begin()
            }
        } onCancel: { DispatchQueue.main.async {
            guard let session=self.session else { return }
            self.task?.cancel();self.finish(session,error:CancellationError())
        } }
    }
    @MainActor public func setMessage(_ message:String) { guard !invalidating else { return };session?.alertMessage=message }
    public func tagReaderSessionDidBecomeActive(_ session:NFCTagReaderSession) {}
    public func tagReaderSession(_ session:NFCTagReaderSession,didInvalidateWithError error:Error) {
        guard self.session === session else { return }
        invalidating=true
        if outcome==nil { outcome = .failure(error) }
        let finishingTask=task;finishingTask?.cancel()
        Task { @MainActor in
            await finishingTask?.value
            guard self.session === session else { return }
            let continuation=self.continuation,result=self.outcome ?? .failure(error)
            self.session=nil;self.continuation=nil;self.task=nil;self.work=nil;self.outcome=nil;self.deadline=nil
            self.detecting=false;self.invalidating=false
            self.nextSessionAt=ProcessInfo.processInfo.systemUptime+1.5
            continuation?.resume(with:result)
        }
    }
    public func tagReaderSession(_ session:NFCTagReaderSession,didDetect tags:[NFCTag]) {
        guard self.session === session,!detecting,!invalidating else { return }
        guard tags.count==1,let tag=tags.first else { session.alertMessage="Present just one card.";session.restartPolling();return }
        detecting=true
        session.connect(to:tag) { error in
            guard self.session === session,!self.invalidating else { return }
            if let error { self.finish(session,error:error);return }
            self.task=Task { @MainActor in
                do {
                    let card=try await ConnectedCard.open(tag,management:self.managementSession,transferDeadline:self.deadline)
                    try await self.work?(card)
                    self.finish(session,error:nil)
                } catch { self.finish(session,error:error) }
            }
        }
    }
    private func finish(_ session:NFCTagReaderSession,error:Error?) {
        guard self.session === session,outcome==nil else { return }
        outcome=error.map{.failure($0)} ?? .success(())
        guard !invalidating else { return };invalidating=true
        if let error {
            let native=error as NSError
            let paused=resumableTransfer && (error is TransferPause || error is CancellationError || native.domain=="NFCError")
            if paused { session.alertMessage="Transfer paused. Progress saved. Scan again to continue.";session.invalidate() }
            else { session.invalidate(errorMessage:error.localizedDescription) }
        } else { session.alertMessage="Done";session.invalidate() }
    }
}

public struct ISOCardWire: CardWire {
    public let tag: NFCISO7816Tag
    public var deadline:TimeInterval? = nil
    public init(tag:NFCISO7816Tag,deadline:TimeInterval?=nil) { self.tag=tag;self.deadline=deadline }
    public func command(_ instruction: UInt8, p1: UInt8, p2: UInt8, data: Data, responseLength: Int) async throws -> Data {
        try Task.checkCancellation()
        if let deadline,ProcessInfo.processInfo.systemUptime>=deadline { throw TransferPause.sessionLimit }
        let apdu = NFCISO7816APDU(instructionClass: 0x80, instructionCode: instruction, p1Parameter: p1, p2Parameter: p2, data: data, expectedResponseLength: responseLength == 0 ? -1 : responseLength)
        return try await Self.send(tag, apdu)
    }
    public static func send(_ tag: NFCISO7816Tag, _ apdu: NFCISO7816APDU) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            tag.sendCommand(apdu: apdu) { data, sw1, sw2, error in
                if let error {
                    let e=error as NSError
                    if e.domain=="NFCError",[3,4,5,105].contains(e.code),((apdu.data?.count ?? 0)>255 || apdu.expectedResponseLength>256) { continuation.resume(throwing:StorageError.transferSizeUnsupported) }
                    else { continuation.resume(throwing:error) };return
                }
                guard sw1 == 0x90 && sw2 == 0 else {
                    let error: Error
                    switch (sw1,sw2) {
                    case (0x6A,0x82),(0x6D,0): error = StorageError.unsupported
                    case (0x67,0),(0x6C,_): error = StorageError.transferSizeUnsupported
                    case (0x69,0x85): error = StorageError.pendingTransfer
                    case (0x6A,0x84): error = StorageError.noSpace
                    default: error = NFCFailure.message("The card couldn’t complete this operation. Your previous directory is preserved.")
                    }
                    continuation.resume(throwing: error); return
                }
                continuation.resume(returning: data)
            }
        }
    }
}

public final class ConnectedCard {
    public let identifier: String
    public let volume: CardVolume?
    public let ndef: NFCNDEFTag
    public let isNTAG216: Bool
    public let iso: NFCISO7816Tag?
    private var scannedContents: [UInt16:Data]?
    private init(id: Data, ndef: NFCNDEFTag, volume: CardVolume?, isNTAG216: Bool = false, iso: NFCISO7816Tag? = nil) {
        identifier = id.map { String(format: "%02x", $0) }.joined(); self.ndef = ndef; self.volume = volume; self.isNTAG216 = isNTAG216; self.iso = iso
    }
    public static func open(_ tag: NFCTag, management: Bool = false, storageSelected: Bool = false, transferDeadline:TimeInterval? = nil) async throws -> ConnectedCard {
        switch tag {
        case .iso7816(let iso):
            let isStorage = !management && (storageSelected || [GPClient.appletAID,GPClient.legacyAppletAID].contains(where:{$0.map{String(format:"%02X",$0)}.joined()==iso.initialSelectedAID.uppercased()}))
            return .init(id:iso.identifier,ndef:iso,volume:isStorage ? CardVolume(wire:ISOCardWire(tag:iso,deadline:transferDeadline)) : nil,iso:iso)
        case .miFare(let tag):
            let version: Data? = try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                tag.sendMiFareCommand(commandPacket: Data([0x60])) { data, error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data) }
                }
            }
            let is216 = version.map { $0.count == 8 && $0[1] == 4 && $0[2] == 4 && $0[6] == 0x13 } ?? false
            return .init(id: tag.identifier, ndef: tag, volume: nil, isNTAG216: is216)
        default: throw StorageError.unsupported
        }
    }
    public func readNDEF() async throws -> NFCNDEFMessage? {
        try await withCheckedThrowingContinuation { continuation in
            ndef.readNDEF { message, error in
                if let error {
                    if (error as NSError).code == NFCReaderError.Code.ndefReaderSessionErrorZeroLengthMessage.rawValue { continuation.resume(returning: nil) } else { continuation.resume(throwing: error) }
                } else { continuation.resume(returning: message) }
            }
        }
    }
    public func status() async throws -> (NFCNDEFStatus, Int) {
        try await withCheckedThrowingContinuation { continuation in
            ndef.queryNDEFStatus { status, capacity, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: (status, capacity)) }
            }
        }
    }
    public static func fingerprint(_ message: NFCNDEFMessage?) -> Data {
        var bytes = Data()
        for record in message?.records ?? [] {
            bytes.append(record.typeNameFormat.rawValue)
            for field in [record.type, record.identifier, record.payload] {
                var length = UInt32(field.count).bigEndian; withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }; bytes.append(field)
            }
        }
        return Hash.sha256(bytes)
    }
    public func snapshot() async throws -> NFCCardSnapshot {
        if let volume {
            let info = try await volume.info(), directory = try await volume.mount(info)
            return .init(id: info.cardID.map { String(format: "%02x", $0) }.joined(), name: "Storage Card", kind: .javaCard, directory: directory, capacity: info.capacity, used: directory.entries.flatMap(\.blocks).count * 256, writable: true, fingerprint: info.activeHash, cardID: info.cardID, totalBlocks: info.totalBlocks,dataStartBlock:info.dataStartBlock, pending: info.hasStaging)
        }
        let (status, capacity) = try await status()
        guard status != .notSupported else { throw StorageError.unsupported }
        let message = try await readNDEF()
        var directory = Directory(); var foreign = false
        if let records = message?.records, !records.isEmpty {
            if records.count == 1, records[0].typeNameFormat == .nfcExternal, records[0].type == TagArchive.recordType {
                let decoded = try TagArchive.decode(records[0].payload)
                directory = decoded.0; scannedContents = decoded.1
            } else { foreign = true }
        }
        return .init(id: identifier, name: isNTAG216 ? "NTAG216" : "NDEF Card", kind: isNTAG216 ? .ntag216 : .ndef, directory: directory, capacity: capacity, used: message?.length ?? 0, writable: status == .readWrite && !foreign, fingerprint: Self.fingerprint(message), foreign: foreign)
    }
    public func tagContents() async throws -> [UInt16: Data] {
        if let scannedContents { return scannedContents }
        guard let message = try await readNDEF(), message.records.count == 1, let record = message.records.first,
              record.typeNameFormat == .nfcExternal, record.type == TagArchive.recordType else { throw StorageError.unsupported }
        return try TagArchive.decode(record.payload).1
    }
    public static func message(directory: Directory, contents: [UInt16: Data]) throws -> NFCNDEFMessage {
        let archive = try TagArchive.encode(directory, contents: contents)
        return NFCNDEFMessage(records: [.init(format: .nfcExternal, type: TagArchive.recordType, identifier: Data(), payload: archive)])
    }
    public func writeTag(directory: Directory, contents: [UInt16: Data], expected: Data, progress: @escaping (TransferProgress) -> Void) async throws {
        scannedContents = nil
        let current = try await readNDEF()
        guard Self.fingerprint(current) == expected else { throw StorageError.changedCard }
        let (status, capacity) = try await status(), message = try Self.message(directory: directory, contents: contents)
        guard status == .readWrite else { throw StorageError.unsupported }
        guard message.length <= capacity else { throw StorageError.noSpace }
        progress(.init(phase: .writing, completed: 0, total: message.length))
        let start = Date()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ndef.writeNDEF(message) { error in if let error { continuation.resume(throwing: error) } else { continuation.resume() } }
        }
        progress(.init(phase: .verifying, completed: message.length, total: message.length, bytesPerSecond: Double(message.length)/max(0.001, Date().timeIntervalSince(start))))
        let check = try await readNDEF()
        guard Self.fingerprint(check) == Self.fingerprint(message) else { throw StorageError.damagedFile }
        _ = try TagArchive.decode(check!.records[0].payload)
    }
}
#endif

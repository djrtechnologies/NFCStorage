import Foundation

public struct GPResponse: Sendable {
    public let data: Data
    public let status: UInt16
    public init(data: Data = Data(), status: UInt16 = 0x9000) { self.data=data;self.status=status }
}
public protocol GPWire { func exchange(_ bytes: Data) async throws -> GPResponse }
public struct GPFailure: LocalizedError, CustomNSError {
    public static var errorDomain: String { "NFCStorage.CardSetup" }
    public var errorCode: Int { Int(status) }
    public var errorUserInfo: [String:Any] { [NSLocalizedDescriptionKey:errorDescription ?? "Card setup failed", "operation":step] }
    public let step: String
    public let status: UInt16
    public init(step: String, status: UInt16) { self.step=step;self.status=status }
    public var errorDescription: String? {
        switch status {
        case 0x6982,0x6983,0x6300: "The card didn’t authorize \(step). Check the management key in Settings."
        case 0x6A84: "There isn’t enough free card memory for \(step)."
        case 0x6A89: "A storage package already exists. Inspect the card in Settings before formatting."
        default: "The card couldn’t complete \(step). Scan it again in Settings to check its current applications."
        }
    }
}
public enum GPRegistryError: LocalizedError {
    case invalid, changed, protectedItem, differentCard
    public var errorDescription: String? {
        switch self {
        case .invalid: "The card’s application list couldn’t be read safely. Nothing was removed."
        case .changed: "The card’s applications changed. Inspect the card again before formatting."
        case .protectedItem: "Only explicitly selected applet instances can be removed. Packages and card-management objects are protected."
        case .differentCard: "Scan the same card that you inspected in Settings."
        }
    }
}

public struct GPEntry: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case application, package }
    public let aid: Data
    public let kind: Kind
    public let privileges: Data
    public let loadFile: Data?
    public let domain: Data?
    public let modules: [Data]
    public var id: String { kind.rawValue+aid.map { String(format:"%02X",$0) }.joined() }
    public var isDomain: Bool { kind == .application && ((privileges.first ?? 0)&0x80 != 0 || aid == GPClient.managementAID) }
    public var knownAppletName:String? {
        guard kind == .application else { return nil }
        if aid==GPClient.appletAID { return "NFC Storage" }
        if aid==GPClient.legacyAppletAID { return "NFC Storage (Previous Version)" }
        if aid==Data([0xD2,0x76,0,0,0x85,1,1]) { return "NDEF Storage" }
        return nil
    }
    public init(aid: Data, kind: Kind, privileges: Data = Data(), loadFile: Data? = nil, domain: Data? = nil, modules: [Data] = []) {
        self.aid=aid;self.kind=kind;self.privileges=privileges;self.loadFile=loadFile;self.domain=domain;self.modules=modules
    }
}
public struct GPRegistry: Equatable, Sendable {
    public let entries: [GPEntry]
    public init(entries: [GPEntry]) throws {
        guard entries.count<=256,Set(entries.map(\.id)).count==entries.count else { throw GPRegistryError.invalid }
        self.entries=entries
    }
    public var fingerprint: Data {
        var data=Data()
        func field(_ bytes: Data) { data.number(bytes.count,bytes:2);data.append(bytes) }
        for e in entries.sorted(by:{$0.id<$1.id}) {
            data.append(e.kind == .application ? 1 : 2);field(e.aid);field(e.privileges);field(e.loadFile ?? Data());field(e.domain ?? Data())
            for m in e.modules.sorted(by:{$0.lexicographicallyPrecedes($1)}) { field(m) };field(Data())
        }
        return Hash.sha256(data)
    }
    // Only applet instances may be deleted.
    public var removable: [GPEntry] {
        let packageAIDs=Set(entries.filter{$0.kind == .package}.map(\.aid))
        return entries.filter { e in
            guard e.kind == .application,(5...16).contains(e.aid.count),(1...3).contains(e.privileges.count),!e.isDomain,!packageAIDs.contains(e.aid),e.aid != GPClient.managementAID else { return false }
            guard !e.aid.starts(with:Data([0xA0,0,0,0,0x62])),!e.aid.starts(with:Data([0xA0,0,0,1,0x51])) else { return false }
            if let domain=e.domain,domain != GPClient.managementAID { return false }
            return true
        }.sorted{$0.id<$1.id}
    }
    public static func parse(_ bytes: Data, kind: GPEntry.Kind) throws -> [GPEntry] {
        let containers=try BERTLV.parse(bytes)
        return try containers.map { t in
            guard t.tag==0xE3 else { throw GPRegistryError.invalid }
            let fields=try BERTLV.parse(t.value)
            func one(_ tag: Int) throws -> Data? {
                let values=fields.filter{$0.tag==tag};guard values.count<=1 else { throw GPRegistryError.invalid };return values.first?.value
            }
            guard let aid=try one(0x4F),(5...16).contains(aid.count),let life=try one(0x9F70),!life.isEmpty else { throw GPRegistryError.invalid }
            let privileges=try one(0xC5) ?? Data()
            if kind == .application { guard (1...3).contains(privileges.count) else { throw GPRegistryError.invalid } }
            let load=try one(0xC4),domain=try one(0xCC),modules=fields.filter{$0.tag==0x84}.map(\.value)
            for value in [load,domain].compactMap({$0})+modules { guard (5...16).contains(value.count) else { throw GPRegistryError.invalid } }
            return GPEntry(aid:aid,kind:kind,privileges:privileges,loadFile:load,domain:domain,modules:modules)
        }
    }
}
struct BERTLV {
    let tag: Int
    let value: Data
    static func parse(_ bytes: Data) throws -> [BERTLV] {
        let b=[UInt8](bytes);var at=0,result:[BERTLV]=[]
        while at<b.count {
            guard result.count<512 else { throw GPRegistryError.invalid }
            var tag=Int(b[at]);at+=1
            if tag&31==31 {
                var ended=false
                for _ in 0..<2 {
                    guard at<b.count else { throw GPRegistryError.invalid }
                    let next=b[at];at+=1;tag=(tag<<8)|Int(next)
                    if next&0x80==0 { ended=true;break }
                }
                guard ended else { throw GPRegistryError.invalid }
            }
            guard at<b.count else { throw GPRegistryError.invalid }
            let first=b[at];at+=1;var length=Int(first)
            if first&0x80 != 0 {
                let count=Int(first&0x7F);guard (1...2).contains(count),at<=b.count-count else { throw GPRegistryError.invalid }
                length=0;for _ in 0..<count { length=(length<<8)|Int(b[at]);at+=1 }
            }
            guard at<=b.count-length else { throw GPRegistryError.invalid }
            result.append(.init(tag:tag,value:Data(b[at..<at+length])));at+=length
        }
        return result
    }
}
public struct GPInspection: Sendable {
    public let identity: Data
    public let registry: GPRegistry
    public init(identity: Data, registry: GPRegistry) { self.identity=identity;self.registry=registry }
}

public actor GPClient {
    public static let managementAID=Data([0xA0,0,0,1,0x51,0,0,0])
    public static let legacyAppletAID=Data([0xF0,0x4E,0x46,0x43,0x53,0x54,0x4F,0x52,0x45,0x01])
    public static let packageAID=Data([0xF0,0x4E,0x46,0x43,0x53,0x54,0x4F,0x52,0x45,0x02])
    public static let appletAID=packageAID+Data([1])
    let wire: any GPWire
    private var channel: SCP02?
    private let trace: (String)->Void
    public init(wire: any GPWire, trace: @escaping (String)->Void = {_ in}) { self.wire=wire;self.trace=trace }
    private struct AppletDeletionPermit {
        let aid:Data
        init(entry:GPEntry,registry:GPRegistry) throws {
            guard entry.kind == .application,registry.removable.contains(entry),!registry.entries.contains(where:{$0.kind == .package && $0.aid==entry.aid}) else { throw GPRegistryError.protectedItem }
            aid=entry.aid
        }
    }
    private func exchange(_ command: Data, deletionPermit: AppletDeletionPermit? = nil, step: String, allowing: Set<UInt16> = []) async throws -> GPResponse {
        try Task.checkCancellation()
        if command.count>=2 && command[1]==0xE4 {
            guard let permit=deletionPermit,command.count>=14,command[0]==0x84,command[2]==0,command[3]==0,command.count==Int(command[4])+6 else { throw GPRegistryError.protectedItem }
            let payload=command.subdata(in:5..<command.count-9)
            guard payload==Data([0x4F,UInt8(permit.aid.count)])+permit.aid else { throw GPRegistryError.protectedItem }
        }
        trace("Starting "+step)
        do {
            var response=try await wire.exchange(command)
            if response.status>>8==0x6C {
                var corrected=command;corrected[corrected.count-1]=UInt8(response.status&255)
                response=try await wire.exchange(corrected)
            }
            var data=response.data
            for _ in 0..<32 {
                guard response.status>>8==0x61 else { break }
                response=try await wire.exchange(Data([0,0xC0,0,0,UInt8(response.status&255)]));data.append(response.data)
                guard data.count<=32768 else { throw ProvisioningError.invalidResponse }
            }
            trace("Finished \(step): \(String(format:"%04X",response.status))")
            guard response.status==0x9000 || allowing.contains(response.status) else { throw GPFailure(step:step,status:response.status) }
            return .init(data:data,status:response.status)
        } catch {
            trace("Failed \(step): \((error as NSError).domain) \((error as NSError).code)")
            throw error
        }
    }
    public func open(hostChallenge: Data, key: Data) async throws {
        channel=nil
        _ = try await exchange(Data([0,0xA4,4,0,8])+Self.managementAID+Data([0]),step:"selecting card management")
        let response=try await exchange(Data([0x80,0x50,0,0,8])+hostChallenge+Data([0]),step:"checking the management key")
        var next=try SCP02(hostChallenge:hostChallenge,initializeResponse:response.data,key:key)
        _ = try await exchange(next.externalAuthenticate()+Data([0]),step:"authorizing card management")
        channel=next
    }
    private func secured(_ ins: UInt8,p1: UInt8 = 0,p2: UInt8 = 0,data: Data,step: String,allowing: Set<UInt16> = [],deletionPermit: AppletDeletionPermit? = nil) async throws -> GPResponse {
        guard var next=channel else { throw ProvisioningError.invalidResponse }
        let wrapped=try next.wrap(instruction:ins,p1:p1,p2:p2,data:data)+Data([0]);channel=next
        do { return try await exchange(wrapped,deletionPermit:deletionPermit,step:step,allowing:allowing) }
        catch { channel=nil;throw error }
    }
    func status(_ p1: UInt8, filter: Data = Data([0x4F,0])) async throws -> Data {
        var data=Data(),p2:UInt8=2
        for _ in 0..<64 {
            let response=try await secured(0xF2,p1:p1,p2:p2,data:filter,step:"reading installed applications",allowing:[0x6310,0x6A88,0x6A86])
            if response.status==0x6A88 { return data }
            if response.status==0x6A86 { throw GPFailure(step:"reading installed applications",status:response.status) }
            data.append(response.data);guard data.count<=32768 else { throw GPRegistryError.invalid }
            if response.status==0x9000 { return data }
            guard !response.data.isEmpty else { throw GPRegistryError.invalid };p2=3
        }
        throw GPRegistryError.invalid
    }
    public func registry() async throws -> GPRegistry {
        let issuer=try GPRegistry.parse(await status(0x80),kind:.application)
        let applications=try GPRegistry.parse(await status(0x40),kind:.application)
        var apps=issuer
        for entry in applications {
            if let existing=apps.firstIndex(where:{$0.id==entry.id}) {
                let prior=apps[existing]
                guard prior.privileges==entry.privileges else { throw GPRegistryError.invalid }
                apps[existing]=GPEntry(aid:entry.aid,kind:.application,privileges:entry.privileges,loadFile:prior.loadFile ?? entry.loadFile,domain:prior.domain ?? entry.domain,modules:Array(Set(prior.modules+entry.modules)))
            } else { apps.append(entry) }
        }
        let packages=try GPRegistry.parse(await status(0x20),kind:.package)
        let registry=try GPRegistry(entries:apps+packages)
        for entry in registry.entries {
            trace("Registry \(entry.id) domain=\(entry.domain?.map{String(format:"%02X",$0)}.joined() ?? "none") load=\(entry.loadFile?.map{String(format:"%02X",$0)}.joined() ?? "none")")
        }
        return registry
    }
    public func inspect(fallbackIdentity: Data) async throws -> GPInspection {
        let cplc=try await secured(0xCA,p1:0x9F,p2:0x7F,data:Data(),step:"identifying the card",allowing:[0x6A88,0x6A86,0x6D00,0x6985,0x6A81,0x6982])
        let identity=Hash.sha256(cplc.status==0x9000 && cplc.data.count>=42 ? cplc.data : fallbackIdentity)
        return GPInspection(identity:identity,registry:try await registry())
    }
    public func remove(approved: GPInspection, current: GPInspection, selected: Set<String>, progress: (Int,Int)->Void) async throws {
        guard current.identity==approved.identity else { throw GPRegistryError.differentCard }
        guard current.registry.fingerprint==approved.registry.fingerprint else { throw GPRegistryError.changed }
        let candidates=current.registry.removable
        guard selected.isSubset(of:Set(candidates.map(\.id))) else { throw GPRegistryError.protectedItem }
        let targets=candidates.filter{selected.contains($0.id)}
        for (index,entry) in targets.enumerated() {
            let permit=try AppletDeletionPermit(entry:entry,registry:current.registry)
            _ = try await secured(0xE4,data:Data([0x4F,UInt8(entry.aid.count)])+entry.aid,step:"removing an approved applet",deletionPermit:permit)
            progress(index+1,targets.count)
        }
        let after=try await registry()
        guard after.entries.allSatisfy({!selected.contains($0.id)}) else { throw GPRegistryError.changed }
    }
    public func install(load: Data, progress: (Int,Int)->Void) async throws {
        guard !load.isEmpty,load.count<=40000 else { throw ProvisioningError.invalidResponse }
        let existing=try await status(0x20,filter:Data([0x4F,UInt8(Self.packageAID.count)])+Self.packageAID)
        let packages=try GPRegistry.parse(existing,kind:.package)
        if !packages.contains(where:{$0.aid==Self.packageAID}) {
            let forLoad=Data([UInt8(Self.packageAID.count)])+Self.packageAID+Data([8])+Self.managementAID+Data([0,0,0])
            _ = try await secured(0xE6,p1:2,data:forLoad,step:"preparing storage installation")
            let count=(load.count+219)/220
            for block in 0..<count {
                let start=block*220,end=min(load.count,start+220)
                _ = try await secured(0xE8,p1:block==count-1 ? 0x80 : 0,p2:UInt8(block),data:load.subdata(in:start..<end),step:"loading storage software")
                progress(end,load.count)
            }
        }
        let aid=Self.appletAID
        let install=Data([UInt8(Self.packageAID.count)])+Self.packageAID+Data([UInt8(aid.count)])+aid+Data([UInt8(aid.count)])+aid+Data([1,0,2,0xC9,0,0])
        _ = try await secured(0xE6,p1:0x0C,data:install,step:"creating the storage application")
    }
}

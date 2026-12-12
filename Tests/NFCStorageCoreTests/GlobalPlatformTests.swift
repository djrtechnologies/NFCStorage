import XCTest
@testable import NFCStorageCore

private func bytes(_ hex:String)->Data { let b=Array(hex);return Data(stride(from:0,to:b.count,by:2).map{UInt8(String(b[$0...$0+1]),radix:16)!}) }
private func tlv(_ tag:Int,_ value:Data)->Data {
    var d=Data();if tag>255 {d.append(UInt8(tag>>8))};d.append(UInt8(tag&255))
    if value.count<128 {d.append(UInt8(value.count))} else {d.append(0x81);d.append(UInt8(value.count))};d.append(value);return d
}
private func encoded(_ e:GPEntry)->Data {
    var d=tlv(0x4F,e.aid)+tlv(0x9F70,Data([7]))
    if e.kind == .application {d+=tlv(0xC5,e.privileges)}
    if let load=e.loadFile {d+=tlv(0xC4,load)};if let domain=e.domain {d+=tlv(0xCC,domain)}
    for module in e.modules {d+=tlv(0x84,module)}
    return tlv(0xE3,d)
}
private let ndefAID=bytes("D2760000850101"),ndefPackage=bytes("D2760000850100")
private let sysPackage=bytes("A000000151535953")
private func sampleRegistry() throws -> GPRegistry {
    try GPRegistry(entries:[
        .init(aid:GPClient.managementAID,kind:.application,privileges:Data([0x80]),loadFile:sysPackage),
        .init(aid:ndefAID,kind:.application,privileges:Data([0]),loadFile:ndefPackage,domain:GPClient.managementAID),
        .init(aid:ndefPackage,kind:.package,domain:GPClient.managementAID,modules:[ndefAID]),
        .init(aid:sysPackage,kind:.package,modules:[GPClient.managementAID])
    ])
}
final class GPRegistryTests:XCTestCase {
    func testRegistryDecodingProtectsDomainsAndTheirSoftware() throws {
        let registry=try sampleRegistry()
        let apps=registry.entries.filter{$0.kind == .application}.reduce(Data()){$0+encoded($1)}
        let packages=registry.entries.filter{$0.kind == .package}.reduce(Data()){$0+encoded($1)}
        let parsed=try GPRegistry(entries:GPRegistry.parse(apps,kind:.application)+GPRegistry.parse(packages,kind:.package))
        XCTAssertEqual(parsed.fingerprint,registry.fingerprint)
        XCTAssertEqual(Set(parsed.removable.map(\.aid)),Set([ndefAID]))
        for end in 1..<apps.count where apps[end-1] != 0 { _ = try? GPRegistry.parse(Data(apps.prefix(end)),kind:.application) }
        XCTAssertThrowsError(try GPRegistry.parse(tlv(0xE3,tlv(0x4F,ndefAID)),kind:.application))
    }
    func testProtectedAndForeignDomainsAreNeverFormatTargets() throws {
        let sd=bytes("F001020304"),sdPackage=bytes("F001020305"),foreign=bytes("F001020306")
        let registry=try GPRegistry(entries:[
            .init(aid:sd,kind:.application,privileges:Data([0x80]),loadFile:sdPackage),
            .init(aid:sdPackage,kind:.package),
            .init(aid:foreign,kind:.application,privileges:Data([0]),domain:sd),
            .init(aid:bytes("A0000000620101"),kind:.package)
        ])
        XCTAssertTrue(registry.removable.isEmpty)
    }
    func testEveryPackageAndAmbiguousAIDIsExcluded() throws {
        let arbitrary=bytes("F0FE010203"),collision=bytes("F0FE010204")
        let registry=try GPRegistry(entries:[
            .init(aid:arbitrary,kind:.package,domain:GPClient.managementAID),
            .init(aid:collision,kind:.package),
            .init(aid:collision,kind:.application,privileges:Data([0]),domain:GPClient.managementAID)
        ])
        XCTAssertTrue(registry.removable.isEmpty)
    }
    func testNDEFLabelsUseExactInstanceIdentityNotSharedPrefix() throws {
        let known=GPEntry(aid:ndefAID,kind:.application,privileges:Data([0]))
        let unrelated=GPEntry(aid:bytes("D2760000850102"),kind:.application,privileges:Data([0]))
        let package=GPEntry(aid:ndefAID,kind:.package)
        XCTAssertEqual(known.knownAppletName,"NDEF Storage")
        XCTAssertNil(unrelated.knownAppletName)
        XCTAssertNil(package.knownAppletName)
        let registry=try GPRegistry(entries:[known,unrelated])
        XCTAssertEqual(registry.removable.filter{$0.knownAppletName != nil}.map(\.id),[known.id])
    }
    func testLongLengthAndMalformedTLVs() throws {
        let extra=tlv(0x53,Data(repeating:0,count:130))
        let content=tlv(0x4F,ndefAID)+tlv(0x9F70,Data([7]))+tlv(0xC5,Data([0]))+extra
        XCTAssertEqual(try GPRegistry.parse(tlv(0xE3,content),kind:.application).count,1)
        for d in [Data([0xE3,0x80]),Data([0xE3,0x82,1]),Data([0xE3,10,0x4F,5,1])]{XCTAssertThrowsError(try GPRegistry.parse(d,kind:.application))}
    }
}

private final class FakeManagementCard:GPWire {
    var entries:[GPEntry]=(try! sampleRegistry()).entries
    var commands:[Data]=[]
    var failLoad=false
    var paginate=true
    var load=Data()
    var deleted:[Data]=[]
    func exchange(_ b:Data) async throws -> GPResponse {
        commands.append(b)
        guard b.count>=5 else {throw ProvisioningError.invalidResponse}
        let ins=b[1]
        if ins==0xA4 {return GPResponse()}
        if ins==0x50 {return .init(data:Data(repeating:0,count:10)+bytes("00021234A0A1A2A3A4A5D1E5B45BA6055E55"))}
        XCTAssertEqual(b.last,0,"Every management command must have explicit Le")
        XCTAssertEqual(b.count,Int(b[4])+6)
        if ins==0x82 {XCTAssertEqual(b,bytes("84820100101E4249E52475E31DF5FD06667396C82500"));return GPResponse()}
        let data=b.subdata(in:5..<b.count-9)
        switch ins {
        case 0xCA:return .init(data:Data(repeating:0x5A,count:45))
        case 0xF2:
            let kind:GPEntry.Kind=(b[2]==0x40 || b[2]==0x80) ? .application:.package
            var values=entries.filter{$0.kind==kind}
            if b[2]==0x80 { values=values.filter{$0.aid==GPClient.managementAID} }
            if data.count>2 {values=values.filter{$0.aid==Data(data.dropFirst(2))}}
            if values.isEmpty{return .init(status:0x6A88)}
            if paginate && b[2]==0x40 {
                if b[3]==2 {return .init(data:encoded(values[0]),status:0x6310)}
                return .init(data:values.dropFirst().reduce(Data()){$0+encoded($1)})
            }
            return .init(data:values.reduce(Data()){$0+encoded($1)})
        case 0xE4:
            XCTAssertEqual(b[3],0,"Format must never cascade deletion")
            let aid=Data(data.dropFirst(2))
            XCTAssertTrue(entries.contains{$0.kind == .application && !$0.isDomain && $0.aid==aid},"Physical DELETE must target an applet instance")
            XCTAssertFalse(entries.contains{$0.kind == .package && $0.aid==aid},"Physical DELETE must never target a package")
            deleted.append(aid)
            if let index=entries.firstIndex(where:{$0.aid==aid}) {entries.remove(at:index);return GPResponse()}
            return .init(status:0x6A88)
        case 0xE6:
            if b[2]==0x0C {entries.append(.init(aid:GPClient.appletAID,kind:.application,privileges:Data([0]),loadFile:GPClient.packageAID,domain:GPClient.managementAID))}
            return GPResponse()
        case 0xE8:
            if failLoad {throw StorageError.interrupted}
            load.append(data)
            if b[2]==0x80 {entries.append(.init(aid:GPClient.packageAID,kind:.package,domain:GPClient.managementAID))}
            return GPResponse()
        default:XCTFail("Unexpected management command");return .init(status:0x6D00)
        }
    }
}
final class GlobalPlatformFlowTests:XCTestCase {
    private func session(_ wire:FakeManagementCard) async throws -> GPClient {
        let client=GPClient(wire:wire);try await client.open(hostChallenge:bytes("0102030405060708"),key:SCP02.defaultKey);return client
    }
    func testInspectRemoveAndInstallExactApprovedTargets() async throws {
        let wire=FakeManagementCard(),client=try await session(wire)
        let inspection=try await client.inspect(fallbackIdentity:Data([1,2,3,4]))
        XCTAssertTrue(wire.deleted.isEmpty,"Inspection is read-only")
        let current=try await client.inspect(fallbackIdentity:Data([1,2,3,4]))
        let approved=Set(inspection.registry.removable.map(\.id))
        try await client.remove(approved:inspection,current:current,selected:approved){_,_ in}
        XCTAssertEqual(wire.deleted,[ndefAID])
        XCTAssertTrue(wire.entries.contains{$0.kind == .package && $0.aid==ndefPackage},"The old applet package must remain installed")
        XCTAssertFalse(wire.deleted.contains(ndefPackage),"Never delete executable load files")
        XCTAssertTrue(wire.entries.contains{$0.aid==GPClient.managementAID})
        XCTAssertTrue(wire.entries.contains{$0.aid==sysPackage})
        let code=Data((0..<503).map{UInt8(truncatingIfNeeded:$0)})
        try await client.install(load:code){_,_ in}
        XCTAssertEqual(wire.load,code)
        XCTAssertTrue(wire.entries.contains{$0.aid==GPClient.appletAID})
        XCTAssertFalse(wire.commands.contains{$0[1]==0xD8},"Never change keys")
    }
    func testBulkUpgradeKeepsThePreviousPackage() async throws {
        let wire=FakeManagementCard()
        let oldPackage=Data(GPClient.legacyAppletAID.dropLast())
        wire.entries.append(.init(aid:oldPackage,kind:.package,domain:GPClient.managementAID))
        wire.entries.append(.init(aid:GPClient.legacyAppletAID,kind:.application,privileges:Data([0]),loadFile:oldPackage,domain:GPClient.managementAID))
        let client=try await session(wire),inspection=try await client.inspect(fallbackIdentity:Data([1]))
        let old=try XCTUnwrap(inspection.registry.removable.first{$0.aid==GPClient.legacyAppletAID})
        XCTAssertEqual(old.knownAppletName,"NFC Storage (Previous Version)")
        try await client.remove(approved:inspection,current:inspection,selected:[old.id]){_,_ in}
        try await client.install(load:Data(repeating:1,count:3500)){_,_ in}
        XCTAssertEqual(wire.deleted,[GPClient.legacyAppletAID])
        XCTAssertTrue(wire.entries.contains{$0.kind == .package && $0.aid==oldPackage})
        XCTAssertTrue(wire.entries.contains{$0.kind == .package && $0.aid==GPClient.packageAID})
        XCTAssertTrue(wire.entries.contains{$0.kind == .application && $0.aid==GPClient.appletAID})
    }
    func testChangedCardRegistryOrProtectedSelectionCannotDelete() async throws {
        let wire=FakeManagementCard(),client=try await session(wire),registry=try sampleRegistry()
        let approved=GPInspection(identity:Data([1]),registry:registry)
        for current in [GPInspection(identity:Data([2]),registry:registry),GPInspection(identity:Data([1]),registry:try GPRegistry(entries:[]))] {
            do {try await client.remove(approved:approved,current:current,selected:Set(registry.removable.map(\.id))){_,_ in};XCTFail()}catch{}
        }
        do {try await client.remove(approved:approved,current:approved,selected:[registry.entries[0].id]){_,_ in};XCTFail()}catch{}
        XCTAssertTrue(wire.deleted.isEmpty)
    }
    func testPackageOnlyAndMixedDeletionRequestsFailBeforeAnyDelete() async throws {
        let wire=FakeManagementCard(),client=try await session(wire)
        let inspected=try await client.inspect(fallbackIdentity:Data([1,2,3,4]))
        let package=try XCTUnwrap(inspected.registry.entries.first{$0.kind == .package && $0.aid==ndefPackage})
        let applet=try XCTUnwrap(inspected.registry.removable.first)
        for selected:Set<String> in [[package.id],[applet.id,package.id]] {
            do {try await client.remove(approved:inspected,current:inspected,selected:selected){_,_ in};XCTFail("Package deletion was accepted")}catch{}
            XCTAssertTrue(wire.deleted.isEmpty,"Reject the entire mixed request before deleting even its valid applet")
        }
    }
    func testBadKeyNeverSendsAuthenticationOrDeletion() async throws {
        let wire=FakeManagementCard(),client=GPClient(wire:wire)
        do {try await client.open(hostChallenge:bytes("0102030405060708"),key:Data(repeating:0,count:16));XCTFail()}catch{}
        XCTAssertFalse(wire.commands.contains{$0[1]==0x82 || $0[1]==0xE4})
    }
    func testLostConnectionDoesNotReplayStatefulLoad() async throws {
        let wire=FakeManagementCard(),client=try await session(wire);wire.failLoad=true
        do {try await client.install(load:Data(repeating:1,count:300)){_,_ in};XCTFail()}catch{}
        XCTAssertEqual(wire.commands.filter{$0[1]==0xE8}.count,1)
        do {try await client.install(load:Data(repeating:1,count:300)){_,_ in};XCTFail()}catch{}
        XCTAssertEqual(wire.commands.filter{$0[1]==0xE8}.count,1)
    }
}

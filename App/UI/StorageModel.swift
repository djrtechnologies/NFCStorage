import SwiftUI
import UniformTypeIdentifiers
import NFCStorageCore
import NFCStorageNFC

struct QueuedFile: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    let size: Int
}
@MainActor final class StorageModel: ObservableObject {
    let music=LocalMusicSession()
    @Published var archive: ZIPArchive?
    @Published var archiveURL: URL?
    @Published var cards: [NFCCardSnapshot] = []
    @Published var selectedID: String?
    @Published var queue: [QueuedFile] = []
    @Published var busy = false
    @Published var progress: TransferProgress?
    @Published var errorTitle = "Couldn’t Complete Operation"
    @Published var error: String?
    @Published var notice: String?
    @Published var previewURL: URL?
    @Published var shareURL: URL?
    @Published var exportURL: URL?
    @Published var managementKey = "404142434445464748494A4B4C4D4E4F"
    @Published var cardInspection: GPInspection?
    @Published var selectedApplications = Set<String>()
    @Published var formattedCapacity: Int?
    @Published var setupMessage: String?
    @Published var transferPaused=false
    @Published var pendingPlan: TransferPlan?
    @Published var transferRecovery:TransferRecoveryStatus?
    @Published var pendingRead:ReadCheckpoint?
    private let reader = NFCReader()
    private let root: URL
    private var operation: Task<Void, Never>?
    private var lastNFCProgressAt:TimeInterval = -.infinity
    private var lastNFCPhase:TransferProgress.Phase?
    private var operationStarted=ProcessInfo.processInfo.systemUptime
    var selected: NFCCardSnapshot? { cards.first { $0.id == selectedID } }
    var queuedSize: Int { queue.reduce(0) { $0 + $1.size } }
    var cacheURL: URL { root.appendingPathComponent("directories.json") }
    var planURL: URL { root.appendingPathComponent("pending.json") }
    var readCheckpointURL:URL { root.appendingPathComponent("read-checkpoint.json") }
    var checkpointURL:URL { root.appendingPathComponent("transfer-checkpoint.json") }
    init() {
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("NFCStorage", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: cacheURL)
            pendingRead=(try? Data(contentsOf:readCheckpointURL)).flatMap{try? JSONDecoder().decode(ReadCheckpoint.self,from:$0)}
            if FileManager.default.fileExists(atPath: planURL.path) { pendingPlan = try JSONDecoder().decode(TransferPlan.self, from: Data(contentsOf: planURL));refreshTransferRecovery() }
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("NFCPlayback"))
        } catch { self.error = "Saved card information couldn’t be restored: \(error.localizedDescription)" }
    }
    func cache(_ card: NFCCardSnapshot) throws {
        cards = [card]; selectedID = card.id
    }
    func run(transfer:Bool=false,reading:Bool=false,_ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true; progress = nil; notice = nil; errorTitle = "Couldn’t Complete Operation"; transferPaused=false;lastNFCProgressAt = -.infinity;lastNFCPhase=nil;operationStarted=ProcessInfo.processInfo.systemUptime
        operation = Task { @MainActor in
            defer { busy = false; progress = nil; operation = nil }
            do { try await action() } catch is CancellationError {
                if transfer,self.pendingPlan != nil { self.refreshTransferRecovery();self.notice=self.recoveryPauseMessage }
                else if reading,self.pendingRead != nil { self.notice=self.readPauseMessage }
                else { notice="Stopped. Scan the card again to check its contents." }
            }
            catch {
                self.record(error)
                let native=error as NSError
                if transfer,self.pendingPlan != nil,(error is TransferPause || native.domain=="NFCError" || (error as? StorageError) == .interrupted) {
                    self.refreshTransferRecovery();self.transferPaused=true;self.notice=self.recoveryPauseMessage;return
                }
                if reading,self.pendingRead != nil,(error is TransferPause || native.domain=="NFCError" || (error as? StorageError) == .interrupted) { self.notice=self.readPauseMessage;return }
                if error is ZIPError { self.errorTitle = "Couldn’t Open ZIP" }
                self.error = native.domain == "NFCError" ? "The card connection ended. Keep the card at the top of your iPhone and scan again." : error.localizedDescription
            }
        }
    }
    private func refreshTransferRecovery() {
        guard let plan=pendingPlan else { transferRecovery=nil;return }
        let checkpoint=(try? Data(contentsOf:checkpointURL)).flatMap{try? JSONDecoder().decode(TransferCheckpoint.self,from:$0)}
        transferRecovery=TransferRecoveryStatus(plan:plan,checkpoint:checkpoint)
    }
    var resumeTransferTitle:String {
        switch transferRecovery?.phase {
        case .verifying:return "Resume Verification"
        case .writing:return "Resume Write"
        default:return "Resume Transfer"
        }
    }
    var recoveryPauseMessage:String {
        transferRecovery?.phase == .verifying ? "Verification paused. Progress is saved. Tap Resume Verification and scan the same card." : "Transfer paused. Progress is saved. Scan the same card to continue."
    }
    var selectedCardHasPendingTransfer:Bool { selected?.cardID != nil && selected?.cardID==pendingPlan?.cardID }
    func cancel() { operation?.cancel() }
    func report(_ value: TransferProgress) {
        progress = value
        let now=ProcessInfo.processInfo.systemUptime
        guard value.phase != lastNFCPhase || now-lastNFCProgressAt>=0.5 else { return }
        lastNFCProgressAt=now;lastNFCPhase=value.phase
        let speed = value.bytesPerSecond > 0 ? " · \(sizeText(Int(value.bytesPerSecond)))/s" : ""
        if value.phase == .initializing || value.phase == .removing {
            reader.setMessage("\(value.phase.rawValue)…\nKeep the card steady.");return
        }
        reader.setMessage("\(value.phase.rawValue) · \(sizeText(value.completed)) of \(sizeText(value.total))\(speed)\nKeep the card steady.")
    }
    private func record(_ error: Error) {
        let e = error as NSError
        let state=progress.map{"\($0.phase.rawValue) \($0.completed)/\($0.total) bytes"} ?? "preparing"
        let elapsed=String(format:"%.1f",ProcessInfo.processInfo.systemUptime-operationStarted)
        let message = "\(Date()) | \(e.domain) | \(e.code) | \(e.localizedDescription) | \(state) | \(elapsed)s\n"
        try? Data(message.utf8).write(to: root.appendingPathComponent("last-error.txt"), options: .atomic)
    }
    var readPauseMessage:String { "Read paused. Progress is saved. Tap Resume Read and scan the same card." }
    func scan(readArchive: Bool = true) {
        guard !busy else { return }
        archive = nil; archiveURL = nil; cards = []; selectedID = nil
        run(reading:readArchive) {
            var downloaded:(Data,String)?
            try await self.reader.scan(resumableTransfer:readArchive) { card in
                let snapshot = try await card.snapshot()
                try await MainActor.run { try self.cache(snapshot) }
                let zips = snapshot.directory.entries.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".zip") }
                if readArchive && zips.count == 1 { downloaded = (try await self.readArchiveBytes(zips[0],card:card,snapshot:snapshot),zips[0].name) }
            }
            if let (data,name)=downloaded { try self.loadArchive(data,name:name);self.clearRead() }
        }
    }
    private func readArchiveBytes(_ entry: FileEntry, card: ConnectedCard,snapshot:NFCCardSnapshot) async throws -> Data {
        let data: Data
        if let volume = card.volume {
            var journal=pendingRead.flatMap{$0.matches(cardID:snapshot.id,manifestHash:snapshot.fingerprint,entry:entry) ? $0 : nil} ?? ReadCheckpoint(cardID:snapshot.id,manifestHash:snapshot.fingerprint,entry:entry)
            try saveRead(journal)
            let start=ProcessInfo.processInfo.systemUptime,resumeAt=journal.bytes.count
            data = try await volume.read(entry,startingWith:journal.bytes,savePartial:{ bytes in
                journal.bytes=bytes
                let saved=journal
                try await MainActor.run { try self.saveRead(saved) }
            }) { count in Task { @MainActor in self.report(.init(phase:.reading,completed:count,total:entry.size,bytesPerSecond:Double(max(0,count-resumeAt))/max(0.001,ProcessInfo.processInfo.systemUptime-start))) } }
        } else { guard let bytes = try await card.tagContents()[entry.id] else { throw StorageError.invalidFormat }; data = bytes }
        guard Hash.sha256(data) == entry.digest else { throw StorageError.damagedFile }
        return data
    }
    private func saveRead(_ value:ReadCheckpoint) throws {
        try JSONEncoder().encode(value).write(to:readCheckpointURL,options:.atomic);pendingRead=value
    }
    private func clearRead() { try? FileManager.default.removeItem(at:readCheckpointURL);pendingRead=nil }
    func resumeRead() {
        guard let saved=pendingRead else { return }
        run(reading:true) {
            var downloaded:Data?
            try await self.reader.scan(resumableTransfer:true,message:"Scan the same card to continue reading.") { card in
                let current=try await card.snapshot()
                guard current.id==saved.cardID else { throw StorageError.wrongCard }
                guard current.fingerprint==saved.manifestHash,current.directory.entries.contains(saved.entry) else { throw StorageError.changedCard }
                try await MainActor.run { try self.cache(current) }
                downloaded=try await self.readArchiveBytes(saved.entry,card:card,snapshot:current)
            }
            if let downloaded { try self.loadArchive(downloaded,name:saved.entry.name);self.clearRead() }
        }
    }
    private func loadArchive(_ data: Data, name: String) throws {
        let zip = try ZIPArchive(data: data, name: name); try zip.validateContents()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("NFCPlayback").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name); try data.write(to: url, options: .atomic)
        archive = zip; archiveURL = url
    }
    func openStoredArchive(_ entry: FileEntry) {
        guard let expected = selected else { return }
        run(reading:true) {
            var downloaded:Data?
            try await self.reader.scan(resumableTransfer:true) { card in
                let current = try await card.snapshot()
                guard current.id == expected.id, current.fingerprint == expected.fingerprint else { throw StorageError.changedCard }
                downloaded = try await self.readArchiveBytes(entry,card:card,snapshot:current)
            }
            if let downloaded { try self.loadArchive(downloaded,name:entry.name);self.clearRead() }
        }
    }
    func presentPreview(_ url:URL) {
        do {
            if try ExternalMedia.shouldShare(url) {
                music.current?.pause()
                shareURL=url
            } else if LocalMusicSession.canPlay(url) { music.play(url) }
            else { previewURL=url }
        } catch { errorTitle="Couldn’t Open File";self.error=error.localizedDescription }
    }
    func openZIPItem(_ item: ZIPItem, export: Bool = false) {
        guard let archive else { return }
        do {
            if !export,LocalMusicSession.canPlay(URL(fileURLWithPath:item.name)) {
                let audio=archive.items.filter{!$0.isDirectory && LocalMusicSession.canPlay(URL(fileURLWithPath:$0.name))}.sorted{$0.path.localizedStandardCompare($1.path) == .orderedAscending}
                let folder=FileManager.default.temporaryDirectory.appendingPathComponent("NFCPlayback").appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                let tracks=audio.map { entry in
                    let url=folder.appendingPathComponent(UUID().uuidString).appendingPathComponent(entry.name)
                    return LocalMusicTrack(id:"\(archive.id)/\(entry.id)",title:(entry.name as NSString).deletingPathExtension,resolve:{
                        if !FileManager.default.fileExists(atPath:url.path) {
                            try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
                            try archive.contents(of:entry).write(to:url,options:.atomic)
                        }
                        return url
                    })
                }
                guard let index=audio.firstIndex(where:{$0.id==item.id}) else { return }
                music.play(tracks,at:index);return
            }
            let data = try archive.contents(of: item)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("NFCPlayback").appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(item.name); try data.write(to: url, options: .atomic)
            if export { exportURL = url } else { presentPreview(url) }
        } catch { self.errorTitle = error is ZIPError ? "Couldn’t Open ZIP" : "Couldn’t Complete Operation"; self.error = error.localizedDescription }
    }
    func unzipForExport() {
        guard let archive else { return }
        do {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("NFCPlayback").appendingPathComponent(UUID().uuidString).appendingPathComponent((archive.name as NSString).deletingPathExtension, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for item in archive.items {
                let target = folder.appendingPathComponent(item.path, isDirectory: item.isDirectory)
                if item.isDirectory { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) }
                else { try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true); try archive.contents(of:item).write(to: target, options: .atomic) }
            }
            exportURL = folder
        } catch { self.errorTitle = error is ZIPError ? "Couldn’t Open ZIP" : "Couldn’t Complete Operation"; self.error = error.localizedDescription }
    }
    func importFiles(_ urls: [URL]) {
        do {
            let staging = root.appendingPathComponent("Queue", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            var additions: [QueuedFile] = []
            do {
                for url in urls {
                    let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                    try FileEntry.validateName(url.lastPathComponent)
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard values.isRegularFile == true else { throw NFCFailure.message("Choose files rather than folders.") }
                    guard let size = values.fileSize, size <= 262_144 else { throw NFCFailure.message("This file is larger than the supported cards can hold.") }
                    let target = staging.appendingPathComponent(UUID().uuidString)
                    var coordinationError: NSError?, copyError: Error?
                    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
                        do { try FileManager.default.copyItem(at: source, to: target) } catch { copyError = error }
                    }
                    if let coordinationError { throw coordinationError }; if let copyError { throw copyError }
                    additions.append(.init(url: target, name: url.lastPathComponent, size: size))
                }
                for file in additions { let zip = try ZIPArchive(data: Data(contentsOf: file.url), name: file.name); try zip.validateContents() }
                for file in queue { try? FileManager.default.removeItem(at: file.url) }; queue = additions
            } catch { for file in additions { try? FileManager.default.removeItem(at: file.url) }; throw error }
        } catch { self.errorTitle = error is ZIPError ? "Couldn’t Open ZIP" : "Couldn’t Complete Operation"; self.error = error.localizedDescription }
    }
    func removeQueued(_ id: UUID) { if let file = queue.first(where: { $0.id == id }) { try? FileManager.default.removeItem(at: file.url) }; queue.removeAll { $0.id == id } }
    func checkWritable(_ current: NFCCardSnapshot, expected: NFCCardSnapshot) throws {
        guard current.id == expected.id, current.cardID == expected.cardID else { throw StorageError.wrongCard }
        guard current.fingerprint == expected.fingerprint else { throw StorageError.changedCard }
        guard current.writable else { throw StorageError.unsupported }
    }
    func write(parent: UInt16 = 0, replacing: Bool) {
        if pendingPlan != nil { resume();return }
        guard let expected = selected else { error = "Scan the destination card first."; return }
        let files = queue
        run(transfer:true) {
            let incoming = try files.map { IncomingFile(name: $0.name, bytes: try Data(contentsOf: $0.url)) }
            try await self.reader.scan(resumableTransfer:true,message: "Hold the same card near your iPhone until the transfer finishes.") { card in
                let current = try await card.snapshot(); try await self.checkWritable(current, expected: expected)
                try await self.change(card, snapshot: current, updated: current.directory, incoming: incoming, parent: parent, replacing: replacing)
                let updated = try await card.snapshot()
                try await MainActor.run {
                    try self.cache(updated)
                    if self.pendingPlan?.cardID == updated.cardID { try self.clearPlan() }
                    for file in files { self.removeQueued(file.id) }
                    self.notice = "Files written and verified."
                }
            }
        }
    }
    private func change(_ card: ConnectedCard, snapshot: NFCCardSnapshot, updated: Directory, incoming: [IncomingFile] = [], parent: UInt16 = 0, replacing: Bool = false) async throws {
        if let volume = card.volume, let totalBlocks = snapshot.totalBlocks, let cardID = snapshot.cardID {
            guard pendingPlan == nil else { throw StorageError.pendingTransfer }
            let plan = try TransferPlan(cardID: cardID, baseHash: snapshot.fingerprint, original: snapshot.directory, updated: updated, incoming: incoming, parent: parent, replacing: replacing, totalBlocks: totalBlocks,dataStartBlock:snapshot.dataStartBlock ?? 32,metadataLimit:snapshot.dataStartBlock==16 ? 2048 : 4096)
            try JSONEncoder().encode(plan).write(to: planURL, options: .atomic); pendingPlan = plan
            try? FileManager.default.removeItem(at:checkpointURL)
            refreshTransferRecovery()
            try await self.applyTransfer(plan,to:volume)
        } else {
            var next = updated
            var contents = snapshot.directory.entries.isEmpty ? [:] : try await card.tagContents()
            for file in incoming {
                if let conflict = next.entries.first(where: { $0.parent == parent && $0.name.lowercased() == file.name.lowercased() }) {
                    guard replacing, !conflict.isDirectory else { throw StorageError.nameExists }; next.remove(conflict.id)
                }
                let id = try next.nextID(); next.entries.append(.init(id: id, parent: parent, name: file.name, size: file.bytes.count, digest: Hash.sha256(file.bytes))); contents[id] = file.bytes
            }
            contents = contents.filter { id, _ in next.entries.contains { $0.id == id } }
            try await card.writeTag(directory: next, contents: contents, expected: snapshot.fingerprint) { value in Task { @MainActor in self.report(value) } }
        }
    }
    private func applyTransfer(_ plan:TransferPlan,to volume:CardVolume) async throws {
        let checkpoint=(try? Data(contentsOf:checkpointURL)).flatMap{try? JSONDecoder().decode(TransferCheckpoint.self,from:$0)}
        try await volume.apply(plan,checkpoint:checkpoint,saveCheckpoint:{ value in
            try await MainActor.run {
                try JSONEncoder().encode(value).write(to:self.checkpointURL,options:.atomic)
                self.transferRecovery=TransferRecoveryStatus(plan:plan,checkpoint:value)
            }
        }) { value in Task { @MainActor in self.report(value) } }
    }
    private func clearPlan() throws {
        if FileManager.default.fileExists(atPath:planURL.path) { try FileManager.default.removeItem(at:planURL) }
        try? FileManager.default.removeItem(at:checkpointURL);pendingPlan=nil;transferRecovery=nil;transferPaused=false
    }
    func resume() {
        guard let plan = pendingPlan else { return }
        run(transfer:true) {
            let prompt=self.transferRecovery?.phase == .verifying ? "Scan the same card to continue verification." : "Scan the card with the unfinished transfer."
            try await self.reader.scan(resumableTransfer:true,message:prompt) { card in
                guard let volume = card.volume else { throw StorageError.wrongCard }
                try await self.applyTransfer(plan,to:volume)
                let snapshot = try await card.snapshot()
                try await MainActor.run {
                    for file in self.queue {
                        if plan.directory.entries.contains(where:{$0.name==file.name && $0.digest==(try? Hash.sha256(file:file.url))}) { self.removeQueued(file.id) }
                    }
                    try self.clearPlan();try self.cache(snapshot);self.notice="Transfer completed and verified."
                }
            }
        }
    }
    func discard() {
        guard let selected else { return }
        run { try await self.reader.scan { card in
            let current = try await card.snapshot()
            guard current.id == selected.id, current.cardID == selected.cardID, let volume = card.volume else { throw StorageError.wrongCard }
            try await volume.discardStaging()
            let snapshot = try await card.snapshot()
            try await MainActor.run { if self.pendingPlan?.cardID == current.cardID { try self.clearPlan() }; try self.cache(snapshot); self.notice = "Unfinished transfer discarded. Existing files are preserved." }
        } }
    }
    func mutate(_ update: @escaping (inout Directory) throws -> Void) {
        guard let expected = selected else { return }
        run { try await self.reader.scan { card in
            let current = try await card.snapshot(); try await self.checkWritable(current, expected: expected)
            var next = current.directory; try update(&next)
            try await self.change(card, snapshot: current, updated: next)
            let snapshot = try await card.snapshot(); try await MainActor.run {
                try self.cache(snapshot)
                if self.pendingPlan?.cardID == snapshot.cardID { try self.clearPlan() }
            }
        } }
    }
    func open(_ entry: FileEntry, export: Bool = false) {
        guard let expected = selected else { return }
        run { try await self.reader.scan(message: "Scan the card to retrieve \(entry.name).") { card in
            let current = try await card.snapshot()
            guard current.id == expected.id, current.cardID == expected.cardID else { throw StorageError.wrongCard }
            guard let actual = current.directory.entries.first(where: { $0.id == entry.id }), actual == entry else { throw StorageError.changedCard }
            let bytes: Data
            if let volume = card.volume { bytes = try await volume.read(actual) { count in Task { @MainActor in self.progress = .init(phase: .verifying, completed: count, total: entry.size) } } }
            else { guard let data = try await card.tagContents()[entry.id] else { throw StorageError.invalidFormat }; bytes = data }
            guard Hash.sha256(bytes) == entry.digest else { throw StorageError.damagedFile }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("NFCPlayback").appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(entry.name); try bytes.write(to: url, options: .atomic)
            await MainActor.run { if export { self.exportURL = url } else { self.presentPreview(url) } }
        } }
    }
}
extension StorageModel {
    private func setupKey() throws -> Data {
        let clean=managementKey.filter{!$0.isWhitespace}
        guard clean.count==32,clean.allSatisfy({$0.isHexDigit}) else { throw NFCFailure.message("Enter a 16-byte management key: 32 hexadecimal characters.") }
        let chars=Array(clean)
        return Data(stride(from:0,to:chars.count,by:2).map{UInt8(String(chars[$0...$0+1]),radix:16)!})
    }
    func inspectCardForFormatting() {
        let key:Data
        do { key=try setupKey() } catch { self.error=error.localizedDescription;return }
        cardInspection=nil;selectedApplications=[];formattedCapacity=nil;setupMessage=nil;CardSetupLog.begin()
        run { try await self.reader.scan(management:true,message:"Hold the card steady to inspect its applications.") { card in
            guard let iso=card.iso else { throw NFCFailure.message("Large-capacity formatting requires a Java Card. An NTAG216 cannot be expanded.") }
            let client=try await GlobalPlatformInstaller.client(tag:iso,key:key)
            let inspection=try await client.inspect(fallbackIdentity:iso.identifier)
            await MainActor.run {
                self.cardInspection=inspection
                self.selectedApplications=Set(inspection.registry.removable.filter{$0.knownAppletName != nil}.map(\.id))
                self.setupMessage="Ready to format. Review the applets below. No applets have been removed."
            }
        } }
    }
    func formatCard() {
        guard let approved=cardInspection else { return }
        let selected=selectedApplications,key:Data
        do { key=try setupKey() } catch { self.error=error.localizedDescription;return }
        CardSetupLog.begin();formattedCapacity=nil;setupMessage=nil
        run {
            var removalStarted=false
            do {
                try await self.reader.scan(management:true,message:"Scan the same card to format it. Keep it steady.") { card in
                    guard let iso=card.iso else { throw GPRegistryError.differentCard }
                    let client=try await GlobalPlatformInstaller.client(tag:iso,key:key)
                    let current=try await client.inspect(fallbackIdentity:iso.identifier)
                    guard current.identity==approved.identity,current.registry.fingerprint==approved.registry.fingerprint else { throw GPRegistryError.changed }
                    removalStarted = !selected.isEmpty
                    try await client.remove(approved:approved,current:current,selected:selected) { done,total in Task { @MainActor in self.report(.init(phase:.removing,completed:done,total:total)) } }
                    let afterRemoval=try await client.registry()
                    if !afterRemoval.entries.contains(where:{$0.kind == .application && $0.aid == GPClient.appletAID}) {
                        try await client.install(load:GlobalPlatformInstaller.bundledLoad()) { done,total in Task { @MainActor in self.report(.init(phase:.installing,completed:done,total:total)) } }
                    }
                    let storage=try await GlobalPlatformInstaller.selectStorage(tag:iso)
                    guard let volume=storage.volume else { throw StorageError.unsupported }
                    var info=try await volume.info()
                    for index in 0..<64 {
                        await MainActor.run { self.report(.init(phase:.initializing,completed:index,total:64)) }
                        _ = try await volume.wire.command(0x30)
                        let next=try await volume.info()
                        if next.totalBlocks==info.totalBlocks { info=next;break };info=next
                    }
                    if info.activeLength==0 {
                        let empty=Directory(generation:info.generation)
                        let plan=try TransferPlan(cardID:info.cardID,baseHash:info.activeHash,original:empty,updated:empty,incoming:[],parent:0,replacing:false,totalBlocks:info.totalBlocks,dataStartBlock:info.dataStartBlock,metadataLimit:info.metadataLimit)
                        try await volume.apply(plan) { value in Task { @MainActor in self.report(value) } }
                    }
                    let snapshot=try await storage.snapshot()
                    try await MainActor.run {
                        try self.cache(snapshot);self.archive=nil;self.archiveURL=nil
                        self.formattedCapacity=snapshot.capacity;self.cardInspection=nil;self.selectedApplications=[]
                        self.setupMessage="Card ready. \(sizeText(snapshot.capacity)) of usable storage."
                        self.notice=self.setupMessage
                    }
                }
            } catch {
                if removalStarted { self.cardInspection=nil;self.selectedApplications=[];self.setupMessage="Formatting stopped. Some selected applets may have been removed. Inspect the card again to continue." }
                throw error
            }
        }
    }
}

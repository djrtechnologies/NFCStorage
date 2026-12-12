import SwiftUI
import UniformTypeIdentifiers
import NFCStorageCore

func sizeText(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
func fileIcon(_ name: String, folder: Bool = false) -> String {
    if folder { return "folder.fill" }
    switch (name as NSString).pathExtension.lowercased() {
    case "ecdc","mp3","m4a","wav","flac","aac": return "music.note"
    case "av2","ivf","obu","mp4","m4v","mov","mkv": return "film"
    case "jpg","jpeg","png","heic","gif": return "photo"
    case "zip": return "doc.zipper"
    case "pdf": return "doc.richtext"
    default: return "doc"
    }
}

struct StorageHome: View {
    @EnvironmentObject var model: StorageModel
    @State private var importing=false
    @State private var confirmWrite=false
    @State private var settings=false
    var body: some View {
        TabView {
            readTab.tabItem { Label("Read",systemImage:"folder") }
            writeTab.tabItem { Label("Write",systemImage:"square.and.arrow.down") }
        }
        .safeAreaInset(edge:.bottom,spacing:0) { LocalMusicMiniPlayer(session:model.music) }
        .onChange(of:model.music.error) { _,value in if let value { model.errorTitle="Couldn’t Play Audio";model.error=value;model.music.error=nil } }
        .sheet(isPresented:Binding(get:{model.music.showNowPlaying},set:{model.music.showNowPlaying=$0})) { LocalMusicPlayerView(session:model.music) }
        .disabled(model.busy)
        .overlay { if model.busy { TransferOverlay() } }
        .fileImporter(isPresented:$importing,allowedContentTypes:[.zip],allowsMultipleSelection:false) { result in
            switch result { case .success(let urls):model.importFiles(urls);case .failure(let error):model.error=error.localizedDescription }
        }
        .alert("Write ZIP to Card?",isPresented:$confirmWrite) {
            Button("Write ZIP") { model.write(replacing:true) };Button("Cancel",role:.cancel) {}
        } message: { Text("\(model.queue.first?.name ?? "Archive") · \(sizeText(model.queuedSize))\nA ZIP with the same name will be replaced after verification. Keep the card steady until writing finishes.") }
        .alert(model.errorTitle,isPresented:Binding(get:{model.error != nil && !settings},set:{if !$0 && !settings {model.error=nil}})) {
            Button("OK") { model.error=nil }
        } message: { Text(model.error ?? "") }
        .sheet(isPresented:$settings) { CardSettingsView() }
        .sheet(isPresented:Binding(get:{model.previewURL != nil},set:{if !$0 {model.previewURL=nil}})) { if let url=model.previewURL { MediaPreview(url:url) } }
        .sheet(isPresented:Binding(get:{model.shareURL != nil},set:{if !$0 {model.shareURL=nil}})) { if let url=model.shareURL { ShareSheet(url:url) } }
        .sheet(isPresented:Binding(get:{model.exportURL != nil},set:{if !$0 {model.exportURL=nil}})) { if let url=model.exportURL { FileExportPicker(url:url) } }
    }
    private var readTab: some View {
        NavigationStack {
            Group {
                if let archive=model.archive { ZIPFolderView(archive:archive,folder:"",title:"Read").id(archive.id) }
                else { readContents }
            }
            .navigationTitle("Read")
            .toolbar {
                ToolbarItem(placement:.topBarLeading) { Button("Scan",systemImage:"wave.3.right") { model.scan() } }
                ToolbarItemGroup(placement:.topBarTrailing) {
                    if let url=model.archiveURL {
                        Menu { ShareLink("Export ZIP",item:url);Button("Unzip to Files",systemImage:"folder") { model.unzipForExport() } } label: { Image(systemName:"square.and.arrow.up") }
                    }
                    Button("Settings",systemImage:"gearshape") { settings=true }
                }
            }
            .safeAreaInset(edge:.top) {
                VStack(spacing:8) {
                    if model.pendingPlan != nil { TransferRecoveryPanel() }
                    if model.pendingRead != nil { ReadRecoveryPanel() }
                }.padding(.horizontal).padding(.vertical,model.pendingPlan != nil || model.pendingRead != nil ? 8 : 0).background(.bar)
            }
            .safeAreaInset(edge:.bottom) { cardFooter }
        }
    }
    private var readContents: some View {
        List {
            if let card=model.selected {
                Section {
                    if card.directory.entries.isEmpty {
                        if model.selectedCardHasPendingTransfer {
                            ContentUnavailableView(model.transferRecovery?.phase == .verifying ? "Verification Pending" : "Transfer Pending",systemImage:"checkmark.shield",description:Text("The archive will appear here after its full integrity check finishes. Use the resume button above."))
                        } else { ContentUnavailableView("Empty Card",systemImage:"externaldrive",description:Text("Add an uncompressed ZIP from the Write tab.")) }
                    }
                    ForEach(card.directory.entries.filter{!$0.isDirectory}) { entry in
                        Button { if entry.name.lowercased().hasSuffix(".zip") { model.openStoredArchive(entry) } else { model.open(entry) } } label: {
                            HStack { Image(systemName:fileIcon(entry.name)).foregroundStyle(.tint);Text(entry.name).foregroundStyle(.primary);Spacer();Text(sizeText(entry.size)).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            } else {
                Section {
                    VStack(spacing:18) {
                        Image(systemName:"wave.3.right.circle.fill").font(.system(size:66)).foregroundStyle(.tint)
                        Text("Files on a card.").font(.title2.bold())
                        Text("Scan your card to browse its ZIP archive and open your files.").foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("Scan Card",systemImage:"wave.3.right") { model.scan() }.buttonStyle(.borderedProminent).controlSize(.large)
                    }.frame(maxWidth:.infinity).padding(.vertical,42)
                }.listRowBackground(Color.clear)
            }
        }
    }
    private var writeTab: some View {
        NavigationStack {
            List {
                if model.pendingPlan != nil { Section { TransferRecoveryPanel() } }
                Section("Archive") {
                    Button("Choose ZIP",systemImage:"plus.circle.fill") { importing=true }
                    if let file=model.queue.first {
                        HStack {
                            Image(systemName:"doc.zipper").font(.title2).foregroundStyle(.tint)
                            VStack(alignment:.leading,spacing:4) { Text(file.name);Text(sizeText(file.size)).font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            Button { model.removeQueued(file.id) } label: { Image(systemName:"minus.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.borderless).accessibilityLabel("Remove ZIP")
                        }
                    } else { Text("Choose a ZIP created with Store or No Compression.").font(.subheadline).foregroundStyle(.secondary) }
                }
                Section("Destination") {
                    Button("Scan Card",systemImage:"wave.3.right") { model.scan(readArchive:false) }
                    if let card=model.selected {
                        if model.selectedCardHasPendingTransfer {
                            LabeledContent("Written",value:sizeText(model.transferRecovery?.writtenBytes ?? 0))
                            Text("Verification must finish before the new archive is ready to browse.").font(.footnote).foregroundStyle(.secondary)
                        } else { LabeledContent("Available",value:sizeText(card.available)) }
                        LabeledContent("Total Storage",value:sizeText(card.capacity))
                    }
                }
                if !model.queue.isEmpty {
                    Section {
                        Button("Write ZIP",systemImage:"square.and.arrow.down") { confirmWrite=true }.disabled(model.selected?.writable != true)
                    } footer: { Text("Existing archives are kept unless they have the same name. Replacing an archive needs space for both copies until verification finishes.") }
                }

            }
            .navigationTitle("Write")
            .toolbar { ToolbarItem(placement:.topBarTrailing) { Button("Settings",systemImage:"gearshape") { settings=true } } }
            .safeAreaInset(edge:.bottom) { cardFooter }
        }
    }
    @ViewBuilder private var cardFooter: some View {
        if model.selectedCardHasPendingTransfer,let recovery=model.transferRecovery {
            Text(recovery.phase == .verifying ? "\(sizeText(recovery.writtenBytes)) written · verification pending" : "Transfer pending · progress saved").font(.caption).foregroundStyle(.secondary).padding(10).frame(maxWidth:.infinity).background(.bar)
        } else if let notice=model.notice { Text(notice).font(.footnote).padding().frame(maxWidth:.infinity).background(.bar) }
        else if let card=model.selected { Text("\(sizeText(card.used)) used · \(sizeText(card.available)) available").font(.caption).foregroundStyle(.secondary).padding(10).frame(maxWidth:.infinity).background(.bar) }
    }
}

struct ReadRecoveryPanel:View {
    @EnvironmentObject var model:StorageModel
    var body:some View {
        if let saved=model.pendingRead {
            VStack(alignment:.leading,spacing:10) {
                Label("Read Paused",systemImage:"doc.zipper").font(.headline)
                Text("\(saved.entry.name) · \(sizeText(saved.bytes.count)) of \(sizeText(saved.entry.size)) retrieved.").font(.subheadline).foregroundStyle(.secondary)
                ProgressView(value:Double(saved.bytes.count),total:Double(max(1,saved.entry.size)))
                Button("Resume Read",systemImage:"arrow.clockwise") { model.resumeRead() }.buttonStyle(.borderedProminent)
            }.frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,4)
        }
    }
}

struct TransferRecoveryPanel:View {
    @EnvironmentObject var model:StorageModel
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            Label(model.transferRecovery?.phase == .verifying ? "Verification Pending" : "Transfer Pending",systemImage:"checkmark.shield").font(.headline)
            if let recovery=model.transferRecovery {
                if recovery.phase == .verifying {
                    Text("All \(sizeText(recovery.writeTotal)) written. \(sizeText(recovery.verifiedBytes)) of \(sizeText(recovery.verificationTotal)) checked.").font(.subheadline).foregroundStyle(.secondary)
                    ProgressView(value:Double(recovery.verifiedBytes),total:Double(max(1,recovery.verificationTotal)))
                } else if recovery.phase == .writing {
                    Text("\(sizeText(recovery.writtenBytes)) of \(sizeText(recovery.writeTotal)) written.").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Button(model.resumeTransferTitle,systemImage:"arrow.clockwise") { model.resume() }.buttonStyle(.borderedProminent)
            Text("Scan the same card. Your progress is saved.").font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,4)
    }
}

struct CardSettingsView: View {
    @EnvironmentObject var model: StorageModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmFormat=false
    @State private var showKey=false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Show Management Key",isOn:$showKey)
                    if showKey { TextField("Management Key",text:$model.managementKey).textInputAutocapitalization(.characters).autocorrectionDisabled().font(.system(.footnote,design:.monospaced)) }
                    else { SecureField("Management Key",text:$model.managementKey).textInputAutocapitalization(.characters).autocorrectionDisabled() }
                } header: { Text("Card Key") } footer: { Text("The GlobalPlatform default key is filled in. The key is used only for card setup.") }
                Section {
                    Button("Inspect Card",systemImage:"wave.3.right") { model.inspectCardForFormatting() }
                } footer: { Text("Scan the card to review its applets before formatting. Inspection does not remove anything.") }
                if let inspection=model.cardInspection {
                    Section {
                        ForEach(Array(inspection.registry.removable.enumerated()),id:\.element.id) { index,entry in
                            Toggle(isOn:Binding(get:{model.selectedApplications.contains(entry.id)},set:{if $0 {model.selectedApplications.insert(entry.id)} else {model.selectedApplications.remove(entry.id)}})) {
                                Label(applicationName(entry,index:index),systemImage:"app")
                            }
                        }
                        if inspection.registry.removable.isEmpty { Text("No removable applets found.").foregroundStyle(.secondary) }
                    } header: { Text("Applets to Remove") } footer: { Text("Only the selected applets and their stored files will be deleted. Unidentified applets start unselected. Packages, card-management domains and system software cannot be removed.") }
                    Section {
                        Button("Format Card",systemImage:"externaldrive.badge.plus",role:.destructive) { confirmFormat=true }
                    } footer: { Text("After removal, NFC Storage installs one storage application and allocates the available memory. The exact capacity is reported when setup finishes.") }
                }
                if let message=model.setupMessage { Section { Text(message).font(.subheadline) } }
                if let capacity=model.formattedCapacity {
                    Section {
                        LabeledContent("Usable Storage",value:sizeText(capacity)).font(.headline)
                        if capacity<200_000 { Text("This is the space available on this card after setup.").foregroundStyle(.secondary) }
                    }
                }
            }
            .disabled(model.busy)
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() }.disabled(model.busy) }
            .overlay { if model.busy { TransferOverlay() } }
        }
        .interactiveDismissDisabled(model.busy)
        .alert("Format This Card?",isPresented:$confirmFormat) {
            Button("Remove Applets and Format",role:.destructive) { model.formatCard() }
            Button("Cancel",role:.cancel) {}
        } message: { Text("The \(model.selectedApplications.count) selected applets will be removed, including their stored files. Packages and system software will be kept. Export anything you want to keep first. The storage application will then be installed using the available memory.") }
        .alert(model.errorTitle,isPresented:Binding(get:{model.error != nil},set:{if !$0 {model.error=nil}})) { Button("OK") {model.error=nil} } message: { Text(model.error ?? "") }
    }
    private func applicationName(_ entry: GPEntry,index: Int) -> String {
        entry.knownAppletName ?? "Other Applet \(index+1)"
    }

}

struct ZIPFolderView: View {
    @EnvironmentObject var model: StorageModel
    let archive: ZIPArchive
    let folder: String
    let title: String
    var body: some View {
        List {
            if folder.isEmpty { Section { Text(archive.name).font(.subheadline).foregroundStyle(.secondary) } }
            let entries = archive.children(of: folder)
            if entries.isEmpty { ContentUnavailableView("Empty Folder", systemImage: "folder") }
            ForEach(entries) { item in
                if item.isDirectory {
                    NavigationLink { ZIPFolderView(archive: archive, folder: item.path, title: item.name) } label: { ZIPRow(item: item) }
                } else {
                    Button { model.openZIPItem(item) } label: { ZIPRow(item: item).foregroundStyle(.primary) }
                        .contextMenu { Button("Open", systemImage: "doc") { model.openZIPItem(item) }; Button("Save to Files", systemImage: "square.and.arrow.up") { model.openZIPItem(item, export: true) } }
                }
            }
        }.navigationTitle(title)
    }
}
struct ZIPRow: View {
    let item: ZIPItem
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: fileIcon(item.name, folder: item.isDirectory)).font(.title2).foregroundStyle(.tint).frame(width: 32)
            VStack(alignment: .leading, spacing: 4) { Text(item.name).lineLimit(2); if !item.isDirectory { Text(sizeText(item.size)).font(.caption).foregroundStyle(.secondary) } }
        }.padding(.vertical, 5)
    }
}
struct TransferOverlay: View {
    @EnvironmentObject var model: StorageModel
    var body: some View {
        VStack(spacing: 12) {
            if let progress = model.progress {
                Text(progress.phase.rawValue).font(.headline)
                ProgressView(value: Double(progress.completed), total: Double(max(1,progress.total)))
                if progress.phase != .initializing && progress.phase != .removing { Text("\(sizeText(progress.completed)) of \(sizeText(progress.total))").font(.caption).monospacedDigit() }
                if progress.bytesPerSecond > 0 { Text("\(sizeText(Int(progress.bytesPerSecond)))/s").font(.caption).foregroundStyle(.secondary) }
            } else { ProgressView(); Text("Waiting for card…").font(.headline) }
            Button("Stop", role: .cancel) { model.cancel() }
        }.padding(24).frame(width: 280).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24)).shadow(radius: 20)
    }
}

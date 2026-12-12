import SwiftUI
import AVKit
import Observation
import MediaPlayer
import UniformTypeIdentifiers

@MainActor @Observable final class LocalMusicPlayback {
    let url:URL
    let native=AVPlayer()
    private(set) var title:String
    private(set) var artist=""
    private(set) var album=""
    private(set) var artwork:UIImage?
    private(set) var artworkTint=ArtworkTint.neutral
    private(set) var position=0.0
    private(set) var duration=0.0
    private(set) var isPlaying=false
    private(set) var error:String?
    private(set) var ready=false
    private(set) var loading=true
    private(set) var codecLabel="Audio"
    private(set) var sampleRate:Double?
    private(set) var bitsPerSample:Int?
    private(set) var channelCount:Int?
    private(set) var liveBitrateKbps:Double?
    private(set) var isMeasuringBitrate=false
    private(set) var audioFormat:MusicBitrateProbe.Format?
    private var bitrateProbe:MusicBitrateProbe?
    private var bitrateTask:Task<Void,Never>?
    private var detailed=false
    private var endReported=false
    var onEnded:(()->Void)?
    var onUpdate:(()->Void)?
    var repeats=false
    private var ticker:Task<Void,Never>?
    private var access:LocalFileAccess?
    private var wanted=true
    private var generation=0
    private var interruption:NSObjectProtocol?
    private var resumeAfterInterruption=false

    init(url:URL) { self.url=url;title=url.deletingPathExtension().lastPathComponent }
    func start() async {
        generation+=1;let token=generation
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback,mode:.default)
            try AVAudioSession.sharedInstance().setActive(true)
            interruption=NotificationCenter.default.addObserver(forName:AVAudioSession.interruptionNotification,object:nil,queue:.main) { [weak self] note in
                let kind=(note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                let options=AVAudioSession.InterruptionOptions(rawValue:note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if kind == .began { self.resumeAfterInterruption=self.wanted;self.pause() }
                    else if kind == .ended,self.resumeAfterInterruption,options.contains(.shouldResume) { self.toggle() }
                }
            }
            let lease=try LocalFileAccess(url:url);access=lease
            let asset=AVURLAsset(url:url)
            native.replaceCurrentItem(with:AVPlayerItem(asset:asset))
            bitrateProbe=MusicBitrateProbe(url:url,asset:asset)
            native.automaticallyWaitsToMinimizeStalling=false
            if wanted { native.play() }
            let length=try await asset.load(.duration).seconds
            guard token==generation,!Task.isCancelled else { return }
            duration=length.isFinite ? max(0,length) : 0
            ready=true;loading=false;startBitrateAnalysis()
            ticker=Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self else { return };self.tick()
                    do { try await Task.sleep(for:.milliseconds(100)) } catch { return }
                }
            }
            await loadMetadata(token:token)
        } catch is CancellationError { }
        catch { guard token==generation else { return };self.error=error.localizedDescription;loading=false }
    }
    private func tick() {
        let time=native.currentTime().seconds
        position=time.isFinite ? max(0,time) : 0;isPlaying=native.rate>0
        if let failure=native.currentItem?.error { error=failure.localizedDescription }
        if ready,duration>0,position>=duration-0.02,native.rate==0,repeats,wanted { seek(to:0);native.play() }
        onUpdate?()
        let ended=ready && duration>0 && position>=duration-0.02 && native.rate==0
        if ended,!repeats,wanted,!endReported { endReported=true;onEnded?() }
    }
    func pause() { wanted=false;native.pause();isPlaying=false;onUpdate?() }
    func toggle() { if wanted { pause() } else { resume() } }
    func resume() {
        wanted=true;endReported=false
        try? AVAudioSession.sharedInstance().setActive(true)
        if duration>0,position>=duration-0.1 { seek(to:0) };native.play()
    }
    func seek(to value:Double) {
        guard value.isFinite else { return }
        let target=max(0,min(value,duration));position=target;endReported=false
        startBitrateAnalysis();onUpdate?()
        native.seek(to:CMTime(seconds:target,preferredTimescale:48_000),toleranceBefore:.zero,toleranceAfter:.zero)
    }
    func stop() {
        generation+=1;ticker?.cancel();ticker=nil
        bitrateTask?.cancel();bitrateTask=nil;bitrateProbe=nil;onEnded=nil;onUpdate=nil
        native.pause();native.replaceCurrentItem(with:nil)
        access=nil;isPlaying=false
        if let interruption { NotificationCenter.default.removeObserver(interruption) };interruption=nil
        try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
    }
    func setDetailedDiagnosticsVisible(_ visible:Bool) {
        detailed=visible;startBitrateAnalysis()
    }
    private func startBitrateAnalysis() {
        bitrateTask?.cancel();bitrateTask=nil
        guard let probe=bitrateProbe else { return }
        let token=generation,window=detailed ? 0.4 : 2
        isMeasuringBitrate=liveBitrateKbps==nil
        bitrateTask=Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let format=try await probe.format()
                try Task.checkCancellation();guard generation==token else { return }
                audioFormat=format;codecLabel=format.codec;sampleRate=format.sampleRate;bitsPerSample=format.bitsPerSample;channelCount=format.channels
                while !Task.isCancelled,generation==token {
                    let point=duration>0 ? min(position,max(0,duration-0.001)) : position
                    let rate=try await probe.sample(at:point,window:window)
                    try Task.checkCancellation();guard generation==token else { return }
                    liveBitrateKbps=rate;isMeasuringBitrate=false
                    try await Task.sleep(for:detailed ? .milliseconds(250) : .seconds(2))
                }
            } catch is CancellationError {} catch { if generation==token { isMeasuringBitrate=false } }
        }
    }
    private func loadMetadata(token:Int) async {
        guard let metadata=try? await AVURLAsset(url:url).load(.commonMetadata),token==generation,!Task.isCancelled else { return }
        for item in metadata {
            switch item.commonKey {
            case .commonKeyTitle: if let value=try? await item.load(.stringValue),!value.isEmpty,token==generation { title=value }
            case .commonKeyArtist: if let value=try? await item.load(.stringValue),token==generation { artist=value }
            case .commonKeyAlbumName: if let value=try? await item.load(.stringValue),token==generation { album=value }
            case .commonKeyArtwork: if let value=try? await item.load(.dataValue),token==generation { artwork=UIImage(data:value);artworkTint=ArtworkTint.read(value) }
            default:break
            }
        }
    }
}

struct LocalMusicTrack:Identifiable {
    let id:String
    let title:String
    let resolve:() throws -> URL
}

@MainActor @Observable final class LocalMusicSession {
    enum RepeatMode:String { case off="Off",one="One",all="All" }
    private(set) var current:LocalMusicPlayback?
    private(set) var queue:[LocalMusicTrack]=[]
    private(set) var index=0
    private(set) var shuffle=false
    private(set) var repeatMode=RepeatMode.off
    var showNowPlaying=false
    var error:String?
    private var originalQueue:[LocalMusicTrack]=[]
    private var opening:Task<Void,Never>?
    private var remoteTargets:[(MPRemoteCommand,Any)]=[]
    private var lastMetadataAt=0.0
    private var lastPlaying=false
    var hasNext:Bool { index+1<queue.count || repeatMode == .all }
    static func canPlay(_ url:URL)->Bool {
        let ext=url.pathExtension.lowercased()
        guard !ExternalMedia.extensions.contains(ext) else { return false }
        return UTType(filenameExtension:ext)?.conforms(to:.audio)==true || ["flac","opus","ogg","oga","alac","caf","aif","aiff"].contains(ext)
    }
    init() { installRemoteCommands() }
    func play(_ url:URL) {
        play([LocalMusicTrack(id:url.path,title:url.deletingPathExtension().lastPathComponent,resolve:{url})],at:0)
    }
    func play(_ tracks:[LocalMusicTrack],at index:Int) {
        guard tracks.indices.contains(index) else { return }
        if queue.indices.contains(self.index),queue[self.index].id==tracks[index].id,current != nil { showNowPlaying=true;return }
        originalQueue=tracks;queue=tracks;shuffle=false;self.index=index;showNowPlaying=true;openCurrent()
    }
    private func openCurrent() {
        guard queue.indices.contains(index) else { return }
        opening?.cancel();current?.stop();current=nil
        do {
            let player=LocalMusicPlayback(url:try queue[index].resolve());current=player
            player.repeats=repeatMode == .one
            player.onEnded={ [weak self] in self?.next(automatic:true) }
            player.onUpdate={ [weak self] in self?.updateMetadata() }
            lastMetadataAt=0
            opening=Task { await player.start() }
            updateMetadata()
        } catch { self.error=error.localizedDescription;current=nil;showNowPlaying=false;MPNowPlayingInfoCenter.default().nowPlayingInfo=nil }
    }
    func next(automatic:Bool=false) {
        if index+1<queue.count { index+=1;openCurrent() }
        else if repeatMode == .all { index=0;openCurrent() }
        else if automatic { current?.pause() }
    }
    func previous() {
        if (current?.position ?? 0)>3 || index==0 { current?.seek(to:0) }
        else { index-=1;openCurrent() }
    }
    func jump(to index:Int) { guard queue.indices.contains(index) else { return };self.index=index;openCurrent() }
    func toggleShuffle() {
        guard queue.indices.contains(index) else { return }
        let active=queue[index];shuffle.toggle()
        if shuffle { queue=[active]+queue.filter{$0.id != active.id}.shuffled();index=0 }
        else { queue=originalQueue;index=queue.firstIndex{$0.id==active.id} ?? 0 }
    }
    func cycleRepeat() {
        switch repeatMode { case .off:repeatMode = .all;case .all:repeatMode = .one;case .one:repeatMode = .off }
        current?.repeats=repeatMode == .one
    }
    func stop() {
        opening?.cancel();opening=nil;current?.stop();current=nil;queue=[];originalQueue=[];showNowPlaying=false
        MPNowPlayingInfoCenter.default().nowPlayingInfo=nil
    }
    private func updateMetadata() {
        guard let music=current else { return }
        let now=ProcessInfo.processInfo.systemUptime
        guard now-lastMetadataAt>=1 || music.isPlaying != lastPlaying else { return }
        lastMetadataAt=now;lastPlaying=music.isPlaying
        var info:[String:Any]=[MPMediaItemPropertyTitle:music.title,MPMediaItemPropertyArtist:music.artist,
            MPMediaItemPropertyAlbumTitle:music.album,MPMediaItemPropertyPlaybackDuration:music.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime:music.position,MPNowPlayingInfoPropertyPlaybackRate:music.isPlaying ? 1.0 : 0.0]
        if let artwork=music.artwork { info[MPMediaItemPropertyArtwork]=MPMediaItemArtwork(boundsSize:artwork.size){_ in artwork} }
        MPNowPlayingInfoCenter.default().nowPlayingInfo=info
        MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled=hasNext
    }
    private func installRemoteCommands() {
        let center=MPRemoteCommandCenter.shared()
        func add(_ command:MPRemoteCommand,action:@escaping @MainActor (MPRemoteCommandEvent)->Void) {
            let target=command.addTarget { event in Task { @MainActor in action(event) };return .success }
            remoteTargets.append((command,target))
        }
        add(center.playCommand){ [weak self] _ in self?.current?.resume() }
        add(center.pauseCommand){ [weak self] _ in self?.current?.pause() }
        add(center.togglePlayPauseCommand){ [weak self] _ in self?.current?.toggle() }
        add(center.nextTrackCommand){ [weak self] _ in self?.next() }
        add(center.previousTrackCommand){ [weak self] _ in self?.previous() }
        add(center.changePlaybackPositionCommand){ [weak self] event in
            if let event=event as? MPChangePlaybackPositionCommandEvent { self?.current?.seek(to:event.positionTime) }
        }
        center.skipForwardCommand.isEnabled=false;center.skipBackwardCommand.isEnabled=false
    }
}

struct LocalMusicPlayerView:View {
    let session:LocalMusicSession
    @Environment(\.dismiss) private var dismiss
    @State private var seek=0.0
    @State private var scrubbing=false
    @State private var showQueue=false
    @State private var showsAudioDetails=false
    @Environment(\.scenePhase) private var scenePhase
    var body:some View {
        NavigationStack {
            if let music=session.current {
                GeometryReader { geometry in
                    ScrollView {
                        VStack(spacing:16) {
                            MusicArtwork(music:music).frame(width:artworkSize(geometry.size),height:artworkSize(geometry.size))
                                .shadow(color:.black.opacity(0.35),radius:26,y:14).padding(.top,12)
                            songControls(music)
                        }.padding(.horizontal,24).padding(.bottom,24).frame(maxWidth:550)
                            .frame(maxWidth:.infinity,minHeight:geometry.size.height)
                    }.background { MusicAmbientBackground(tint:music.artworkTint,animated:music.isPlaying) }
                }
                .navigationTitle("").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) { Button("Close",systemImage:"chevron.down") { dismiss() } }
                    ToolbarItem { Button("Stop music",systemImage:"stop.circle") { session.stop();dismiss() } }
                }
                .modifier(MusicAudioDetailsOverlay(music:music,isPresented:$showsAudioDetails))
                .onChange(of:scenePhase) { _,phase in music.setDetailedDiagnosticsVisible(showsAudioDetails && phase == .active) }
                .onDisappear { music.setDetailedDiagnosticsVisible(false) }
            }
        }.preferredColorScheme(.dark).tint(.white)
            .sheet(isPresented:$showQueue) { queueView }
    }
    private func artworkSize(_ size:CGSize)->CGFloat { max(180,min(500,size.width-48,size.height-470)) }
    private func songControls(_ music:LocalMusicPlayback)->some View {
        VStack(spacing:16) {
            VStack(spacing:5) {
                MusicSeekSlider(position:$seek,scrubbing:$scrubbing,playbackPosition:music.position,duration:music.duration,onSeek:{music.seek(to:$0)}).frame(height:32)
                HStack { Text(Self.time(scrubbing ? seek : music.position));Spacer();Text(Self.time(music.duration)) }
                    .monospacedDigit().font(.caption).foregroundStyle(.white.opacity(0.75))
            }.padding(.top,8)
            VStack(spacing:7) {
                if !music.artist.isEmpty { Text(music.artist).font(.title3).foregroundStyle(.white.opacity(0.9)) }
                Text(music.title).font(.title2.bold()).multilineTextAlignment(.center)
                if !music.album.isEmpty { Text(music.album).font(.subheadline).foregroundStyle(.white.opacity(0.65)).multilineTextAlignment(.center) }
            }.frame(maxWidth:.infinity)
            MusicQualityView(music:music) { showsAudioDetails=true }
            if music.loading { ProgressView().accessibilityLabel("Loading song") }
            if let error=music.error { Text(error).font(.callout) }
            HStack(spacing:48) {
                Button { session.previous() } label: { Image(systemName:"backward.end.fill").font(.system(size:30)) }.accessibilityLabel("Previous song")
                Button { music.toggle() } label: {
                    Image(systemName:music.isPlaying ? "pause.fill" : "play.fill").font(.system(size:34))
                        .frame(width:84,height:84).glassEffect(.regular.interactive(),in:.circle)
                }.accessibilityLabel(music.isPlaying ? "Pause music" : "Play music")
                Button { session.next() } label: { Image(systemName:"forward.end.fill").font(.system(size:30)) }
                    .disabled(!session.hasNext).accessibilityLabel("Next song")
            }.buttonStyle(.plain).padding(.vertical,4)
            HStack {
                Button { showQueue=true } label: { Label("Up next",systemImage:"list.bullet") }
                Spacer()
                Button { session.toggleShuffle() } label: { Image(systemName:"shuffle") }.accessibilityLabel("Shuffle").accessibilityValue(session.shuffle ? "On" : "Off").opacity(session.shuffle ? 1 : 0.5)
                Spacer()
                Button { session.cycleRepeat() } label: { Image(systemName:session.repeatMode == .one ? "repeat.1" : "repeat") }
                    .accessibilityLabel("Repeat").accessibilityValue(session.repeatMode.rawValue).opacity(session.repeatMode == .off ? 0.5 : 1)
                Spacer()
                MusicRoutePicker().frame(width:44,height:44).accessibilityLabel("Audio output")
            }.font(.title3).labelStyle(.iconOnly).buttonStyle(.plain).frame(height:48)
        }.frame(maxWidth:500)
    }
    private var queueView:some View {
        NavigationStack {
            List {
                ForEach(Array(session.queue.enumerated()),id:\.element.id) { index,item in
                    Button { session.jump(to:index) } label: {
                        HStack(spacing:12) {
                            Image(systemName:"music.note").frame(width:44,height:44)
                            Text(item.title).foregroundStyle(.primary)
                            Spacer()
                            if session.index==index { Image(systemName:session.current?.isPlaying==true ? "speaker.wave.2.fill" : "pause.fill") }
                        }
                    }
                }
            }.navigationTitle("Play Queue").toolbar { Button("Done") { showQueue=false } }
        }
    }
    static func time(_ value:Double)->String {
        guard value.isFinite else { return "0:00" }
        let seconds=Int(max(0,value));return String(format:"%d:%02d",seconds/60,seconds%60)
    }
}

struct MusicArtwork:View {
    let music:LocalMusicPlayback
    var body:some View {
        ZStack {
            Color(white:0.10)
            if let image=music.artwork { Image(uiImage:image).resizable().aspectRatio(contentMode:.fit) }
            else { Image(systemName:"music.note").font(.largeTitle).foregroundStyle(.secondary) }
        }.clipShape(RoundedRectangle(cornerRadius:12)).accessibilityHidden(true)
    }
}
struct LocalMusicMiniPlayer:View {
    let session:LocalMusicSession
    var body:some View {
        if let music=session.current {
            HStack(spacing:8) {
                Button { session.showNowPlaying=true } label: {
                    HStack(spacing:10) {
                        MusicArtwork(music:music).frame(width:44,height:44)
                        VStack(alignment:.leading,spacing:2) {
                            Text(music.title).font(.subheadline.bold()).lineLimit(1)
                            if !music.artist.isEmpty { Text(music.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }.contentShape(Rectangle())
                }.accessibilityLabel("Now playing: \(music.title)")
                Button { music.toggle() } label: {
                    Image(systemName:music.isPlaying ? "pause.fill" : "play.fill").frame(width:44,height:44).contentShape(Rectangle())
                }.accessibilityLabel(music.isPlaying ? "Pause music" : "Play music")
                Button { session.next() } label: { Image(systemName:"forward.end.fill").frame(width:44,height:44).contentShape(Rectangle()) }
                    .disabled(!session.hasNext).accessibilityLabel("Next song")
            }.buttonStyle(.plain).padding(10).glassEffect(.regular.interactive(),in:.rect(cornerRadius:18))
                .padding(.horizontal,12).padding(.bottom,6)
        }
    }
}
private struct MusicRoutePicker:UIViewRepresentable {
    func makeUIView(context:Context)->AVRoutePickerView {
        let view=AVRoutePickerView();view.tintColor = .white;view.prioritizesVideoDevices=false;return view
    }
    func updateUIView(_ view:AVRoutePickerView,context:Context) {}
}

import SwiftUI
import AVFoundation

struct MusicQualityView: View {
    let music: LocalMusicPlayback
    let showDetails: () -> Void

    var body: some View {
        Button(action: showDetails) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(music.codecLabel).accessibilityIdentifier("musicCodec")
                if let details = MusicAudioQuality(codec: music.codecLabel, sampleRate: music.sampleRate,
                                                    bitsPerSample: music.bitsPerSample).details {
                    Text(details).accessibilityIdentifier("musicLosslessQuality")
                }
                Spacer(minLength: 8)
                if let rate = music.liveBitrateKbps {
                    let label = BitrateFormat.kilobitsPerSecond(rate)
                    Text(label)
                        .monospacedDigit()
                        .accessibilityLabel("Live bitrate")
                        .accessibilityValue(label)
                        .accessibilityIdentifier("musicLiveBitrate")
                } else if music.isMeasuringBitrate {
                    Text("—").monospacedDigit().accessibilityLabel("Measuring live bitrate")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.vertical, 10).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("musicAudioDetailsButton")
        .accessibilityHint("Opens track format and source details")
    }
}

struct MusicAudioDetailsOverlay: ViewModifier {
    let music: LocalMusicPlayback
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.modifier(MediaDetailsOverlay(isPresented: $isPresented) { close in
            MusicAudioDetails(music: music, close: close)
        })
    }
}

private struct MusicAudioDetails: View {
    let music: LocalMusicPlayback
    let close: () -> Void
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        MediaDetailsCard(title: "Audio Details", identifier: "musicAudioDetailsOverlay",
                         scrollIdentifier: "musicAudioDetailsScroll", close: close) {
            MediaDetailsSection("Live bitrate") {
                Text(music.liveBitrateKbps.map { BitrateFormat.kilobitsPerSecond($0) } ?? (music.isMeasuringBitrate ? "Measuring…" : "Unavailable"))
                    .font(.largeTitle.weight(.semibold)).monospacedDigit()
                    .accessibilityIdentifier("musicFastBitrate")
                if let average = music.audioFormat?.estimatedKbps {
                    LabeledContent("Estimated average", value: BitrateFormat.kilobitsPerSecond(average))
                }
            }
            MediaDetailsSection("Audio track") {
                LabeledContent("Codec", value: MusicAudioQuality.fullCodecName(music.codecLabel))
                    .accessibilityIdentifier("musicDetailsCodec")
                if let formatID = music.audioFormat?.formatID {
                    LabeledContent("Format identifier", value: formatID)
                }
                if let rate = music.sampleRate, rate.isFinite, rate > 0 {
                    LabeledContent("Sample rate", value: MusicAudioQuality.kilohertz(rate))
                        .accessibilityIdentifier("musicDetailsSampleRate")
                }
                if let bits = music.bitsPerSample, bits > 0 { LabeledContent("Bit depth", value: "\(bits)-bit") }
                if let channels = music.channelCount, channels > 0 {
                    let label = channels == 1 ? "Mono" : channels == 2 ? "Stereo" : "\(channels)"
                    LabeledContent("Channels", value: label)
                }
                if let frames = music.audioFormat?.framesPerPacket, frames > 0 {
                    LabeledContent("Frames per packet", value: frames.formatted())
                }
                if let quality = MusicAudioQuality(codec: music.codecLabel, sampleRate: music.sampleRate,
                                                    bitsPerSample: music.bitsPerSample).details {
                    LabeledContent("Encoding", value: quality)
                }
                if music.duration > 0 {
                    LabeledContent("Duration", value: Duration.seconds(music.duration).formatted(.time(pattern: .minuteSecond)))
                }
            }
            MediaDetailsSection("Source") {
                LabeledContent("Playback",value:"Local file from NFC archive")
                LabeledContent("File",value:music.url.lastPathComponent)
                LabeledContent("File type",value:music.url.pathExtension.uppercased())
                if let size=(try? music.url.resourceValues(forKeys:[.fileSizeKey]))?.fileSize {
                    LabeledContent("File size",value:ByteCountFormatter.string(fromByteCount:Int64(size),countStyle:.file))
                }
            }
            #if os(iOS) || os(tvOS)
            MediaDetailsSection("Output session") {
                let session = AVAudioSession.sharedInstance()
                if !session.currentRoute.outputs.isEmpty {
                    LabeledContent("Route", value: session.currentRoute.outputs.map(\.portName).joined(separator: ", "))
                }
                if session.sampleRate > 0 {
                    LabeledContent("Sample rate", value: MusicAudioQuality.kilohertz(session.sampleRate))
                }
                if session.outputNumberOfChannels > 0 {
                    LabeledContent("Channels", value: String(session.outputNumberOfChannels))
                }
            }
            #endif
        }
        .onAppear { music.setDetailedDiagnosticsVisible(scenePhase == .active) }
        .onDisappear { music.setDetailedDiagnosticsVisible(false) }
        .onChange(of: scenePhase) { _, phase in music.setDetailedDiagnosticsVisible(phase == .active) }
    }
}

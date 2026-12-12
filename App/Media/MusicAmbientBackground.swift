import SwiftUI
import AVFoundation

struct MusicAmbientBackground: View {
    let tint: ArtworkTint
    var animated = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var elapsed = 0.0
    @State private var started: Date?
    @State private var palette: ArtworkTint
    @State private var transition: PaletteTransition?

    init(tint: ArtworkTint, animated: Bool = false) {
        self.tint = tint
        self.animated = animated
        _palette = State(initialValue: tint)
    }

    private var moving: Bool { animated && !reduceMotion && scenePhase == .active }

    private struct PaletteTransition {
        static let duration = 0.8
        let from: [ArtworkTint.Layer]
        let to: [ArtworkTint.Layer]
        let start: Date

        func layers(at time: Date) -> [ArtworkTint.Layer] {
            let progress = min(1, max(0, time.timeIntervalSince(start) / Self.duration))
            let eased = progress * progress * (3 - 2 * progress)
            return ArtworkTint.Layer.blend(from, into: to, fraction: eased)
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !moving && transition == nil)) { context in
            let currentRun = started.map { max(0, context.date.timeIntervalSince($0)) } ?? 0
            let time = (elapsed + currentRun) / 16
            GeometryReader { frame in
                let radius = max(frame.size.width, frame.size.height) * 0.86
                ZStack {
                    Color(white: 0.028)
                    let layers = transition?.layers(at: context.date) ?? palette.layers
                    ForEach(Array(layers.enumerated()), id: \.offset) { index, layer in
                        let phase = time + Double(index) * 2.1
                        RadialGradient(colors: [layer.rgb.color.opacity(layer.opacity * (index == 0 ? 0.47 : 0.32)), .clear],
                                       center: UnitPoint(x: 0.48 + 0.38 * cos(phase), y: 0.5 + 0.30 * sin(phase)),
                                       startRadius: 0, endRadius: radius)
                    }
                }
            }
        }
        .onChange(of: tint) { _, next in
            let now = Date()
            if !reduceMotion, scenePhase == .active {
                transition = PaletteTransition(from: transition?.layers(at: now) ?? palette.layers, to: next.layers, start: now)
            } else {
                transition = nil
            }
            palette = next
        }
        .task(id: transition?.start) {
            guard transition != nil else { return }
            do { try await Task.sleep(for: .seconds(PaletteTransition.duration)) }
            catch { return }
            if !Task.isCancelled { transition = nil }
        }
        .onChange(of: reduceMotion) { _, reduced in if reduced { transition = nil } }
        .onChange(of: moving, initial: true) { _, active in
            let now = Date()
            if active {
                started = now
            } else if let started {
                elapsed += max(0, now.timeIntervalSince(started))
                self.started = nil
            }
        }
        .ignoresSafeArea().accessibilityHidden(true)
    }
}

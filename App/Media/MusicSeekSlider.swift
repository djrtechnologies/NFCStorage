#if os(iOS)
import SwiftUI
import UIKit

struct MusicSeekSlider: UIViewRepresentable {
    @Binding var position: Double
    @Binding var scrubbing: Bool
    let playbackPosition: Double
    let duration: Double
    let onSeek: (Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UISlider {
        let slider = LineSeekSlider()
        #if targetEnvironment(macCatalyst)
        slider.preferredBehavioralStyle = .pad
        #endif
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.26)
        let transparent = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
        slider.setThumbImage(transparent, for: .normal)
        slider.setThumbImage(transparent, for: .highlighted)
        slider.accessibilityLabel = "Song position"
        slider.accessibilityIdentifier = "musicSeekSlider"
        slider.onDrag = { [weak coordinator = context.coordinator] value in
            coordinator?.preview(value)
        }
        slider.onFinish = { [weak coordinator = context.coordinator] value in
            coordinator?.finish(value)
        }
        slider.addTarget(context.coordinator, action: #selector(Coordinator.adjusted(_:)), for: .valueChanged)
        return slider
    }

    func updateUIView(_ slider: UISlider, context: Context) {
        context.coordinator.parent = self
        slider.isEnabled = duration > 0
        guard !context.coordinator.editing else { return }
        slider.maximumValue = Float(max(1, duration))
        slider.value = Float(min(max(0, playbackPosition), duration))
        slider.accessibilityValue = LocalMusicPlayerView.time(playbackPosition)
    }

    @MainActor final class Coordinator: NSObject {
        var parent: MusicSeekSlider
        var editing = false
        init(_ parent: MusicSeekSlider) { self.parent = parent }

        func preview(_ value: Double) {
            editing = true
            parent.position = value
            parent.scrubbing = true
        }

        func finish(_ value: Double?) {
            editing = false
            if let value, parent.duration > 0 {
                parent.position = value
                parent.onSeek(value)
            }
            parent.scrubbing = false
        }

        @objc func adjusted(_ slider: UISlider) {
            if !editing { finish(Double(slider.value)) }
        }
    }
}

private final class LineSeekSlider: UISlider, UIGestureRecognizerDelegate {
    var onDrag: ((Double) -> Void)?
    var onFinish: ((Double?) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        pan.delegate = self
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.require(toFail: pan)
        addGestureRecognizer(pan)
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool { false }

    override func trackRect(forBounds bounds: CGRect) -> CGRect {
        CGRect(x: 0, y: bounds.midY - 1, width: bounds.width, height: 2)
    }

    override func accessibilityIncrement() { adjust(by: 10) }
    override func accessibilityDecrement() { adjust(by: -10) }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard isEnabled else { return false }
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: self)
        return abs(velocity.x) >= abs(velocity.y)
    }

    private func adjust(by seconds: Float) {
        guard isEnabled else { return }
        value = min(maximumValue, max(minimumValue, value + seconds))
        sendActions(for: .valueChanged)
    }

    private func move(to x: CGFloat) -> Double {
        let track = trackRect(forBounds: bounds)
        let fraction = Float(min(1, max(0, (x - track.minX) / max(1, track.width))))
        let progress = effectiveUserInterfaceLayoutDirection == .rightToLeft ? 1 - fraction : fraction
        value = minimumValue + progress * (maximumValue - minimumValue)
        return Double(value)
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        onFinish?(move(to: gesture.location(in: self).x))
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began, .changed: onDrag?(move(to: gesture.location(in: self).x))
        case .ended: onFinish?(move(to: gesture.location(in: self).x))
        case .cancelled, .failed: onFinish?(nil)
        default: break
        }
    }
}
#endif

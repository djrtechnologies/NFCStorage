import Foundation

enum PlaybackError: LocalizedError {
    case malformedContainer(String), unsupportedContainer(String), rangeUnavailable, resourceChanged
    case unsupportedTrack(String), unsupportedVideo(String)
    case noSupportedTracks, nativeDecoder(String, Int32), server(Int)
    var errorDescription: String? {
        switch self {
        case .malformedContainer(let detail): "Invalid media container: \(detail)"
        case .unsupportedContainer(let detail): "This container feature is not supported yet: \(detail)"
        case .rangeUnavailable: "The server did not honor the media byte-range request. Playback stopped without downloading the full file."
        case .resourceChanged: "The media file changed during playback. Reopen it to continue."
        case .unsupportedTrack(let detail): "Track unavailable: \(detail)"
        case .unsupportedVideo(let codec): "\(codec) video isn’t supported on this device."
        case .noSupportedTracks: "No audio or video track could be played by the current Apple playback path. See the track diagnostics."
        case .nativeDecoder(let stage, let status): "Apple \(stage) returned error \(status)."
        case .server(let status): "The media server returned HTTP \(status)."
        }
    }
}

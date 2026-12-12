import Foundation

nonisolated enum BitrateFormat {
    static func kilobitsPerSecond(_ rate: Double, locale: Locale = .current) -> String {
        if rate >= 1_000 {
            return (rate / 1_000).formatted(.number.precision(.fractionLength(0...3)).locale(locale)) + " Mbps"
        }
        return rate.formatted(.number.precision(.fractionLength(0)).locale(locale)) + " kbps"
    }

    static func megabitsPerSecond(_ rate: Double) -> String {
        kilobitsPerSecond(rate * 1_000)
    }
}

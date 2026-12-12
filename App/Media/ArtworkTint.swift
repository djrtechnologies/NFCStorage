import CoreGraphics
import Foundation
import ImageIO
import SwiftUI

struct ArtworkTint: Equatable, Sendable {
    struct RGB: Equatable, Sendable {
        let red: Double
        let green: Double
        let blue: Double
        var color: Color { Color(red: red, green: green, blue: blue) }
    }

    struct Layer: Equatable {
        let rgb: RGB
        let opacity: Double

        static func blend(_ from: [Layer], into to: [Layer], fraction: Double) -> [Layer] {
            if fraction <= 0 { return from }
            if fraction >= 1 { return to }
            func mix(_ first: Double, _ second: Double) -> Double { first + (second - first) * fraction }
            return (0..<max(from.count, to.count)).map { index in
                let old = index < from.count ? from[index] : Layer(rgb: to[index].rgb, opacity: 0)
                let new = index < to.count ? to[index] : Layer(rgb: from[index].rgb, opacity: 0)
                return Layer(rgb: RGB(red: mix(old.rgb.red, new.rgb.red), green: mix(old.rgb.green, new.rgb.green),
                                      blue: mix(old.rgb.blue, new.rgb.blue)), opacity: mix(old.opacity, new.opacity))
            }
        }
    }

    let colors: [RGB]
    var layers: [Layer] { colors.map { Layer(rgb: $0, opacity: 1) } }
    static let neutral = ArtworkTint(colors: [
        RGB(red: 0.17, green: 0.17, blue: 0.17),
        RGB(red: 0.08, green: 0.08, blue: 0.08)
    ])

    private struct Bucket {
        var count = 0
        var red = 0.0, green = 0.0, blue = 0.0
        var average: RGB {
            RGB(red: red / Double(count), green: green / Double(count), blue: blue / Double(count))
        }
    }

    static func read(_ data: Data) -> ArtworkTint {
        let size = 64
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: size
              ] as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return .neutral }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var buckets: [Int: Bucket] = [:]
        var visible = 0
        for offset in stride(from: 0, to: image.width * image.height * 4, by: 4) {
            let alpha = Double(pixels[offset + 3])
            guard alpha >= 128 else { continue }
            let r = min(1, Double(pixels[offset]) / alpha)
            let g = min(1, Double(pixels[offset + 1]) / alpha)
            let b = min(1, Double(pixels[offset + 2]) / alpha)
            let key = Int(r * 7.999) << 6 | Int(g * 7.999) << 3 | Int(b * 7.999)
            buckets[key, default: Bucket()].count += 1
            buckets[key, default: Bucket()].red += r
            buckets[key, default: Bucket()].green += g
            buckets[key, default: Bucket()].blue += b
            visible += 1
        }
        var colors: [RGB] = []
        for (_, bucket) in buckets.sorted(by: {
            $0.value.count == $1.value.count ? $0.key < $1.key : $0.value.count > $1.value.count
        }) where bucket.count >= max(1, visible / 50) {
            let color = bucket.average
            guard !colors.contains(where: {
                max(abs($0.red - color.red), abs($0.green - color.green), abs($0.blue - color.blue)) < 0.15
            }) else { continue }
            colors.append(color)
            if colors.count == 3 { break }
        }
        return colors.isEmpty ? .neutral : ArtworkTint(colors: colors)
    }
}

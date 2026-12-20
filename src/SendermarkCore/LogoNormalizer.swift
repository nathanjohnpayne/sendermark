import CoreGraphics
import Foundation
import ImageIO

/// Logo normalization for the Contacts and Messages crops, using Core Graphics (PRD § Architecture).
///
/// Contacts shows a card's picture through a circle and Messages through a rounded square. A
/// logo is changed only where one of those would spoil it (PRD § Logo pipeline 4): most arrive
/// as finished square tiles and are returned byte for byte.
public enum LogoNormalizer {
    /// Every returned image is smaller than this many bytes, leaving room below iCloud's
    /// 224 KB photo limit.
    public static let sizeLimit = 200_000

    /// The part of the inscribed circle's radius kept clear of the mark. The safe area is the
    /// circle inscribed in the square canvas, which is what Contacts shows, less this margin.
    public static let safeAreaMargin = 0.05

    /// A transparent logo whose mark is on average lighter than this (relative luminance,
    /// 0 to 1) is flattened onto black; any other onto white.
    static let lightMarkLuminance = 0.5
    /// A pixel is part of the mark when any channel differs from the tile's background by
    /// more than this, out of 255.
    static let backgroundTolerance = 24
    /// In a transparent logo, a pixel is part of the mark when its alpha is above this.
    static let alphaFloor: UInt8 = 16
    /// A changed image is never larger than this on a side: Logo.dev serves nothing larger.
    static let outputSide = 800
    /// Shrinking to get under the size limit stops here.
    static let minimumSide = 256
    static let maximumSourceSide = 4096
    /// A smaller source has too few pixels for a mark to be placed inside the safe area.
    static let minimumSourceSide = 16

    /// What was done to the image, for the review sheet (#24).
    public enum Change: String, Sendable {
        /// The bytes returned are the bytes given.
        case unchanged
        /// The picture was shrunk onto its background so the mark fits the circle.
        case padded
        /// The picture was redrawn or re-encoded without shrinking the mark for the circle:
        /// flattened, squared, or brought under the size limit.
        case reencoded
    }

    public enum Backdrop: String, Sendable {
        case white, black
    }

    public enum Encoding: String, Sendable {
        case png, jpeg
    }

    public struct Normalized: Sendable, Equatable {
        /// The bytes to write: a square, opaque image smaller than `sizeLimit`.
        public let data: Data
        public let change: Change
        public let encoding: Encoding
        /// Width and height of the returned image, in pixels.
        public let side: Int
        /// What a transparent logo was flattened onto; nil when the source was opaque.
        public let flattenedOnto: Backdrop?
        /// The furthest any part of the source's mark lay from the centre of its square
        /// canvas, as a fraction of the inscribed circle's radius. Above
        /// `1 - safeAreaMargin`, the circle would have cut or crowded the mark, and the image
        /// was padded. A corner of the canvas is at about 1.41. Zero when no mark was found.
        public let markExtent: Double
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case notAnImage
        case unsupportedDimensions(width: Int, height: Int)
        /// A transparent image with nothing in it but pixels too faint to count as a mark.
        case emptyImage
        case cannotMeetSizeLimit

        public var description: String {
            switch self {
            case .notAnImage:
                "The download could not be read as an image."
            case .unsupportedDimensions(let width, let height):
                "An image of \(width) by \(height) pixels cannot be used as a logo."
            case .emptyImage:
                "The image is transparent throughout, or nearly; there is no logo in it."
            case .cannotMeetSizeLimit:
                "The image could not be brought under \(sizeLimit / 1000) KB."
            }
        }
    }

    /// Returns the bytes to write for a downloaded logo, or the reason there are none.
    public static func normalize(_ data: Data) throws(Failure) -> Normalized {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let stored = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw .notAnImage }
        guard max(stored.width, stored.height) >= minimumSourceSide,
              stored.width <= maximumSourceSide, stored.height <= maximumSourceSide
        else { throw .unsupportedDimensions(width: stored.width, height: stored.height) }
        // A file can store its picture turned or mirrored and say so in its orientation tag.
        // Everything below works on the picture as it is meant to be seen, because a redrawn
        // image carries no tag.
        let image = try upright(stored, from: source)
        let width = image.width, height = image.height
        guard let pixels = Pixels(image) else { throw .notAnImage }

        let backdrop = try pixels.isOpaque ? nil : pixels.backdropForMark()
        let background = backdrop.map { $0 == .white ? Colour(255, 255, 255) : Colour(0, 0, 0) }
            ?? pixels.borderColour()
        let extent = pixels.markExtent(background: backdrop == nil ? background : nil)
        let safeRadius = 1 - safeAreaMargin
        let isSafe = extent <= safeRadius

        let sourceEncoding: Encoding? =
            switch CGImageSourceGetType(source) as String? {
            case "public.png": .png
            case "public.jpeg": .jpeg
            default: nil
            }
        if backdrop == nil, width == height, isSafe, data.count < sizeLimit, let sourceEncoding {
            return Normalized(
                data: data, change: .unchanged, encoding: sourceEncoding, side: width,
                flattenedOnto: nil, markExtent: extent)
        }

        // Padding shrinks the whole picture about its centre until the furthest part of the
        // mark sits two pixels inside the safe radius; the two pixels absorb the soft edge
        // that scaling leaves.
        let canvas = Double(max(width, height))
        let padScale = isSafe ? 1 : max(safeRadius * canvas / 2 - 2, 1) / (extent * canvas / 2)

        var side = min(max(width, height), outputSide)
        while true {
            guard let drawn = draw(image, side: side, scale: padScale, background: background) else {
                throw .notAnImage
            }
            let attempts: [(Encoding, Double?)] = [(.png, nil), (.jpeg, 0.9), (.jpeg, 0.8), (.jpeg, 0.7), (.jpeg, 0.6)]
            for (encoding, quality) in attempts {
                if let encoded = encode(drawn, as: encoding, quality: quality), encoded.count < sizeLimit {
                    return Normalized(
                        data: encoded, change: isSafe ? .reencoded : .padded, encoding: encoding, side: side,
                        flattenedOnto: backdrop, markExtent: extent)
                }
            }
            guard side > minimumSide else { throw .cannotMeetSizeLimit }
            side = max(side * 4 / 5, minimumSide)
        }
    }

    // MARK: Drawing and encoding

    private static func upright(_ stored: CGImage, from source: CGImageSource) throws(Failure) -> CGImage {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        guard orientation != 1 else { return stored }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(stored.width, stored.height),
        ]
        guard let turned = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw .notAnImage
        }
        return turned
    }

    /// The picture on a square, opaque canvas of the given side, filled with the background,
    /// with the source centred and scaled to fit and then by `scale`.
    private static func draw(_ image: CGImage, side: Int, scale: Double, background: Colour) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(
            red: Double(background.red) / 255, green: Double(background.green) / 255,
            blue: Double(background.blue) / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.interpolationQuality = .high
        let factor = Double(side) / Double(max(image.width, image.height)) * scale
        let width = Double(image.width) * factor, height = Double(image.height) * factor
        context.draw(
            image, in: CGRect(x: (Double(side) - width) / 2, y: (Double(side) - height) / 2, width: width, height: height))
        return context.makeImage()
    }

    private static func encode(_ image: CGImage, as encoding: Encoding, quality: Double?) -> Data? {
        let data = NSMutableData()
        let type = (encoding == .png ? "public.png" : "public.jpeg") as CFString
        guard let destination = CGImageDestinationCreateWithData(data, type, 1, nil) else { return nil }
        let properties = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
        CGImageDestinationAddImage(destination, image, properties)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    // MARK: Reading the pixels

    struct Colour: Equatable {
        var red: Int, green: Int, blue: Int
        init(_ red: Int, _ green: Int, _ blue: Int) {
            self.red = red
            self.green = green
            self.blue = blue
        }
    }

    /// The image as 8-bit sRGB with premultiplied alpha, four bytes a pixel.
    struct Pixels {
        let width: Int
        let height: Int
        let bytes: [UInt8]
        let isOpaque: Bool

        init?(_ image: CGImage) {
            width = image.width
            height = image.height
            var buffer = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
                guard let context = CGContext(
                    data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                return true
            }
            guard drawn else { return nil }
            bytes = buffer
            isOpaque = !stride(from: 3, to: buffer.count, by: 4).contains { buffer[$0] != 255 }
        }

        /// What to flatten a transparent logo onto: black when its mark is light, else white.
        /// The mark's lightness is the average relative luminance of its pixels, each weighted
        /// by its alpha.
        func backdropForMark() throws(Failure) -> Backdrop {
            var weight = 0.0, sum = 0.0
            for index in stride(from: 0, to: bytes.count, by: 4) {
                let alpha = bytes[index + 3]
                guard alpha > LogoNormalizer.alphaFloor else { continue }
                func linear(_ premultiplied: UInt8) -> Double {
                    Self.linear[min(Int(premultiplied) * 255 / Int(alpha), 255)]
                }
                let luminance =
                    0.2126 * linear(bytes[index]) + 0.7152 * linear(bytes[index + 1]) + 0.0722 * linear(bytes[index + 2])
                weight += Double(alpha)
                sum += luminance * Double(alpha)
            }
            guard weight > 0 else { throw .emptyImage }
            return sum / weight > LogoNormalizer.lightMarkLuminance ? .black : .white
        }

        private static let linear: [Double] = (0...255).map { value in
            let channel = Double(value) / 255
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }

        /// The tile's background: the most common colour on its outermost ring of pixels.
        func borderColour() -> Colour {
            var buckets: [Int: (count: Int, red: Int, green: Int, blue: Int)] = [:]
            func add(_ x: Int, _ y: Int) {
                let index = (y * width + x) * 4
                let red = Int(bytes[index]), green = Int(bytes[index + 1]), blue = Int(bytes[index + 2])
                let key = (red >> 3) << 10 | (green >> 3) << 5 | (blue >> 3)
                let old = buckets[key] ?? (0, 0, 0, 0)
                buckets[key] = (old.count + 1, old.red + red, old.green + green, old.blue + blue)
            }
            // Each ring pixel is counted once: the rows take the corners, the columns the rest.
            for x in 0..<width {
                add(x, 0)
                if height > 1 { add(x, height - 1) }
            }
            for y in 1..<max(height - 1, 1) {
                add(0, y)
                if width > 1 { add(width - 1, y) }
            }
            // Ties go to the lower key so the answer does not depend on dictionary order.
            let most = buckets.max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }!.value
            return Colour(most.red / most.count, most.green / most.count, most.blue / most.count)
        }

        /// The furthest any part of the mark lies from the centre of the square canvas the
        /// image is centred on, as a fraction of the inscribed circle's radius. The mark is
        /// every pixel that differs from `background`, or, when that is nil, every pixel that
        /// is not transparent. Each pixel counts by its corner furthest from the centre.
        func markExtent(background: Colour?) -> Double {
            let canvas = Double(max(width, height))
            let centre = canvas / 2
            func squares(_ count: Int) -> [Double] {
                let offset = (canvas - Double(count)) / 2
                return (0..<count).map { position in
                    let near = Double(position) + offset - centre
                    let far = max(abs(near), abs(near + 1))
                    return far * far
                }
            }
            let across = squares(width), down = squares(height)
            let tolerance = LogoNormalizer.backgroundTolerance
            var furthest = 0.0
            for y in 0..<height {
                for x in 0..<width where across[x] + down[y] > furthest {
                    let index = (y * width + x) * 4
                    let isMark: Bool
                    if let background {
                        isMark = abs(Int(bytes[index]) - background.red) > tolerance
                            || abs(Int(bytes[index + 1]) - background.green) > tolerance
                            || abs(Int(bytes[index + 2]) - background.blue) > tolerance
                    } else {
                        isMark = bytes[index + 3] > LogoNormalizer.alphaFloor
                    }
                    if isMark { furthest = across[x] + down[y] }
                }
            }
            return furthest.squareRoot() / centre
        }
    }
}

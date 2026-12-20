import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import SendermarkCore

// The sample tiles are drawn here with Core Graphics, so no image file is committed and no
// real logo is used. Sizes and positions are fractions of the tile.

private typealias RGB = (red: Double, green: Double, blue: Double)
private let white: RGB = (1, 1, 1)
private let black: RGB = (0, 0, 0)

/// A PNG tile. `background` nil makes it transparent. `draw` gets the context and the tile's
/// width and height.
private func tile(
    width: Int = 800, height: Int = 800, background: RGB?, _ draw: (CGContext, Double, Double) -> Void
) -> Data {
    let alpha: CGImageAlphaInfo = background == nil ? .premultipliedLast : .noneSkipLast
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: alpha.rawValue)!
    if let background {
        context.setFillColor(red: background.red, green: background.green, blue: background.blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
    draw(context, Double(width), Double(height))
    return png(context.makeImage()!)
}

private func png(_ image: CGImage) -> Data {
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

private func fill(_ context: CGContext, _ colour: RGB, _ rect: CGRect, ellipse: Bool = false) {
    context.setFillColor(red: colour.red, green: colour.green, blue: colour.blue, alpha: 1)
    ellipse ? context.fillEllipse(in: rect) : context.fill(rect)
}

private func pixels(_ data: Data) throws -> LogoNormalizer.Pixels {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    return try #require(LogoNormalizer.Pixels(image))
}

private func colour(_ pixels: LogoNormalizer.Pixels, x: Int, y: Int) -> [Int] {
    let index = (y * pixels.width + x) * 4
    return [Int(pixels.bytes[index]), Int(pixels.bytes[index + 1]), Int(pixels.bytes[index + 2])]
}

/// The samples #19 names, and a few more.
private enum Sample: String, CaseIterable, CustomTestStringConvertible {
    case opaqueFullBleed, opaqueWithMargin, transparentDarkMark, transparentLightMark
    case markTouchesEdge, markNearCorner, transparentMarkNearCorner, tooLarge, notSquare, small

    var testDescription: String { rawValue }

    var data: Data {
        switch self {
        case .opaqueFullBleed:
            tile(background: (0, 0.3, 0.8)) { context, w, h in
                fill(context, white, CGRect(x: 0.25 * w, y: 0.25 * h, width: 0.5 * w, height: 0.5 * h), ellipse: true)
            }
        case .opaqueWithMargin:
            tile(background: white) { context, w, h in
                fill(context, black, CGRect(x: 0.3 * w, y: 0.3 * h, width: 0.4 * w, height: 0.4 * h))
            }
        case .transparentDarkMark:
            tile(background: nil) { context, w, h in
                fill(context, (0.1, 0.1, 0.3), CGRect(x: 0.2 * w, y: 0.2 * h, width: 0.6 * w, height: 0.6 * h), ellipse: true)
            }
        case .transparentLightMark:
            tile(background: nil) { context, w, h in
                fill(context, (1, 1, 0.9), CGRect(x: 0.2 * w, y: 0.2 * h, width: 0.6 * w, height: 0.6 * h), ellipse: true)
            }
        case .markTouchesEdge:
            tile(background: white) { context, w, h in
                fill(context, black, CGRect(x: 0, y: 0.4 * h, width: 0.5 * w, height: 0.2 * h))
            }
        case .markNearCorner:
            // Touches no edge, but lies outside the circle.
            tile(background: white) { context, w, h in
                fill(context, black, CGRect(x: 0.3 * w, y: 0.3 * h, width: 0.4 * w, height: 0.4 * h))
                fill(context, black, CGRect(x: 0.1 * w, y: 0.1 * h, width: 0.1 * w, height: 0.1 * h))
            }
        case .transparentMarkNearCorner:
            tile(background: nil) { context, w, h in
                fill(context, black, CGRect(x: 0.05 * w, y: 0.05 * h, width: 0.9 * w, height: 0.9 * h))
            }
        case .tooLarge:
            // Noise does not compress, so this PNG is far over the limit; its mark is safe.
            noise(side: 800, from: 0.3, to: 0.7)
        case .notSquare:
            tile(width: 800, height: 400, background: white) { context, w, h in
                fill(context, black, CGRect(x: 0.4 * w, y: 0.3 * h, width: 0.2 * w, height: 0.4 * h))
            }
        case .small:
            tile(width: 128, height: 128, background: white) { context, w, h in
                fill(context, black, CGRect(x: 0, y: 0.3 * h, width: w, height: 0.3 * h))
            }
        }
    }
}

/// A white tile with a block of repeatable noise between two fractions of its side.
private func noise(side: Int, from: Double, to: Double) -> Data {
    var bytes = [UInt8](repeating: 255, count: side * side * 4)
    var state: UInt64 = 42
    for y in Int(from * Double(side))..<Int(to * Double(side)) {
        for x in Int(from * Double(side))..<Int(to * Double(side)) {
            for channel in 0..<3 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                bytes[(y * side + x) * 4 + channel] = UInt8(truncatingIfNeeded: state >> 33)
            }
        }
    }
    return bytes.withUnsafeMutableBytes { raw in
        png(
            CGContext(
                data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
                .makeImage()!)
    }
}

private let safeRadius = 1 - LogoNormalizer.safeAreaMargin

@Suite("Logo normalizer")
struct LogoNormalizerTests {
    @Test("every returned image is square, opaque and under the size limit", arguments: Sample.allCases)
    fileprivate func alwaysSquareOpaqueAndSmall(sample: Sample) throws {
        let result = try LogoNormalizer.normalize(sample.data)
        let image = try pixels(result.data)
        #expect(image.width == image.height)
        #expect(image.width == result.side)
        #expect(image.isOpaque)
        #expect(result.data.count < LogoNormalizer.sizeLimit)
        #expect(result.data.count < 200_000)
    }

    @Test("no returned image has any of its mark outside the circular safe area", arguments: Sample.allCases)
    fileprivate func alwaysInsideTheCircle(sample: Sample) throws {
        let result = try LogoNormalizer.normalize(sample.data)
        // A JPEG's ripples next to an edge are not the mark; only lossless results are measured.
        guard result.encoding == .png else { return }
        let image = try pixels(result.data)
        #expect(image.markExtent(background: image.borderColour()) <= safeRadius)
    }

    @Test(
        "an opaque square tile under the limit whose mark is inside the circle is returned byte for byte",
        arguments: [Sample.opaqueFullBleed, .opaqueWithMargin])
    fileprivate func unchanged(sample: Sample) throws {
        let data = sample.data
        let result = try LogoNormalizer.normalize(data)
        #expect(result.data == data)
        #expect(result.change == .unchanged)
        #expect(result.encoding == .png && result.side == 800 && result.flattenedOnto == nil)
        #expect(result.markExtent > 0 && result.markExtent <= safeRadius)
    }

    @Test(
        "a mark outside the circle is padded, whether or not it touches an edge",
        arguments: [Sample.markTouchesEdge, .markNearCorner, .small])
    fileprivate func padded(sample: Sample) throws {
        let data = sample.data
        let result = try LogoNormalizer.normalize(data)
        #expect(result.change == .padded)
        #expect(result.data != data)
        #expect(result.markExtent > safeRadius)

        // The padding is the tile's own background, and the result needs no further change.
        let image = try pixels(result.data)
        #expect(colour(image, x: 0, y: 0) == [255, 255, 255])
        let again = try LogoNormalizer.normalize(result.data)
        #expect(again.change == .unchanged && again.data == result.data)
    }

    @Test("the mark's furthest distance from the centre is reported")
    func extent() throws {
        // The corner block's outer corner is 0.4 of the side from the centre on each axis.
        let corner = try LogoNormalizer.normalize(Sample.markNearCorner.data)
        #expect(abs(corner.markExtent - 0.8 * 2.0.squareRoot()) < 0.01)
        // The edge bar reaches the left edge, 0.1 of the side above and below the centre.
        let edge = try LogoNormalizer.normalize(Sample.markTouchesEdge.data)
        #expect(abs(edge.markExtent - (1.0 + 0.04).squareRoot()) < 0.01)
        // A square of 0.4 of the side: its corners are 0.2 away on each axis.
        let margin = try LogoNormalizer.normalize(Sample.opaqueWithMargin.data)
        #expect(abs(margin.markExtent - 0.4 * 2.0.squareRoot()) < 0.01)
    }

    @Test("a transparent logo with a dark mark is flattened onto white")
    func flattensOntoWhite() throws {
        let result = try LogoNormalizer.normalize(Sample.transparentDarkMark.data)
        #expect(result.flattenedOnto == .white && result.change == .reencoded)
        let image = try pixels(result.data)
        #expect(colour(image, x: 0, y: 0) == [255, 255, 255])
        #expect(colour(image, x: 400, y: 400) != [255, 255, 255])
    }

    @Test("a transparent logo with a light mark is flattened onto black")
    func flattensOntoBlack() throws {
        let result = try LogoNormalizer.normalize(Sample.transparentLightMark.data)
        #expect(result.flattenedOnto == .black && result.change == .reencoded)
        let image = try pixels(result.data)
        #expect(colour(image, x: 0, y: 0) == [0, 0, 0])
        #expect(colour(image, x: 400, y: 400) != [0, 0, 0])
    }

    @Test("a transparent logo whose mark is outside the circle is flattened and padded")
    func flattensAndPads() throws {
        let result = try LogoNormalizer.normalize(Sample.transparentMarkNearCorner.data)
        #expect(result.flattenedOnto == .white && result.change == .padded)
    }

    @Test("an image over the limit is re-encoded until it is under it")
    func reencodesUnderTheLimit() throws {
        let data = Sample.tooLarge.data
        #expect(data.count > LogoNormalizer.sizeLimit)
        let result = try LogoNormalizer.normalize(data)
        #expect(result.change == .reencoded)
        #expect(result.data.count < LogoNormalizer.sizeLimit)
        #expect(result.side >= 256)
    }

    @Test("an image that is not square is centred on a square of its own background")
    func squares() throws {
        let result = try LogoNormalizer.normalize(Sample.notSquare.data)
        #expect(result.change == .reencoded && result.side == 800)
        let image = try pixels(result.data)
        #expect(colour(image, x: 400, y: 10) == [255, 255, 255])
        #expect(colour(image, x: 400, y: 400) == [0, 0, 0])
    }

    @Test("a picture stored on its side is measured and redrawn the way it is meant to be seen")
    func orientation() throws {
        // Stored 800 by 400 with a block at its left end, tagged "turn a quarter clockwise to
        // view": seen upright it is 400 by 800 with the block at the top.
        let stored = tile(width: 800, height: 400, background: white) { context, w, h in
            fill(context, black, CGRect(x: 0.1 * w, y: 0.3 * h, width: 0.2 * w, height: 0.4 * h))
        }
        let source = try #require(CGImageSourceCreateWithData(stored as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let tagged = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(tagged, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))

        let result = try LogoNormalizer.normalize(tagged as Data)
        #expect(result.change == .reencoded && result.side == 800)
        let drawn = try pixels(result.data)
        #expect(try #require(colour(drawn, x: 400, y: 160).max()) < 60)
        #expect(try #require(colour(drawn, x: 400, y: 640).min()) > 200)
        #expect(try #require(colour(drawn, x: 160, y: 400).min()) > 200)
    }

    @Test("a background that holds a bare majority of the border is still the background")
    func borderCountsEachPixelOnce() throws {
        // On a 16-pixel tile the ring has 60 pixels. Black takes 29 of them, all four corners
        // included; counting the corners twice would make it 33 against white's 31.
        let data = tile(width: 16, height: 16, background: white) { context, _, _ in
            fill(context, black, CGRect(x: 0, y: 0, width: 16, height: 1))
            fill(context, black, CGRect(x: 0, y: 15, width: 11, height: 1))
            fill(context, black, CGRect(x: 15, y: 15, width: 1, height: 1))
            fill(context, black, CGRect(x: 0, y: 14, width: 1, height: 1))
        }
        #expect(try pixels(data).borderColour() == LogoNormalizer.Colour(255, 255, 255))
    }

    @Test("an image too small to place a mark inside the circle is refused")
    func tooSmall() throws {
        #expect(throws: LogoNormalizer.Failure.unsupportedDimensions(width: 2, height: 2)) {
            try LogoNormalizer.normalize(tile(width: 2, height: 2, background: white) { _, _, _ in })
        }
        let smallest = tile(width: 16, height: 16, background: white) { context, w, h in
            fill(context, black, CGRect(x: 0, y: 0, width: w, height: 4))
        }
        let result = try LogoNormalizer.normalize(smallest)
        #expect(result.change == .padded)
        let drawn = try pixels(result.data)
        #expect(drawn.markExtent(background: drawn.borderColour()) <= safeRadius)
    }

    @Test("what is not a logo is refused with a reason")
    func failures() throws {
        #expect(throws: LogoNormalizer.Failure.notAnImage) { try LogoNormalizer.normalize(Data("<html>".utf8)) }
        #expect(throws: LogoNormalizer.Failure.notAnImage) { try LogoNormalizer.normalize(Data()) }
        #expect(throws: LogoNormalizer.Failure.emptyImage) {
            try LogoNormalizer.normalize(tile(background: nil) { _, _, _ in })
        }
        #expect(throws: LogoNormalizer.Failure.emptyImage) {
            try LogoNormalizer.normalize(
                tile(background: nil) { context, w, h in
                    context.setFillColor(red: 0, green: 0, blue: 0, alpha: 0.04)
                    context.fill(CGRect(x: 0, y: 0, width: w, height: h))
                })
        }
    }
}

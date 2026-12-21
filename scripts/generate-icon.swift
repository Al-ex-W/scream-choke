#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Generates the macOS app icon (a baby-blue waveform on black marble) purely with
/// CoreGraphics + `/usr/bin/iconutil` (no AppKit GUI dependency).

// MARK: - Marble

/// Black marble with thin white veins and a few flecks. Deterministic, so every build
/// produces the same slab.
struct Marble {
    var seed: UInt32 = 2
    /// Strength of the mineral flecks, which get in the way behind small text.
    var flecks = 1.0

    private func hash(_ x: Int32, _ y: Int32, _ salt: UInt32) -> Double {
        var h = UInt32(bitPattern: x) &* 374_761_393 &+ UInt32(bitPattern: y) &* 668_265_263
        h = (h ^ (seed &+ salt) &* 2_246_822_519) &* 3_266_489_917
        h = (h ^ (h >> 13)) &* 1_274_126_177
        return Double(h ^ (h >> 16)) / Double(UInt32.max)
    }

    /// Smooth value noise in -1...1.
    private func noise(_ x: Double, _ y: Double, _ salt: UInt32) -> Double {
        let fx = x.rounded(.down), fy = y.rounded(.down)
        let ix = Int32(fx), iy = Int32(fy)
        let tx = x - fx, ty = y - fy
        let sx = tx * tx * tx * (tx * (tx * 6 - 15) + 10)
        let sy = ty * ty * ty * (ty * (ty * 6 - 15) + 10)
        let top = hash(ix, iy, salt) * (1 - sx) + hash(ix + 1, iy, salt) * sx
        let bottom = hash(ix, iy + 1, salt) * (1 - sx) + hash(ix + 1, iy + 1, salt) * sx
        return (top * (1 - sy) + bottom * sy) * 2 - 1
    }

    private func fractal(_ x: Double, _ y: Double, _ salt: UInt32, octaves: Int) -> Double {
        var total = 0.0, amplitude = 0.5, frequency = 1.0
        for octave in 0..<octaves {
            total += noise(x * frequency, y * frequency, salt &+ UInt32(octave)) * amplitude
            amplitude *= 0.5
            frequency *= 2.03
        }
        return total
    }

    /// Bright where the field crosses zero, which traces a thin continuous line.
    private func vein(_ field: Double, width: Double) -> Double {
        let d = field / width
        return 1 / (1 + d * d * d * d)
    }

    /// Brightness 0...1 at a point in the unit square.
    func brightness(_ u: Double, _ v: Double) -> Double {
        // Bend the coordinates so veins wander like fractures instead of contour lines.
        let wx = u + 0.22 * fractal(u * 2.6, v * 2.6, 10, octaves: 5)
        let wy = v + 0.22 * fractal(u * 2.6, v * 2.6, 20, octaves: 5)

        // Veins run along a diagonal.
        let along = wx * 0.80 + wy * 0.60
        let across = wx * -0.60 + wy * 0.80

        let mainStrength = max(0, min(1, 0.55 + 1.5 * noise(along * 3.0, across * 3.0, 40)))
        let main = vein(noise(along * 1.1, across * 3.0, 30), width: 0.018) * mainStrength

        let hairStrength = max(0, 0.15 + 1.1 * noise(u * 4, v * 4, 60))
        let hair = vein(noise(along * 2.6, across * 5.2, 50), width: 0.016) * min(1, hairStrength)

        let cloud = 0.5 + fractal(wx * 3, wy * 3, 70, octaves: 3)

        // Sparse mineral chips: tiny, irregular, uneven in brightness.
        let chipField = noise(wx * 34, wy * 34, 80) * 0.7 + noise(wx * 71, wy * 71, 81) * 0.3
        let chipDensity = 0.64 - 0.10 * noise(u * 3, v * 3, 82)
        let chip = max(0, min(1, (chipField - chipDensity) / 0.10))
            * (0.35 + 0.40 * hash(Int32(u * 24), Int32(v * 24), 83))

        return min(1, 0.055 + 0.045 * cloud + 0.72 * main + 0.30 * hair + flecks * chip)
    }

    /// `gain` below 1 darkens the stone so white text stays readable on it.
    func image(pixelSize: Int, gain: Double = 1) -> CGImage? {
        var pixels = [UInt8](repeating: 255, count: pixelSize * pixelSize * 4)
        for y in 0..<pixelSize {
            for x in 0..<pixelSize {
                let value = gain * brightness(
                    (Double(x) + 0.5) / Double(pixelSize),
                    (Double(y) + 0.5) / Double(pixelSize)
                )
                let i = (y * pixelSize + x) * 4
                pixels[i] = UInt8(value * 250)
                pixels[i + 1] = UInt8(value * 250)
                pixels[i + 2] = UInt8(min(255, value * 255 + 2))
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: pixelSize, height: pixelSize,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: pixelSize * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}

// MARK: - Icon

func renderIcon(pixelSize: Int, marble: CGImage) -> CGImage? {
    let size = CGFloat(pixelSize)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        return nil
    }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Clear transparent canvas
    ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))

    // Standard macOS Big Sur / Sonoma / Sequoia icon safe area (~80.5% of canvas)
    let inset = size * 0.0975
    let squircleRect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let cornerRadius = squircleRect.width * 0.2237
    let squirclePath = CGPath(roundedRect: squircleRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    let background = CGColor(colorSpace: colorSpace, components: [0.05, 0.05, 0.06, 1.0])!
    let waveform = [
        CGColor(colorSpace: colorSpace, components: [0.80, 0.93, 1.00, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.60, 0.83, 0.97, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.36, 0.65, 0.88, 1.0])!
    ] as CFArray

    // Standard macOS icon drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -size * 0.01),
        blur: size * 0.02,
        color: CGColor(colorSpace: colorSpace, components: [0.0, 0.0, 0.0, 0.3])!
    )
    ctx.addPath(squirclePath)
    ctx.setFillColor(background)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.clip()
    // Veins turn to noise at the smallest sizes, so fade them back there.
    ctx.setAlpha(pixelSize <= 32 ? 0.45 : 1)
    ctx.draw(marble, in: squircleRect)
    ctx.setAlpha(1)
    // Polished edge, so the shape holds on dark backgrounds (half the stroke is clipped)
    ctx.addPath(squirclePath)
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.16])!)
    ctx.setLineWidth(max(1, size * 0.008))
    ctx.strokePath()
    ctx.restoreGState()

    // Waveform: five bars, few enough to stay legible at 16px
    let barHeights: [CGFloat] = [0.18, 0.40, 0.56, 0.32, 0.18]
    let step = squircleRect.width * 0.125
    let barWidth = step * 0.58
    let startX = squircleRect.midX - CGFloat(barHeights.count - 1) * step * 0.5

    let bars = CGMutablePath()
    for (index, heightFactor) in barHeights.enumerated() {
        let height = squircleRect.height * heightFactor
        let rect = CGRect(
            x: startX + CGFloat(index) * step - barWidth * 0.5,
            y: squircleRect.midY - height * 0.5,
            width: barWidth,
            height: height
        )
        bars.addRoundedRect(in: rect, cornerWidth: barWidth * 0.5, cornerHeight: barWidth * 0.5)
    }

    ctx.addPath(bars)
    ctx.clip()
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: waveform, locations: [0, 0.5, 1]) {
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: bars.boundingBox.minX, y: bars.boundingBox.maxY),
            end: CGPoint(x: bars.boundingBox.maxX, y: bars.boundingBox.minY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    return ctx.makeImage()
}

func writeImage(_ image: CGImage, to url: URL, type: UTType = .png) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
        throw NSError(domain: "GenerateIcon", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Failed to create image destination at \(url.path)"
        ])
    }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "GenerateIcon", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Failed to finalize image at \(url.path)"
        ])
    }
}

func main() throws {
    let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "dist/scream-choke.icns"
    let outputURL = URL(fileURLWithPath: outputPath)
    let fm = FileManager.default

    try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let tmpDir = fm.temporaryDirectory.appendingPathComponent("scream-choke-icon-\(UUID().uuidString)", isDirectory: true)
    let iconsetDir = tmpDir.appendingPathComponent("scream-choke.iconset", isDirectory: true)
    try fm.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    let entries: [(name: String, pixels: Int)] = [
        ("icon_16x16.png", 16),
        ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32),
        ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128),
        ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256),
        ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512),
        ("icon_512x512@2x.png", 1024),
    ]

    guard let marble = Marble().image(pixelSize: 824) else {
        throw NSError(domain: "GenerateIcon", code: 4, userInfo: [
            NSLocalizedDescriptionKey: "Failed to render marble"
        ])
    }

    for entry in entries {
        guard let image = renderIcon(pixelSize: entry.pixels, marble: marble) else {
            throw NSError(domain: "GenerateIcon", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Failed to render \(entry.name) (\(entry.pixels)px)"
            ])
        }
        try writeImage(image, to: iconsetDir.appendingPathComponent(entry.name))
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    process.arguments = ["-c", "icns", iconsetDir.path, "-o", outputURL.path]
    let stderrPipe = Pipe()
    process.standardError = stderrPipe
    try process.run()
    process.waitUntilExit()

    guard process.terminationStatus == 0 else {
        let errText = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        throw NSError(domain: "GenerateIcon", code: Int(process.terminationStatus), userInfo: [
            NSLocalizedDescriptionKey: "iconutil failed: \(errText)"
        ])
    }

    // The panel's slab, from the same stone.
    let slabURL = outputURL.deletingLastPathComponent().appendingPathComponent("marble.jpg")
    guard let slab = Marble(flecks: 0.35).image(pixelSize: 1200, gain: 0.7) else {
        throw NSError(domain: "GenerateIcon", code: 5, userInfo: [
            NSLocalizedDescriptionKey: "Failed to render the panel's marble"
        ])
    }
    try writeImage(slab, to: slabURL, type: .jpeg)

    print("Generated \(outputURL.path) and \(slabURL.lastPathComponent)")
}

do {
    try main()
} catch {
    fputs("error: \(error.localizedDescription)\n", stderr)
    exit(1)
}

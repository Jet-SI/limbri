#!/usr/bin/env swift
// Only used at packaging time. Finder supplies the two icons and their labels.
import AppKit

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard CommandLine.arguments.count == 3 else {
    fail("Usage: swift scripts/dmg/background.swift <logo.png> <output.tiff>")
}
guard let image = NSImage(contentsOfFile: CommandLine.arguments[1]),
      let rawLogo = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fail("Cannot load the Limbri wordmark.")
}

// Exclude the near-white matte before downsampling the original wordmark.
let logo = rawLogo.copy(maskingColorComponents: [250, 255, 250, 255, 250, 255]) ?? rawLogo
let canvasSize = CGSize(width: 560, height: 360)
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
let paper = NSColor(srgbRed: 246/255, green: 246/255, blue: 248/255, alpha: 1).cgColor
let ink = NSColor(srgbRed: 133/255, green: 133/255, blue: 139/255, alpha: 1).cgColor

func render(scale: CGFloat) -> NSBitmapImageRep {
    guard let ctx = CGContext(
        data: nil, width: Int(canvasSize.width * scale), height: Int(canvasSize.height * scale),
        bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { fail("Cannot create the installer background.") }
    ctx.scaleBy(x: scale, y: scale)
    ctx.setFillColor(paper)
    ctx.fill(CGRect(origin: .zero, size: canvasSize))

    let height = 104 * CGFloat(logo.height) / CGFloat(logo.width)
    ctx.interpolationQuality = .high
    ctx.setBlendMode(.multiply)
    ctx.draw(logo, in: CGRect(x: 228, y: canvasSize.height - 44 - height/2, width: 104, height: height))
    ctx.setBlendMode(.normal)

    // Switch to Finder coordinates, measured from the top left of the content.
    ctx.translateBy(x: 0, y: canvasSize.height)
    ctx.scaleBy(x: 1, y: -1)
    ctx.setStrokeColor(ink)
    ctx.setLineWidth(2.5)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokeEllipse(in: CGRect(x: 216, y: 154, width: 8, height: 8))
    ctx.move(to: CGPoint(x: 224, y: 158))
    ctx.addCurve(to: CGPoint(x: 340, y: 138),
                 control1: CGPoint(x: 280, y: 158), control2: CGPoint(x: 280, y: 138))
    ctx.move(to: CGPoint(x: 332, y: 131))
    ctx.addLine(to: CGPoint(x: 340, y: 138))
    ctx.addLine(to: CGPoint(x: 332, y: 145))
    ctx.strokePath()

    guard let result = ctx.makeImage() else { fail("Cannot render the installer background.") }
    let rep = NSBitmapImageRep(cgImage: result)
    rep.size = canvasSize
    return rep
}

let reps = [render(scale: 1), render(scale: 2)]
guard let tiff = NSBitmapImageRep.tiffRepresentationOfImageReps(in: reps, using: .lzw, factor: 0)
else { fail("Cannot encode the installer background.") }
try tiff.write(to: URL(fileURLWithPath: CommandLine.arguments[2]), options: .atomic)

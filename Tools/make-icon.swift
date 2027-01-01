#!/usr/bin/env swift
// Draws the app icon and builds Resources/AppIcon.icns.
// Run: swift Tools/make-icon.swift && python3 Tools/optimize-icon.py
import AppKit

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let resources = root.appendingPathComponent("Resources", isDirectory: true)
try? FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)

func rgba(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
  CGColor(
    red: CGFloat((hex >> 16) & 0xFF) / 255,
    green: CGFloat((hex >> 8) & 0xFF) / 255,
    blue: CGFloat(hex & 0xFF) / 255,
    alpha: alpha
  )
}

func drawLinear(_ context: CGContext, colors: [CGColor], locations: [CGFloat], start: CGPoint, end: CGPoint) {
  guard let gradient = CGGradient(
    colorsSpace: CGColorSpaceCreateDeviceRGB(),
    colors: colors as CFArray,
    locations: locations
  ) else { return }
  context.drawLinearGradient(gradient, start: start, end: end, options: [])
}

func drawRadial(_ context: CGContext, colors: [CGColor], center: CGPoint, radius: CGFloat) {
  guard let gradient = CGGradient(
    colorsSpace: CGColorSpaceCreateDeviceRGB(),
    colors: colors as CFArray,
    locations: [0, 1]
  ) else { return }
  context.drawRadialGradient(
    gradient,
    startCenter: center,
    startRadius: 0,
    endCenter: center,
    endRadius: radius,
    options: []
  )
}

func makeIcon(size: CGFloat) -> NSImage {
  let image = NSImage(size: NSSize(width: size, height: size))
  image.lockFocus()
  defer { image.unlockFocus() }

  guard let context = NSGraphicsContext.current?.cgContext else { return image }
  context.setAllowsAntialiasing(true)
  context.setShouldAntialias(true)

  let inset = size * 0.088
  let rect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
  let radius = size * 0.232
  let tile = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

  // Soft drop shadow under the tile.
  context.saveGState()
  context.setShadow(
    offset: CGSize(width: 0, height: -size * 0.018),
    blur: size * 0.048,
    color: rgba(0x0A0E38, 0.42)
  )
  context.setFillColor(rgba(0x4B63FF))
  context.addPath(tile)
  context.fillPath()
  context.restoreGState()

  // Tile body.
  context.saveGState()
  context.addPath(tile)
  context.clip()

  drawLinear(
    context,
    colors: [rgba(0x3B86FF), rgba(0x5D4BFF), rgba(0xA63DFF)],
    locations: [0.0, 0.52, 1.0],
    start: CGPoint(x: rect.minX, y: rect.maxY),
    end: CGPoint(x: rect.maxX, y: rect.minY)
  )

  // Aurora glows for depth and colour richness.
  drawRadial(
    context,
    colors: [rgba(0x8EF2FF, 0.58), rgba(0x8EF2FF, 0.0)],
    center: CGPoint(x: rect.minX + rect.width * 0.16, y: rect.maxY - rect.height * 0.10),
    radius: rect.width * 0.78
  )
  drawRadial(
    context,
    colors: [rgba(0xFF6BE0, 0.46), rgba(0xFF6BE0, 0.0)],
    center: CGPoint(x: rect.maxX - rect.width * 0.12, y: rect.minY + rect.height * 0.10),
    radius: rect.width * 0.80
  )
  drawLinear(
    context,
    colors: [rgba(0x120A4E, 0.0), rgba(0x120A4E, 0.36)],
    locations: [0.42, 1.0],
    start: CGPoint(x: rect.midX, y: rect.maxY),
    end: CGPoint(x: rect.midX, y: rect.minY)
  )

  // Glassy top highlight.
  drawLinear(
    context,
    colors: [rgba(0xFFFFFF, 0.26), rgba(0xFFFFFF, 0.04), rgba(0xFFFFFF, 0.0)],
    locations: [0.0, 0.38, 0.62],
    start: CGPoint(x: rect.midX, y: rect.maxY),
    end: CGPoint(x: rect.midX, y: rect.minY)
  )

  // Subtle circular halo behind the waveform.
  let centre = CGPoint(x: rect.midX, y: rect.midY)
  drawRadial(
    context,
    colors: [rgba(0xFFFFFF, 0.20), rgba(0xFFFFFF, 0.0)],
    center: centre,
    radius: rect.width * 0.42
  )

  // Waveform / equaliser: five capsules with a smooth cadence.
  let barWidth = size * 0.078
  let gap = size * 0.048
  let ratios: [CGFloat] = [0.22, 0.40, 0.58, 0.40, 0.22]
  let totalWidth = barWidth * CGFloat(ratios.count) + gap * CGFloat(ratios.count - 1)
  var x = rect.midX - totalWidth / 2

  for ratio in ratios {
    let height = size * ratio
    let barRect = CGRect(x: x, y: centre.y - height / 2, width: barWidth, height: height)
    let bar = CGPath(
      roundedRect: barRect,
      cornerWidth: barWidth / 2,
      cornerHeight: barWidth / 2,
      transform: nil
    )

    context.saveGState()
    context.setShadow(
      offset: CGSize(width: 0, height: -size * 0.008),
      blur: size * 0.030,
      color: rgba(0x171A55, 0.38)
    )
    context.setFillColor(rgba(0xFFFFFF, 0.98))
    context.addPath(bar)
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(bar)
    context.clip()
    drawLinear(
      context,
      colors: [rgba(0xFFFFFF, 1.0), rgba(0xDDE6FF, 0.95)],
      locations: [0.0, 1.0],
      start: CGPoint(x: barRect.midX, y: barRect.maxY),
      end: CGPoint(x: barRect.midX, y: barRect.minY)
    )
    context.restoreGState()

    x += barWidth + gap
  }
  context.restoreGState()

  // Inner rim light, clipped to the tile edge.
  context.saveGState()
  context.addPath(tile)
  context.clip()
  let rim = CGPath(
    roundedRect: rect.insetBy(dx: size * 0.004, dy: size * 0.004),
    cornerWidth: radius,
    cornerHeight: radius,
    transform: nil
  )
  context.addPath(rim)
  context.setLineWidth(size * 0.010)
  context.setStrokeColor(rgba(0xFFFFFF, 0.16))
  context.strokePath()

  context.saveGState()
  context.clip(to: CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2))
  context.addPath(rim)
  context.setLineWidth(size * 0.014)
  context.setStrokeColor(rgba(0xFFFFFF, 0.30))
  context.strokePath()
  context.restoreGState()
  context.restoreGState()

  return image
}

func png(_ image: NSImage, size: CGFloat) -> Data? {
  guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
  ) else { return nil }
  rep.size = NSSize(width: size, height: size)
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
  NSGraphicsContext.restoreGraphicsState()
  return rep.representation(using: .png, properties: [:])
}

let iconset = root.appendingPathComponent("build/AppIcon.iconset", isDirectory: true)
try? FileManager.default.removeItem(at: iconset)
try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

let master = makeIcon(size: 1024)
if let data = png(master, size: 1024) {
  try? data.write(to: resources.appendingPathComponent("icon-1024.png"))
}

for base in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let pixels = base * scale
    let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
    if let data = png(makeIcon(size: CGFloat(pixels)), size: CGFloat(pixels)) {
      try? data.write(to: iconset.appendingPathComponent(name))
    }
  }
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconset.path, "-o", resources.appendingPathComponent("AppIcon.icns").path]
try? process.run()
process.waitUntilExit()
print(process.terminationStatus == 0 ? "icon ok" : "iconutil failed")

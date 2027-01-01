#!/usr/bin/env swift
// Draws the Cadence app icon with pure CoreGraphics and builds Resources/AppIcon.icns.
// Run: swift Tools/make-icon.swift && python3 Tools/optimize-icon.py
import AppKit

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let resources = root.appendingPathComponent("Resources", isDirectory: true)
try? FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)

func rgba(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
  CGColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
          green: CGFloat((hex >> 8) & 0xFF) / 255,
          blue: CGFloat(hex & 0xFF) / 255,
          alpha: alpha)
}

func drawLinear(_ ctx: CGContext, colors: [CGColor], locations: [CGFloat], start: CGPoint, end: CGPoint) {
  guard let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: locations) else { return }
  ctx.drawLinearGradient(g, start: start, end: end, options: [])
}

func drawRadial(_ ctx: CGContext, colors: [CGColor], locations: [CGFloat], center: CGPoint, radius: CGFloat) {
  guard let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: locations) else { return }
  ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
}

func squircle(rect: CGRect, exponent n: CGFloat = 4.4) -> CGPath {
  let path = CGMutablePath()
  let cx = rect.midX, cy = rect.midY
  let a = rect.width / 2, b = rect.height / 2
  let p = 2 / n
  let steps = 720
  for i in 0...steps {
    let t = CGFloat(i) / CGFloat(steps) * .pi * 2
    let ct = cos(t), st = sin(t)
    let x = cx + a * (ct < 0 ? -1 : 1) * pow(abs(ct), p)
    let y = cy + b * (st < 0 ? -1 : 1) * pow(abs(st), p)
    if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
  }
  path.closeSubpath()
  return path
}

func circle(_ center: CGPoint, _ r: CGFloat) -> CGPath {
  CGPath(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2), transform: nil)
}

func makeIcon(size: CGFloat) -> NSImage {
  let image = NSImage(size: NSSize(width: size, height: size))
  image.lockFocus()
  defer { image.unlockFocus() }
  guard let ctx = NSGraphicsContext.current?.cgContext else { return image }
  ctx.setAllowsAntialiasing(true)
  ctx.setShouldAntialias(true)
  ctx.interpolationQuality = .high

  // Work in a 1024 coordinate space, y-up.
  let s = size / 1024
  ctx.scaleBy(x: s, y: s)

  let tileRect = CGRect(x: 82, y: 82, width: 860, height: 860)
  let tile = squircle(rect: tileRect, exponent: 4.4)

  // Drop shadow
  ctx.saveGState()
  ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 42, color: rgba(0x05060F, 0.55))
  ctx.setFillColor(rgba(0x12153A))
  ctx.addPath(tile)
  ctx.fillPath()
  ctx.restoreGState()

  // Tile body
  ctx.saveGState()
  ctx.addPath(tile)
  ctx.clip()

  drawLinear(ctx,
             colors: [rgba(0x0C2A7A), rgba(0x1A1466), rgba(0x480D68)],
             locations: [0, 0.5, 1],
             start: CGPoint(x: tileRect.minX, y: tileRect.maxY),
             end: CGPoint(x: tileRect.maxX, y: tileRect.minY))

  // Aurora color washes
  drawRadial(ctx,
             colors: [rgba(0x3BEAFF, 0.52), rgba(0x3BEAFF, 0.12), rgba(0x3BEAFF, 0)],
             locations: [0, 0.55, 1],
             center: CGPoint(x: tileRect.minX + tileRect.width * 0.16, y: tileRect.maxY - tileRect.height * 0.12),
             radius: tileRect.width * 0.72)
  drawRadial(ctx,
             colors: [rgba(0xFF3EC0, 0.48), rgba(0xFF3EC0, 0.10), rgba(0xFF3EC0, 0)],
             locations: [0, 0.55, 1],
             center: CGPoint(x: tileRect.maxX - tileRect.width * 0.12, y: tileRect.minY + tileRect.height * 0.12),
             radius: tileRect.width * 0.72)
  drawRadial(ctx,
             colors: [rgba(0xFFB562, 0.17), rgba(0xFFB562, 0)],
             locations: [0, 1],
             center: CGPoint(x: 512, y: 505),
             radius: 420)

  // Glassy top sheen
  drawLinear(ctx,
             colors: [rgba(0xFFFFFF, 0.20), rgba(0xFFFFFF, 0.05), rgba(0xFFFFFF, 0)],
             locations: [0, 0.35, 0.62],
             start: CGPoint(x: tileRect.midX, y: tileRect.maxY),
             end: CGPoint(x: tileRect.midX, y: tileRect.minY))

  // Subtle vignette at bottom for depth
  drawLinear(ctx,
             colors: [rgba(0x03040E, 0), rgba(0x03040E, 0.34)],
             locations: [0.55, 1],
             start: CGPoint(x: tileRect.midX, y: tileRect.maxY),
             end: CGPoint(x: tileRect.midX, y: tileRect.minY))

  // Disc geometry
  let dc = CGPoint(x: 512, y: 512)
  let R: CGFloat = 286
  let rimW: CGFloat = 13
  let labelR: CGFloat = 96

  // Soft glow behind disc
  drawRadial(ctx,
             colors: [rgba(0xC8B8FF, 0.18), rgba(0xC8B8FF, 0)],
             locations: [0, 1],
             center: dc,
             radius: 400)

  // Disc drop shadow
  ctx.saveGState()
  ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 36, color: rgba(0x02030A, 0.6))
  ctx.setFillColor(rgba(0x0B0D20))
  ctx.addPath(circle(dc, R))
  ctx.fillPath()
  ctx.restoreGState()

  // Outer aurora rim
  ctx.saveGState()
  ctx.addPath(circle(dc, R))
  ctx.clip()
  drawLinear(ctx,
             colors: [rgba(0x7BFFF4), rgba(0x88A8FF), rgba(0xD57CFF), rgba(0xFF8BCF), rgba(0xFFD38A)],
             locations: [0.0, 0.28, 0.52, 0.78, 1.0],
             start: CGPoint(x: dc.x - R * 0.95, y: dc.y + R * 0.95),
             end: CGPoint(x: dc.x + R * 0.95, y: dc.y - R * 0.95))
  ctx.restoreGState()

  // Vinyl body
  ctx.saveGState()
  ctx.addPath(circle(dc, R - rimW))
  ctx.clip()
  drawLinear(ctx,
             colors: [rgba(0x252A57), rgba(0x0E1028), rgba(0x171A38)],
             locations: [0, 0.5, 1],
             start: CGPoint(x: dc.x - R, y: dc.y + R),
             end: CGPoint(x: dc.x + R, y: dc.y - R))
  drawRadial(ctx,
             colors: [rgba(0xC8D4FF, 0.16), rgba(0xC8D4FF, 0)],
             locations: [0, 1],
             center: CGPoint(x: dc.x - R * 0.30, y: dc.y + R * 0.32),
             radius: R * 1.08)

  // Grooves
  var gy: CGFloat = labelR + 10
  var i = 0
  while gy < R - rimW - 5 {
    let path = CGPath(ellipseIn: CGRect(x: dc.x - gy, y: dc.y - gy, width: gy * 2, height: gy * 2), transform: nil)
    if i % 7 == 3 {
      ctx.addPath(path)
      ctx.setLineWidth(2.2)
      ctx.setStrokeColor(rgba(0xFFFFFF, 0.040))
      ctx.strokePath()
    } else {
      ctx.addPath(path)
      ctx.setLineWidth(1.25)
      ctx.setStrokeColor(rgba(0xFFFFFF, i % 2 == 0 ? 0.11 : 0.055))
      ctx.strokePath()
    }
    gy += 5.6
    i += 1
  }

  // Groove catchlights upper-left
  for (r, alpha) in [(CGFloat(250), CGFloat(0.16)), (CGFloat(228), CGFloat(0.12)), (CGFloat(206), CGFloat(0.09)), (CGFloat(184), CGFloat(0.07)), (CGFloat(162), CGFloat(0.06))] {
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 4, color: rgba(0xB8F6FF, alpha * 0.9))
    ctx.addArc(center: dc, radius: r, startAngle: .pi * 0.52, endAngle: .pi * 0.88, clockwise: false)
    ctx.setLineWidth(2.4)
    ctx.setLineCap(.round)
    ctx.setStrokeColor(rgba(0xE6FBFF, alpha))
    ctx.strokePath()
    ctx.restoreGState()
  }
  // Warm catchlights lower-right
  for (r, alpha) in [(CGFloat(242), CGFloat(0.12)), (CGFloat(212), CGFloat(0.09)), (CGFloat(172), CGFloat(0.07))] {
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 5, color: rgba(0xFF9AD8, alpha))
    ctx.addArc(center: dc, radius: r, startAngle: -.pi * 0.34, endAngle: -.pi * 0.08, clockwise: false)
    ctx.setLineWidth(2.8)
    ctx.setLineCap(.round)
    ctx.setStrokeColor(rgba(0xFFD3EE, alpha))
    ctx.strokePath()
    ctx.restoreGState()
  }

  // Specular diagonal sweep
  ctx.saveGState()
  ctx.translateBy(x: dc.x, y: dc.y)
  ctx.rotate(by: -.pi * 0.29)
  let band = CGPath(rect: CGRect(x: -R * 1.2, y: R * 0.24, width: R * 2.4, height: R * 0.30), transform: nil)
  ctx.addPath(band)
  ctx.clip()
  drawLinear(ctx,
             colors: [rgba(0xFFFFFF, 0), rgba(0xFFFFFF, 0.15), rgba(0xFFFFFF, 0.03), rgba(0xFFFFFF, 0)],
             locations: [0, 0.42, 0.7, 1],
             start: CGPoint(x: 0, y: R * 0.20),
             end: CGPoint(x: 0, y: R * 0.58))
  ctx.restoreGState()

  // Second subtle cool sheen
  ctx.saveGState()
  ctx.translateBy(x: dc.x, y: dc.y)
  ctx.rotate(by: -.pi * 0.29)
  let band2 = CGPath(rect: CGRect(x: -R * 1.2, y: -R * 0.60, width: R * 2.4, height: R * 0.26), transform: nil)
  ctx.addPath(band2)
  ctx.clip()
  drawLinear(ctx,
             colors: [rgba(0x9BDBFF, 0), rgba(0x9BDBFF, 0.10), rgba(0x9BDBFF, 0)],
             locations: [0, 0.5, 1],
             start: CGPoint(x: 0, y: -R * 0.60),
             end: CGPoint(x: 0, y: -R * 0.34))
  ctx.restoreGState()

  ctx.restoreGState()

  // Outer rim highlight arcs
  ctx.saveGState()
  ctx.setLineCap(.round)
  ctx.addArc(center: dc, radius: R - rimW * 0.5, startAngle: .pi * 0.42, endAngle: .pi * 0.86, clockwise: false)
  ctx.setLineWidth(3.2)
  ctx.setStrokeColor(rgba(0xFFFFFF, 0.55))
  ctx.strokePath()
  ctx.addArc(center: dc, radius: R - rimW * 0.5, startAngle: -.pi * 0.16, endAngle: .pi * 0.08, clockwise: false)
  ctx.setLineWidth(2.4)
  ctx.setStrokeColor(rgba(0xFFFFFF, 0.38))
  ctx.strokePath()
  ctx.restoreGState()

  // Center label
  ctx.saveGState()
  ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 10, color: rgba(0x02030A, 0.65))
  ctx.setFillColor(rgba(0xFF6B7A))
  ctx.addPath(circle(dc, labelR))
  ctx.fillPath()
  ctx.restoreGState()

  ctx.saveGState()
  ctx.addPath(circle(dc, labelR))
  ctx.clip()
  drawLinear(ctx,
             colors: [rgba(0xFFF2B8), rgba(0xFF9368), rgba(0xFF3E9B), rgba(0xB43CFF)],
             locations: [0.0, 0.32, 0.68, 1.0],
             start: CGPoint(x: dc.x - labelR * 0.95, y: dc.y + labelR * 0.95),
             end: CGPoint(x: dc.x + labelR * 0.95, y: dc.y - labelR * 0.95))
  drawRadial(ctx,
             colors: [rgba(0xFFFFFF, 0.38), rgba(0xFFFFFF, 0)],
             locations: [0, 1],
             center: CGPoint(x: dc.x - labelR * 0.36, y: dc.y + labelR * 0.40),
             radius: labelR * 1.15)
  drawLinear(ctx,
             colors: [rgba(0x39045A, 0), rgba(0x39045A, 0.28)],
             locations: [0.5, 1],
             start: CGPoint(x: dc.x, y: dc.y + labelR),
             end: CGPoint(x: dc.x, y: dc.y - labelR))
  ctx.restoreGState()

  // Play glyph on the label
  ctx.saveGState()
  let triR: CGFloat = 43
  let tri = CGMutablePath()
  let cxp = dc.x + 6
  tri.move(to: CGPoint(x: cxp - triR * 0.62, y: dc.y + triR * 0.78))
  tri.addLine(to: CGPoint(x: cxp + triR * 0.78, y: dc.y))
  tri.addLine(to: CGPoint(x: cxp - triR * 0.62, y: dc.y - triR * 0.78))
  tri.closeSubpath()
  ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 7, color: rgba(0x4A0A3E, 0.38))
  ctx.addPath(tri)
  ctx.setLineJoin(.round)
  ctx.setLineWidth(16)
  ctx.setStrokeColor(rgba(0xFFFFFF, 0.97))
  ctx.strokePath()
  ctx.addPath(tri)
  ctx.setFillColor(rgba(0xFFFFFF, 0.97))
  ctx.fillPath()
  ctx.restoreGState()
  ctx.saveGState()
  ctx.addPath(tri)
  ctx.clip()
  drawLinear(ctx,
             colors: [rgba(0xFFFFFF, 0.98), rgba(0xDDE8FF, 0.92)],
             locations: [0, 1],
             start: CGPoint(x: dc.x, y: dc.y + triR),
             end: CGPoint(x: dc.x, y: dc.y - triR))
  ctx.restoreGState()

  // Flowing sound-wave arcs at upper right
  let waveAngles: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
    (R + 30, 0.18, 0.58, 0.55),
    (R + 53, 0.22, 0.54, 0.36),
    (R + 76, 0.26, 0.50, 0.20),
  ]
  for (rr, a0, a1, alpha) in waveAngles {
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 8, color: rgba(0x9CF4FF, alpha * 0.5))
    ctx.addArc(center: dc, radius: rr, startAngle: a0, endAngle: a1, clockwise: false)
    ctx.setLineWidth(6.5)
    ctx.setLineCap(.round)
    ctx.setStrokeColor(rgba(0xFFFFFF, alpha))
    ctx.strokePath()
    ctx.restoreGState()
  }

  // Sparkle glints
  func sparkle(_ p: CGPoint, _ r: CGFloat, _ alpha: CGFloat) {
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: r * 0.8, color: rgba(0xFFFFFF, alpha * 0.8))
    ctx.setFillColor(rgba(0xFFFFFF, alpha))
    let path = CGMutablePath()
    path.move(to: CGPoint(x: p.x, y: p.y + r))
    path.addCurve(to: CGPoint(x: p.x + r, y: p.y), control1: CGPoint(x: p.x + r * 0.16, y: p.y + r * 0.16), control2: CGPoint(x: p.x + r * 0.16, y: p.y + r * 0.16))
    path.addCurve(to: CGPoint(x: p.x, y: p.y - r), control1: CGPoint(x: p.x + r * 0.16, y: p.y - r * 0.16), control2: CGPoint(x: p.x + r * 0.16, y: p.y - r * 0.16))
    path.addCurve(to: CGPoint(x: p.x - r, y: p.y), control1: CGPoint(x: p.x - r * 0.16, y: p.y - r * 0.16), control2: CGPoint(x: p.x - r * 0.16, y: p.y - r * 0.16))
    path.addCurve(to: CGPoint(x: p.x, y: p.y + r), control1: CGPoint(x: p.x - r * 0.16, y: p.y + r * 0.16), control2: CGPoint(x: p.x - r * 0.16, y: p.y + r * 0.16))
    path.closeSubpath()
    ctx.addPath(path)
    ctx.fillPath()
    ctx.restoreGState()
  }
  sparkle(CGPoint(x: 300, y: 798), 17, 0.85)
  sparkle(CGPoint(x: 770, y: 750), 10, 0.60)
  sparkle(CGPoint(x: 250, y: 640), 7, 0.45)

  ctx.restoreGState() // tile clip

  // Inner rim highlight
  ctx.saveGState()
  ctx.addPath(tile)
  ctx.clip()
  let rimPath = squircle(rect: tileRect.insetBy(dx: 2.5, dy: 2.5), exponent: 4.4)
  ctx.addPath(rimPath)
  ctx.setLineWidth(5.0)
  ctx.setStrokeColor(rgba(0xFFFFFF, 0.18))
  ctx.strokePath()
  ctx.saveGState()
  ctx.clip(to: CGRect(x: tileRect.minX, y: tileRect.midY, width: tileRect.width, height: tileRect.height / 2))
  ctx.addPath(rimPath)
  ctx.setLineWidth(7.0)
  ctx.setStrokeColor(rgba(0xFFFFFF, 0.26))
  ctx.strokePath()
  ctx.restoreGState()
  ctx.restoreGState()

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

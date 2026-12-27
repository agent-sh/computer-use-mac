// Built with Sources/Plan.swift Sources/Vision.swift by swiftc.
import CoreGraphics
import CoreText
import Darwin
import Foundation
import ImageIO

var failed = false
var passed = 0

func check(_ ok: Bool, _ what: String) {
    print(ok ? "ok  " : "FAIL", what)
    if ok { passed += 1 } else { failed = true }
}

func refused(_ what: String, _ run: () throws -> Void) {
    do {
        try run()
        check(false, "\(what) (expected Refused)")
    } catch is Refused {
        check(true, what)
    } catch {
        check(false, "\(what) (wrong error: \(error))")
    }
}

struct DrawnText {
    let text: String
    /// Exact visual glyph bounding box in global top-left logical screen points.
    let logicalBounds: CGRect
}

/// Render crisp dark text lines on a white background at a given pixel scale.
/// Returns the CGImage and exact CoreText glyph bounds in global top-left logical screen points.
func makeTextCanvas(
    captureBounds: CGRect,
    scale: CGFloat,
    items: [(text: String, logicalOrigin: CGPoint, fontSize: CGFloat)]
) -> (image: CGImage, drawn: [DrawnText]) {
    let pixelW = Int((captureBounds.width * scale).rounded())
    let pixelH = Int((captureBounds.height * scale).rounded())
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: pixelW,
        height: pixelH,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.textMatrix = .identity

    let black = CGColor(colorSpace: colorSpace, components: [0.05, 0.05, 0.05, 1])!
    var drawn: [DrawnText] = []

    for item in items {
        let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, item.fontSize * scale, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: black,
        ]
        let attrStr = CFAttributedStringCreate(nil, item.text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrStr)

        let baselinePxX = (item.logicalOrigin.x - captureBounds.minX) * scale
        let baselinePxYTop = (item.logicalOrigin.y - captureBounds.minY) * scale
        let baselinePxYCG = CGFloat(pixelH) - baselinePxYTop

        ctx.textPosition = CGPoint(x: baselinePxX, y: baselinePxYCG)
        let glyphRectCG = CTLineGetImageBounds(line, ctx)
        CTLineDraw(line, ctx)

        let topLeftPx = CGRect(
            x: glyphRectCG.minX,
            y: CGFloat(pixelH) - glyphRectCG.maxY,
            width: glyphRectCG.width,
            height: glyphRectCG.height
        )
        let logicalRect = CGRect(
            x: captureBounds.minX + topLeftPx.minX / scale,
            y: captureBounds.minY + topLeftPx.minY / scale,
            width: topLeftPx.width / scale,
            height: topLeftPx.height / scale
        )
        drawn.append(DrawnText(text: item.text, logicalBounds: logicalRect))
    }

    return (ctx.makeImage()!, drawn)
}

/// Generate a high-entropy textured CGImage so JPEG and PNG sizes are non-trivial.
func makeNoisyImage(width: Int, height: Int) -> CGImage {
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    var state: UInt64 = 0x1234_5678_9ABC_DEF0
    for y in 0..<height {
        for x in 0..<width {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let n = UInt8((state >> 33) & 0xFF)
            let idx = (y * width + x) * 4
            pixels[idx] = UInt8((x &+ Int(n)) & 0xFF)
            pixels[idx + 1] = UInt8((y &+ Int(n >> 1)) & 0xFF)
            pixels[idx + 2] = UInt8(((x ^ y) &+ Int(n >> 2)) & 0xFF)
            pixels[idx + 3] = 255
        }
    }
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
    )!
}

func rectFrom(_ raw: Any?) -> CGRect? {
    guard let d = raw as? J,
          let x = (d["x"] as? NSNumber)?.doubleValue,
          let y = (d["y"] as? NSNumber)?.doubleValue,
          let w = (d["width"] as? NSNumber)?.doubleValue,
          let h = (d["height"] as? NSNumber)?.doubleValue else { return nil }
    return CGRect(x: x, y: y, width: w, height: h)
}

func rawPixels(_ img: CGImage) -> [UInt8] {
    let w = img.width, h = img.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(
        data: &buf,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return buf
}

func testVisionBoxConversion() {
    let bounds = CGRect(x: -1440, y: -300, width: 1000, height: 500)
    // Top-left quadrant in Vision bottom-left coords: minX=0, minY=0.5, width=0.5, height=0.5
    let topLeft = VisionEngine.visionBoxToLogical(CGRect(x: 0.0, y: 0.5, width: 0.5, height: 0.5), in: bounds)
    check(abs(topLeft.minX - (-1440)) < 1e-6 && abs(topLeft.minY - (-300)) < 1e-6 &&
          abs(topLeft.width - 500) < 1e-6 && abs(topLeft.height - 250) < 1e-6,
          "visionBoxToLogical maps top-left on negative-origin display")

    // Bottom-right quadrant in Vision bottom-left coords: minX=0.5, minY=0.0, width=0.5, height=0.5
    let bottomRight = VisionEngine.visionBoxToLogical(CGRect(x: 0.5, y: 0.0, width: 0.5, height: 0.5), in: bounds)
    check(abs(bottomRight.minX - (-940)) < 1e-6 && abs(bottomRight.minY - (-50)) < 1e-6 &&
          abs(bottomRight.width - 500) < 1e-6 && abs(bottomRight.height - 250) < 1e-6,
          "visionBoxToLogical maps bottom-right on negative-origin display")
}

func testOCRAndNegativeOriginAccuracy() {
    let bounds = CGRect(x: -1440, y: -200, width: 800, height: 420)
    let samples: [(String, CGPoint, CGFloat)] = [
        ("Invoice Total 4820", CGPoint(x: -1360, y: -110), 28),
        ("Submit Payment", CGPoint(x: -1360, y: 10), 28),
        ("Account Settings 2026", CGPoint(x: -1360, y: 130), 28),
    ]
    let (img2x, drawn2x) = makeTextCanvas(captureBounds: bounds, scale: 2.0, items: samples)

    do {
        let res = try VisionEngine.recognize(img2x, in: bounds, query: nil, accurate: true, languages: nil)
        let fullText = res["text"] as? String ?? ""
        let lines = res["lines"] as? [J] ?? []
        let matchCount = res["match_count"] as? Int ?? -1
        let elapsed = res["elapsed_ms"] as? Int ?? -1
        let resBounds = rectFrom(res["bounds"])

        check(matchCount == 3 && lines.count == 3, "OCR finds all 3 rendered lines (got \(lines.count))")
        check(elapsed >= 0, "OCR reports non-negative elapsed_ms (\(elapsed))")
        check(resBounds == bounds, "OCR returns exact captureBounds")
        check(fullText.contains("Invoice Total 4820") && fullText.contains("Submit Payment") && fullText.contains("Account Settings 2026"),
              "OCR text matches rendered lines")

        // Verify each line's center is within <= 3.0 pt of the CoreText glyph center on the negative-origin display.
        var maxDelta: CGFloat = 0
        for (i, expect) in drawn2x.enumerated() {
            guard i < lines.count,
                  let lineBounds = rectFrom(lines[i]["bounds"]),
                  let center = lines[i]["center"] as? J,
                  let cx = (center["x"] as? NSNumber)?.doubleValue,
                  let cy = (center["y"] as? NSNumber)?.doubleValue else {
                check(false, "OCR line \(i) missing geometry")
                continue
            }
            let idx = lines[i]["index"] as? Int ?? -1
            let conf = (lines[i]["confidence"] as? NSNumber)?.doubleValue ?? 0
            let dx = abs(CGFloat(cx) - expect.logicalBounds.midX)
            let dy = abs(CGFloat(cy) - expect.logicalBounds.midY)
            maxDelta = max(maxDelta, max(dx, dy))
            check(idx == i && conf > 0.5 && abs(lineBounds.midX - CGFloat(cx)) < 1e-4 && abs(lineBounds.midY - CGFloat(cy)) < 1e-4,
                  "OCR line \(i) index/confidence/center consistent")
            check(dx <= 3.0 && dy <= 3.0,
                  "OCR line \(i) center within <=3pt on negative-origin 2x Retina (dx=\(String(format: "%.2f", dx)), dy=\(String(format: "%.2f", dy)))")
        }
        check(maxDelta <= 3.0, "OCR max center error across all lines <= 3.0pt (max=\(String(format: "%.2f", maxDelta))pt)")

        // Query filtering (case-insensitive substring).
        let filtered = try VisionEngine.recognize(img2x, in: bounds, query: "payment", accurate: true, languages: nil)
        let filteredLines = filtered["lines"] as? [J] ?? []
        check((filtered["match_count"] as? Int) == 1 && filteredLines.count == 1 &&
              (filteredLines[0]["text"] as? String)?.contains("Submit Payment") == true &&
              (filteredLines[0]["index"] as? Int) == 0,
              "OCR query filters lines case-insensitively and re-indexes")

        // Fast mode and explicit language hints.
        let fastRes = try VisionEngine.recognize(img2x, in: bounds, query: nil, accurate: false, languages: ["en-US"])
        let fastText = fastRes["text"] as? String ?? ""
        check(fastText.contains("Submit Payment") && (fastRes["match_count"] as? Int ?? 0) >= 2,
              "OCR fast mode with explicit languages works")

        // Scale independence: downscaled 0.75x image with identical logical captureBounds maps to same logical coordinates.
        let (imgDown, drawnDown) = makeTextCanvas(captureBounds: bounds, scale: 0.75, items: samples)
        let downRes = try VisionEngine.recognize(imgDown, in: bounds, query: "Submit", accurate: true, languages: nil)
        if let line = (downRes["lines"] as? [J])?.first,
           let c = line["center"] as? J,
           let cx = (c["x"] as? NSNumber)?.doubleValue,
           let cy = (c["y"] as? NSNumber)?.doubleValue {
            let dx = abs(CGFloat(cx) - drawnDown[1].logicalBounds.midX)
            let dy = abs(CGFloat(cy) - drawnDown[1].logicalBounds.midY)
            check(dx <= 3.0 && dy <= 3.0,
                  "OCR coordinates stay scale-independent at 0.75x downscale (dx=\(String(format: "%.2f", dx)), dy=\(String(format: "%.2f", dy)))")
        } else {
            check(false, "OCR failed to find Submit on downscaled image")
        }
    } catch {
        check(false, "OCR threw unexpected error: \(error)")
    }

    refused("OCR rejects invalid zero-size captureBounds") {
        _ = try VisionEngine.recognize(img2x, in: CGRect(x: 0, y: 0, width: 0, height: 100))
    }
}

func testCropRegionZoom() {
    let bounds = CGRect(x: -1000, y: 100, width: 800, height: 400)
    let (img2x, drawn) = makeTextCanvas(captureBounds: bounds, scale: 2.0, items: [
        ("Alpha TopLeft", CGPoint(x: -950, y: 180), 26),
        ("Beta BottomRight", CGPoint(x: -550, y: 420), 26),
    ])

    let region = CGRect(x: -600, y: 320, width: 380, height: 160)
    guard let cropped = VisionEngine.crop(img2x, captureBounds: bounds, region: region) else {
        check(false, "crop returned nil for valid region")
        return
    }
    check(cropped.image.width == 760 && cropped.image.height == 320,
          "crop preserves 1:1 2x Retina pixel dimensions (got \(cropped.image.width)x\(cropped.image.height))")
    check(abs(cropped.bounds.minX - region.minX) < 1e-6 && abs(cropped.bounds.minY - region.minY) < 1e-6 &&
          abs(cropped.bounds.width - region.width) < 1e-6 && abs(cropped.bounds.height - region.height) < 1e-6,
          "crop returns exact global logical bounds")

    do {
        let ocr = try VisionEngine.recognize(cropped.image, in: cropped.bounds, query: nil, accurate: true, languages: nil)
        let lines = ocr["lines"] as? [J] ?? []
        let text = ocr["text"] as? String ?? ""
        check(lines.count == 1 && text.contains("Beta BottomRight") && !text.contains("Alpha"),
              "cropped region OCR isolates target quadrant only")
        if let c = lines.first?["center"] as? J,
           let cx = (c["x"] as? NSNumber)?.doubleValue,
           let cy = (c["y"] as? NSNumber)?.doubleValue {
            let dx = abs(CGFloat(cx) - drawn[1].logicalBounds.midX)
            let dy = abs(CGFloat(cy) - drawn[1].logicalBounds.midY)
            check(dx <= 3.0 && dy <= 3.0,
                  "cropped region OCR keeps global coordinates <=3pt (dx=\(String(format: "%.2f", dx)), dy=\(String(format: "%.2f", dy)))")
        }
    } catch {
        check(false, "cropped OCR threw: \(error)")
    }

    // Disjoint region returns nil.
    check(VisionEngine.crop(img2x, captureBounds: bounds, region: CGRect(x: 500, y: 500, width: 100, height: 100)) == nil,
          "crop returns nil when region does not intersect captureBounds")

    // Partially overlapping region clips cleanly.
    let partial = VisionEngine.crop(img2x, captureBounds: bounds, region: CGRect(x: -1100, y: 50, width: 300, height: 200))
    check(partial != nil && partial!.bounds.minX == -1000 && partial!.bounds.minY == 100 &&
          partial!.bounds.width == 200 && partial!.bounds.height == 150,
          "crop clips partially overlapping region to captureBounds")
}

func testSetOfMarksAnnotation() {
    let bounds = CGRect(x: -1200, y: 50, width: 640, height: 420)
    let (baseImg, _) = makeTextCanvas(captureBounds: bounds, scale: 2.0, items: [
        ("Toolbar", CGPoint(x: -1180, y: 80), 18),
    ])

    // Build dense interactive cluster (including corner, tightly packed toolbar row, and overlapping controls)
    // plus passive, non-showing, and off-screen nodes.
    var nodes: [J] = [
        // Passive nodes that should be skipped:
        ["index": 0, "role": "static text", "name": "Heading", "states": ["showing"],
         "bounds": ["x": -1180.0, "y": 60.0, "width": 120.0, "height": 24.0]],
        ["index": 1, "role": "group", "name": "Container", "states": ["showing"],
         "bounds": ["x": -1200.0, "y": 50.0, "width": 640.0, "height": 420.0]],
        // Hidden interactive node (missing "showing"):
        ["index": 2, "role": "push button", "name": "Hidden Btn", "states": ["sensitive"],
         "bounds": ["x": -1100.0, "y": 150.0, "width": 80.0, "height": 30.0]],
        // Off-screen interactive node:
        ["index": 3, "role": "push button", "name": "Offscreen", "states": ["showing"],
         "bounds": ["x": 2000.0, "y": 2000.0, "width": 80.0, "height": 30.0]],
    ]

    // 16 tightly packed visible interactive elements across all 4 role families.
    let roles = ["push button", "link", "text", "search field", "menu item", "page tab", "check box", "slider"]
    var nextIndex = 4
    // Top-left corner tight cluster (forces collision avoidance!)
    for i in 0..<8 {
        nodes.append([
            "index": nextIndex,
            "role": roles[i % roles.count],
            "name": "Tight \(i)",
            "states": ["showing", "sensitive"],
            "bounds": [
                "x": -1198.0 + Double(i % 4) * 26.0,
                "y": 52.0 + Double(i / 4) * 24.0,
                "width": 24.0,
                "height": 22.0,
            ],
        ])
        nextIndex += 1
    }
    // Identical overlapping bounds (stress-tests greedy ring placement!)
    for i in 0..<8 {
        nodes.append([
            "index": nextIndex,
            "role": roles[(i + 2) % roles.count],
            "name": "Stacked \(i)",
            "states": ["showing", "sensitive"],
            "bounds": [
                "x": -900.0,
                "y": 200.0,
                "width": 90.0,
                "height": 28.0,
            ],
        ])
        nextIndex += 1
    }

    let (annotated, marks) = VisionEngine.annotate(baseImg, captureBounds: bounds, nodes: nodes)
    let (_, marksRepeat) = VisionEngine.annotate(baseImg, captureBounds: bounds, nodes: nodes)

    check(annotated.width == baseImg.width && annotated.height == baseImg.height,
          "SoM output preserves exact image pixel dimensions")
    check(marks.count == 16,
          "SoM annotates all 16 visible interactive nodes and skips passive/hidden/offscreen (got \(marks.count))")

    // Verify pixels actually changed.
    let beforePx = rawPixels(baseImg)
    let afterPx = rawPixels(annotated)
    var diffPixels = 0
    for i in stride(from: 0, to: beforePx.count, by: 4) {
        if beforePx[i] != afterPx[i] || beforePx[i + 1] != afterPx[i + 1] || beforePx[i + 2] != afterPx[i + 2] {
            diffPixels += 1
        }
    }
    check(diffPixels > 1000, "SoM draws visible outlines and pill badges onto image (changed \(diffPixels) px)")

    // Verify zero badge overlap and full containment inside captureBounds.
    let badgeRects = marks.compactMap { rectFrom($0["badge_bounds"]) }
    check(badgeRects.count == marks.count, "SoM marks include badge_bounds for every annotated node")

    var overlaps = 0
    var outOfBounds = 0
    for i in 0..<badgeRects.count {
        let r = badgeRects[i]
        if r.minX < bounds.minX - 0.5 || r.minY < bounds.minY - 0.5 ||
           r.maxX > bounds.maxX + 0.5 || r.maxY > bounds.maxY + 0.5 {
            outOfBounds += 1
        }
        for j in (i + 1)..<badgeRects.count {
            if r.intersects(badgeRects[j]) { overlaps += 1 }
        }
    }
    check(overlaps == 0, "SoM badges have zero pairwise overlaps even on stacked/tight controls (overlaps=\(overlaps))")
    check(outOfBounds == 0, "SoM badges stay fully within captureBounds (outOfBounds=\(outOfBounds))")

    // Deterministic placement check.
    let badgeRectsRepeat = marksRepeat.compactMap { rectFrom($0["badge_bounds"]) }
    check(badgeRects == badgeRectsRepeat, "SoM badge placement is deterministic across runs")
}

func testImageIOEncodeAndMaxBytes() {
    let img = makeNoisyImage(width: 960, height: 640)

    do {
        // Basic JPEG encode
        let jpeg = try VisionEngine.encode(img, png: false, quality: 80, maxBytes: nil)
        check(jpeg.data.count > 4 && jpeg.data[0] == 0xFF && jpeg.data[1] == 0xD8,
              "encode produces valid JPEG header (\(jpeg.data.count) bytes)")
        check(jpeg.width == 960 && jpeg.height == 640 && jpeg.quality == 80,
              "encode preserves JPEG dimensions and quality when unconstrained")

        // Basic PNG encode
        let png = try VisionEngine.encode(img, png: true, quality: 80, maxBytes: nil)
        check(png.data.count > 8 && png.data[0] == 0x89 && png.data[1] == 0x50 && png.data[2] == 0x4E && png.data[3] == 0x47,
              "encode produces valid PNG header (\(png.data.count) bytes)")
        check(png.width == 960 && png.height == 640 && png.quality == nil,
              "encode preserves PNG dimensions and nil quality")

        // JPEG max_bytes fitting (quality step-down)
        let midCap = max(20_000, jpeg.data.count / 3)
        let jpegMid = try VisionEngine.encode(img, png: false, quality: 85, maxBytes: midCap)
        check(jpegMid.data.count <= midCap && jpegMid.data[0] == 0xFF && jpegMid.data[1] == 0xD8,
              "encode JPEG fits under mid max_bytes cap (\(jpegMid.data.count) <= \(midCap), q=\(jpegMid.quality ?? -1))")

        // JPEG max_bytes tight cap forcing both quality reduction AND CGContext resize
        let tightCap = 4_500
        let jpegTight = try VisionEngine.encode(img, png: false, quality: 85, maxBytes: tightCap)
        check(jpegTight.data.count <= tightCap && jpegTight.width < 960 && jpegTight.height < 640,
              "encode JPEG resizes to fit tight max_bytes cap (\(jpegTight.data.count) <= \(tightCap), \(jpegTight.width)x\(jpegTight.height))")

        // Verify decoded JPEG dimensions match reported width/height
        if let src = CGImageSourceCreateWithData(jpegTight.data as CFData, nil),
           let decoded = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            check(decoded.width == jpegTight.width && decoded.height == jpegTight.height,
                  "decoded resized JPEG matches reported dimensions")
        } else {
            check(false, "resized JPEG failed to decode")
        }

        // PNG max_bytes cap forcing CGContext resize
        let pngCap = 18_000
        let pngFit = try VisionEngine.encode(img, png: true, quality: 80, maxBytes: pngCap)
        check(pngFit.data.count <= pngCap && pngFit.width < 960 && pngFit.height < 640 && pngFit.quality == nil &&
              pngFit.data[0] == 0x89 && pngFit.data[1] == 0x50,
              "encode PNG resizes to fit max_bytes cap (\(pngFit.data.count) <= \(pngCap), \(pngFit.width)x\(pngFit.height))")
    } catch {
        check(false, "encode threw unexpected error: \(error)")
    }

    refused("encode rejects non-positive max_bytes") {
        _ = try VisionEngine.encode(img, png: false, quality: 80, maxBytes: 0)
    }
    refused("encode fails cleanly when max_bytes is impossibly tiny") {
        _ = try VisionEngine.encode(img, png: false, quality: 80, maxBytes: 12)
    }
}

func testAtomicSave() {
    let baseTemp = FileManager.default.temporaryDirectory
        .appendingPathComponent("cu-mac-vision-test-\(getpid())-\(UUID().uuidString)")
    do {
        try FileManager.default.createDirectory(at: baseTemp, withIntermediateDirectories: true)
    } catch {
        check(false, "could not create temp test dir: \(error)")
        return
    }
    defer { try? FileManager.default.removeItem(at: baseTemp) }

    let sampleJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])
    let samplePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    let jpgPath = baseTemp.appendingPathComponent("shot.jpg").path
    let pngPath = baseTemp.appendingPathComponent("shot.png").path

    do {
        try VisionEngine.saveAtomic(sampleJPEG, to: jpgPath, png: false)
        let readBack = try Data(contentsOf: URL(fileURLWithPath: jpgPath))
        var st = stat()
        let statOK = lstat(jpgPath, &st) == 0
        let mode = st.st_mode & 0o777
        let isReg = (st.st_mode & S_IFMT) == S_IFREG
        check(readBack == sampleJPEG && statOK && isReg && mode == 0o600,
              "saveAtomic writes JPEG verbatim as regular file with 0600 permissions (mode=0\(String(mode, radix: 8)))")

        try VisionEngine.saveAtomic(samplePNG, to: pngPath, png: true)
        let pngBack = try Data(contentsOf: URL(fileURLWithPath: pngPath))
        var st2 = stat()
        let statOK2 = lstat(pngPath, &st2) == 0
        check(pngBack == samplePNG && statOK2 && (st2.st_mode & 0o777) == 0o600,
              "saveAtomic writes PNG verbatim with 0600 permissions")

        // Ensure no sibling temp files remain.
        let entries = try FileManager.default.contentsOfDirectory(atPath: baseTemp.path)
        let leftovers = entries.filter { $0.hasPrefix(".cu-mac-shot-") }
        check(leftovers.isEmpty, "saveAtomic leaves no sibling temp files behind")
    } catch {
        check(false, "saveAtomic valid write failed: \(error)")
    }

    // Refuse overwriting an existing file and verify original content is untouched.
    refused("saveAtomic refuses to overwrite existing file") {
        try VisionEngine.saveAtomic(Data([1, 2, 3]), to: jpgPath, png: false)
    }
    let unchanged = (try? Data(contentsOf: URL(fileURLWithPath: jpgPath))) == sampleJPEG
    check(unchanged, "existing file remains untouched after refused overwrite")

    // Refuse writing to a symlink pointing to an existing file.
    let linkToExisting = baseTemp.appendingPathComponent("link_existing.jpg").path
    _ = symlink(jpgPath, linkToExisting)
    refused("saveAtomic refuses symlink to existing file") {
        try VisionEngine.saveAtomic(Data([4, 5, 6]), to: linkToExisting, png: false)
    }

    // Refuse writing to a dangling symlink.
    let danglingTarget = baseTemp.appendingPathComponent("does_not_exist.jpg").path
    let danglingLink = baseTemp.appendingPathComponent("dangling.jpg").path
    _ = symlink(danglingTarget, danglingLink)
    refused("saveAtomic refuses dangling symlink") {
        try VisionEngine.saveAtomic(Data([7, 8, 9]), to: danglingLink, png: false)
    }
    check(!FileManager.default.fileExists(atPath: danglingTarget),
          "dangling symlink target was not created")

    // Path and extension validations.
    refused("saveAtomic refuses relative path") {
        try VisionEngine.saveAtomic(sampleJPEG, to: "relative.jpg", png: false)
    }
    refused("saveAtomic refuses parent traversal (..)") {
        try VisionEngine.saveAtomic(sampleJPEG, to: baseTemp.path + "/../escape.jpg", png: false)
    }
    refused("saveAtomic refuses extension mismatch (png data to .jpg)") {
        try VisionEngine.saveAtomic(samplePNG, to: baseTemp.appendingPathComponent("wrong.jpg").path, png: true)
    }
    refused("saveAtomic refuses extension mismatch (jpeg data to .png)") {
        try VisionEngine.saveAtomic(sampleJPEG, to: baseTemp.appendingPathComponent("wrong.png").path, png: false)
    }
    refused("saveAtomic refuses missing parent directory") {
        try VisionEngine.saveAtomic(sampleJPEG, to: baseTemp.appendingPathComponent("missing_dir/shot.jpg").path, png: false)
    }
}

private func testAuditRegressions() {
    // F09: AXWebArea ("document web") must NOT be annotated as interactive; Desk.swift roles are annotated.
    let img = makeNoisyImage(width: 400, height: 300)
    do {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let nodes: [J] = [
            ["index": 0, "role": "document web", "name": "Page", "states": ["showing"], "bounds": ["x": 0, "y": 0, "width": 400, "height": 300]],
            ["index": 1, "role": "text box", "name": "Email", "states": ["showing"], "bounds": ["x": 20, "y": 20, "width": 160, "height": 30]],
            ["index": 2, "role": "search box", "name": "Find", "states": ["showing"], "bounds": ["x": 20, "y": 70, "width": 160, "height": 30]],
            ["index": 3, "role": "menu", "name": "File", "states": ["showing"], "bounds": ["x": 20, "y": 120, "width": 60, "height": 22]],
            ["index": 4, "role": "table cell", "name": "Row 1", "states": ["showing"], "bounds": ["x": 20, "y": 160, "width": 120, "height": 24]],
        ]
        let (_, marks) = VisionEngine.annotate(img, captureBounds: bounds, nodes: nodes)
        let markedRoles = Set(marks.compactMap { $0["role"] as? String })
        check(!markedRoles.contains("document web"), "F09: document web (AXWebArea) is not annotated as interactive")
        check(markedRoles == ["text box", "search box", "menu", "table cell"], "F09: Desk.swift interactive roles are annotated (\(markedRoles))")
    }

    // F20: orderOCRLines does not chain vertically touching lines into one row.
    let paragraph = [
        CGRect(x: 40, y: 10, width: 100, height: 16),   // line 0 (indented)
        CGRect(x: 10, y: 25.5, width: 120, height: 16), // line 1 (touches line 0 by 0.5pt)
        CGRect(x: 10, y: 41, width: 120, height: 16),   // line 2 (touches line 1 by 0.5pt)
        CGRect(x: 200, y: 26, width: 80, height: 16),   // same row as line 1, to the right
    ]
    let order = VisionEngine.orderOCRLines(paragraph)
    check(order == [0, 1, 3, 2], "F20: orderOCRLines preserves paragraph top-to-bottom order without vertical chaining (got \(order))")
}

@main enum Run {
    static func main() {
        testVisionBoxConversion()
        testOCRAndNegativeOriginAccuracy()
        testCropRegionZoom()
        testSetOfMarksAnnotation()
        testImageIOEncodeAndMaxBytes()
        testAtomicSave()
        testAuditRegressions()
        print("Vision tests: \(passed) passed, failed=\(failed)")
        if failed { exit(1) }
    }
}

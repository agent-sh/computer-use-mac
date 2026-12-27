import CoreGraphics
import CoreText
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// On-device Apple Vision OCR, Set-of-Marks annotation, ImageIO encoding, 1:1 DPI cropping,
/// and atomic non-clobbering screenshot file output.
enum VisionEngine {
    // ---- OCR

    /// Run on-device Apple Vision text recognition and map normalized bottom-left Vision boxes
    /// to global top-left logical screen points using `captureBounds`.
    static func recognize(
        _ image: CGImage,
        in captureBounds: CGRect,
        query: String? = nil,
        accurate: Bool = true,
        languages: [String]? = nil
    ) throws -> J {
        guard isValidRect(captureBounds) else {
            throw Refused("Invalid capture bounds for OCR.")
        }
        let began = Date()

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = true
        if let languages, !languages.isEmpty {
            request.recognitionLanguages = languages
            request.automaticallyDetectsLanguage = false
        } else {
            request.automaticallyDetectsLanguage = true
        }

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw Refused("OCR failed: \(error.localizedDescription)")
        }

        let observations = request.results ?? []
        let filterQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines)

        struct RawLine {
            let text: String
            let confidence: Double
            let rect: CGRect
        }

        var rawLines: [RawLine] = []
        rawLines.reserveCapacity(observations.count)

        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let q = filterQuery, !q.isEmpty, text.range(of: q, options: .caseInsensitive) == nil {
                continue
            }
            let rect = visionBoxToLogical(obs.boundingBox, in: captureBounds)
            rawLines.append(RawLine(text: text, confidence: Double(top.confidence), rect: rect))
        }

        let order = orderOCRLines(rawLines.map(\.rect))
        var lines: [J] = []
        lines.reserveCapacity(order.count)
        var joined: [String] = []
        joined.reserveCapacity(order.count)

        for (outIndex, srcIndex) in order.enumerated() {
            let item = rawLines[srcIndex]
            joined.append(item.text)
            lines.append([
                "index": outIndex,
                "text": item.text,
                "confidence": item.confidence,
                "bounds": rectDict(item.rect),
                "center": ["x": item.rect.midX, "y": item.rect.midY],
            ])
        }

        let elapsedMs = max(0, Int(Date().timeIntervalSince(began) * 1000))
        return [
            "text": joined.joined(separator: "\n"),
            "lines": lines,
            "match_count": lines.count,
            "elapsed_ms": elapsedMs,
            "bounds": rectDict(captureBounds),
        ]
    }

    /// Order OCR text boxes top-to-bottom into horizontal visual lines without transitive chaining
    /// of vertically touching lines, then left-to-right within each visual line.
    static func orderOCRLines(_ rects: [CGRect]) -> [Int] {
        guard !rects.isEmpty else { return [] }
        let sorted = rects.indices.sorted { a, b in
            if rects[a].midY != rects[b].midY { return rects[a].midY < rects[b].midY }
            return rects[a].minX < rects[b].minX
        }
        var rows: [(sumMidY: CGFloat, count: Int, refHeight: CGFloat, items: [Int])] = []
        for idx in sorted {
            let r = rects[idx]
            if let lastIdx = rows.indices.last {
                let row = rows[lastIdx]
                let rowMidY = row.sumMidY / CGFloat(row.count)
                let tol = max(1.0, min(r.height, row.refHeight) * 0.5)
                if abs(r.midY - rowMidY) <= tol {
                    rows[lastIdx].sumMidY += r.midY
                    rows[lastIdx].count += 1
                    rows[lastIdx].refHeight = min(row.refHeight, r.height)
                    rows[lastIdx].items.append(idx)
                    continue
                }
            }
            rows.append((sumMidY: r.midY, count: 1, refHeight: r.height, items: [idx]))
        }
        return rows.flatMap { row in
            row.items.sorted { rects[$0].minX < rects[$1].minX }
        }
    }

    /// Convert a Vision normalized bottom-left CGRect ([0, 1] x [0, 1]) into global top-left logical screen points.
    /// Independent of backingScaleFactor or image pixel dimensions, and safe for negative-origin displays.
    static func visionBoxToLogical(_ box: CGRect, in captureBounds: CGRect) -> CGRect {
        let x = captureBounds.minX + box.minX * captureBounds.width
        let y = captureBounds.minY + (1.0 - box.maxY) * captureBounds.height
        let w = box.width * captureBounds.width
        let h = box.height * captureBounds.height
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // ---- Set-of-Marks (SoM) Annotation

    private enum RoleFamily {
        case buttonLink
        case input
        case menuTab
        case other

        var rgba: (r: CGFloat, g: CGFloat, b: CGFloat) {
            switch self {
            case .buttonLink: return (0.14, 0.44, 0.86)
            case .input:      return (0.07, 0.55, 0.40)
            case .menuTab:    return (0.80, 0.42, 0.08)
            case .other:      return (0.46, 0.28, 0.76)
            }
        }
    }

    private static let buttonLinkRoles: Set<String> = [
        "push button", "button", "link", "toggle button", "check box", "radio button",
        "disclosure triangle", "pop up button", "menu button", "color well", "incrementor",
        "swatch", "switch",
    ]

    private static let inputRoles: Set<String> = [
        "text", "entry", "text field", "text box", "text area", "search field", "search box",
        "password text", "combo box", "spin button", "slider", "date field", "stepper",
    ]

    private static let menuTabRoles: Set<String> = [
        "menu", "menu item", "menu bar item", "page tab", "tab", "radio menu item", "check menu item",
        "list item", "tree item", "outline row", "table row", "table cell", "cell", "segmented control",
    ]

    private static let passiveRoles: Set<String> = [
        "static text", "heading", "image", "separator", "scroll bar", "scroll area",
        "group", "panel", "web area", "document web", "window", "application", "document", "toolbar",
        "splitter", "unknown", "filler", "label",
    ]

    private static func roleFamily(for role: String) -> RoleFamily? {
        let r = role.lowercased()
        if buttonLinkRoles.contains(r) { return .buttonLink }
        if inputRoles.contains(r) { return .input }
        if menuTabRoles.contains(r) { return .menuTab }
        if passiveRoles.contains(r) { return nil }
        return .other
    }

    private static func isInteractiveNode(_ node: J) -> (interactive: Bool, family: RoleFamily) {
        let role = (node["role"] as? String ?? "").lowercased()
        let states = node["states"] as? [String] ?? []
        let actions = (node["actions"] as? [String] ?? []).map { $0.lowercased() }
        let editable = isTrue(node["supports_editable_text"]) || states.contains("editable")

        if editable { return (true, .input) }
        if let family = roleFamily(for: role) { return (true, family) }
        let clickableActions: Set<String> = ["press", "click", "show menu", "confirm", "pick"]
        if actions.contains(where: { clickableActions.contains($0) }) {
            return (true, .other)
        }
        return (false, .other)
    }

    /// Render thin crisp role-colored outlines and non-overlapping numbered pill badges
    /// for visible interactive elements.
    static func annotate(
        _ image: CGImage,
        captureBounds: CGRect,
        nodes: [J]
    ) -> (image: CGImage, marks: [J]) {
        guard isValidRect(captureBounds), image.width > 0, image.height > 0, !nodes.isEmpty else {
            return (image, [])
        }

        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        let sx = imgW / captureBounds.width
        let sy = imgH / captureBounds.height
        let uiScale = max(1.0, min(2.5, min(sx, sy)))

        struct Candidate {
            let index: Int
            let role: String
            let name: String
            let logicalRect: CGRect
            let pixelRect: CGRect // top-left pixel space
            let family: RoleFamily
        }

        var items: [Candidate] = []
        items.reserveCapacity(nodes.count)

        for (fallbackIndex, node) in nodes.enumerated() {
            if let states = node["states"] as? [String], !states.contains("showing") {
                continue
            }
            let check = isInteractiveNode(node)
            guard check.interactive else { continue }
            guard let rawRect = parseRect(node["bounds"]), isValidRect(rawRect) else { continue }
            let clipped = rawRect.intersection(captureBounds)
            guard !clipped.isNull, clipped.width >= 2, clipped.height >= 2 else { continue }

            let px = (clipped.minX - captureBounds.minX) * sx
            let py = (clipped.minY - captureBounds.minY) * sy
            let pw = clipped.width * sx
            let ph = clipped.height * sy
            guard pw >= 2, ph >= 2 else { continue }

            let idx = (node["index"] as? NSNumber)?.intValue ?? fallbackIndex
            let role = node["role"] as? String ?? ""
            let name = node["name"] as? String ?? ""
            items.append(Candidate(
                index: idx,
                role: role,
                name: name,
                logicalRect: clipped,
                pixelRect: CGRect(x: px, y: py, width: pw, height: ph),
                family: check.family
            ))
        }

        guard !items.isEmpty else { return (image, []) }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (image, [])
        }

        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: imgW, height: imgH))

        let strokeWidth = max(1.5, min(3.0, 1.5 * uiScale))
        let fontSize = round(11.0 * uiScale)
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)
        let padX = round(4.5 * uiScale)
        let padY = round(2.0 * uiScale)
        let gap = round(2.0 * uiScale)
        let margin = round(1.5 * uiScale)
        let imageRect = CGRect(x: 0, y: 0, width: imgW, height: imgH)

        // Pass 1: draw crisp element outlines first so badges always sit cleanly above outlines.
        for item in items {
            let c = item.family.rgba
            let cgRect = topLeftToCG(item.pixelRect, imageHeight: imgH)
            ctx.saveGState()
            ctx.setStrokeColor(red: c.r, green: c.g, blue: c.b, alpha: 0.85)
            ctx.setLineWidth(strokeWidth)
            let insetRect = cgRect.insetBy(dx: strokeWidth * 0.5, dy: strokeWidth * 0.5)
            if insetRect.width > 1, insetRect.height > 1 {
                let corner = min(3.0 * uiScale, min(insetRect.width, insetRect.height) * 0.25)
                let path = CGPath(roundedRect: insetRect, cornerWidth: corner, cornerHeight: corner, transform: nil)
                ctx.addPath(path)
                ctx.strokePath()
            } else {
                ctx.stroke(cgRect)
            }
            ctx.restoreGState()
        }

        // Pass 2: place and draw compact pill badges with greedy non-overlapping placement.
        var placedBadges: [CGRect] = []
        placedBadges.reserveCapacity(items.count)
        var marks: [J] = []
        marks.reserveCapacity(items.count)

        let whiteColor = CGColor(colorSpace: colorSpace, components: [1, 1, 1, 1])!

        for item in items {
            let label = String(item.index)
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: whiteColor,
            ]
            let attrStr = CFAttributedStringCreate(nil, label as CFString, attrs as CFDictionary)!
            let line = CTLineCreateWithAttributedString(attrStr)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let textW = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            let textH = ascent + descent

            let badgeH = max(round(15.0 * uiScale), ceil(textH + padY * 2.0))
            let badgeW = max(badgeH, ceil(textW + padX * 2.0))

            let badgeTopLeft = placeBadge(
                size: CGSize(width: badgeW, height: badgeH),
                around: item.pixelRect,
                in: imageRect,
                gap: gap,
                margin: margin,
                placed: placedBadges
            )
            placedBadges.append(badgeTopLeft)

            let badgeCG = topLeftToCG(badgeTopLeft, imageHeight: imgH)
            let radius = min(badgeCG.height * 0.5, 5.0 * uiScale)
            let pillPath = CGPath(roundedRect: badgeCG, cornerWidth: radius, cornerHeight: radius, transform: nil)
            let c = item.family.rgba

            ctx.saveGState()
            ctx.addPath(pillPath)
            ctx.setFillColor(red: c.r, green: c.g, blue: c.b, alpha: 0.94)
            ctx.fillPath()

            ctx.addPath(pillPath)
            ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.90)
            ctx.setLineWidth(max(1.0, 0.9 * uiScale))
            ctx.strokePath()

            ctx.textMatrix = .identity
            let tx = badgeCG.minX + (badgeCG.width - textW) * 0.5
            let ty = badgeCG.minY + (badgeCG.height - textH) * 0.5 + descent
            ctx.textPosition = CGPoint(x: tx, y: ty)
            CTLineDraw(line, ctx)
            ctx.restoreGState()

            let logicalBadge = CGRect(
                x: captureBounds.minX + badgeTopLeft.minX / sx,
                y: captureBounds.minY + badgeTopLeft.minY / sy,
                width: badgeTopLeft.width / sx,
                height: badgeTopLeft.height / sy
            )
            marks.append([
                "index": item.index,
                "role": item.role,
                "name": item.name,
                "bounds": rectDict(item.logicalRect),
                "badge_bounds": rectDict(logicalBadge),
            ])
        }

        return (ctx.makeImage() ?? image, marks)
    }

    /// Deterministic greedy non-overlapping placement in top-left pixel coordinates.
    private static func placeBadge(
        size: CGSize,
        around target: CGRect,
        in bounds: CGRect,
        gap: CGFloat,
        margin: CGFloat,
        placed: [CGRect]
    ) -> CGRect {
        let bw = min(size.width, bounds.width)
        let bh = min(size.height, bounds.height)
        let maxX = max(bounds.minX, bounds.maxX - bw)
        let maxY = max(bounds.minY, bounds.maxY - bh)

        func clamped(_ x: CGFloat, _ y: CGFloat) -> CGRect {
            let cx = min(max(bounds.minX, x), maxX)
            let cy = min(max(bounds.minY, y), maxY)
            return CGRect(x: cx, y: cy, width: bw, height: bh)
        }

        func collides(_ r: CGRect) -> Bool {
            let padded = r.insetBy(dx: -margin, dy: -margin)
            for other in placed {
                if padded.intersects(other) { return true }
            }
            return false
        }

        // Priority 1: anchored slots around target (outside edges first so element text stays readable).
        let anchored: [(CGFloat, CGFloat)] = [
            (target.minX, target.minY - bh - gap),             // outside top-left
            (target.maxX - bw, target.minY - bh - gap),        // outside top-right
            (target.minX - bw - gap, target.minY),             // outside left-top
            (target.maxX + gap, target.minY),                  // outside right-top
            (target.minX, target.maxY + gap),                  // outside bottom-left
            (target.maxX - bw, target.maxY + gap),             // outside bottom-right
            (target.minX + 1, target.minY + 1),                // inside top-left
            (target.maxX - bw - 1, target.minY + 1),           // inside top-right
            (target.minX + 1, target.maxY - bh - 1),           // inside bottom-left
            (target.maxX - bw - 1, target.maxY - bh - 1),      // inside bottom-right
        ]

        for (x, y) in anchored {
            let r = clamped(x, y)
            if !collides(r) { return r }
        }

        // Priority 2: deterministic expanding ring around target top-left.
        let stepX = bw + margin * 2.0 + 1.0
        let stepY = bh + margin * 2.0 + 1.0
        let baseX = target.minX
        let baseY = target.minY - bh - gap

        for ring in 1...10 {
            for dy in -ring...ring {
                for dx in -ring...ring {
                    if abs(dx) != ring && abs(dy) != ring { continue }
                    let r = clamped(baseX + CGFloat(dx) * stepX, baseY + CGFloat(dy) * stepY)
                    if !collides(r) { return r }
                }
            }
        }

        // Priority 3: scan image grid for nearest free slot to target origin.
        var best: CGRect?
        var bestDist = CGFloat.greatestFiniteMagnitude
        var gy = bounds.minY
        while gy <= maxY {
            var gx = bounds.minX
            while gx <= maxX {
                let r = CGRect(x: gx, y: gy, width: bw, height: bh)
                if !collides(r) {
                    let dx = r.midX - target.minX
                    let dy = r.midY - target.minY
                    let d2 = dx * dx + dy * dy
                    if d2 < bestDist {
                        bestDist = d2
                        best = r
                    }
                }
                gx += stepX
            }
            gy += stepY
        }

        return best ?? clamped(target.minX, target.minY)
    }

    // ---- Hardware ImageIO Encoding + max_bytes Fitting

    /// Encode a CGImage using hardware ImageIO (CGImageDestination).
    /// When `maxBytes` is set, iteratively lowers JPEG quality and then resizes via CGContext until within budget.
    static func encode(
        _ image: CGImage,
        png: Bool,
        quality: Int = 80,
        maxBytes: Int? = nil
    ) throws -> (data: Data, width: Int, height: Int, quality: Int?) {
        if let maxBytes, maxBytes <= 0 {
            throw Refused("max_bytes must be positive.")
        }
        let startQuality = max(1, min(100, quality))

        guard var bestData = encodeSingle(image, png: png, quality: startQuality) else {
            throw Refused("The picture could not be encoded.")
        }
        guard let maxBytes, bestData.count > maxBytes else {
            return (bestData, image.width, image.height, png ? nil : startQuality)
        }

        var currentImage = image
        var currentQuality = startQuality

        // Step 1 (JPEG only): step quality down before sacrificing resolution.
        if !png {
            var candidates: [Int] = []
            var q = startQuality
            while q > 20 {
                q = max(20, q - 15)
                candidates.append(q)
            }
            if startQuality > 12 { candidates.append(12) }

            for candQ in candidates {
                if let d = encodeSingle(currentImage, png: false, quality: candQ) {
                    currentQuality = candQ
                    bestData = d
                    if d.count <= maxBytes {
                        return (d, currentImage.width, currentImage.height, candQ)
                    }
                }
            }
        }

        // Step 2: iteratively downscale via CGContext until within maxBytes.
        for _ in 0..<12 {
            let ratio = min(0.85, max(0.30, sqrt(Double(maxBytes) / Double(bestData.count)) * 0.88))
            let nextW = max(8, Int((Double(currentImage.width) * ratio).rounded(.down)))
            let nextH = max(8, Int((Double(currentImage.height) * ratio).rounded(.down)))
            if nextW == currentImage.width && nextH == currentImage.height { break }

            guard let resized = resizeImage(currentImage, width: nextW, height: nextH, opaque: !png) else {
                break
            }
            currentImage = resized
            guard let d = encodeSingle(currentImage, png: png, quality: currentQuality) else {
                break
            }
            bestData = d
            if d.count <= maxBytes {
                return (d, currentImage.width, currentImage.height, png ? nil : currentQuality)
            }
        }

        // Step 3 (JPEG last resort): try lowest quality at smallest dimensions.
        if !png, currentQuality > 5 {
            for candQ in [8, 5, 1] where candQ < currentQuality {
                if let d = encodeSingle(currentImage, png: false, quality: candQ) {
                    currentQuality = candQ
                    bestData = d
                    if d.count <= maxBytes {
                        return (d, currentImage.width, currentImage.height, candQ)
                    }
                }
            }
        }

        throw Refused("The picture could not be compressed under \(maxBytes) bytes (smallest was \(bestData.count) bytes).")
    }

    private static func encodeSingle(_ image: CGImage, png: Bool, quality: Int) -> Data? {
        let out = NSMutableData()
        let uti = (png ? UTType.png : UTType.jpeg).identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(out, uti, 1, nil) else { return nil }
        let opts: CFDictionary? = png ? nil : [
            kCGImageDestinationLossyCompressionQuality: Double(max(1, min(100, quality))) / 100.0
        ] as CFDictionary
        CGImageDestinationAddImage(dest, image, opts)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private static func resizeImage(_ image: CGImage, width: Int, height: Int, opaque: Bool) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let alphaInfo: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: alphaInfo.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    // ---- 1:1 DPI Region Zoom Crop

    /// Crop `region` (in global top-left logical screen points) out of `image` whose full extent is `captureBounds`.
    /// Returns the cropped CGImage and its exact logical screen-point bounds.
    static func crop(
        _ image: CGImage,
        captureBounds: CGRect,
        region: CGRect
    ) -> (image: CGImage, bounds: CGRect)? {
        guard isValidRect(captureBounds), isValidRect(region), image.width > 0, image.height > 0 else {
            return nil
        }
        let clipped = region.intersection(captureBounds)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else {
            return nil
        }

        let sx = CGFloat(image.width) / captureBounds.width
        let sy = CGFloat(image.height) / captureBounds.height

        let minX = max(0, min(image.width - 1, Int(floor((clipped.minX - captureBounds.minX) * sx))))
        let minY = max(0, min(image.height - 1, Int(floor((clipped.minY - captureBounds.minY) * sy))))
        let maxX = max(minX + 1, min(image.width, Int(ceil((clipped.maxX - captureBounds.minX) * sx))))
        let maxY = max(minY + 1, min(image.height, Int(ceil((clipped.maxY - captureBounds.minY) * sy))))

        let pixelRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard let cropped = image.cropping(to: pixelRect) else { return nil }

        let actualBounds = CGRect(
            x: captureBounds.minX + CGFloat(minX) / sx,
            y: captureBounds.minY + CGFloat(minY) / sy,
            width: CGFloat(cropped.width) / sx,
            height: CGFloat(cropped.height) / sy
        )
        return (cropped, actualBounds)
    }

    // ---- Atomic 0600 File Save

    /// Atomically write encoded image bytes to an absolute path with 0600 permissions.
    /// Validates extension match and refuses existing files or symlinks (without TOCTOU overwrite).
    static func saveAtomic(_ data: Data, to path: String, png: Bool) throws {
        guard !path.isEmpty else {
            throw Refused("screenshot_file_path must not be empty.")
        }
        guard !path.contains("\0") else {
            throw Refused("screenshot_file_path must not contain null bytes.")
        }
        guard path.hasPrefix("/") else {
            throw Refused("screenshot_file_path must be an absolute path.")
        }
        guard !path.hasSuffix("/") else {
            throw Refused("screenshot_file_path must name a file, not a directory.")
        }
        if path.split(separator: "/").contains("..") {
            throw Refused("screenshot_file_path must not contain parent directory traversal (..).")
        }

        let ext = (path as NSString).pathExtension.lowercased()
        if png {
            guard ext == "png" else {
                throw Refused("screenshot_file_path must end in .png when format is png.")
            }
        } else {
            guard ext == "jpg" || ext == "jpeg" else {
                throw Refused("screenshot_file_path must end in .jpg or .jpeg when format is jpeg.")
            }
        }

        let parent = (path as NSString).deletingLastPathComponent
        var parentStat = stat()
        guard stat(parent, &parentStat) == 0, (parentStat.st_mode & S_IFMT) == S_IFDIR else {
            throw Refused("Parent directory does not exist: \(parent)")
        }

        var targetStat = stat()
        if lstat(path, &targetStat) == 0 {
            if (targetStat.st_mode & S_IFMT) == S_IFLNK {
                throw Refused("Refusing to write to a symlink: \(path)")
            }
            throw Refused("Refusing to overwrite existing file: \(path)")
        } else if errno != ENOENT {
            throw Refused("Cannot access target path: \(String(cString: strerror(errno)))")
        }

        let tempName = ".cu-mac-shot-\(getpid())-\(UUID().uuidString).tmp"
        let tempPath = (parent as NSString).appendingPathComponent(tempName)

        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw Refused("Cannot create temporary file in \(parent): \(String(cString: strerror(errno)))")
        }

        var tempNeedsUnlink = true
        defer {
            if tempNeedsUnlink { _ = unlink(tempPath) }
        }

        do {
            try writeAllAndClose(fd: fd, data: data)
        } catch {
            throw error
        }

        // POSIX link() atomically publishes tempPath at path and fails with EEXIST if path exists or is a symlink.
        if link(tempPath, path) == 0 {
            _ = unlink(tempPath)
            tempNeedsUnlink = false
            return
        }

        let linkErr = errno
        if linkErr == EEXIST {
            var raceStat = stat()
            if lstat(path, &raceStat) == 0, (raceStat.st_mode & S_IFMT) == S_IFLNK {
                throw Refused("Refusing to write to a symlink: \(path)")
            }
            throw Refused("Refusing to overwrite existing file: \(path)")
        }

        // Fallback on filesystems without hard-link support: O_CREAT|O_EXCL|O_NOFOLLOW is also atomic and non-clobbering.
        if linkErr == EPERM || linkErr == ENOTSUP || linkErr == EOPNOTSUPP || linkErr == EXDEV {
            let directFD = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard directFD >= 0 else {
                let openErr = errno
                if openErr == EEXIST || openErr == ELOOP {
                    var checkStat = stat()
                    if lstat(path, &checkStat) == 0, (checkStat.st_mode & S_IFMT) == S_IFLNK {
                        throw Refused("Refusing to write to a symlink: \(path)")
                    }
                    throw Refused("Refusing to overwrite existing file: \(path)")
                }
                throw Refused("Cannot write screenshot file: \(String(cString: strerror(openErr)))")
            }
            do {
                try writeAllAndClose(fd: directFD, data: data)
                return
            } catch {
                _ = unlink(path)
                throw error
            }
        }

        throw Refused("Cannot link screenshot file: \(String(cString: strerror(linkErr)))")
    }

    private static func writeAllAndClose(fd: Int32, data: Data) throws {
        var closed = false
        defer { if !closed { _ = close(fd) } }

        guard fchmod(fd, 0o600) == 0 else {
            throw Refused("Cannot set 0600 permissions on screenshot file: \(String(cString: strerror(errno)))")
        }

        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw Refused("Failed writing screenshot file: \(String(cString: strerror(errno)))")
                }
                offset += written
                remaining -= written
            }
        }

        if fsync(fd) != 0 {
            let err = errno
            if err != EINVAL && err != ENOTSUP && err != EROFS {
                throw Refused("Failed syncing screenshot file: \(String(cString: strerror(err)))")
            }
        }

        closed = true
        if close(fd) != 0 {
            throw Refused("Failed closing screenshot file: \(String(cString: strerror(errno)))")
        }
    }

    // ---- Internal Helpers

    private static func isValidRect(_ r: CGRect) -> Bool {
        r.minX.isFinite && r.minY.isFinite && r.width.isFinite && r.height.isFinite && r.width > 0 && r.height > 0
    }

    private static func rectDict(_ r: CGRect) -> J {
        ["x": r.minX, "y": r.minY, "width": r.width, "height": r.height]
    }

    private static func parseRect(_ raw: Any?) -> CGRect? {
        guard let d = raw as? J,
              let x = (d["x"] as? NSNumber)?.doubleValue,
              let y = (d["y"] as? NSNumber)?.doubleValue,
              let w = (d["width"] as? NSNumber)?.doubleValue,
              let h = (d["height"] as? NSNumber)?.doubleValue else {
            return nil
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func topLeftToCG(_ r: CGRect, imageHeight: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: imageHeight - r.maxY, width: r.width, height: r.height)
    }
}

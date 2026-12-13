import AppKit
import CoreGraphics
import CoreML
import Foundation
import Vision

/// Manga panel detector powered by native CoreML + Vision (YOLO panel detection) when a CoreML model
/// (`ComicPanelDetector.mlmodelc` / `.mlpackage`) is present, with automatic fallback to a zero-dependency
/// CoreGraphics hybrid XY-Cut + CCL detector.
enum MangaPanelDetector {
    static var isCoreMLActive: Bool {
        CoreMLPanelEngine.shared.isAvailable
    }

    /// Detects panels for `image` in reading order (`isRTL = true` for Japanese manga).
    /// Returns normalized `CGRect`s (`0...1`, top-left origin).
    static func detectPanels(in image: NSImage, isRTL: Bool) -> [CGRect] {
        guard let cgImage = resolveCGImage(from: image) else {
            return [CGRect(x: 0, y: 0, width: 1, height: 1)]
        }
        return detectPanels(in: cgImage, isRTL: isRTL)
    }

    static func detectPanels(in cgImage: CGImage, isRTL: Bool) -> [CGRect] {
        let fullPage = [CGRect(x: 0, y: 0, width: 1, height: 1)]
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW >= 64, srcH >= 64 else { return fullPage }

        // Prefer native CoreML YOLO detector (Apple Neural Engine / Metal GPU) when model is available.
        if let aiBoxes = CoreMLPanelEngine.shared.detectNormalizedBoxes(in: cgImage) {
            return postProcessAndSortNormalizedBoxes(
                aiBoxes,
                imageWidth: srcW,
                imageHeight: srcH,
                isRTL: isRTL
            )
        }

        // Downsample to ~720px max dimension so thin 2px gutters stay intact while staying fast (~5-12ms).
        let maxDim: CGFloat = 720
        let scale = min(maxDim / CGFloat(max(srcW, srcH)), 1.0)
        let w = max(Int((CGFloat(srcW) * scale).rounded()), 32)
        let h = max(Int((CGFloat(srcH) * scale).rounded()), 32)

        var pixels = [UInt8](repeating: 255, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let rendered: Bool = pixels.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .medium
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard rendered else { return fullPage }

        guard let polarity = determineGutterPolarity(pixels: pixels, width: w, height: h) else {
            return fullPage
        }

        // Build binary ink mask: 1 = foreground/ink, 0 = gutter/background.
        var ink = [UInt8](repeating: 0, count: w * h)
        let threshold = polarity.threshold
        if polarity.isLightBackground {
            for i in 0..<(w * h) {
                if pixels[i] < threshold {
                    ink[i] = 1
                }
            }
        } else {
            for i in 0..<(w * h) {
                if pixels[i] > threshold {
                    ink[i] = 1
                }
            }
        }

        let fullBox = IntRect(x: 0, y: 0, w: w, h: h)
        guard let contentBox = trimRegion(fullBox, ink: ink, imgW: w, imgH: h),
              contentBox.w >= w / 4,
              contentBox.h >= h / 4 else {
            return fullPage
        }

        let minPanelW = max(Int(Double(contentBox.w) * 0.10), 22)
        let minPanelH = max(Int(Double(contentBox.h) * 0.09), 22)
        let minGutter = max(Int(Double(min(w, h)) * 0.0035), 2)
        let isLandscapeSpread = Double(w) / Double(h) > 1.15
        let contentArea = Double(contentBox.w * contentBox.h)

        // Stage 1: Relaxed Valley XY-Cut (handles thin gutters, bridged speech bubbles, and landscape spreads).
        let xyBoxes = splitRegionXY(
            contentBox,
            ink: ink,
            imgW: w,
            imgH: h,
            minPanelW: minPanelW,
            minPanelH: minPanelH,
            minGutter: minGutter,
            preferCenterVerticalSplit: isLandscapeSpread,
            depth: 0
        )

        // Stage 2: Connected-Component refinement on any cell still large enough to hold slanted/inset panels.
        var refinedBoxes: [IntRect] = []
        refinedBoxes.reserveCapacity(xyBoxes.count * 2)

        for cell in xyBoxes {
            let trimmed = trimRegion(cell, ink: ink, imgW: w, imgH: h) ?? cell
            let cellAreaRatio = Double(trimmed.w * trimmed.h) / max(contentArea, 1)
            if cellAreaRatio >= 0.14 && (trimmed.w >= minPanelW * 2 || trimmed.h >= minPanelH * 2) {
                let cclBoxes = extractConnectedPanels(
                    in: trimmed,
                    ink: ink,
                    imgW: w,
                    imgH: h,
                    minPanelW: minPanelW,
                    minPanelH: minPanelH,
                    contentArea: contentArea
                )
                if cclBoxes.count >= 2 {
                    // Run one more XY-Cut pass on any CCL component that was still merged by a thin bridge.
                    for comp in cclBoxes {
                        let sub = splitRegionXY(
                            comp,
                            ink: ink,
                            imgW: w,
                            imgH: h,
                            minPanelW: minPanelW,
                            minPanelH: minPanelH,
                            minGutter: minGutter,
                            preferCenterVerticalSplit: false,
                            depth: 3
                        )
                        refinedBoxes.append(contentsOf: sub)
                    }
                    continue
                }
            }
            refinedBoxes.append(trimmed)
        }

        // Stage 3: Trim, filter tiny noise, merge nested/heavily overlapping boxes.
        var filtered: [IntRect] = []
        for box in refinedBoxes {
            let trimmed = trimRegion(box, ink: ink, imgW: w, imgH: h) ?? box
            let areaRatio = Double(trimmed.w * trimmed.h) / max(contentArea, 1)
            if trimmed.w < minPanelW || trimmed.h < minPanelH || areaRatio < 0.018 {
                continue
            }
            filtered.append(trimmed)
        }

        let merged = mergeOverlappingBoxes(filtered)
        guard merged.count >= 2 else { return fullPage }

        // Stage 4: Sort in Japanese manga RTL or LTR reading order.
        let ordered = sortPanelsInReadingOrder(
            merged,
            isRTL: isRTL,
            isLandscapeSpread: isLandscapeSpread,
            pageWidth: w,
            pageHeight: h
        )

        let padX = Double(w) * 0.010
        let padY = Double(h) * 0.010

        var normalized: [CGRect] = []
        normalized.reserveCapacity(ordered.count)
        for box in ordered {
            let x0 = max(0.0, (Double(box.x) - padX) / Double(w))
            let y0 = max(0.0, (Double(box.y) - padY) / Double(h))
            let x1 = min(1.0, (Double(box.x + box.w) + padX) / Double(w))
            let y1 = min(1.0, (Double(box.y + box.h) + padY) / Double(h))
            normalized.append(CGRect(x: x0, y: y0, width: max(x1 - x0, 0.05), height: max(y1 - y0, 0.05)))
        }

        return normalized.count >= 2 ? normalized : fullPage
    }

    // MARK: - Internal Geometry & Polarity

    private struct IntRect {
        let x: Int
        let y: Int
        let w: Int
        let h: Int
        var x2: Int { x + w }
        var y2: Int { y + h }
        var midX: Double { Double(x) + Double(w) * 0.5 }
        var midY: Double { Double(y) + Double(h) * 0.5 }
        var area: Int { w * h }
    }

    private struct GapBand {
        let start: Int
        let end: Int
        let avgInkRatio: Double
        var length: Int { end - start }
        var center: Int { (start + end) / 2 }
    }

    private struct GutterPolarity {
        let isLightBackground: Bool
        let threshold: UInt8
    }

    private static func resolveCGImage(from image: NSImage) -> CGImage? {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return cg
        }
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    /// Determines whether gutters are light (standard white/off-white manga paper) or dark (flashback black gutters),
    /// using full-image percentiles + border luminance so bleed panels along the outer edge do not break detection.
    private static func determineGutterPolarity(pixels: [UInt8], width w: Int, height h: Int) -> GutterPolarity? {
        let total = w * h
        guard total > 0 else { return nil }

        var fullHist = [Int](repeating: 0, count: 256)
        for p in pixels { fullHist[Int(p)] += 1 }

        let p02 = percentile(from: fullHist, total: total, fraction: 0.02)
        let p98 = percentile(from: fullHist, total: total, fraction: 0.98)
        guard p98 - p02 >= 45 else { return nil }
        let borderMedian = estimateBorderLuminance(pixels: pixels, width: w, height: h)

        // Count how many pixels sit near the bright gutter peak vs dark floor.
        let brightCut = max(p98 - 26, 165)
        var brightCount = 0
        if p98 >= 170 {
            for v in brightCut..<256 { brightCount += fullHist[v] }
        }
        let brightFraction = Double(brightCount) / Double(total)

        let darkCut = min(p02 + 28, 65)
        var darkCount = 0
        if p02 <= 55 {
            for v in 0...darkCut { darkCount += fullHist[v] }
        }
        let darkFraction = Double(darkCount) / Double(total)

        // Dark-gutter page (black background flashback): dark borders AND substantial dark area AND minimal bright gutters.
        if borderMedian <= 50 && p02 <= 40 && darkFraction >= 0.14 && brightFraction < 0.18 {
            let th = UInt8(min(max(p02 + 28, 28), 75))
            return GutterPolarity(isLightBackground: false, threshold: th)
        }

        // Standard light-gutter manga page (including yellowed scans and dense bleed pages with thin gutters).
        if p98 >= 170 && (borderMedian >= 130 || brightFraction >= 0.025) {
            let th = UInt8(max(min(p98 - 24, 238), 160))
            return GutterPolarity(isLightBackground: true, threshold: th)
        }

        // Fallback dark-gutter check if page is overwhelmingly dark with bright panels.
        if p02 <= 40 && darkFraction >= 0.20 {
            let th = UInt8(min(max(p02 + 28, 28), 75))
            return GutterPolarity(isLightBackground: false, threshold: th)
        }

        return nil
    }

    private static func percentile(from hist: [Int], total: Int, fraction: Double) -> Int {
        let target = max(Int(Double(total) * fraction), 1)
        var acc = 0
        for v in 0..<256 {
            acc += hist[v]
            if acc >= target { return v }
        }
        return 255
    }

    private static func estimateBorderLuminance(pixels: [UInt8], width w: Int, height h: Int) -> Int {
        var hist = [Int](repeating: 0, count: 256)
        let borderX = max(w / 50, 2)
        let borderY = max(h / 50, 2)
        var total = 0

        for y in 0..<borderY {
            let row = y * w
            for x in 0..<w { hist[Int(pixels[row + x])] += 1; total += 1 }
        }
        for y in max(h - borderY, 0)..<h {
            let row = y * w
            for x in 0..<w { hist[Int(pixels[row + x])] += 1; total += 1 }
        }
        for y in borderY..<max(h - borderY, borderY) {
            let row = y * w
            for x in 0..<borderX { hist[Int(pixels[row + x])] += 1; total += 1 }
            for x in max(w - borderX, 0)..<w { hist[Int(pixels[row + x])] += 1; total += 1 }
        }

        guard total > 0 else { return 255 }
        return percentile(from: hist, total: total, fraction: 0.5)
    }

    private static func trimRegion(_ rect: IntRect, ink: [UInt8], imgW: Int, imgH: Int) -> IntRect? {
        let xEnd = min(rect.x + rect.w, imgW)
        let yEnd = min(rect.y + rect.h, imgH)
        guard rect.x < xEnd, rect.y < yEnd else { return nil }

        let rowInkMin = max(Int(Double(xEnd - rect.x) * 0.012), 2)
        let colInkMin = max(Int(Double(yEnd - rect.y) * 0.012), 2)

        var top = rect.y
        while top < yEnd {
            var count = 0
            let base = top * imgW
            for x in rect.x..<xEnd { count += Int(ink[base + x]) }
            if count >= rowInkMin { break }
            top += 1
        }
        if top >= yEnd { return nil }

        var bottom = yEnd - 1
        while bottom > top {
            var count = 0
            let base = bottom * imgW
            for x in rect.x..<xEnd { count += Int(ink[base + x]) }
            if count >= rowInkMin { break }
            bottom -= 1
        }

        var left = rect.x
        while left < xEnd {
            var count = 0
            for y in top...bottom { count += Int(ink[y * imgW + left]) }
            if count >= colInkMin { break }
            left += 1
        }
        if left >= xEnd { return nil }

        var right = xEnd - 1
        while right > left {
            var count = 0
            for y in top...bottom { count += Int(ink[y * imgW + right]) }
            if count >= colInkMin { break }
            right -= 1
        }

        let newW = right - left + 1
        let newH = bottom - top + 1
        guard newW > 0, newH > 0 else { return nil }
        return IntRect(x: left, y: top, w: newW, h: newH)
    }

    // MARK: - Stage 1: Relaxed Valley XY-Cut with Closed-Frame Guard

    private static func splitRegionXY(
        _ rect: IntRect,
        ink: [UInt8],
        imgW: Int,
        imgH: Int,
        minPanelW: Int,
        minPanelH: Int,
        minGutter: Int,
        preferCenterVerticalSplit: Bool,
        depth: Int
    ) -> [IntRect] {
        guard depth < 6 else { return [rect] }
        let trimmed = trimRegion(rect, ink: ink, imgW: imgW, imgH: imgH) ?? rect
        if trimmed.w < minPanelW * 2 && trimmed.h < minPanelH * 2 {
            return [trimmed]
        }

        let hBands = findHorizontalGutterBands(
            in: trimmed, ink: ink, imgW: imgW, minGutter: minGutter, minSide: minPanelH
        )
        let vBands = findVerticalGutterBands(
            in: trimmed, ink: ink, imgW: imgW, minGutter: minGutter, minSide: minPanelW
        )

        if hBands.isEmpty && vBands.isEmpty {
            return [trimmed]
        }

        // For landscape two-page spreads, split the center spine vertically first.
        if preferCenterVerticalSplit, !vBands.isEmpty {
            let midX = trimmed.x + trimmed.w / 2
            let tolerance = Int(Double(trimmed.w) * 0.12)
            if let centerBand = vBands.first(where: { abs($0.center - midX) <= tolerance }) {
                let leftPart = IntRect(x: trimmed.x, y: trimmed.y, w: centerBand.start - trimmed.x, h: trimmed.h)
                let rightPart = IntRect(x: centerBand.end, y: trimmed.y, w: trimmed.x2 - centerBand.end, h: trimmed.h)
                return [leftPart, rightPart].flatMap {
                    splitRegionXY(
                        $0, ink: ink, imgW: imgW, imgH: imgH,
                        minPanelW: minPanelW, minPanelH: minPanelH, minGutter: minGutter,
                        preferCenterVerticalSplit: false, depth: depth + 1
                    )
                }
            }
        }

        // Choose between horizontal and vertical split based on cleanest gutter quality;
        // prefer horizontal splits when both are similarly clean (matches standard manga strip layout).
        let bestH = hBands.map(\.avgInkRatio).min() ?? 1.0
        let bestV = vBands.map(\.avgInkRatio).min() ?? 1.0
        let preferVertical = !vBands.isEmpty && (hBands.isEmpty || (bestV + 0.03 < bestH))

        if !preferVertical && !hBands.isEmpty {
            let children = sliceHorizontally(trimmed, bands: hBands, minHeight: minPanelH)
            if children.count >= 2 {
                return children.flatMap {
                    splitRegionXY(
                        $0, ink: ink, imgW: imgW, imgH: imgH,
                        minPanelW: minPanelW, minPanelH: minPanelH, minGutter: minGutter,
                        preferCenterVerticalSplit: false, depth: depth + 1
                    )
                }
            }
        }

        if !vBands.isEmpty {
            let children = sliceVertically(trimmed, bands: vBands, minWidth: minPanelW)
            if children.count >= 2 {
                return children.flatMap {
                    splitRegionXY(
                        $0, ink: ink, imgW: imgW, imgH: imgH,
                        minPanelW: minPanelW, minPanelH: minPanelH, minGutter: minGutter,
                        preferCenterVerticalSplit: false, depth: depth + 1
                    )
                }
            }
        }

        if preferVertical && !hBands.isEmpty {
            let children = sliceHorizontally(trimmed, bands: hBands, minHeight: minPanelH)
            if children.count >= 2 {
                return children.flatMap {
                    splitRegionXY(
                        $0, ink: ink, imgW: imgW, imgH: imgH,
                        minPanelW: minPanelW, minPanelH: minPanelH, minGutter: minGutter,
                        preferCenterVerticalSplit: false, depth: depth + 1
                    )
                }
            }
        }

        return [trimmed]
    }

    private static func findHorizontalGutterBands(
        in rect: IntRect,
        ink: [UInt8],
        imgW: Int,
        minGutter: Int,
        minSide: Int
    ) -> [GapBand] {
        guard rect.h >= minSide * 2 + minGutter else { return [] }
        let xStart = rect.x
        let xEnd = rect.x2
        let yStart = rect.y
        let yEnd = rect.y2
        let rw = max(rect.w, 1)
        let edgeMargin = max(Int(Double(rw) * 0.045), 3)

        var bands: [GapBand] = []
        var runStart: Int? = nil
        var runInkSum: Double = 0

        for y in yStart..<yEnd {
            let base = y * imgW
            var inkCount = 0
            var curWhite = 0
            var maxWhite = 0
            var inkSegments = 0
            var inInk = false
            for x in xStart..<xEnd {
                if ink[base + x] != 0 {
                    inkCount += 1
                    if !inInk {
                        inkSegments += 1
                        inInk = true
                    }
                    if curWhite > maxWhite { maxWhite = curWhite }
                    curWhite = 0
                } else {
                    inInk = false
                    curWhite += 1
                }
            }
            if curWhite > maxWhite { maxWhite = curWhite }

            let inkRatio = Double(inkCount) / Double(rw)
            let whiteRunRatio = Double(maxWhite) / Double(rw)
            // Accept clean gutters (<= 4.5% ink) OR bridged gutters (e.g. 1-3 speech bubbles/arms crossing <= 22% of gutter).
            let isGutterRow = (inkRatio <= 0.045) || (inkRatio <= 0.22 && whiteRunRatio >= 0.30 && inkSegments <= 3)

            if isGutterRow {
                if runStart == nil {
                    runStart = y
                    runInkSum = 0
                }
                runInkSum += inkRatio
            } else if let start = runStart {
                let len = y - start
                if len >= minGutter,
                   start - yStart >= minSide,
                   yEnd - y >= minSide,
                   !hasContinuousVerticalFrameEdges(
                    in: rect, bandStart: start, bandEnd: y, edgeMargin: edgeMargin, ink: ink, imgW: imgW
                   ) {
                    bands.append(GapBand(start: start, end: y, avgInkRatio: runInkSum / Double(len)))
                }
                runStart = nil
                runInkSum = 0
            }
        }
        return bands
    }

    private static func findVerticalGutterBands(
        in rect: IntRect,
        ink: [UInt8],
        imgW: Int,
        minGutter: Int,
        minSide: Int
    ) -> [GapBand] {
        guard rect.w >= minSide * 2 + minGutter else { return [] }
        let xStart = rect.x
        let xEnd = rect.x2
        let yStart = rect.y
        let yEnd = rect.y2
        let rh = max(rect.h, 1)
        let edgeMargin = max(Int(Double(rh) * 0.045), 3)

        var bands: [GapBand] = []
        var runStart: Int? = nil
        var runInkSum: Double = 0

        for x in xStart..<xEnd {
            var inkCount = 0
            var curWhite = 0
            var maxWhite = 0
            var inkSegments = 0
            var inInk = false
            for y in yStart..<yEnd {
                if ink[y * imgW + x] != 0 {
                    inkCount += 1
                    if !inInk {
                        inkSegments += 1
                        inInk = true
                    }
                    if curWhite > maxWhite { maxWhite = curWhite }
                    curWhite = 0
                } else {
                    inInk = false
                    curWhite += 1
                }
            }
            if curWhite > maxWhite { maxWhite = curWhite }

            let inkRatio = Double(inkCount) / Double(rh)
            let whiteRunRatio = Double(maxWhite) / Double(rh)
            let isGutterCol = (inkRatio <= 0.045) || (inkRatio <= 0.22 && whiteRunRatio >= 0.30 && inkSegments <= 3)

            if isGutterCol {
                if runStart == nil {
                    runStart = x
                    runInkSum = 0
                }
                runInkSum += inkRatio
            } else if let start = runStart {
                let len = x - start
                if len >= minGutter,
                   start - xStart >= minSide,
                   xEnd - x >= minSide,
                   !hasContinuousHorizontalFrameEdges(
                    in: rect, bandStart: start, bandEnd: x, edgeMargin: edgeMargin, ink: ink, imgW: imgW
                   ) {
                    bands.append(GapBand(start: start, end: x, avgInkRatio: runInkSum / Double(len)))
                }
                runStart = nil
                runInkSum = 0
            }
        }
        return bands
    }

    /// Returns `true` if BOTH left and right outer edges of `rect` carry continuous vertical ink lines
    /// throughout `[bandStart, bandEnd)` — meaning this horizontal white band is inside a closed panel frame
    /// (e.g. white sky or empty speech area) rather than a gutter between two panels.
    private static func hasContinuousVerticalFrameEdges(
        in rect: IntRect,
        bandStart: Int,
        bandEnd: Int,
        edgeMargin: Int,
        ink: [UInt8],
        imgW: Int
    ) -> Bool {
        let len = bandEnd - bandStart
        guard len > 0 else { return false }
        let leftEnd = min(rect.x + edgeMargin, rect.x2)
        let rightStart = max(rect.x2 - edgeMargin, rect.x)

        var leftHits = 0
        var rightHits = 0
        for y in bandStart..<bandEnd {
            let base = y * imgW
            var hasL = false
            for x in rect.x..<leftEnd where ink[base + x] != 0 { hasL = true; break }
            var hasR = false
            for x in rightStart..<rect.x2 where ink[base + x] != 0 { hasR = true; break }
            if hasL { leftHits += 1 }
            if hasR { rightHits += 1 }
        }
        let minHits = Int(Double(len) * 0.78)
        return leftHits >= max(minHits, 1) && rightHits >= max(minHits, 1)
    }

    /// Symmetric closed-frame guard for vertical white bands inside a wide panel.
    private static func hasContinuousHorizontalFrameEdges(
        in rect: IntRect,
        bandStart: Int,
        bandEnd: Int,
        edgeMargin: Int,
        ink: [UInt8],
        imgW: Int
    ) -> Bool {
        let len = bandEnd - bandStart
        guard len > 0 else { return false }
        let topEnd = min(rect.y + edgeMargin, rect.y2)
        let bottomStart = max(rect.y2 - edgeMargin, rect.y)

        var topHits = 0
        var bottomHits = 0
        for x in bandStart..<bandEnd {
            var hasT = false
            for y in rect.y..<topEnd where ink[y * imgW + x] != 0 { hasT = true; break }
            var hasB = false
            for y in bottomStart..<rect.y2 where ink[y * imgW + x] != 0 { hasB = true; break }
            if hasT { topHits += 1 }
            if hasB { bottomHits += 1 }
        }
        let minHits = Int(Double(len) * 0.78)
        return topHits >= max(minHits, 1) && bottomHits >= max(minHits, 1)
    }

    private static func sliceHorizontally(_ rect: IntRect, bands: [GapBand], minHeight: Int) -> [IntRect] {
        var result: [IntRect] = []
        var cursorY = rect.y
        let endY = rect.y2

        for band in bands {
            let h = band.start - cursorY
            if h >= minHeight {
                result.append(IntRect(x: rect.x, y: cursorY, w: rect.w, h: h))
                cursorY = band.end
            }
        }
        let tailH = endY - cursorY
        if tailH >= minHeight {
            result.append(IntRect(x: rect.x, y: cursorY, w: rect.w, h: tailH))
        } else if !result.isEmpty, let last = result.popLast() {
            result.append(IntRect(x: last.x, y: last.y, w: last.w, h: endY - last.y))
        }
        return result
    }

    private static func sliceVertically(_ rect: IntRect, bands: [GapBand], minWidth: Int) -> [IntRect] {
        var result: [IntRect] = []
        var cursorX = rect.x
        let endX = rect.x2

        for band in bands {
            let w = band.start - cursorX
            if w >= minWidth {
                result.append(IntRect(x: cursorX, y: rect.y, w: w, h: rect.h))
                cursorX = band.end
            }
        }
        let tailW = endX - cursorX
        if tailW >= minWidth {
            result.append(IntRect(x: cursorX, y: rect.y, w: tailW, h: rect.h))
        } else if !result.isEmpty, let last = result.popLast() {
            result.append(IntRect(x: last.x, y: last.y, w: endX - last.x, h: last.h))
        }
        return result
    }

    // MARK: - Stage 2: Connected Components for Slanted / Non-Guillotine Panels

    private static func extractConnectedPanels(
        in rect: IntRect,
        ink: [UInt8],
        imgW: Int,
        imgH: Int,
        minPanelW: Int,
        minPanelH: Int,
        contentArea: Double
    ) -> [IntRect] {
        let rw = rect.w
        let rh = rect.h
        guard rw > 0, rh > 0 else { return [] }

        var visited = [UInt8](repeating: 0, count: rw * rh)
        var stack: [Int] = []
        stack.reserveCapacity(1024)

        var candidates: [IntRect] = []
        let minComponentArea = max(contentArea * 0.032, Double(minPanelW * minPanelH))

        for ly in 0..<rh {
            let gy = rect.y + ly
            let gRow = gy * imgW
            let lRow = ly * rw
            for lx in 0..<rw {
                let lIdx = lRow + lx
                if visited[lIdx] != 0 || ink[gRow + rect.x + lx] == 0 {
                    continue
                }

                visited[lIdx] = 1
                stack.removeAll(keepingCapacity: true)
                stack.append(lIdx)

                var minX = lx
                var maxX = lx
                var minY = ly
                var maxY = ly
                var pixelCount = 0

                while let cur = stack.popLast() {
                    pixelCount += 1
                    let cy = cur / rw
                    let cx = cur - cy * rw
                    if cx < minX { minX = cx }
                    if cx > maxX { maxX = cx }
                    if cy < minY { minY = cy }
                    if cy > maxY { maxY = cy }

                    // 4-connected neighbors preserve diagonal white gutters cleanly.
                    if cx > 0 {
                        let n = cur - 1
                        if visited[n] == 0 && ink[(rect.y + cy) * imgW + (rect.x + cx - 1)] != 0 {
                            visited[n] = 1
                            stack.append(n)
                        }
                    }
                    if cx + 1 < rw {
                        let n = cur + 1
                        if visited[n] == 0 && ink[(rect.y + cy) * imgW + (rect.x + cx + 1)] != 0 {
                            visited[n] = 1
                            stack.append(n)
                        }
                    }
                    if cy > 0 {
                        let n = cur - rw
                        if visited[n] == 0 && ink[(rect.y + cy - 1) * imgW + (rect.x + cx)] != 0 {
                            visited[n] = 1
                            stack.append(n)
                        }
                    }
                    if cy + 1 < rh {
                        let n = cur + rw
                        if visited[n] == 0 && ink[(rect.y + cy + 1) * imgW + (rect.x + cx)] != 0 {
                            visited[n] = 1
                            stack.append(n)
                        }
                    }
                }

                let bw = maxX - minX + 1
                let bh = maxY - minY + 1
                let bboxArea = Double(bw * bh)
                // Require real panel dimensions and non-trivial ink mass.
                if bw >= minPanelW && bh >= minPanelH && bboxArea >= minComponentArea && pixelCount >= 80 {
                    candidates.append(IntRect(x: rect.x + minX, y: rect.y + minY, w: bw, h: bh))
                }
            }
        }

        // Remove boxes strictly contained inside a larger panel box (e.g. speech bubbles inside a framed panel).
        let merged = mergeOverlappingBoxes(candidates)
        // Only accept CCL split if it produced >= 2 distinct panels that together cover a meaningful share of the cell.
        guard merged.count >= 2 else { return [] }
        let coveredSum = merged.reduce(0) { $0 + $1.area }
        guard Double(coveredSum) >= Double(rect.area) * 0.45 else { return [] }
        return merged
    }

    // MARK: - Stage 3: Overlap Merging

    private static func mergeOverlappingBoxes(_ boxes: [IntRect]) -> [IntRect] {
        guard boxes.count > 1 else { return boxes }
        var current = boxes.sorted { $0.area > $1.area }
        var didMerge = true

        while didMerge {
            didMerge = false
            var next: [IntRect] = []
            var consumed = [Bool](repeating: false, count: current.count)

            for i in 0..<current.count {
                if consumed[i] { continue }
                var a = current[i]
                for j in (i + 1)..<current.count {
                    if consumed[j] { continue }
                    let b = current[j]
                    let ix0 = max(a.x, b.x)
                    let iy0 = max(a.y, b.y)
                    let ix1 = min(a.x2, b.x2)
                    let iy1 = min(a.y2, b.y2)
                    if ix1 > ix0 && iy1 > iy0 {
                        let inter = Double((ix1 - ix0) * (iy1 - iy0))
                        let minArea = Double(max(min(a.area, b.area), 1))
                        // Merge if one box is mostly contained inside the other (>= 62% overlap of smaller box).
                        if inter / minArea >= 0.62 {
                            let ux0 = min(a.x, b.x)
                            let uy0 = min(a.y, b.y)
                            let ux1 = max(a.x2, b.x2)
                            let uy1 = max(a.y2, b.y2)
                            a = IntRect(x: ux0, y: uy0, w: ux1 - ux0, h: uy1 - uy0)
                            consumed[j] = true
                            didMerge = true
                        }
                    }
                }
                next.append(a)
            }
            current = next.sorted { $0.area > $1.area }
        }
        return current
    }

    // MARK: - Stage 4: MAGI DAG Topological Reading-Order Sort

    private struct FRect {
        var x1: Double
        var y1: Double
        var x2: Double
        var y2: Double
        var width: Double { max(x2 - x1, 0) }
        var height: Double { max(y2 - y1, 0) }
        var midX: Double { (x1 + x2) * 0.5 }
        var midY: Double { (y1 + y2) * 0.5 }
    }

    private static func sortPanelsInReadingOrder(
        _ panels: [IntRect],
        isRTL: Bool,
        isLandscapeSpread: Bool,
        pageWidth: Int,
        pageHeight: Int
    ) -> [IntRect] {
        guard panels.count > 1 else { return panels }

        if isLandscapeSpread {
            let mid = Double(pageWidth) * 0.5
            let leftHalf = panels.filter { $0.midX < mid }
            let rightHalf = panels.filter { $0.midX >= mid }
            if !leftHalf.isEmpty && !rightHalf.isEmpty {
                let first = isRTL ? rightHalf : leftHalf
                let second = isRTL ? leftHalf : rightHalf
                return sortPanelsMAGI(first, isRTL: isRTL, pageW: pageWidth, pageH: pageHeight)
                    + sortPanelsMAGI(second, isRTL: isRTL, pageW: pageWidth, pageH: pageHeight)
            }
        }

        return sortPanelsMAGI(panels, isRTL: isRTL, pageW: pageWidth, pageH: pageHeight)
    }

    /// Port of MAGI's (`ragavsachdeva/magi`) directed-graph topological sort for manga panels:
    /// erodes panels by 5%, builds pairwise reading-order edges, breaks any cycles by cutting the
    /// longest-distance edge, and runs Kahn's topological sort with an RTL/LTR tie-breaker.
    private static func sortPanelsMAGI(_ group: [IntRect], isRTL: Bool, pageW: Int, pageH: Int) -> [IntRect] {
        let n = group.count
        guard n > 1 else { return group }

        let pw = Double(max(pageW, 1))
        let ph = Double(max(pageH, 1))

        // Normalize into [0, 1] RTL space (for LTR, mirror X so the exact same RTL rules apply).
        let rawRects: [FRect] = group.map { b in
            let nx1 = Double(b.x) / pw
            let ny1 = Double(b.y) / ph
            let nx2 = Double(b.x2) / pw
            let ny2 = Double(b.y2) / ph
            if isRTL {
                return FRect(x1: nx1, y1: ny1, x2: nx2, y2: ny2)
            } else {
                return FRect(x1: 1.0 - nx2, y1: ny1, x2: 1.0 - nx1, y2: ny2)
            }
        }

        let rects = rawRects.map { erodeRect($0, fraction: 0.05) }

        // Directed adjacency map: adj[u][v] = Euclidean center distance weight.
        var adj: [[Int: Double]] = Array(repeating: [:], count: n)

        for i in 0..<n {
            for j in (i + 1)..<n {
                let dist = centerDistance(rects[i], rects[j])
                if let dir = magiDirectedEdge(rects[i], rects[j]) {
                    if dir > 0 {
                        adj[i][j] = dist
                    } else {
                        adj[j][i] = dist
                    }
                }
            }
        }

        // Break any directed cycles by removing the longest-distance edge in each cycle (MAGI rule).
        var safety = 0
        while safety < n * n, let cycle = findDirectedCycle(adj: adj) {
            safety += 1
            var worstU = cycle[0]
            var worstV = cycle[1 % cycle.count]
            var worstWeight = -1.0
            for k in 0..<cycle.count {
                let u = cycle[k]
                let v = cycle[(k + 1) % cycle.count]
                let w = adj[u][v] ?? 0
                if w > worstWeight {
                    worstWeight = w
                    worstU = u
                    worstV = v
                }
            }
            adj[worstU].removeValue(forKey: worstV)
        }

        // Kahn's topological sort with deterministic top-to-bottom, right-to-left tie-breaker.
        var inDegree = Array(repeating: 0, count: n)
        for u in 0..<n {
            for v in adj[u].keys {
                inDegree[v] += 1
            }
        }

        var ready = (0..<n).filter { inDegree[$0] == 0 }
        var orderedIndices: [Int] = []
        orderedIndices.reserveCapacity(n)

        let compareReady: (Int, Int) -> Bool = { a, b in
            let ra = rects[a]
            let rb = rects[b]
            if abs(ra.midY - rb.midY) > 0.04 {
                return ra.midY < rb.midY
            }
            return ra.midX > rb.midX
        }

        while !ready.isEmpty {
            ready.sort(by: compareReady)
            let u = ready.removeFirst()
            orderedIndices.append(u)
            for v in adj[u].keys {
                inDegree[v] -= 1
                if inDegree[v] == 0 {
                    ready.append(v)
                }
            }
        }

        if orderedIndices.count < n {
            let seen = Set(orderedIndices)
            let remaining = (0..<n).filter { !seen.contains($0) }.sorted(by: compareReady)
            orderedIndices.append(contentsOf: remaining)
        }

        return orderedIndices.map { group[$0] }
    }

    private static func erodeRect(_ r: FRect, fraction: Double) -> FRect {
        let dx = r.width * fraction
        let dy = r.height * fraction
        let x1 = r.x1 + dx
        let x2 = r.x2 - dx
        let y1 = r.y1 + dy
        let y2 = r.y2 - dy
        if x1 >= x2 || y1 >= y2 {
            return FRect(x1: r.midX - 0.001, y1: r.midY - 0.001, x2: r.midX + 0.001, y2: r.midY + 0.001)
        }
        return FRect(x1: x1, y1: y1, x2: x2, y2: y2)
    }

    private static func centerDistance(_ a: FRect, _ b: FRect) -> Double {
        let dx = a.midX - b.midX
        let dy = a.midY - b.midY
        return (dx * dx + dy * dy).squareRoot()
    }

    private static func rectsIntersect(_ a: FRect, _ b: FRect) -> Bool {
        a.x1 < b.x2 && a.x2 > b.x1 && a.y1 < b.y2 && a.y2 > b.y1
    }

    /// Returns `+1` for edge `a -> b`, `-1` for edge `b -> a`, or `nil` if ambiguous.
    /// Operates in RTL coordinates (top-to-bottom, right-to-left).
    private static func magiDirectedEdge(_ rectA: FRect, _ rectB: FRect) -> Int? {
        var a = rectA
        var b = rectB
        var shrinks = 0
        while rectsIntersect(a, b) && shrinks < 6 {
            a = erodeRect(a, fraction: 0.12)
            b = erodeRect(b, fraction: 0.12)
            shrinks += 1
        }

        let aAboveB = a.y2 <= b.y1
        let bAboveA = b.y2 <= a.y1
        let aLeftOfB = a.x2 <= b.x1
        let bLeftOfA = b.x2 <= a.x1 // i.e. A is strictly right of B

        // MAGI core pairwise ordering rules (RTL):
        if aAboveB && !aLeftOfB { return 1 }
        if bAboveA && !bLeftOfA { return -1 }
        if bLeftOfA && !bAboveA { return 1 }
        if aLeftOfB && !aAboveB { return -1 }

        // Diagonal / overlapping fallback: prefer top-to-bottom unless strongly offset right-to-left.
        if abs(a.midY - b.midY) > 0.05 {
            return a.midY < b.midY ? 1 : -1
        }
        return a.midX >= b.midX ? 1 : -1
    }

    private static func findDirectedCycle(adj: [[Int: Double]]) -> [Int]? {
        let n = adj.count
        var state = Array(repeating: 0, count: n) // 0=unvisited, 1=visiting, 2=done
        var stack: [Int] = []

        func dfs(_ u: Int) -> [Int]? {
            state[u] = 1
            stack.append(u)
            for v in adj[u].keys {
                if state[v] == 1 {
                    if let idx = stack.firstIndex(of: v) {
                        return Array(stack[idx...])
                    }
                } else if state[v] == 0 {
                    if let cycle = dfs(v) {
                        return cycle
                    }
                }
            }
            stack.removeLast()
            state[u] = 2
            return nil
        }

        for i in 0..<n where state[i] == 0 {
            if let cycle = dfs(i) {
                return cycle
            }
        }
        return nil
    }

    /// Post-processes normalized top-left `CGRect` detections from CoreML (filters tiny noise, sorts in RTL/LTR reading order, adds gentle visual padding).
    fileprivate static func postProcessAndSortNormalizedBoxes(
        _ rawBoxes: [CGRect],
        imageWidth: Int,
        imageHeight: Int,
        isRTL: Bool
    ) -> [CGRect] {
        let fullPage = [CGRect(x: 0, y: 0, width: 1, height: 1)]
        let filtered = rawBoxes.filter { box in
            box.width >= 0.055 && box.height >= 0.055 && (box.width * box.height) >= 0.012
        }
        guard filtered.count >= 2 else { return fullPage }

        let gridW = 1000
        let gridH = max(Int((1000.0 * Double(imageHeight) / Double(max(imageWidth, 1))).rounded()), 200)
        let intBoxes: [IntRect] = filtered.map { r in
            let x0 = max(0, min(gridW - 1, Int((r.minX * Double(gridW)).rounded())))
            let y0 = max(0, min(gridH - 1, Int((r.minY * Double(gridH)).rounded())))
            let x1 = max(x0 + 1, min(gridW, Int((r.maxX * Double(gridW)).rounded())))
            let y1 = max(y0 + 1, min(gridH, Int((r.maxY * Double(gridH)).rounded())))
            return IntRect(x: x0, y: y0, w: x1 - x0, h: y1 - y0)
        }

        let isLandscapeSpread = Double(imageWidth) / Double(max(imageHeight, 1)) > 1.15
        let ordered = sortPanelsInReadingOrder(
            intBoxes,
            isRTL: isRTL,
            isLandscapeSpread: isLandscapeSpread,
            pageWidth: gridW,
            pageHeight: gridH
        )

        let pad: CGFloat = 0.008
        return ordered.map { b in
            let x0 = max(0.0, CGFloat(b.x) / CGFloat(gridW) - pad)
            let y0 = max(0.0, CGFloat(b.y) / CGFloat(gridH) - pad)
            let x1 = min(1.0, CGFloat(b.x2) / CGFloat(gridW) + pad)
            let y1 = min(1.0, CGFloat(b.y2) / CGFloat(gridH) + pad)
            return CGRect(x: x0, y: y0, width: max(x1 - x0, 0.04), height: max(y1 - y0, 0.04))
        }
    }
}

// MARK: - Native CoreML + Vision Panel Engine (RF-DETR Manga109 & YOLO)

private final class CoreMLPanelEngine: @unchecked Sendable {
    static let shared = CoreMLPanelEngine()

    private let lock = NSLock()
    private var loadAttempted = false
    private var vnModel: VNCoreMLModel?
    private var inputDimension: CGFloat = 576

    var isAvailable: Bool {
        ensureLoaded() != nil
    }

    private func modelCacheDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("LanArk", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    private func locateModelURL() -> URL? {
        let fm = FileManager.default
        let cacheDir = modelCacheDirectory()
        // Prioritize Manga109 RF-DETR over generic Western-comic YOLO models.
        let modelStems = [
            "MangaPanelRFDETR",
            "manga-panel-rfdetr-med-576-fp16",
            "ComicPanelDetector",
        ]
        var candidates: [URL?] = []
        for stem in modelStems {
            candidates.append(Bundle.main.url(forResource: stem, withExtension: "mlmodelc"))
            candidates.append(Bundle.main.url(forResource: stem, withExtension: "mlpackage"))
            candidates.append(cacheDir.appendingPathComponent("\(stem).mlmodelc"))
            candidates.append(cacheDir.appendingPathComponent("\(stem).mlpackage"))
        }
        for case let url? in candidates where fm.fileExists(atPath: url.path) {
            return url
        }
        return nil
    }

    private func ensureLoaded() -> VNCoreMLModel? {
        lock.lock()
        defer { lock.unlock() }
        if loadAttempted { return vnModel }
        loadAttempted = true

        guard let sourceURL = locateModelURL() else {
            return nil
        }

        do {
            let compiledURL: URL
            if sourceURL.pathExtension == "mlmodelc" {
                compiledURL = sourceURL
            } else {
                let fm = FileManager.default
                let cacheDir = modelCacheDirectory()
                try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                let stem = sourceURL.deletingPathExtension().lastPathComponent
                let cachedCompiled = cacheDir.appendingPathComponent("\(stem).mlmodelc")

                var needsCompile = !fm.fileExists(atPath: cachedCompiled.path)
                if !needsCompile,
                   let srcMod = (try? fm.attributesOfItem(atPath: sourceURL.path)[.modificationDate]) as? Date,
                   let dstMod = (try? fm.attributesOfItem(atPath: cachedCompiled.path)[.modificationDate]) as? Date,
                   srcMod > dstMod {
                    needsCompile = true
                }

                if needsCompile {
                    let tempCompiled = try MLModel.compileModel(at: sourceURL)
                    if fm.fileExists(atPath: cachedCompiled.path) {
                        try? fm.removeItem(at: cachedCompiled)
                    }
                    try fm.copyItem(at: tempCompiled, to: cachedCompiled)
                    try? fm.removeItem(at: tempCompiled)
                }
                compiledURL = cachedCompiled
            }

            let config = MLModelConfiguration()
            config.computeUnits = .all
            let mlModel = try MLModel(contentsOf: compiledURL, configuration: config)

            if let firstImageInput = mlModel.modelDescription.inputDescriptionsByName.values.first(where: { $0.type == .image }),
               let constraint = firstImageInput.imageConstraint {
                inputDimension = CGFloat(max(constraint.pixelsWide, constraint.pixelsHigh, 320))
            }

            vnModel = try VNCoreMLModel(for: mlModel)
            NSLog("[LanArk] Loaded CoreML panel model: %@", sourceURL.lastPathComponent)
            return vnModel
        } catch {
            NSLog("[LanArk] CoreML panel model load failed: %@", error.localizedDescription)
            vnModel = nil
            return nil
        }
    }

    /// Runs CoreML detection (RF-DETR or YOLO) and returns normalized top-left `CGRect`s (`0...1`), or `nil` if no CoreML model is loaded.
    func detectNormalizedBoxes(in cgImage: CGImage) -> [CGRect]? {
        guard let model = ensureLoaded() else { return nil }

        let request = VNCoreMLRequest(model: model)
        // RF-DETR Manga109 expects whole-page direct stretch to 576x576 RGB (no letterbox).
        request.imageCropAndScaleOption = .scaleFill

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            NSLog("[LanArk] CoreML panel inference failed: %@", error.localizedDescription)
            return nil
        }

        guard let results = request.results, !results.isEmpty else {
            return []
        }

        // Path A: CoreML model exported with built-in NMS (`VNRecognizedObjectObservation`).
        if let objectObservations = results as? [VNRecognizedObjectObservation] {
            var scored: [(CGRect, Float)] = []
            scored.reserveCapacity(objectObservations.count)
            for obs in objectObservations where obs.confidence >= 0.28 {
                let bb = obs.boundingBox
                // Vision uses bottom-left origin; convert to SwiftUI top-left origin.
                let rect = CGRect(
                    x: max(0, min(1, bb.minX)),
                    y: max(0, min(1, 1.0 - bb.maxY)),
                    width: max(0, min(1, bb.width)),
                    height: max(0, min(1, bb.height))
                )
                scored.append((rect, obs.confidence))
            }
            return applyGreedyNMS(scored, iouThreshold: 0.62)
        }

        let multiArrays: [MLMultiArray] = results.compactMap {
            ($0 as? VNCoreMLFeatureValueObservation)?.featureValue.multiArrayValue
        }

        // Path B: RF-DETR dual-tensor output (`dets: [1, 300, 4]`, `labels: [1, 300, 5]`), matched by shape.
        if multiArrays.count >= 2,
           let rfdetrBoxes = decodeRFDETRTensors(multiArrays, inputDim: inputDimension) {
            return rfdetrBoxes
        }

        // Path C: Single raw YOLO tensor output (`[1, 4+C, N]` or `[1, N, 4+C]`) fallback.
        if let firstArray = multiArrays.first {
            return decodeRawYOLOTensor(firstArray, inputDim: inputDimension)
        }

        return []
    }

    /// Decodes `forkger/manga-panel-rfdetr` outputs:
    /// - `dets`: `[1, 300, 4]` normalized `(cx, cy, w, h)`
    /// - `labels`: `[1, 300, 5]` logits with sigmoid, class `1 = panel` (2 = text, 3 = body)
    private func decodeRFDETRTensors(_ arrays: [MLMultiArray], inputDim: CGFloat) -> [CGRect]? {
        var detsArray: MLMultiArray?
        var labelsArray: MLMultiArray?

        for arr in arrays {
            let shape = arr.shape.map { $0.intValue }
            guard shape.count >= 2 else { continue }
            let queries = shape[shape.count - 2]
            let feat = shape[shape.count - 1]
            if queries >= 50 && feat == 4 && detsArray == nil {
                detsArray = arr
            } else if queries >= 50 && feat >= 2 && feat != 4 && labelsArray == nil {
                labelsArray = arr
            }
        }

        guard let dets = detsArray, let labels = labelsArray else {
            return nil
        }

        let dShape = dets.shape.map { $0.intValue }
        let lShape = labels.shape.map { $0.intValue }
        let numQueries = min(dShape[dShape.count - 2], lShape[lShape.count - 2])
        let numClasses = lShape[lShape.count - 1]
        guard numQueries > 0, numClasses >= 2 else { return [] }

        let panelClassIdx = numClasses >= 5 ? 1 : 0

        let dStrides = dets.strides.map { $0.intValue }
        let dStrideQ = dStrides[dShape.count - 2]
        let dStrideF = dStrides[dShape.count - 1]

        let lStrides = labels.strides.map { $0.intValue }
        let lStrideQ = lStrides[lShape.count - 2]
        let lStrideF = lStrides[lShape.count - 1]

        @inline(__always)
        func read(_ array: MLMultiArray, offset: Int) -> Float {
            switch array.dataType {
            case .float16:
                return Float(array.dataPointer.assumingMemoryBound(to: Float16.self)[offset])
            case .float32:
                return array.dataPointer.assumingMemoryBound(to: Float.self)[offset]
            default:
                return array[offset].floatValue
            }
        }

        func extract(threshold: Float) -> [(CGRect, Float)] {
            var out: [(CGRect, Float)] = []
            for q in 0..<numQueries {
                let logit = read(labels, offset: q * lStrideQ + panelClassIdx * lStrideF)
                let score = 1.0 / (1.0 + exp(-logit))
                guard score >= threshold else { continue }

                var cx = CGFloat(read(dets, offset: q * dStrideQ + 0 * dStrideF))
                var cy = CGFloat(read(dets, offset: q * dStrideQ + 1 * dStrideF))
                var bw = CGFloat(read(dets, offset: q * dStrideQ + 2 * dStrideF))
                var bh = CGFloat(read(dets, offset: q * dStrideQ + 3 * dStrideF))

                if max(cx, cy, bw, bh) > 2.0 {
                    cx /= inputDim
                    cy /= inputDim
                    bw /= inputDim
                    bh /= inputDim
                }

                let x0 = max(0, min(1, cx - bw * 0.5))
                let y0 = max(0, min(1, cy - bh * 0.5))
                let x1 = max(x0, min(1, cx + bw * 0.5))
                let y1 = max(y0, min(1, cy + bh * 0.5))
                out.append((CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0), score))
            }
            return out
        }

        var scored = extract(threshold: 0.42)
        if scored.count < 2 {
            scored = extract(threshold: 0.28)
        }
        return applyGreedyNMS(scored, iouThreshold: 0.60)
    }

    private func decodeRawYOLOTensor(_ array: MLMultiArray, inputDim: CGFloat) -> [CGRect] {
        let shape = array.shape.map { $0.intValue }
        guard shape.count >= 2 else { return [] }

        let d1: Int
        let d2: Int
        if shape.count == 3 {
            d1 = shape[1]
            d2 = shape[2]
        } else {
            d1 = shape[0]
            d2 = shape[1]
        }

        // Ultralytics YOLOv8/v11/v12 default is [1, 4+C, N] where d1 < d2 (e.g. 5 x 8400).
        let channelFirst = d1 < d2
        let channels = channelFirst ? d1 : d2
        let numBoxes = channelFirst ? d2 : d1
        guard channels >= 5, numBoxes > 0 else { return [] }

        let strides = array.strides.map { $0.intValue }
        let strideC = channelFirst ? strides[shape.count - 2] : strides[shape.count - 1]
        let strideN = channelFirst ? strides[shape.count - 1] : strides[shape.count - 2]

        var scored: [(CGRect, Float)] = []
        let isFloat32 = (array.dataType == .float32)
        let isFloat16 = (array.dataType == .float16)

        func readVal(_ offset: Int) -> Float {
            if isFloat32 {
                return array.dataPointer.assumingMemoryBound(to: Float.self)[offset]
            } else if isFloat16 {
                return Float(array.dataPointer.assumingMemoryBound(to: Float16.self)[offset])
            } else {
                return array[offset].floatValue
            }
        }

        for i in 0..<numBoxes {
            var bestConf: Float = 0
            for c in 4..<channels {
                let v = readVal(c * strideC + i * strideN)
                if v > bestConf { bestConf = v }
            }
            guard bestConf >= 0.30 else { continue }

            var cx = CGFloat(readVal(0 * strideC + i * strideN))
            var cy = CGFloat(readVal(1 * strideC + i * strideN))
            var bw = CGFloat(readVal(2 * strideC + i * strideN))
            var bh = CGFloat(readVal(3 * strideC + i * strideN))

            // Normalize if coordinates are in pixel space (0...inputDim).
            if max(cx, cy, bw, bh) > 2.0 {
                cx /= inputDim
                cy /= inputDim
                bw /= inputDim
                bh /= inputDim
            }

            let x0 = max(0, min(1, cx - bw * 0.5))
            let y0 = max(0, min(1, cy - bh * 0.5))
            let x1 = max(x0, min(1, cx + bw * 0.5))
            let y1 = max(y0, min(1, cy + bh * 0.5))
            scored.append((CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0), bestConf))
        }

        return applyGreedyNMS(scored, iouThreshold: 0.55)
    }

    private func applyGreedyNMS(_ items: [(CGRect, Float)], iouThreshold: CGFloat) -> [CGRect] {
        let sorted = items.sorted { $0.1 > $1.1 }
        var kept: [CGRect] = []
        for (box, _) in sorted {
            let isDup = kept.contains { existing in
                let inter = existing.intersection(box)
                guard !inter.isNull, inter.width > 0, inter.height > 0 else { return false }
                let interArea = inter.width * inter.height
                let unionArea = (existing.width * existing.height) + (box.width * box.height) - interArea
                guard unionArea > 0 else { return false }
                return (interArea / unionArea) >= iouThreshold
            }
            if !isDup {
                kept.append(box)
            }
        }
        return kept
    }
}

/// Thread-safe in-memory cache of detected panels per `(archiveId, pageNumber, isRTL)`.
actor MangaPanelCache {
    static let shared = MangaPanelCache()

    private var entries: [String: [CGRect]] = [:]
    private var order: [String] = []
    private let maxEntries = 120

    private func cacheKey(archiveId: String, pageNumber: Int, isRTL: Bool) -> String {
        "\(archiveId)#\(pageNumber)#\(isRTL ? "rtl" : "ltr")"
    }

    func panels(for image: NSImage, archiveId: String, pageNumber: Int, isRTL: Bool) async -> [CGRect] {
        let key = cacheKey(archiveId: archiveId, pageNumber: pageNumber, isRTL: isRTL)
        if let cached = entries[key] {
            return cached
        }
        let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let detected: [CGRect]
        if let cgImage {
            detected = await Task.detached(priority: .userInitiated) {
                MangaPanelDetector.detectPanels(in: cgImage, isRTL: isRTL)
            }.value
        } else {
            detected = [CGRect(x: 0, y: 0, width: 1, height: 1)]
        }

        entries[key] = detected
        order.append(key)
        if order.count > maxEntries {
            let evicted = order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        return detected
    }

    func clear(for archiveId: String) {
        let prefix = "\(archiveId)#"
        entries = entries.filter { !$0.key.hasPrefix(prefix) }
        order.removeAll { $0.hasPrefix(prefix) }
    }
}

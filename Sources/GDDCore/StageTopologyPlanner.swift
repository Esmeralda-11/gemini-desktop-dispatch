import Foundation

public enum StageTopologyPlanner {
    public static let safeWindowInset: Double = 24.0
    private static let headlessMarkers = [
        "headless", "dummy", "placeholder", "offline", "unplugged", "virtual framebuffer", "none",
    ]
    private static let virtualMarkers = [
        "crisp", "geministage", "gdd virtual stage", "virtual stage", "virtual display", "virtual", "deskpad",
        "fluffydisplay", "betterdisplay virtual",
    ]
    private static func finite(_ v: Double, fallback: Double = 0.0, min minV: Double = 0.0) -> Double {
        v.isFinite ? max(minV, v) : fallback
    }

    private static func alignUp16(_ v: Double) -> Double { ceil(v / 16.0) * 16.0 }
    private static func alignDown16(_ v: Double) -> Double { floor(v / 16.0) * 16.0 }

    private static func effInset(_ wL: Double, _ dL: Double, _ ins: Double) -> Double {
        wL <= dL ? (dL >= wL + ins * 2.0 ? ins : max(0.0, floor((dL - wL) * 0.5))) : 0.0
    }

    public static func isWindowFullyContained(
        _ w: StageRect, within d: StageRect, inset: Double = 0.0, tolerance: Double = 2.0
    ) -> Bool {
        guard w.isValidPositive, d.isValidPositive else { return false }
        let ins = (inset.isFinite && inset > 0) ? inset : 0.0
        let tol = (tolerance.isFinite && tolerance >= 0) ? tolerance : 0.0
        func ok(_ w0: Double, _ w1: Double, _ wL: Double, _ d0: Double, _ d1: Double, _ dL: Double) -> Bool {
            wL <= dL
                ? (w0 >= d0 + effInset(wL, dL, ins) - tol && w1 <= d1 - effInset(wL, dL, ins) + tol)
                : (w0 >= d0 - tol && w0 <= max(d0, d1 - wL) + tol)
        }
        return ok(w.minX, w.maxX, w.width, d.minX, d.maxX, d.width)
            && ok(w.minY, w.maxY, w.height, d.minY, d.maxY, d.height)
    }

    public static func clampWindowOrigin(
        _ windowSize: StageSize, within df: StageRect, preferredOrigin: StagePoint? = nil,
        inset: Double = safeWindowInset
    ) -> StagePoint {
        let w = finite(windowSize.width, fallback: StageDisplayConstants.defaultWindowSize.width, min: 1.0)
        let h = finite(windowSize.height, fallback: StageDisplayConstants.defaultWindowSize.height, min: 1.0)
        guard df.isValidPositive else {
            return (preferredOrigin?.x.isFinite == true && preferredOrigin?.y.isFinite == true)
                ? preferredOrigin! : StagePoint(x: 0, y: 0)
        }
        let ins = (inset.isFinite && inset > 0) ? inset : 0.0
        let ix = effInset(w, df.width, ins)
        let iy = effInset(h, df.height, ins)
        let dx =
            (preferredOrigin?.x.isFinite == true)
            ? preferredOrigin!.x : (df.minX + max(0.0, floor((df.width - w) * 0.5)))
        let dy =
            (preferredOrigin?.y.isFinite == true)
            ? preferredOrigin!.y : (df.minY + max(0.0, floor((df.height - h) * 0.5)))
        return StagePoint(
            x: min(max(dx, df.minX + ix), max(df.minX + ix, df.maxX - ix - w)),
            y: min(max(dy, df.minY + iy), max(df.minY + iy, df.maxY - iy - h)))
    }

    public static func isHeadlessEnvironment(displays: [DisplayInfo]) -> Bool {
        displays.isEmpty || (displays.count == 1 && isHeadlessPlaceholderDisplay(displays[0]))
    }

    public static func isHeadlessPlaceholderDisplay(_ d: DisplayInfo) -> Bool {
        if d.isBuiltin || d.vendorNumber == StageDisplayConstants.gddVendorID
            || d.vendorNumber == StageDisplayConstants.crispVendorID
        {
            return false
        }
        if d.id == 0 || d.frame.width <= 0 || d.frame.height <= 0 || (d.frame.width <= 640 && d.frame.height <= 480) {
            return true
        }
        if let n = d.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !n.isEmpty,
            (headlessMarkers.contains(where: n.contains) || virtualMarkers.contains(where: n.contains))
        {
            return headlessMarkers.contains(where: n.contains)
        }
        return d.vendorNumber == 0 || d.vendorNumber == StageDisplayConstants.unknownEDIDVendorID
            || d.vendorNumber == 0xFFFF_FFFF
    }

    public static func minimumReusableStageSize(windowSize: StageSize) -> StageSize {
        StageSize(
            width: max(StageDisplayConstants.minimumStageSize.width, ceil(finite(windowSize.width) + 64.0)),
            height: max(StageDisplayConstants.minimumStageSize.height, ceil(finite(windowSize.height) + 48.0)))
    }

    public static func computeStageSize(windowSize: StageSize) -> StageSize {
        StageSize(
            width: max(
                StageDisplayConstants.minimumStageSize.width, ceil((finite(windowSize.width) + 160.0) / 16.0) * 16.0),
            height: max(
                StageDisplayConstants.minimumStageSize.height, ceil((finite(windowSize.height) + 120.0) / 16.0) * 16.0))
    }

    /// Computes adaptive 1x non-HiDPI virtual stage width for left/right physical screen attachment:
    /// `min(1600, max(1120, ceil((windowW + 80)/16)*16))`, independent of host display width.
    public static func computeAdaptiveSideStageWidth(windowWidth: Double) -> Double {
        let w = finite(windowWidth, fallback: StageDisplayConstants.defaultWindowSize.width, min: 320.0)
        return min(
            StageDisplayConstants.adaptiveMaxStageWidth,
            max(StageDisplayConstants.adaptiveMinStageWidth, alignUp16(w + 80.0)))
    }

    public static func computeDiagonalStageOrigin(mainFrame: StageRect) -> StagePoint {
        StagePoint(x: mainFrame.maxX, y: mainFrame.maxY)
    }

    public static func computeDiagonalStageOrigin(avoiding displays: [DisplayInfo], fallbackMain: StageRect)
        -> StagePoint
    {
        let valid = displays.map(\.frame).filter { $0.width > 0 && $0.height > 0 }
        return (valid.map(\.maxX).max()).flatMap { mx in valid.map(\.maxY).max().map { StagePoint(x: mx, y: $0) } }
            ?? computeDiagonalStageOrigin(mainFrame: fallbackMain)
    }

    public static func computeParkWindowOrigin(stageFrame: StageRect, windowSize: StageSize) -> StagePoint {
        clampWindowOrigin(windowSize, within: stageFrame, preferredOrigin: nil, inset: safeWindowInset)
    }

    public static func computeRecallWindowOrigin(mainFrame: StageRect, windowSize: StageSize) -> StagePoint {
        let w = finite(windowSize.width, fallback: StageDisplayConstants.defaultWindowSize.width, min: 1.0)
        let h = finite(windowSize.height, fallback: StageDisplayConstants.defaultWindowSize.height, min: 1.0)
        let ins = (mainFrame.height > h + 80.0) ? 38.0 : 0.0
        let uH = max(1.0, mainFrame.height - ins)
        return StagePoint(
            x: mainFrame.minX + max(0.0, floor((mainFrame.width - min(w, mainFrame.width)) * 0.5)),
            y: mainFrame.minY + ins + max(0.0, floor((uH - min(h, uH)) * 0.5)))
    }

    public static func isWindowOffscreen(windowFrame: StageRect, onlineDisplayFrames: [StageRect]) -> Bool {
        !windowFrame.isValidPositive || onlineDisplayFrames.isEmpty
            || !onlineDisplayFrames.contains {
                isWindowFullyContained(windowFrame, within: $0, inset: 0.0, tolerance: 2.0)
            }
    }

    public static func isReusableVirtualStageDisplay(_ d: DisplayInfo) -> Bool {
        !d.isBuiltin
            && (d.vendorNumber == StageDisplayConstants.gddVendorID
                || d.vendorNumber == StageDisplayConstants.crispVendorID
                || (d.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).map {
                    !($0.isEmpty) && virtualMarkers.contains(where: $0.contains)
                } == true)
    }

    public static func findReusableExternalStage(displays: [DisplayInfo], minSize: StageSize) -> DisplayInfo? {
        displays.filter {
            !$0.isMain && !$0.isBuiltin && $0.frame.width >= minSize.width && $0.frame.height >= minSize.height
                && isReusableVirtualStageDisplay($0)
        }
        .sorted { a, b in
            (a.vendorNumber == StageDisplayConstants.gddVendorID)
                != (b.vendorNumber == StageDisplayConstants.gddVendorID)
                ? (a.vendorNumber == StageDisplayConstants.gddVendorID)
                : ((a.frame.width * a.frame.height != b.frame.width * b.frame.height)
                    ? (a.frame.width * a.frame.height > b.frame.width * b.frame.height) : (a.id < b.id))
        }.first
    }

    /// Extracts real physical displays (deduplicating exact-frame mirrored displays, filtering placeholders & virtual stages).
    public static func extractPhysicalDisplays(from displays: [DisplayInfo], excludingIDs: Set<UInt32> = [])
        -> [DisplayInfo]
    {
        let candidates = displays.filter {
            !excludingIDs.contains($0.id) && $0.frame.isValidPositive && !isHeadlessPlaceholderDisplay($0)
                && !isReusableVirtualStageDisplay($0)
        }.sorted { a, b in
            if a.isMain != b.isMain { return a.isMain }
            if a.isBuiltin != b.isBuiltin { return a.isBuiltin }
            return a.id < b.id
        }
        var unique: [DisplayInfo] = []
        for disp in candidates {
            if !unique.contains(where: {
                abs($0.frame.x - disp.frame.x) < 0.5 && abs($0.frame.y - disp.frame.y) < 0.5
                    && abs($0.frame.width - disp.frame.width) < 0.5 && abs($0.frame.height - disp.frame.height) < 0.5
            }) {
                unique.append(disp)
            }
        }
        return unique
    }

    private struct EdgeCandidate {
        let host: DisplayInfo
        let edge: StageAttachedEdge
        let rect: StageRect
        let margins: StageCornerMargins
        let avoidsDock: Bool
    }

    private static func computeSideVerticalPlacement(
        hostFrame: StageRect, edge: StageAttachedEdge, hotCorners: HotCornerConfig
    ) -> (y: Double, height: Double, margins: StageCornerMargins)? {
        let hostH = hostFrame.height
        guard hostH.isFinite && hostH > 0 else { return nil }
        let stageH: Double
        let y: Double
        if hostH >= 1100.0 {
            stageH = min(StageDisplayConstants.adaptiveMaxStageHeight, alignDown16(hostH - 224.0))
            y = hostFrame.minY + floor((hostH - stageH) * 0.5)
        } else if hostH >= 1060.0 {
            stageH = alignDown16(hostH - 208.0)
            y = hostFrame.minY + floor((hostH - stageH) * 0.5)
        } else if hostH >= 960.0 {
            stageH = alignDown16(hostH - 160.0)
            y = hostFrame.minY + floor((hostH - stageH) * 0.5)
        } else if hostH >= 860.0 {
            stageH = alignDown16(hostH - 128.0)
            y = hostFrame.minY + floor((hostH - stageH) * 0.5)
        } else if hostH >= 800.0 {
            stageH = alignDown16(hostH - 80.0)
            y = hostFrame.minY + floor((hostH - stageH) * 0.5)
        } else {
            // Tier 1 (< 800pt, e.g. 1366x768 or 1024x640): If at least one hot corner on the attached side is disabled,
            // preserve the enabled corner (>= 40pt physical wall) and extend past the disabled corner to reach 720pt.
            let (topEnabled, bottomEnabled) =
                (edge == .left)
                ? (hotCorners.topLeft, hotCorners.bottomLeft) : (hotCorners.topRight, hotCorners.bottomRight)
            guard hostH >= 120.0, !topEnabled || !bottomEnabled else { return nil }
            stageH = StageDisplayConstants.adaptiveMinStageHeight
            if !bottomEnabled {
                y = hostFrame.minY + 40.0
            } else {
                y = hostFrame.maxY - 40.0 - stageH
            }
        }
        guard stageH >= StageDisplayConstants.adaptiveMinStageHeight else { return nil }
        let seamOverlap = min(hostFrame.maxY, y + stageH) - max(hostFrame.minY, y)
        guard seamOverlap >= 64.0 else { return nil }
        let topM = max(0.0, y - hostFrame.minY)
        let botM = max(0.0, hostFrame.maxY - (y + stageH))
        return (y, stageH, StageCornerMargins(top: topM, bottom: botM))
    }

    private static func computeTopPlacement(
        hostFrame: StageRect, desiredSideWidth: Double
    ) -> (rect: StageRect, margins: StageCornerMargins)? {
        let hostW = hostFrame.width
        guard hostW.isFinite && hostW > 0 else { return nil }
        let margin = min(80.0, max(40.0, floor(hostW * 0.06)))
        let availW = hostW - margin * 2.0
        let alignedAvailW = alignDown16(availW)
        guard availW >= 800.0, alignedAvailW >= 800.0 else { return nil }
        let stageW = min(alignedAvailW, desiredSideWidth)
        let stageH = StageDisplayConstants.adaptiveMinStageHeight
        let x = hostFrame.minX + floor((hostW - stageW) * 0.5)
        let y = hostFrame.minY - stageH
        let rect = StageRect(x: x, y: y, width: stageW, height: stageH)
        return (
            rect,
            StageCornerMargins(left: max(0.0, x - hostFrame.minX), right: max(0.0, hostFrame.maxX - rect.maxX))
        )
    }

    private static func isEdgeInternallyShared(
        host: DisplayInfo, edge: StageAttachedEdge, allHosts: [DisplayInfo]
    ) -> Bool {
        let hf = host.frame
        for other in allHosts where other.id != host.id {
            let of = other.frame
            switch edge {
            case .right:
                let yOverlap = min(hf.maxY, of.maxY) - max(hf.minY, of.minY)
                if yOverlap > 0.0 && of.minX >= hf.maxX - 2.0 { return true }
                if yOverlap > -16.0 && abs(of.minX - hf.maxX) <= 32.0 { return true }
            case .left:
                let yOverlap = min(hf.maxY, of.maxY) - max(hf.minY, of.minY)
                if yOverlap > 0.0 && of.maxX <= hf.minX + 2.0 { return true }
                if yOverlap > -16.0 && abs(of.maxX - hf.minX) <= 32.0 { return true }
            case .top:
                let xOverlap = min(hf.maxX, of.maxX) - max(hf.minX, of.minX)
                if xOverlap > 0.0 && of.maxY <= hf.minY + 2.0 { return true }
                if xOverlap > -16.0 && abs(of.maxY - hf.minY) <= 32.0 { return true }
            case .diagonalCorner:
                break
            }
        }
        return false
    }

    private static func passesMultiDisplayCollisionAndGap(
        stageRect: StageRect, host: DisplayInfo, obstacles: [DisplayInfo]
    ) -> Bool {
        guard stageRect.isValidPositive else { return false }
        let gap = StageDisplayConstants.secondaryDisplayMinGap
        let padded = StageRect(
            x: stageRect.minX - gap, y: stageRect.minY - gap, width: stageRect.width + gap * 2.0,
            height: stageRect.height + gap * 2.0)
        for obs in obstacles where obs.frame.isValidPositive {
            if stageRect.intersects(obs.frame) { return false }
            let isMirroredHost =
                abs(obs.frame.x - host.frame.x) < 0.5 && abs(obs.frame.y - host.frame.y) < 0.5
                && abs(obs.frame.width - host.frame.width) < 0.5 && abs(obs.frame.height - host.frame.height) < 0.5
            if obs.id != host.id && !isMirroredHost && padded.intersects(obs.frame) { return false }
        }
        return true
    }

    public static func inferAttachedEdge(
        stageFrame: StageRect, hostFrames: [StageRect]
    ) -> (edge: StageAttachedEdge, hostFrame: StageRect, margins: StageCornerMargins)? {
        guard stageFrame.isValidPositive else { return nil }
        for hf in hostFrames where hf.isValidPositive {
            let yOverlap = min(hf.maxY, stageFrame.maxY) - max(hf.minY, stageFrame.minY)
            if yOverlap > 0 && abs(stageFrame.minX - hf.maxX) <= 2.0 {
                return (
                    .right, hf,
                    StageCornerMargins(
                        top: max(0.0, stageFrame.minY - hf.minY), bottom: max(0.0, hf.maxY - stageFrame.maxY))
                )
            }
            if yOverlap > 0 && abs(stageFrame.maxX - hf.minX) <= 2.0 {
                return (
                    .left, hf,
                    StageCornerMargins(
                        top: max(0.0, stageFrame.minY - hf.minY), bottom: max(0.0, hf.maxY - stageFrame.maxY))
                )
            }
            let xOverlap = min(hf.maxX, stageFrame.maxX) - max(hf.minX, stageFrame.minX)
            if xOverlap > 0 && abs(stageFrame.maxY - hf.minY) <= 2.0 {
                return (
                    .top, hf,
                    StageCornerMargins(
                        left: max(0.0, stageFrame.minX - hf.minX), right: max(0.0, hf.maxX - stageFrame.maxX))
                )
            }
        }
        if let first = hostFrames.first(where: \.isValidPositive) {
            return (.diagonalCorner, first, StageCornerMargins())
        }
        return nil
    }

    public static func resolvePlacement(
        displays: [DisplayInfo],
        windowSize: StageSize = StageDisplayConstants.defaultWindowSize,
        preferReuseExternal: Bool = true,
        virtualDisplayAvailable: Bool,
        context: StagePlacementContext = StagePlacementContext()
    ) -> StageResolvedPlacement {
        let legacyStageSize = computeStageSize(windowSize: windowSize)
        if isHeadlessEnvironment(displays: displays) {
            if !virtualDisplayAvailable {
                return StageResolvedPlacement(action: .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable))
            }
            let primarySize = StageDisplayConstants.defaultPrimarySize
            let primaryFrame = StageRect(origin: StagePoint(x: 0, y: 0), size: primarySize)
            if context.edgePreference == .corner {
                let origin = StagePoint(x: primarySize.width, y: primarySize.height)
                let rect = StageRect(origin: origin, size: legacyStageSize)
                return StageResolvedPlacement(
                    action: .createHeadlessPair(
                        primarySize: primarySize, stageSize: legacyStageSize, stageOrigin: origin),
                    attachedEdge: .diagonalCorner,
                    stageFrame: rect,
                    cornerMargins: StageCornerMargins())
            }
            let sideWidth = computeAdaptiveSideStageWidth(windowWidth: windowSize.width)
            if context.edgePreference == .top,
                let topSpan = computeTopPlacement(hostFrame: primaryFrame, desiredSideWidth: sideWidth)
            {
                return StageResolvedPlacement(
                    action: .createHeadlessPair(
                        primarySize: primarySize, stageSize: topSpan.rect.size, stageOrigin: topSpan.rect.origin),
                    attachedEdge: .top,
                    stageFrame: topSpan.rect,
                    cornerMargins: topSpan.margins)
            }
            let preferredSide: StageAttachedEdge =
                (context.edgePreference == .left
                    || (context.edgePreference == .auto && context.dockOrientation == .right))
                ? .left : .right
            if let vSpan = computeSideVerticalPlacement(
                hostFrame: primaryFrame, edge: preferredSide, hotCorners: context.hotCorners)
            {
                let x = (preferredSide == .right) ? primaryFrame.maxX : (primaryFrame.minX - sideWidth)
                let rect = StageRect(x: x, y: vSpan.y, width: sideWidth, height: vSpan.height)
                return StageResolvedPlacement(
                    action: .createHeadlessPair(
                        primarySize: primarySize, stageSize: rect.size, stageOrigin: rect.origin),
                    attachedEdge: preferredSide,
                    stageFrame: rect,
                    cornerMargins: vSpan.margins)
            }
            let origin = StagePoint(x: primarySize.width, y: primarySize.height)
            let rect = StageRect(origin: origin, size: legacyStageSize)
            return StageResolvedPlacement(
                action: .createHeadlessPair(
                    primarySize: primarySize, stageSize: legacyStageSize, stageOrigin: origin),
                attachedEdge: .diagonalCorner,
                stageFrame: rect,
                cornerMargins: StageCornerMargins())
        }
        guard let main = displays.first(where: \.isMain) ?? displays.first else {
            return StageResolvedPlacement(action: .fallbackKeepBehind(reason: .primaryDisplayMissing))
        }
        if preferReuseExternal,
            let reusable = findReusableExternalStage(
                displays: displays, minSize: minimumReusableStageSize(windowSize: windowSize))
        {
            let phys = extractPhysicalDisplays(from: displays, excludingIDs: [reusable.id])
            let inferred = inferAttachedEdge(
                stageFrame: reusable.frame, hostFrames: (phys.isEmpty ? [main] : phys).map(\.frame))
            return StageResolvedPlacement(
                action: .reuseExistingStage(
                    display: reusable,
                    parkOrigin: computeParkWindowOrigin(stageFrame: reusable.frame, windowSize: windowSize)),
                attachedEdge: inferred?.edge ?? .diagonalCorner,
                hostDisplay: phys.first(where: { $0.frame == inferred?.hostFrame }) ?? main,
                stageFrame: reusable.frame,
                cornerMargins: inferred?.margins)
        }
        guard virtualDisplayAvailable else {
            return StageResolvedPlacement(action: .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable))
        }

        let physical = extractPhysicalDisplays(from: displays)
        let hosts = physical.isEmpty ? [main] : physical
        let obstacles = displays.filter { $0.frame.isValidPositive && !isHeadlessPlaceholderDisplay($0) }

        func buildDiagonalFallback() -> StageResolvedPlacement {
            let origin = computeDiagonalStageOrigin(avoiding: obstacles, fallbackMain: main.frame)
            let rect = StageRect(origin: origin, size: legacyStageSize)
            if obstacles.contains(where: { rect.intersects($0.frame) }) {
                return StageResolvedPlacement(action: .fallbackKeepBehind(reason: .displayConfigurationFailed))
            }
            return StageResolvedPlacement(
                action: .createSingleStage(mainDisplay: main, stageSize: legacyStageSize, stageOrigin: origin),
                attachedEdge: .diagonalCorner,
                hostDisplay: main,
                stageFrame: rect,
                cornerMargins: StageCornerMargins())
        }

        if context.edgePreference == .corner {
            return buildDiagonalFallback()
        }

        let sideWidth = computeAdaptiveSideStageWidth(windowWidth: windowSize.width)
        var candidates: [EdgeCandidate] = []
        for host in hosts {
            let hf = host.frame
            for side in [StageAttachedEdge.right, .left] {
                guard !isEdgeInternallyShared(host: host, edge: side, allHosts: hosts),
                    let vSpan = computeSideVerticalPlacement(
                        hostFrame: hf, edge: side, hotCorners: context.hotCorners)
                else { continue }
                let x = (side == .right) ? hf.maxX : (hf.minX - sideWidth)
                let rect = StageRect(x: x, y: vSpan.y, width: sideWidth, height: vSpan.height)
                guard passesMultiDisplayCollisionAndGap(stageRect: rect, host: host, obstacles: obstacles) else {
                    continue
                }
                let avoidsDock =
                    !((side == .left && context.dockOrientation == .left)
                        || (side == .right && context.dockOrientation == .right))
                candidates.append(
                    EdgeCandidate(
                        host: host, edge: side, rect: rect, margins: vSpan.margins, avoidsDock: avoidsDock))
            }
            if !isEdgeInternallyShared(host: host, edge: .top, allHosts: hosts),
                let topSpan = computeTopPlacement(hostFrame: hf, desiredSideWidth: sideWidth),
                passesMultiDisplayCollisionAndGap(stageRect: topSpan.rect, host: host, obstacles: obstacles)
            {
                candidates.append(
                    EdgeCandidate(
                        host: host, edge: .top, rect: topSpan.rect, margins: topSpan.margins, avoidsDock: true))
            }
        }

        func edgeRank(_ e: StageAttachedEdge) -> Int {
            switch e {
            case .right: 3
            case .left: 2
            case .top: 1
            case .diagonalCorner: 0
            }
        }

        func betterHost(_ a: EdgeCandidate, _ b: EdgeCandidate) -> Bool {
            if a.avoidsDock != b.avoidsDock { return a.avoidsDock }
            if abs(a.host.frame.height - b.host.frame.height) > 0.5 {
                return a.host.frame.height > b.host.frame.height
            }
            if abs(a.host.frame.width - b.host.frame.width) > 0.5 {
                return a.host.frame.width > b.host.frame.width
            }
            if a.host.isMain != b.host.isMain { return a.host.isMain }
            return a.host.id < b.host.id
        }

        var chosen: EdgeCandidate?
        if context.edgePreference != .auto {
            let targetEdge: StageAttachedEdge =
                switch context.edgePreference {
                case .right: .right
                case .left: .left
                case .top: .top
                case .auto, .corner: .right
                }
            chosen = candidates.filter { $0.edge == targetEdge }.sorted(by: betterHost).first
        }

        if chosen == nil {
            chosen =
                candidates.filter(\.avoidsDock).sorted { a, b in
                    let ra = edgeRank(a.edge)
                    let rb = edgeRank(b.edge)
                    return ra != rb ? (ra > rb) : betterHost(a, b)
                }.first
        }

        if let winner = chosen {
            return StageResolvedPlacement(
                action: .createSingleStage(
                    mainDisplay: main, stageSize: winner.rect.size, stageOrigin: winner.rect.origin),
                attachedEdge: winner.edge,
                hostDisplay: winner.host,
                stageFrame: winner.rect,
                cornerMargins: winner.margins)
        }

        return buildDiagonalFallback()
    }

    public static func planTopology(
        displays: [DisplayInfo], windowSize: StageSize = StageDisplayConstants.defaultWindowSize,
        preferReuseExternal: Bool = true, virtualDisplayAvailable: Bool
    ) -> StageTopologyAction {
        planTopology(
            displays: displays, windowSize: windowSize, preferReuseExternal: preferReuseExternal,
            virtualDisplayAvailable: virtualDisplayAvailable, context: StagePlacementContext())
    }

    public static func planTopology(
        displays: [DisplayInfo], windowSize: StageSize = StageDisplayConstants.defaultWindowSize,
        preferReuseExternal: Bool = true, virtualDisplayAvailable: Bool,
        context: StagePlacementContext
    ) -> StageTopologyAction {
        resolvePlacement(
            displays: displays, windowSize: windowSize, preferReuseExternal: preferReuseExternal,
            virtualDisplayAvailable: virtualDisplayAvailable, context: context
        ).action
    }

    public static func clampFrame(_ frame: StageRect, toVisibleMain vm: StageRect) -> StageRect {
        guard vm.isValidPositive else { return frame }
        let w = min(
            (frame.width.isFinite && frame.width > 0) ? frame.width : StageDisplayConstants.defaultWindowSize.width,
            vm.width)
        let h = min(
            (frame.height.isFinite && frame.height > 0) ? frame.height : StageDisplayConstants.defaultWindowSize.height,
            vm.height)
        return StageRect(
            x: min(max(frame.x.isFinite ? frame.x : vm.minX, vm.minX), max(vm.minX, vm.maxX - w)),
            y: min(max(frame.y.isFinite ? frame.y : vm.minY, vm.minY), max(vm.minY, vm.maxY - h)), width: w, height: h)
    }

    public static func computeVisibleAreaRatio(target: StageRect, occludersAbove: [StageRect], within bounds: StageRect)
        -> Double
    {
        guard target.isValidPositive, bounds.isValidPositive, let base = intersectRect(target, bounds) else {
            return 0.0
        }
        let area = target.width * target.height
        let clipped = occludersAbove.compactMap { intersectRect($0, base) }
        if clipped.isEmpty { return min(1.0, max(0.0, (base.width * base.height) / area)) }
        let xs = ([base.minX, base.maxX] + clipped.flatMap { [$0.minX, $0.maxX] }).sorted()
        let ys = ([base.minY, base.maxY] + clipped.flatMap { [$0.minY, $0.maxY] }).sorted()
        var vis = 0.0
        for ix in 0..<(xs.count - 1) where xs[ix + 1] > xs[ix] {
            let cw = xs[ix + 1] - xs[ix]
            let mx = (xs[ix] + xs[ix + 1]) * 0.5
            let act = clipped.filter { mx >= $0.minX && mx < $0.maxX }
            if act.isEmpty {
                vis += cw * base.height
            } else {
                for iy in 0..<(ys.count - 1)
                where ys[iy + 1] > ys[iy]
                    && !act.contains(where: {
                        ((ys[iy] + ys[iy + 1]) * 0.5) >= $0.minY && ((ys[iy] + ys[iy + 1]) * 0.5) < $0.maxY
                    })
                { vis += cw * (ys[iy + 1] - ys[iy]) }
            }
        }
        return min(1.0, max(0.0, vis / area))
    }

    public static func isPointInSummonHotzone(_ p: StagePoint, mainFrame mf: StageRect, mainVisibleFrame vf: StageRect)
        -> Bool
    {
        guard mf.contains(p) else { return false }
        if StageRect(
            x: mf.maxX - min(360.0, mf.width), y: mf.minY, width: min(360.0, mf.width), height: min(140.0, mf.height)
        ).contains(p) {
            return true
        }
        let topY = max(mf.minY, min(mf.maxY, vf.minY))
        let l = max(0.0, vf.minX - mf.minX)
        let r = max(0.0, mf.maxX - vf.maxX)
        let b = max(0.0, mf.maxY - vf.maxY)
        let bx = min(64.0, mf.width)
        return (l > 4.0 || r > 4.0 || b > 4.0)
            ? ((b > 4.0 && p.y >= mf.maxY - b) || (l > 4.0 && p.y >= topY && p.x < mf.minX + l)
                || (r > 4.0 && p.y >= topY && p.x >= mf.maxX - r))
            : (p.y >= mf.maxY - min(64.0, mf.height) || (p.y >= topY && (p.x < mf.minX + bx || p.x >= mf.maxX - bx)))
    }

    /// Single-axis seam-hugging cursor clamping:
    /// - `.right` seam: clamps `x` to `hostFrame.maxX - 1.0`, `y` glides freely within `[hostFrame.minY, hostFrame.maxY - 1.0]`
    /// - `.left` seam: clamps `x` to `hostFrame.minX`, `y` glides freely within `[hostFrame.minY, hostFrame.maxY - 1.0]`
    /// - `.top` seam: clamps `y` to `hostFrame.minY`, `x` glides freely within `[hostFrame.minX, hostFrame.maxX - 1.0]`
    /// - `.diagonalCorner`: clamps to nearest physical screen edge pixel across all physical displays.
    /// Never intercepts cursor movement inside or between real physical displays.
    public static func clampCursorOutOfVirtualStage(
        cursor: StagePoint,
        stageFrame: StageRect,
        mainFrame: StageRect,
        otherPhysicalFrames: [StageRect] = [],
        attachedEdge: StageAttachedEdge? = nil,
        hostFrame: StageRect? = nil
    ) -> StagePoint? {
        guard cursor.x.isFinite, cursor.y.isFinite, stageFrame.isValidPositive, mainFrame.isValidPositive,
            stageFrame.contains(cursor), !mainFrame.contains(cursor)
        else { return nil }
        let validOthers = otherPhysicalFrames.filter(\.isValidPositive)
        guard !validOthers.contains(where: { $0.contains(cursor) }) else { return nil }

        let allPhysical = [mainFrame] + validOthers
        let resolvedEdgeAndHost: (edge: StageAttachedEdge, host: StageRect) = {
            if let explicitEdge = attachedEdge {
                if let explicitHost = hostFrame, explicitHost.isValidPositive {
                    return (explicitEdge, explicitHost)
                }
                if let matched = inferAttachedEdge(stageFrame: stageFrame, hostFrames: allPhysical),
                    matched.edge == explicitEdge
                {
                    return (explicitEdge, matched.hostFrame)
                }
                return (explicitEdge, mainFrame)
            }
            if let inferred = inferAttachedEdge(stageFrame: stageFrame, hostFrames: allPhysical) {
                return (inferred.edge, inferred.hostFrame)
            }
            return (.diagonalCorner, mainFrame)
        }()

        let hf = resolvedEdgeAndHost.host
        switch resolvedEdgeAndHost.edge {
        case .right:
            return StagePoint(
                x: max(hf.minX, hf.maxX - 1.0),
                y: min(max(cursor.y, hf.minY), max(hf.minY, hf.maxY - 1.0)))
        case .left:
            return StagePoint(
                x: hf.minX,
                y: min(max(cursor.y, hf.minY), max(hf.minY, hf.maxY - 1.0)))
        case .top:
            return StagePoint(
                x: min(max(cursor.x, hf.minX), max(hf.minX, hf.maxX - 1.0)),
                y: hf.minY)
        case .diagonalCorner:
            let candidates = allPhysical.map { f -> (pt: StagePoint, distSq: Double) in
                let pt = StagePoint(
                    x: min(max(cursor.x, f.minX), max(f.minX, f.maxX - 1.0)),
                    y: min(max(cursor.y, f.minY), max(f.minY, f.maxY - 1.0)))
                return (pt, (cursor.x - pt.x) * (cursor.x - pt.x) + (cursor.y - pt.y) * (cursor.y - pt.y))
            }
            return candidates.min { $0.distSq < $1.distSq }?.pt
        }
    }

    private static func intersectRect(_ a: StageRect, _ b: StageRect) -> StageRect? {
        let x0 = max(a.minX, b.minX)
        let y0 = max(a.minY, b.minY)
        let x1 = min(a.maxX, b.maxX)
        let y1 = min(a.maxY, b.maxY)
        return (x1 > x0 && y1 > y0) ? StageRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0) : nil
    }
}

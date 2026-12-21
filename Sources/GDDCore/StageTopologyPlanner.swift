import Foundation

public enum StageTopologyPlanner {
    public static let safeWindowInset: Double = 24.0

    private static func finite(_ v: Double, fallback: Double = 0.0, min minV: Double = 0.0) -> Double {
        v.isFinite ? max(minV, v) : fallback
    }

    private static func alignUp16(_ v: Double) -> Double {
        ceil(v / 16.0) * 16.0
    }

    private static func alignDown16(_ v: Double) -> Double {
        floor(v / 16.0) * 16.0
    }

    private static func effInset(_ wL: Double, _ dL: Double, _ ins: Double) -> Double {
        if wL > dL {
            return 0.0
        }
        return dL >= wL + ins * 2.0 ? ins : max(0.0, floor((dL - wL) * 0.5))
    }

    public static func isWindowFullyContained(
        _ w: StageRect,
        within d: StageRect,
        inset: Double = 0.0,
        tolerance: Double = 2.0
    ) -> Bool {
        guard w.isValidPositive, d.isValidPositive else { return false }
        let ins = (inset.isFinite && inset > 0) ? inset : 0.0
        let tol = (tolerance.isFinite && tolerance >= 0) ? tolerance : 0.0
        func ok(_ w0: Double, _ w1: Double, _ wL: Double, _ d0: Double, _ d1: Double, _ dL: Double)
            -> Bool
        {
            if wL <= dL {
                let ei = effInset(wL, dL, ins)
                return w0 >= d0 + ei - tol && w1 <= d1 - ei + tol
            }
            return w0 >= d0 - tol && w0 <= max(d0, d1 - wL) + tol
        }
        return ok(w.minX, w.maxX, w.width, d.minX, d.maxX, d.width)
            && ok(w.minY, w.maxY, w.height, d.minY, d.maxY, d.height)
    }

    public static func clampWindowOrigin(
        _ windowSize: StageSize,
        within df: StageRect,
        preferredOrigin: StagePoint? = nil,
        inset: Double = safeWindowInset
    ) -> StagePoint {
        let w = finite(
            windowSize.width, fallback: StageDisplayConstants.defaultWindowSize.width, min: 1.0)
        let h = finite(
            windowSize.height, fallback: StageDisplayConstants.defaultWindowSize.height, min: 1.0)
        guard df.isValidPositive else {
            if let pref = preferredOrigin, pref.x.isFinite, pref.y.isFinite {
                return pref
            }
            return StagePoint(x: 0, y: 0)
        }
        let ins = (inset.isFinite && inset > 0) ? inset : 0.0
        let ix = effInset(w, df.width, ins)
        let iy = effInset(h, df.height, ins)
        let dx: Double =
            if let pref = preferredOrigin, pref.x.isFinite {
                pref.x
            } else {
                df.minX + max(0.0, floor((df.width - w) * 0.5))
            }
        let dy: Double =
            if let pref = preferredOrigin, pref.y.isFinite {
                pref.y
            } else {
                df.minY + max(0.0, floor((df.height - h) * 0.5))
            }
        return StagePoint(
            x: min(max(dx, df.minX + ix), max(df.minX + ix, df.maxX - ix - w)),
            y: min(max(dy, df.minY + iy), max(df.minY + iy, df.maxY - iy - h)))
    }

    /// Returns `true` iff zero active human viewer displays (`.physicalViewer` or `.externalVirtualViewer`) exist.
    public static func isHeadlessEnvironment(
        displays: [DisplayInfo],
        ownedStageIDs: Set<UInt32> = []
    ) -> Bool {
        !displays.contains { $0.reclassified(ownedStageIDs: ownedStageIDs).role.isHumanViewer }
    }

    /// Deterministic check for inactive, sleeping, closed-clamshell, or `< 640x480` OS dummy framebuffers.
    public static func isInactiveOrDummyDisplay(
        _ d: DisplayInfo,
        ownedStageIDs: Set<UInt32> = []
    ) -> Bool {
        d.reclassified(ownedStageIDs: ownedStageIDs).role == .inactiveOrDummy
    }

    public static func computeStageSize(windowSize: StageSize) -> StageSize {
        StageSize(
            width: max(
                StageDisplayConstants.minimumStageSize.width,
                ceil((finite(windowSize.width) + 160.0) / 16.0) * 16.0),
            height: max(
                StageDisplayConstants.minimumStageSize.height,
                ceil((finite(windowSize.height) + 120.0) / 16.0) * 16.0))
    }

    /// Computes adaptive 1x non-HiDPI virtual stage width for left/right screen attachment.
    public static func computeAdaptiveSideStageWidth(windowWidth: Double) -> Double {
        let w = finite(windowWidth, fallback: StageDisplayConstants.defaultWindowSize.width, min: 320.0)
        return min(
            StageDisplayConstants.adaptiveMaxStageWidth,
            max(StageDisplayConstants.adaptiveMinStageWidth, alignUp16(w + 80.0)))
    }

    public static func computeDiagonalStageOrigin(mainFrame: StageRect) -> StagePoint {
        StagePoint(x: mainFrame.maxX, y: mainFrame.maxY)
    }

    public static func computeDiagonalStageOrigin(
        avoiding displays: [DisplayInfo],
        fallbackMain: StageRect
    ) -> StagePoint {
        let valid = displays.map(\.frame).filter { $0.width > 0 && $0.height > 0 }
        guard let mx = valid.map(\.maxX).max(), let my = valid.map(\.maxY).max() else {
            return computeDiagonalStageOrigin(mainFrame: fallbackMain)
        }
        return StagePoint(x: mx, y: my)
    }

    public static func computeParkWindowOrigin(stageFrame: StageRect, windowSize: StageSize)
        -> StagePoint
    {
        clampWindowOrigin(windowSize, within: stageFrame, preferredOrigin: nil, inset: safeWindowInset)
    }

    public static func computeRecallWindowOrigin(mainFrame: StageRect, windowSize: StageSize)
        -> StagePoint
    {
        let w = finite(
            windowSize.width, fallback: StageDisplayConstants.defaultWindowSize.width, min: 1.0)
        let h = finite(
            windowSize.height, fallback: StageDisplayConstants.defaultWindowSize.height, min: 1.0)
        let ins = (mainFrame.height > h + 80.0) ? 38.0 : 0.0
        let uH = max(1.0, mainFrame.height - ins)
        return StagePoint(
            x: mainFrame.minX + max(0.0, floor((mainFrame.width - min(w, mainFrame.width)) * 0.5)),
            y: mainFrame.minY + ins + max(0.0, floor((uH - min(h, uH)) * 0.5)))
    }

    public static func isWindowOffscreen(windowFrame: StageRect, onlineDisplayFrames: [StageRect])
        -> Bool
    {
        !windowFrame.isValidPositive || onlineDisplayFrames.isEmpty
            || !onlineDisplayFrames.contains {
                isWindowFullyContained(windowFrame, within: $0, inset: 0.0, tolerance: 2.0)
            }
    }

    /// Extracts all active human viewer displays (`.physicalViewer` + `.externalVirtualViewer`),
    /// deduplicating mirrored frames and excluding `.gddOwnedStage` and `.inactiveOrDummy`.
    public static func extractViewerDisplays(
        from displays: [DisplayInfo],
        excludingIDs: Set<UInt32> = []
    ) -> [DisplayInfo] {
        let candidates =
            displays
            .map { $0.reclassified(ownedStageIDs: excludingIDs) }
            .filter { !excludingIDs.contains($0.id) && $0.frame.isValidPositive && $0.role.isHumanViewer }
            .sorted { a, b in
                if a.isMain != b.isMain { return a.isMain }
                if a.isAsleep != b.isAsleep { return !a.isAsleep }
                if a.isBuiltin != b.isBuiltin { return a.isBuiltin }
                if (a.role == .physicalViewer) != (b.role == .physicalViewer) {
                    return a.role == .physicalViewer
                }
                return a.id < b.id
            }
        var unique: [DisplayInfo] = []
        for disp in candidates {
            let duplicate = unique.contains {
                abs($0.frame.x - disp.frame.x) < 0.5
                    && abs($0.frame.y - disp.frame.y) < 0.5
                    && abs($0.frame.width - disp.frame.width) < 0.5
                    && abs($0.frame.height - disp.frame.height) < 0.5
            }
            if !duplicate {
                unique.append(disp)
            }
        }
        return unique
    }

    /// Extracts strictly hardware-backed `.physicalViewer` displays (deduplicating mirrored frames).
    public static func extractPhysicalDisplays(
        from displays: [DisplayInfo],
        excludingIDs: Set<UInt32> = []
    ) -> [DisplayInfo] {
        extractViewerDisplays(from: displays, excludingIDs: excludingIDs).filter {
            $0.role == .physicalViewer
        }
    }

    private struct EdgeCandidate {
        let host: DisplayInfo
        let edge: StageAttachedEdge
        let rect: StageRect
        let margins: StageCornerMargins
        let avoidsDock: Bool
    }

    private static func computeSideVerticalPlacement(
        hostFrame: StageRect,
        edge: StageAttachedEdge,
        hotCorners: HotCornerConfig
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
            let (topEnabled, bottomEnabled) =
                (edge == .left)
                ? (hotCorners.topLeft, hotCorners.bottomLeft)
                : (hotCorners.topRight, hotCorners.bottomRight)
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
        hostFrame: StageRect,
        desiredSideWidth: Double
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
            StageCornerMargins(
                left: max(0.0, x - hostFrame.minX), right: max(0.0, hostFrame.maxX - rect.maxX))
        )
    }

    private static func isEdgeInternallyShared(
        host: DisplayInfo,
        edge: StageAttachedEdge,
        allHosts: [DisplayInfo]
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
        stageRect: StageRect,
        host: DisplayInfo,
        obstacles: [DisplayInfo]
    ) -> Bool {
        guard stageRect.isValidPositive else { return false }
        let gap = StageDisplayConstants.secondaryDisplayMinGap
        let padded = StageRect(
            x: stageRect.minX - gap,
            y: stageRect.minY - gap,
            width: stageRect.width + gap * 2.0,
            height: stageRect.height + gap * 2.0)
        for obs in obstacles where obs.frame.isValidPositive {
            if stageRect.intersects(obs.frame) { return false }
            let isMirroredHost =
                abs(obs.frame.x - host.frame.x) < 0.5
                && abs(obs.frame.y - host.frame.y) < 0.5
                && abs(obs.frame.width - host.frame.width) < 0.5
                && abs(obs.frame.height - host.frame.height) < 0.5
            if obs.id != host.id && !isMirroredHost && padded.intersects(obs.frame) {
                return false
            }
        }
        return true
    }

    public static func inferAttachedEdge(
        stageFrame: StageRect,
        hostFrames: [StageRect]
    ) -> (edge: StageAttachedEdge, hostFrame: StageRect, margins: StageCornerMargins)? {
        guard stageFrame.isValidPositive else { return nil }
        for hf in hostFrames where hf.isValidPositive {
            let yOverlap = min(hf.maxY, stageFrame.maxY) - max(hf.minY, stageFrame.minY)
            if yOverlap > 0 && abs(stageFrame.minX - hf.maxX) <= 2.0 {
                return (
                    .right, hf,
                    StageCornerMargins(
                        top: max(0.0, stageFrame.minY - hf.minY),
                        bottom: max(0.0, hf.maxY - stageFrame.maxY))
                )
            }
            if yOverlap > 0 && abs(stageFrame.maxX - hf.minX) <= 2.0 {
                return (
                    .left, hf,
                    StageCornerMargins(
                        top: max(0.0, stageFrame.minY - hf.minY),
                        bottom: max(0.0, hf.maxY - stageFrame.maxY))
                )
            }
            let xOverlap = min(hf.maxX, stageFrame.maxX) - max(hf.minX, stageFrame.minX)
            if xOverlap > 0 && abs(stageFrame.maxY - hf.minY) <= 2.0 {
                return (
                    .top, hf,
                    StageCornerMargins(
                        left: max(0.0, stageFrame.minX - hf.minX),
                        right: max(0.0, hf.maxX - stageFrame.maxX))
                )
            }
        }
        if let first = hostFrames.first(where: \.isValidPositive) {
            return (.diagonalCorner, first, StageCornerMargins())
        }
        return nil
    }

    /// Resolves single-virtual-display placement:
    /// - Pure headless (`viewerDisplays.isEmpty`): `.teardownStage` when idle (`!hasActiveRenderDemand`),
    ///   or `.leaseHeadlessCanvas(1920x1080)` at `(0, 0)` when active render demand exists.
    /// - External viewer(s) online: normalizes primary viewer to `(0, 0)` if `gddOwnedStage` was holding `(0, 0)`,
    ///   defaults to `.diagonalCorner` when any viewer is `.externalVirtualViewer` (such as UU Remote),
    ///   and attaches the single isolated `0x4744:0x4402` secondary stage outside all human viewers.
    public static func resolvePlacement(
        displays: [DisplayInfo],
        windowSize: StageSize = StageDisplayConstants.defaultWindowSize,
        virtualDisplayAvailable: Bool,
        context: StagePlacementContext = StagePlacementContext(),
        ownedStageIDs: Set<UInt32> = [],
        hasActiveRenderDemand: Bool = true
    ) -> StageResolvedPlacement {
        let rawViewers = extractViewerDisplays(from: displays, excludingIDs: ownedStageIDs)
        if rawViewers.isEmpty {
            if !hasActiveRenderDemand {
                return StageResolvedPlacement(action: .teardownStage)
            }
            guard virtualDisplayAvailable else {
                return StageResolvedPlacement(
                    action: .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable))
            }
            let canvasSize = StageDisplayConstants.headlessCanvasSize
            let canvasRect = StageRect(origin: StagePoint(x: 0, y: 0), size: canvasSize)
            return StageResolvedPlacement(
                action: .leaseHeadlessCanvas(canvasSize: canvasSize),
                attachedEdge: nil,
                hostDisplay: nil,
                stageFrame: canvasRect,
                cornerMargins: nil)
        }

        guard virtualDisplayAvailable else {
            return StageResolvedPlacement(
                action: .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable))
        }

        let primaryViewerCandidate = rawViewers.first(where: \.isMain) ?? rawViewers[0]
        let shiftX = primaryViewerCandidate.isMain ? 0.0 : -primaryViewerCandidate.frame.x
        let shiftY = primaryViewerCandidate.isMain ? 0.0 : -primaryViewerCandidate.frame.y
        let viewers: [DisplayInfo] = rawViewers.map { d in
            var copy = d
            copy.frame.x += shiftX
            copy.frame.y += shiftY
            copy.isMain = (d.id == primaryViewerCandidate.id)
            return copy
        }
        let allShiftedViewers: [DisplayInfo] =
            displays
            .map { $0.reclassified(ownedStageIDs: ownedStageIDs) }
            .filter { !ownedStageIDs.contains($0.id) && $0.frame.isValidPositive && $0.role.isHumanViewer }
            .map { d in
                var copy = d
                copy.frame.x += shiftX
                copy.frame.y += shiftY
                copy.isMain = (d.id == primaryViewerCandidate.id)
                return copy
            }
            .sorted { a, b in
                if a.isMain != b.isMain { return a.isMain }
                return a.id < b.id
            }
        let main = viewers.first(where: \.isMain) ?? viewers[0]
        let diagonalStageSize = computeStageSize(windowSize: windowSize)
        let obstacles = viewers

        func buildDiagonalFallback() -> StageResolvedPlacement {
            let origin = computeDiagonalStageOrigin(avoiding: obstacles, fallbackMain: main.frame)
            let rect = StageRect(origin: origin, size: diagonalStageSize)
            if obstacles.contains(where: { rect.intersects($0.frame) }) {
                return StageResolvedPlacement(
                    action: .fallbackKeepBehind(reason: .displayConfigurationFailed))
            }
            return StageResolvedPlacement(
                action: .createSingleStage(
                    mainDisplay: main,
                    stageSize: diagonalStageSize,
                    stageOrigin: origin),
                attachedEdge: .diagonalCorner,
                hostDisplay: main,
                stageFrame: rect,
                cornerMargins: StageCornerMargins(),
                viewerDisplays: allShiftedViewers)
        }

        let hasExternalVirtualViewer = viewers.contains { $0.role == .externalVirtualViewer }
        if context.edgePreference == .corner
            || (context.edgePreference == .auto && hasExternalVirtualViewer)
        {
            return buildDiagonalFallback()
        }

        let sideWidth = computeAdaptiveSideStageWidth(windowWidth: windowSize.width)
        var candidates: [EdgeCandidate] = []
        for host in viewers {
            let hf = host.frame
            for side in [StageAttachedEdge.right, .left] {
                guard !isEdgeInternallyShared(host: host, edge: side, allHosts: viewers),
                    let vSpan = computeSideVerticalPlacement(
                        hostFrame: hf, edge: side, hotCorners: context.hotCorners)
                else { continue }
                let x = (side == .right) ? hf.maxX : (hf.minX - sideWidth)
                let rect = StageRect(x: x, y: vSpan.y, width: sideWidth, height: vSpan.height)
                guard passesMultiDisplayCollisionAndGap(stageRect: rect, host: host, obstacles: obstacles)
                else {
                    continue
                }
                let avoidsDock =
                    !((side == .left && context.dockOrientation == .left)
                    || (side == .right && context.dockOrientation == .right))
                candidates.append(
                    EdgeCandidate(
                        host: host, edge: side, rect: rect, margins: vSpan.margins, avoidsDock: avoidsDock))
            }
            if !isEdgeInternallyShared(host: host, edge: .top, allHosts: viewers),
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
                    mainDisplay: main,
                    stageSize: winner.rect.size,
                    stageOrigin: winner.rect.origin),
                attachedEdge: winner.edge,
                hostDisplay: winner.host,
                stageFrame: winner.rect,
                cornerMargins: winner.margins,
                viewerDisplays: allShiftedViewers)
        }

        return buildDiagonalFallback()
    }

    public static func clampFrame(_ frame: StageRect, toVisibleMain vm: StageRect) -> StageRect {
        guard vm.isValidPositive else { return frame }
        let w = min(
            (frame.width.isFinite && frame.width > 0)
                ? frame.width : StageDisplayConstants.defaultWindowSize.width,
            vm.width)
        let h = min(
            (frame.height.isFinite && frame.height > 0)
                ? frame.height : StageDisplayConstants.defaultWindowSize.height,
            vm.height)
        return StageRect(
            x: min(max(frame.x.isFinite ? frame.x : vm.minX, vm.minX), max(vm.minX, vm.maxX - w)),
            y: min(max(frame.y.isFinite ? frame.y : vm.minY, vm.minY), max(vm.minY, vm.maxY - h)),
            width: w,
            height: h)
    }

    public static func initialTopClearance(
        isMainDisplay: Bool, bounds: StageRect, inset: Double
    ) -> Double {
        (!isMainDisplay && bounds.height > 440.0) ? max(inset, 38.0) : inset
    }

    public static func maxSafeWindowSize(
        within bounds: StageRect, inset: Double, topClearance: Double,
        minWidth: Double = StageWindowPrefsStore.minimumValidWidth,
        minHeight: Double = StageWindowPrefsStore.minimumValidHeight
    ) -> StageSize {
        StageSize(
            width: max(minWidth, bounds.width - inset * 2.0),
            height: max(minHeight, bounds.height - topClearance - inset))
    }

    public static func clampOriginWithTopClearance(
        _ windowSize: StageSize, within bounds: StageRect, preferredOrigin: StagePoint? = nil,
        inset: Double, topClearance: Double, applyTopClearance: Bool
    ) -> StagePoint {
        var origin = clampWindowOrigin(
            windowSize, within: bounds, preferredOrigin: preferredOrigin, inset: inset)
        if applyTopClearance && bounds.height > 440.0 {
            let minY = bounds.minY + topClearance
            let maxY = max(bounds.minY + inset, bounds.maxY - inset - windowSize.height)
            if origin.y < minY { origin.y = min(minY, maxY) }
        }
        return origin
    }

    public static func refinedObservedTopClearance(
        afterFrame: StageRect, bounds: StageRect, currentTopClearance: Double, inset: Double,
        minHeight: Double = StageWindowPrefsStore.minimumValidHeight
    ) -> Double {
        let onTargetX = afterFrame.midX >= bounds.minX && afterFrame.midX <= bounds.maxX
        let observed = ceil(afterFrame.minY - bounds.minY)
        let maxAllowed = max(currentTopClearance, bounds.height - minHeight - inset)
        guard onTargetX, observed > currentTopClearance, observed <= 96.0 else {
            return currentTopClearance
        }
        return min(observed, maxAllowed)
    }

    public static func isPointInSummonHotzone(
        _ p: StagePoint,
        mainFrame mf: StageRect,
        mainVisibleFrame vf: StageRect
    ) -> Bool {
        guard mf.contains(p) else { return false }
        let bannerRect = StageRect(
            x: mf.maxX - min(360.0, mf.width),
            y: mf.minY,
            width: min(360.0, mf.width),
            height: min(140.0, mf.height)
        )
        if bannerRect.contains(p) {
            return true
        }
        let topY = max(mf.minY, min(mf.maxY, vf.minY))
        let l = max(0.0, vf.minX - mf.minX)
        let r = max(0.0, mf.maxX - vf.maxX)
        let b = max(0.0, mf.maxY - vf.maxY)
        let bx = min(64.0, mf.width)
        if l > 4.0 || r > 4.0 || b > 4.0 {
            return (b > 4.0 && p.y >= mf.maxY - b)
                || (l > 4.0 && p.y >= topY && p.x < mf.minX + l)
                || (r > 4.0 && p.y >= topY && p.x >= mf.maxX - r)
        }
        return p.y >= mf.maxY - min(64.0, mf.height)
            || (p.y >= topY && (p.x < mf.minX + bx || p.x >= mf.maxX - bx))
    }
}

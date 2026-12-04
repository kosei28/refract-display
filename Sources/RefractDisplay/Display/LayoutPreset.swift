import Foundation
import CoreGraphics

struct VirtualScreenConfig: Identifiable, Codable, Equatable {
    var id: UUID
    /// Logical X origin on the 2D layout canvas (CG coordinate convention: +X right)
    var x: Int
    /// Logical Y origin on the 2D layout canvas (CG coordinate convention: +Y down)
    var y: Int
    var width: UInt32
    var height: UInt32

    init(id: UUID = UUID(), x: Int = 0, y: Int = 0, width: UInt32, height: UInt32) {
        self.id = id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    enum CodingKeys: String, CodingKey {
        case id, x, y, width, height
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.x = try c.decodeIfPresent(Int.self, forKey: .x) ?? 0
        self.y = try c.decodeIfPresent(Int.self, forKey: .y) ?? 0
        self.width = try c.decode(UInt32.self, forKey: .width)
        self.height = try c.decode(UInt32.self, forKey: .height)
    }

    var rect: CGRect {
        CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(width), height: CGFloat(height))
    }

    var maxX: Int { x + Int(width) }
    var maxY: Int { y + Int(height) }

    /// Approximate physical dimensions in mm (assuming ~96 DPI logical density)
    var sizeInMillimeters: CGSize {
        let mmPerPixel = 25.4 / 96.0
        return CGSize(
            width: Double(width) * mmPerPixel,
            height: Double(height) * mmPerPixel
        )
    }

    var resolutionLabel: String {
        "\(width)×\(height)"
    }
}

struct ResolutionOption: Identifiable {
    let id: String
    let label: String
    let width: UInt32
    let height: UInt32

    static let common: [ResolutionOption] = [
        ResolutionOption(id: "1920x1080", label: "1920×1080 (Full HD 16:9)", width: 1920, height: 1080),
        ResolutionOption(id: "2560x1440", label: "2560×1440 (WQHD 16:9)", width: 2560, height: 1440),
        ResolutionOption(id: "1440x900", label: "1440×900 (16:10)", width: 1440, height: 900),
        ResolutionOption(id: "1680x1050", label: "1680×1050 (16:10)", width: 1680, height: 1050),
        ResolutionOption(id: "1280x1080", label: "1280×1080 (32:9 3分割)", width: 1280, height: 1080),
        ResolutionOption(id: "960x1080", label: "960×1080 (サブ縦長)", width: 960, height: 1080),
        ResolutionOption(id: "1280x720", label: "1280×720 (HD 16:9)", width: 1280, height: 720),
        ResolutionOption(id: "1080x1920", label: "1080×1920 (縦長 9:16)", width: 1080, height: 1920),
        ResolutionOption(id: "1080x1440", label: "1080×1440 (縦長 3:4)", width: 1080, height: 1440)
    ]
}

struct DisplayPreset: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var screens: [VirtualScreenConfig]
    var primaryIndex: Int
    var isBuiltIn: Bool

    static let maxScreenCount = 6
    static let minScreenCount = 1

    var safePrimaryIndex: Int {
        guard !screens.isEmpty else { return 0 }
        return min(max(primaryIndex, 0), screens.count - 1)
    }

    /// Bounding box covering all screens in logical 2D canvas coordinates.
    var boundingBox: CGRect {
        guard let first = screens.first else {
            return CGRect(x: 0, y: 0, width: 1920, height: 1080)
        }
        var minX = first.x
        var minY = first.y
        var maxX = first.maxX
        var maxY = first.maxY
        for s in screens.dropFirst() {
            minX = min(minX, s.x)
            minY = min(minY, s.y)
            maxX = max(maxX, s.maxX)
            maxY = max(maxY, s.maxY)
        }
        return CGRect(
            x: CGFloat(minX),
            y: CGFloat(minY),
            width: CGFloat(max(1, maxX - minX)),
            height: CGFloat(max(1, maxY - minY))
        )
    }

    var totalCanvasWidth: Int { Int(boundingBox.width) }
    var totalCanvasHeight: Int { Int(boundingBox.height) }

    // MARK: - 2D Layout Helpers

    /// Shifts coordinates so the primary screen is anchored at (0, 0).
    mutating func normalizeToPrimaryOrigin() {
        guard !screens.isEmpty else { return }
        let p = screens[safePrimaryIndex]
        let ox = p.x
        let oy = p.y
        for i in screens.indices {
            screens[i].x -= ox
            screens[i].y -= oy
        }
    }

    mutating func arrangeHorizontalRow() {
        var curX = 0
        for i in screens.indices {
            screens[i].x = curX
            screens[i].y = 0
            curX += Int(screens[i].width)
        }
        normalizeToPrimaryOrigin()
    }

    mutating func arrangeVerticalColumn() {
        var curY = 0
        for i in screens.indices {
            screens[i].x = 0
            screens[i].y = curY
            curY += Int(screens[i].height)
        }
        normalizeToPrimaryOrigin()
    }

    mutating func arrangeGrid(columns: Int) {
        let cols = max(1, columns)
        var rowY = 0
        var rowStart = 0
        while rowStart < screens.count {
            let rowEnd = min(rowStart + cols, screens.count)
            var curX = 0
            var rowMaxH = 0
            for i in rowStart..<rowEnd {
                screens[i].x = curX
                screens[i].y = rowY
                curX += Int(screens[i].width)
                rowMaxH = max(rowMaxH, Int(screens[i].height))
            }
            rowY += rowMaxH
            rowStart = rowEnd
        }
        normalizeToPrimaryOrigin()
    }

    /// Snaps `movingIndex` flush against the closest non-overlapping edge of another screen,
    /// aligning edges or centers when nearby (like macOS System Settings -> Displays).
    mutating func snapScreen(at movingIndex: Int, desiredX: Int, desiredY: Int) {
        guard movingIndex >= 0 && movingIndex < screens.count else { return }
        guard screens.count > 1 else {
            screens[movingIndex].x = 0
            screens[movingIndex].y = 0
            return
        }

        let w = Int(screens[movingIndex].width)
        let h = Int(screens[movingIndex].height)
        let others = screens.enumerated().filter { $0.offset != movingIndex }.map(\.element)

        var bestPos: (x: Int, y: Int)?
        var bestDistSq: Double = .greatestFiniteMagnitude

        func evaluateCandidate(cx: Int, cy: Int) {
            // Reject any overlap with other screens
            let candRect = CGRect(x: cx, y: cy, width: w, height: h)
            for other in others {
                let inter = candRect.intersection(other.rect)
                if !inter.isNull && inter.width > 0.5 && inter.height > 0.5 {
                    return
                }
            }
            let dx = Double(cx - desiredX)
            let dy = Double(cy - desiredY)
            let dSq = dx * dx + dy * dy
            if dSq < bestDistSq {
                bestDistSq = dSq
                bestPos = (cx, cy)
            }
        }

        let alignThreshold = 140

        for other in others {
            let ox = other.x
            let oy = other.y
            let ow = Int(other.width)
            let oh = Int(other.height)

            // 1. Attach to LEFT or RIGHT edge of `other`
            let minYTouch = oy - h + 60
            let maxYTouch = oy + oh - 60
            var clampedY = min(max(desiredY, minYTouch), maxYTouch)
            // Magnet-align top, bottom, or vertical center
            for snapY in [oy, oy + oh - h, oy + (oh - h) / 2] {
                if abs(clampedY - snapY) <= alignThreshold {
                    clampedY = snapY
                    break
                }
            }
            evaluateCandidate(cx: ox - w, cy: clampedY)
            evaluateCandidate(cx: ox + ow, cy: clampedY)

            // 2. Attach to TOP or BOTTOM edge of `other`
            let minXTouch = ox - w + 60
            let maxXTouch = ox + ow - 60
            var clampedX = min(max(desiredX, minXTouch), maxXTouch)
            // Magnet-align left, right, or horizontal center
            for snapX in [ox, ox + ow - w, ox + (ow - w) / 2] {
                if abs(clampedX - snapX) <= alignThreshold {
                    clampedX = snapX
                    break
                }
            }
            evaluateCandidate(cx: clampedX, cy: oy - h)
            evaluateCandidate(cx: clampedX, cy: oy + oh)
        }

        if let best = bestPos {
            screens[movingIndex].x = best.x
            screens[movingIndex].y = best.y
        }
        normalizeToPrimaryOrigin()
    }

    /// Resolves any overlap or disconnected islands (e.g. after resizing or deleting a screen).
    mutating func repairConnectivity() {
        guard screens.count > 1 else {
            normalizeToPrimaryOrigin()
            return
        }

        // Check for overlaps or disconnected graphs using BFS from primaryIndex
        func areTouching(_ a: VirtualScreenConfig, _ b: VirtualScreenConfig) -> Bool {
            let horizTouch = (a.maxX == b.x || b.maxX == a.x) && (min(a.maxY, b.maxY) > max(a.y, b.y))
            let vertTouch = (a.maxY == b.y || b.maxY == a.y) && (min(a.maxX, b.maxX) > max(a.x, b.x))
            return horizTouch || vertTouch
        }

        func hasOverlap(_ a: VirtualScreenConfig, _ b: VirtualScreenConfig) -> Bool {
            let inter = a.rect.intersection(b.rect)
            return !inter.isNull && inter.width > 0.5 && inter.height > 0.5
        }

        var needsRepair = false
        for i in 0..<screens.count {
            for j in (i + 1)..<screens.count {
                if hasOverlap(screens[i], screens[j]) {
                    needsRepair = true
                    break
                }
            }
            if needsRepair { break }
        }

        if !needsRepair {
            var visited: Set<Int> = [safePrimaryIndex]
            var queue: [Int] = [safePrimaryIndex]
            while !queue.isEmpty {
                let cur = queue.removeFirst()
                for i in 0..<screens.count where !visited.contains(i) {
                    if areTouching(screens[cur], screens[i]) {
                        visited.insert(i)
                        queue.append(i)
                    }
                }
            }
            if visited.count < screens.count {
                needsRepair = true
            }
        }

        if needsRepair {
            // Re-snap each non-primary screen incrementally against the already-placed connected set
            let pIdx = safePrimaryIndex
            var placed: [Int] = [pIdx]
            let remaining = (0..<screens.count).filter { $0 != pIdx }
            for idx in remaining {
                let origX = screens[idx].x
                let origY = screens[idx].y
                // Temporarily evaluate against only already-placed screens
                let placedScreens = placed.map { screens[$0] }
                let w = Int(screens[idx].width)
                let h = Int(screens[idx].height)
                var bestPos: (Int, Int)?
                var bestDist = Double.greatestFiniteMagnitude
                for other in placedScreens {
                    let candidates = [
                        (other.x + Int(other.width), other.y),
                        (other.x - w, other.y),
                        (other.x, other.y + Int(other.height)),
                        (other.x, other.y - h)
                    ]
                    for (cx, cy) in candidates {
                        let r = CGRect(x: cx, y: cy, width: w, height: h)
                        let overlaps = placedScreens.contains { o in
                            let inter = r.intersection(o.rect)
                            return !inter.isNull && inter.width > 0.5 && inter.height > 0.5
                        }
                        if !overlaps {
                            let d = hypot(Double(cx - origX), Double(cy - origY))
                            if d < bestDist {
                                bestDist = d
                                bestPos = (cx, cy)
                            }
                        }
                    }
                }
                if let bp = bestPos {
                    screens[idx].x = bp.0
                    screens[idx].y = bp.1
                }
                placed.append(idx)
            }
        }

        normalizeToPrimaryOrigin()
    }

    // MARK: - Built-in Presets (aspect-agnostic)

    static let defaultPresetID = "builtin.row_3_fhd"

    static let builtInPresets: [DisplayPreset] = [
        DisplayPreset(
            id: "builtin.grid_2x2_fhd",
            name: "2×2 グリッド (1920×1080 × 4)",
            screens: [
                VirtualScreenConfig(x: 0, y: 0, width: 1920, height: 1080),
                VirtualScreenConfig(x: 1920, y: 0, width: 1920, height: 1080),
                VirtualScreenConfig(x: 0, y: 1080, width: 1920, height: 1080),
                VirtualScreenConfig(x: 1920, y: 1080, width: 1920, height: 1080)
            ],
            primaryIndex: 0,
            isBuiltIn: true
        ),
        DisplayPreset(
            id: "builtin.row_2_fhd",
            name: "横 2 画面 (1920×1080 × 2)",
            screens: [
                VirtualScreenConfig(x: 0, y: 0, width: 1920, height: 1080),
                VirtualScreenConfig(x: 1920, y: 0, width: 1920, height: 1080)
            ],
            primaryIndex: 0,
            isBuiltIn: true
        ),
        DisplayPreset(
            id: "builtin.row_3_fhd",
            name: "横 3 画面 (1920×1080 × 3)",
            screens: [
                VirtualScreenConfig(x: -1920, y: 0, width: 1920, height: 1080),
                VirtualScreenConfig(x: 0, y: 0, width: 1920, height: 1080),
                VirtualScreenConfig(x: 1920, y: 0, width: 1920, height: 1080)
            ],
            primaryIndex: 1,
            isBuiltIn: true
        ),
        DisplayPreset(
            id: "builtin.col_2_fhd",
            name: "縦 2 画面 (1920×1080 × 2)",
            screens: [
                VirtualScreenConfig(x: 0, y: 0, width: 1920, height: 1080),
                VirtualScreenConfig(x: 0, y: 1080, width: 1920, height: 1080)
            ],
            primaryIndex: 0,
            isBuiltIn: true
        ),
        DisplayPreset(
            id: "builtin.center_wide_3",
            name: "中央ワイド 3 画面 (960 + 1920 + 960)",
            screens: [
                VirtualScreenConfig(x: -960, y: 0, width: 960, height: 1080),
                VirtualScreenConfig(x: 0, y: 0, width: 1920, height: 1080),
                VirtualScreenConfig(x: 1920, y: 0, width: 960, height: 1080)
            ],
            primaryIndex: 1,
            isBuiltIn: true
        ),
        DisplayPreset(
            id: "builtin.t_layout_3",
            name: "上 1 ＋ 下 2 (2560×1440 + 1280×1080 × 2)",
            screens: [
                VirtualScreenConfig(x: 0, y: 0, width: 2560, height: 1440),
                VirtualScreenConfig(x: 0, y: 1440, width: 1280, height: 1080),
                VirtualScreenConfig(x: 1280, y: 1440, width: 1280, height: 1080)
            ],
            primaryIndex: 0,
            isBuiltIn: true
        )
    ]

    static func makeEmptyCustom(existingNames: [String]) -> DisplayPreset {
        var candidate = "カスタム構成"
        var suffix = 2
        while existingNames.contains(candidate) {
            candidate = "カスタム構成 \(suffix)"
            suffix += 1
        }
        return DisplayPreset(
            id: "custom.\(UUID().uuidString)",
            name: candidate,
            screens: [
                VirtualScreenConfig(x: 0, y: 0, width: 1920, height: 1080),
                VirtualScreenConfig(x: 1920, y: 0, width: 1920, height: 1080)
            ],
            primaryIndex: 0,
            isBuiltIn: false
        )
    }
}

import AppKit

/// EQ-style mic-activity meter: five rounded vertical bars whose heights
/// track a 0..1 level, center-weighted so the cluster reads as an organic
/// "listening" visual. Opacity rises with level.
final class LevelMeterView: NSView {
    private static let weights: [CGFloat] = [0.5, 0.8, 1.0, 0.8, 0.5]
    private static let barW: CGFloat = 3.0
    private static let gap: CGFloat = 3.5
    private static let minH: CGFloat = 4.0

    private var level: CGFloat = 0
    private var phase: CGFloat = 0
    private var processingTimer: Timer?

    /// Wave animation across the bars while the transcript is finalized —
    /// replaces the mic level, which is silent after the trigger releases.
    func startProcessing() {
        guard processingTimer == nil else { return }
        phase = 0
        let timer = Timer(timeInterval: 1.0 / 30.0, target: self,
                          selector: #selector(processingTick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        processingTimer = timer
    }

    func stopProcessing() {
        processingTimer?.invalidate()
        processingTimer = nil
        level = 0
        needsDisplay = true
    }

    @objc private func processingTick() {
        phase += 0.22
        needsDisplay = true
    }

    func setLevel(_ newLevel: Double) {
        guard processingTimer == nil else { return }
        let lvl = CGFloat(max(0, min(1, newLevel)))
        // Skip redraws for imperceptible changes, but always honor a
        // return-to-zero so the meter settles.
        if abs(lvl - level) < 0.01 && !(lvl == 0 && level != 0) { return }
        level = lvl
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let n = Self.weights.count
        let totalW = CGFloat(n) * Self.barW + CGFloat(n - 1) * Self.gap
        let x0 = (bounds.width - totalW) / 2
        let cy = bounds.height / 2
        let maxH = bounds.height
        let processing = processingTimer != nil
        for (i, weight) in Self.weights.enumerated() {
            let lvl: CGFloat
            if processing {
                let wave = (sin(phase - CGFloat(i) * 0.85) + 1) / 2  // 0..1
                lvl = weight * (0.25 + 0.55 * wave)
            } else {
                lvl = level * weight
            }
            let h = Self.minH + lvl * (maxH - Self.minH)
            let x = x0 + CGFloat(i) * (Self.barW + Self.gap)
            let rect = NSRect(x: x, y: cy - h / 2, width: Self.barW, height: h)
            let path = NSBezierPath(roundedRect: rect, xRadius: Self.barW / 2, yRadius: Self.barW / 2)
            OverlayTheme.ink(alpha: 0.22 + 0.63 * min(1, lvl)).setFill()
            path.fill()
        }
    }
}

/// Theme helpers shared by the HUD views.
enum OverlayTheme {
    static var isDark: Bool {
        if let style = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") {
            return style.lowercased().contains("dark")
        }
        return NSApp.effectiveAppearance.name.rawValue.contains("Dark")
    }

    /// Near-black on a light surface, near-white on a dark one.
    static func ink(alpha: CGFloat = 0.55) -> NSColor {
        NSColor(calibratedWhite: isDark ? 1.0 : 0.0, alpha: alpha)
    }
}

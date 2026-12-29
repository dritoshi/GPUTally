import AppKit

enum MeterIcon {
    /// 上段 = 使った割合、下段 = 期間の経過割合。上が下より長ければ使いすぎのペース。
    static func meter(used: Double, elapsed: Double?) -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 16), flipped: false) { rect in
            func bar(y: CGFloat, height: CGFloat, fraction: Double) {
                let track = NSRect(x: 1, y: y, width: rect.width - 2, height: height)
                let path = NSBezierPath(roundedRect: track, xRadius: height / 2, yRadius: height / 2)
                NSColor.black.withAlphaComponent(0.28).setFill()
                path.fill()
                guard fraction > 0 else { return }
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                NSColor.black.setFill()
                NSRect(x: track.minX, y: y, width: track.width * min(fraction, 1), height: height).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            if let elapsed {
                bar(y: 8, height: 5, fraction: used)
                bar(y: 3, height: 3, fraction: elapsed)
            } else {
                bar(y: 5, height: 6, fraction: used)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    static let limitSymbol = "exclamationmark.octagon.fill"

    /// 上限まで使ったとき。棒は100%で止まって超えたことがわからないので、形を変える。
    static func limitReached() -> NSImage {
        let image = NSImage(systemSymbolName: limitSymbol, accessibilityDescription: String(localized: "上限に達しています"))!
        image.isTemplate = true
        return image
    }

    static func plain() -> NSImage {
        let image = NSImage(systemSymbolName: "memorychip", accessibilityDescription: "GPU")!
        image.isTemplate = true
        return image
    }
}

import AppKit
import CoreGraphics

/// Shotter のシンボル（点線の範囲選択の枠 ＋ 塗りつぶしのカメラ）。
///
/// メニューバーのアイコン・About の見出し・アプリアイコン（tools/generate-icon.swift）で
/// 同じ形を使うため、描き方をここ 1 か所にまとめている。色はどこにも持たず、呼び出し側が決める。
///
/// 形は 1024 × 1024 の下書き（y は下向き）の座標で書いてあり、余白を除いた
/// 136〜888 の範囲（`designBounds`）が、渡された矩形いっぱいに収まるよう拡大縮小する。
enum AppGlyph {

    /// 下書きのうち、実際に形がある範囲。
    static let designBounds = CGRect(x: 136, y: 136, width: 752, height: 752)

    /// 点線の太さ（下書きの座標）。
    private static let strokeWidth: CGFloat = 68

    /// `rect` いっぱいに形を描く。`context` は y が上向き（AppKit・Core Graphics の既定）であること。
    static func draw(in context: CGContext, rect: CGRect, color: CGColor) {
        let scale = min(rect.width / designBounds.width, rect.height / designBounds.height)
        let drawnSize = CGSize(width: designBounds.width * scale, height: designBounds.height * scale)
        let origin = CGPoint(x: rect.midX - drawnSize.width / 2, y: rect.midY - drawnSize.height / 2)

        context.saveGState()
        defer { context.restoreGState() }

        // 下書きの座標（y 下向き）→ 描画先（y 上向き）。
        context.translateBy(x: origin.x, y: origin.y + drawnSize.height)
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -designBounds.minX, y: -designBounds.minY)

        context.setFillColor(color)
        context.setStrokeColor(color)

        // 点線の枠。角は L 字、辺は丸い端の短い線。右下はカメラが占めるので描かない。
        context.addPath(framePath)
        context.setLineWidth(strokeWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()

        // カメラ。レンズは輪の部分だけくり抜く（偶奇規則）。
        context.addPath(cameraPath)
        context.fillPath(using: .evenOdd)
    }

    /// メニューバー用のテンプレート画像。ライト/ダークモードに合わせて macOS が着色する。
    static func templateImage(pointSize: CGFloat, accessibilityDescription: String? = nil) -> NSImage {
        let size = NSSize(width: pointSize, height: pointSize)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            draw(in: context, rect: rect, color: .black)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    // MARK: - 形（下書きの座標）

    private static var framePath: CGPath {
        let path = CGMutablePath()
        let left: CGFloat = 170, top: CGFloat = 170, right: CGFloat = 854, bottom: CGFloat = 854
        let cornerRadius = strokeWidth / 2

        func corner(from start: CGPoint, through vertex: CGPoint, to end: CGPoint) {
            path.move(to: start)
            path.addArc(tangent1End: vertex, tangent2End: end, radius: cornerRadius)
            path.addLine(to: end)
        }
        func dash(_ a: CGPoint, _ b: CGPoint) {
            path.move(to: a)
            path.addLine(to: b)
        }

        // 角（左上・右上・左下）
        corner(from: CGPoint(x: left, y: 238), through: CGPoint(x: left, y: top), to: CGPoint(x: 238, y: top))
        corner(from: CGPoint(x: 786, y: top), through: CGPoint(x: right, y: top), to: CGPoint(x: right, y: 238))
        corner(from: CGPoint(x: left, y: 786), through: CGPoint(x: left, y: bottom), to: CGPoint(x: 238, y: bottom))

        // 上辺
        dash(CGPoint(x: 375, y: top), CGPoint(x: 443, y: top))
        dash(CGPoint(x: 579, y: top), CGPoint(x: 647, y: top))
        // 左辺
        dash(CGPoint(x: left, y: 375), CGPoint(x: left, y: 443))
        dash(CGPoint(x: left, y: 579), CGPoint(x: left, y: 647))
        // 右辺（下半分はカメラ）
        dash(CGPoint(x: right, y: 375), CGPoint(x: right, y: 443))

        return path
    }

    private static var cameraPath: CGPath {
        let path = CGMutablePath()

        // 本体
        path.addRoundedRect(in: CGRect(x: 341, y: 546, width: 547, height: 342), cornerWidth: 38, cornerHeight: 38)

        // 上の出っ張り（ファインダー部）。本体と重ねると偶奇規則で抜けるので、本体の上辺に接するだけにする。
        path.move(to: CGPoint(x: 436, y: 546))
        path.addCurve(to: CGPoint(x: 497, y: 512), control1: CGPoint(x: 462, y: 546), control2: CGPoint(x: 485, y: 532))
        path.addLine(to: CGPoint(x: 505, y: 497))
        path.addCurve(to: CGPoint(x: 531, y: 478), control1: CGPoint(x: 510, y: 486), control2: CGPoint(x: 519, y: 478))
        path.addLine(to: CGPoint(x: 695, y: 478))
        path.addCurve(to: CGPoint(x: 721, y: 497), control1: CGPoint(x: 707, y: 478), control2: CGPoint(x: 716, y: 486))
        path.addLine(to: CGPoint(x: 729, y: 512))
        path.addCurve(to: CGPoint(x: 790, y: 546), control1: CGPoint(x: 741, y: 532), control2: CGPoint(x: 764, y: 546))
        path.closeSubpath()

        // レンズ: 外側の円でくり抜き、内側の円で塗り戻す。
        let lensCenter = CGPoint(x: 614, y: 716)
        path.addEllipse(in: CGRect(x: lensCenter.x - 137, y: lensCenter.y - 137, width: 274, height: 274))
        path.addEllipse(in: CGRect(x: lensCenter.x - 68, y: lensCenter.y - 68, width: 136, height: 136))

        return path
    }
}

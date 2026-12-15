import AppKit
import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal

// MARK: - 1:1 `treesheet/src/style.css` Light & Dark Theme Tokens

enum WorkbenchPalette {
    private static func dynamicColor(lightHex: UInt32, lightAlpha: CGFloat = 1.0, darkHex: UInt32, darkAlpha: CGFloat = 1.0) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? darkHex : lightHex
            let alpha = isDark ? darkAlpha : lightAlpha
            let r = CGFloat((hex >> 16) & 0xff) / 255.0
            let g = CGFloat((hex >> 8) & 0xff) / 255.0
            let b = CGFloat(hex & 0xff) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
        }
    }

    static let chromeNS = dynamicColor(lightHex: 0xf6f6f8, darkHex: 0x292a2c)
    static let subtleNS = dynamicColor(lightHex: 0xededf0, darkHex: 0x222326)
    static let surfaceNS = dynamicColor(lightHex: 0xffffff, darkHex: 0x343538)
    static let textNS = dynamicColor(lightHex: 0x202124, darkHex: 0xf5f5f7)
    static let secondaryNS = dynamicColor(lightHex: 0x595b65, darkHex: 0xb9bbc3)
    static let lineNS = dynamicColor(lightHex: 0xd4d5da, darkHex: 0x494b50)
    static let hoverNS = dynamicColor(lightHex: 0xe4e5e9, darkHex: 0x44464b)
    static let accentNS = dynamicColor(lightHex: 0x1767b1, darkHex: 0x83bdff)
    static let tintNS = dynamicColor(lightHex: 0xe0edfa, darkHex: 0x263f5b)

    /// `--chrome` (`#f6f6f8` light / `#292a2c` dark)
    static var chrome: Color { Color(nsColor: chromeNS) }
    /// `--subtle` (`#ededf0` light / `#222326` dark)
    static var subtle: Color { Color(nsColor: subtleNS) }
    /// `--surface` (`#ffffff` light / `#343538` dark)
    static var surface: Color { Color(nsColor: surfaceNS) }
    /// `--text` (`#202124` light / `#f5f5f7` dark)
    static var text: Color { Color(nsColor: textNS) }
    /// `--secondary` (`#595b65` light / `#b9bbc3` dark)
    static var secondary: Color { Color(nsColor: secondaryNS) }
    /// `--line` (`#d4d5da` light / `#494b50` dark)
    static var line: Color { Color(nsColor: lineNS) }
    /// `--hover` (`#e4e5e9` light / `#44464b` dark)
    static var hover: Color { Color(nsColor: hoverNS) }
    /// `--accent` (`#1767b1` light / `#83bdff` dark)
    static var accent: Color { Color(nsColor: accentNS) }
    /// `--tint` (`#e0edfa` light / `#263f5b` dark)
    static var tint: Color { Color(nsColor: tintNS) }

    /// `#247ac3` split-drop preview border & tab insertion indicator (`style.css` lines 311–354)
    static let dropBorder = Color(.sRGB, red: Double(0x24) / 255.0, green: Double(0x7a) / 255.0, blue: Double(0xc3) / 255.0, opacity: 1.0)
    static let dropFill = Color(.sRGB, red: Double(0x24) / 255.0, green: Double(0x7a) / 255.0, blue: Double(0xc3) / 255.0, opacity: 0.11)
    static let primaryActionBlue = Color(.sRGB, red: Double(0x21) / 255.0, green: Double(0x66) / 255.0, blue: Double(0xa9) / 255.0, opacity: 1.0)
}

// MARK: - 1:1 Vector Tool Icons (`Toolbar.tsx` & `FormatInspector.tsx`)

enum WorkbenchIconKind: Hashable {
    case outline
    case folder
    case save
    case undo
    case redo
    case zoomout
    case zoomin
    case grid
    case photo
    case find
    case format
    case more
    case next
    case prev
    case close
    case bold
    case italic
    case underline
    case strikethrough
    case typewriter
    case link
    case note
    case alignauto
    case alignleft
    case aligncenter
    case alignright
    case valignauto
    case aligntop
    case alignmiddle
    case alignbottom
}

struct ToolIconView: View {
    let icon: WorkbenchIconKind
    var size: CGFloat = 18

    var body: some View {
        Canvas { ctx, canvasSize in
            let scale = min(canvasSize.width, canvasSize.height) / 24.0
            let strokeStyle = StrokeStyle(lineWidth: 1.65 * scale, lineCap: .round, lineJoin: .round)
            let shading = GraphicsContext.Shading.foreground

            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * scale, y: y * scale)
            }

            func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: x * scale, y: y * scale, width: w * scale, height: h * scale)
            }

            switch icon {
            case .outline:
                var p = Path()
                p.addRoundedRect(in: rect(3, 3, 18, 18), cornerSize: CGSize(width: 3.5 * scale, height: 3.5 * scale))
                p.move(to: pt(10, 3))
                p.addLine(to: pt(10, 21))
                p.move(to: pt(10, 11))
                p.addLine(to: pt(21, 11))
                p.move(to: pt(15, 11))
                p.addLine(to: pt(15, 21))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .folder:
                var p = Path()
                p.move(to: pt(3, 7))
                p.addLine(to: pt(3, 5.5))
                p.addQuadCurve(to: pt(4.5, 4), control: pt(3, 4))
                p.addLine(to: pt(9, 4))
                p.addLine(to: pt(11, 6))
                p.addLine(to: pt(19.5, 6))
                p.addQuadCurve(to: pt(21, 7.5), control: pt(21, 6))
                p.addLine(to: pt(21, 9))
                p.addRoundedRect(in: rect(2.8, 8.8, 18.0, 10.7), cornerSize: CGSize(width: 1.6 * scale, height: 1.6 * scale))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .save:
                var p = Path()
                p.move(to: pt(12, 3))
                p.addLine(to: pt(12, 14))
                p.move(to: pt(8, 10))
                p.addLine(to: pt(12, 14))
                p.addLine(to: pt(16, 10))
                p.move(to: pt(4, 15))
                p.addLine(to: pt(4, 18.5))
                p.addQuadCurve(to: pt(5.5, 20), control: pt(4, 20))
                p.addLine(to: pt(18.5, 20))
                p.addQuadCurve(to: pt(20, 18.5), control: pt(20, 20))
                p.addLine(to: pt(20, 15))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .undo:
                var p = Path()
                p.move(to: pt(8, 5))
                p.addLine(to: pt(3, 10))
                p.addLine(to: pt(8, 15))
                p.move(to: pt(3.5, 10))
                p.addLine(to: pt(15, 10))
                p.addArc(center: pt(15, 15.5), radius: 5.5 * scale, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .redo:
                var p = Path()
                p.move(to: pt(16, 5))
                p.addLine(to: pt(21, 10))
                p.addLine(to: pt(16, 15))
                p.move(to: pt(20.5, 10))
                p.addLine(to: pt(9, 10))
                p.addArc(center: pt(9, 15.5), radius: 5.5 * scale, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: true)
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .zoomout:
                var p = Path()
                p.addEllipse(in: rect(3.5, 3.5, 14, 14))
                p.move(to: pt(16, 16))
                p.addLine(to: pt(21, 21))
                p.move(to: pt(7.5, 10.5))
                p.addLine(to: pt(13.5, 10.5))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .zoomin:
                var p = Path()
                p.addEllipse(in: rect(3.5, 3.5, 14, 14))
                p.move(to: pt(16, 16))
                p.addLine(to: pt(21, 21))
                p.move(to: pt(7.5, 10.5))
                p.addLine(to: pt(13.5, 10.5))
                p.move(to: pt(10.5, 7.5))
                p.addLine(to: pt(10.5, 13.5))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .grid:
                var p = Path()
                p.addRoundedRect(in: rect(3, 4, 18, 16), cornerSize: CGSize(width: 2.5 * scale, height: 2.5 * scale))
                p.move(to: pt(3, 10))
                p.addLine(to: pt(21, 10))
                p.move(to: pt(10, 10))
                p.addLine(to: pt(10, 20))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .photo:
                var p = Path()
                p.addRoundedRect(in: rect(3, 4, 18, 16), cornerSize: CGSize(width: 2.5 * scale, height: 2.5 * scale))
                p.addEllipse(in: rect(6.8, 7.8, 2.4, 2.4))
                p.move(to: pt(4, 18))
                p.addLine(to: pt(9, 13))
                p.addLine(to: pt(12, 16))
                p.addLine(to: pt(16, 10))
                p.addLine(to: pt(21, 16))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .find:
                var p = Path()
                p.addEllipse(in: rect(3.4, 3.4, 14.2, 14.2))
                p.move(to: pt(16, 16))
                p.addLine(to: pt(21, 21))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .format:
                var p = Path()
                p.addRoundedRect(in: rect(3, 4, 18, 16), cornerSize: CGSize(width: 3 * scale, height: 3 * scale))
                p.move(to: pt(14, 4))
                p.addLine(to: pt(14, 20))
                p.move(to: pt(16.5, 9))
                p.addLine(to: pt(18.5, 9))
                p.move(to: pt(16.5, 12))
                p.addLine(to: pt(18.5, 12))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .more:
                for cx in [5.0, 12.0, 19.0] {
                    let dot = Path(ellipseIn: rect(cx - 1.6, 10.4, 3.2, 3.2))
                    ctx.fill(dot, with: shading)
                }

            case .next:
                var p = Path()
                p.move(to: pt(9, 5))
                p.addLine(to: pt(16, 12))
                p.addLine(to: pt(9, 19))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .prev:
                var p = Path()
                p.move(to: pt(15, 5))
                p.addLine(to: pt(8, 12))
                p.addLine(to: pt(15, 19))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .close:
                var p = Path()
                p.move(to: pt(6, 6))
                p.addLine(to: pt(18, 18))
                p.move(to: pt(18, 6))
                p.addLine(to: pt(6, 18))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .bold:
                var p = Path()
                p.move(to: pt(7, 5))
                p.addLine(to: pt(13.5, 5))
                p.addArc(center: pt(13.5, 8.5), radius: 3.5 * scale, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
                p.addLine(to: pt(7, 12))
                p.move(to: pt(7, 12))
                p.addLine(to: pt(14.5, 12))
                p.addArc(center: pt(14.5, 15.5), radius: 3.5 * scale, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
                p.addLine(to: pt(7, 19))
                p.addLine(to: pt(7, 5))
                ctx.stroke(p, with: shading, style: StrokeStyle(lineWidth: 2.1 * scale, lineCap: .round, lineJoin: .round))

            case .italic:
                var p = Path()
                p.move(to: pt(10, 5))
                p.addLine(to: pt(18, 5))
                p.move(to: pt(6, 19))
                p.addLine(to: pt(14, 19))
                p.move(to: pt(14, 5))
                p.addLine(to: pt(10, 19))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .underline:
                var p = Path()
                p.move(to: pt(6.5, 4.5))
                p.addLine(to: pt(6.5, 11))
                p.addArc(center: pt(12, 11), radius: 5.5 * scale, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: true)
                p.addLine(to: pt(17.5, 4.5))
                p.move(to: pt(5, 20))
                p.addLine(to: pt(19, 20))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .strikethrough:
                var p = Path()
                p.move(to: pt(4, 12))
                p.addLine(to: pt(20, 12))
                p.move(to: pt(16, 6.5))
                p.addQuadCurve(to: pt(8, 8), control: pt(12, 4))
                p.addQuadCurve(to: pt(12, 12), control: pt(8, 11))
                p.move(to: pt(12, 12))
                p.addQuadCurve(to: pt(16, 16.5), control: pt(16, 13))
                p.addQuadCurve(to: pt(8, 17.5), control: pt(12, 20))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .typewriter:
                var p = Path()
                p.move(to: pt(8.5, 7))
                p.addLine(to: pt(4, 12))
                p.addLine(to: pt(8.5, 17))
                p.move(to: pt(15.5, 7))
                p.addLine(to: pt(20, 12))
                p.addLine(to: pt(15.5, 17))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .link:
                var p = Path()
                p.move(to: pt(10, 14))
                p.addLine(to: pt(14, 10))
                p.move(to: pt(8.5, 11))
                p.addLine(to: pt(6.2, 13.3))
                p.addArc(center: pt(8.7, 15.8), radius: 3.5 * scale, startAngle: .degrees(225), endAngle: .degrees(45), clockwise: true)
                p.addLine(to: pt(13.5, 16))
                p.move(to: pt(15.5, 13))
                p.addLine(to: pt(17.8, 10.7))
                p.addArc(center: pt(15.3, 8.2), radius: 3.5 * scale, startAngle: .degrees(45), endAngle: .degrees(225), clockwise: true)
                p.addLine(to: pt(10.5, 8))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .note:
                var p = Path()
                p.addRoundedRect(in: rect(4, 4, 16, 16), cornerSize: CGSize(width: 2.5 * scale, height: 2.5 * scale))
                p.move(to: pt(8, 9))
                p.addLine(to: pt(16, 9))
                p.move(to: pt(8, 13))
                p.addLine(to: pt(16, 13))
                p.move(to: pt(8, 17))
                p.addLine(to: pt(13, 17))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .alignauto:
                var p = Path()
                p.move(to: pt(4, 6))
                p.addLine(to: pt(20, 6))
                p.move(to: pt(4, 10))
                p.addLine(to: pt(14, 10))
                p.move(to: pt(4, 14))
                p.addLine(to: pt(18, 14))
                p.move(to: pt(4, 18))
                p.addLine(to: pt(12, 18))
                p.move(to: pt(16.5, 18.5))
                p.addLine(to: pt(18.5, 13.5))
                p.addLine(to: pt(20.5, 18.5))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .alignleft:
                var p = Path()
                for (y, endX) in [(6.0, 20.0), (10.0, 14.0), (14.0, 20.0), (18.0, 15.0)] {
                    p.move(to: pt(4, y))
                    p.addLine(to: pt(endX, y))
                }
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .aligncenter:
                var p = Path()
                for (y, x1, x2) in [(6.0, 4.0, 20.0), (10.0, 7.0, 17.0), (14.0, 4.0, 20.0), (18.0, 7.0, 17.0)] {
                    p.move(to: pt(x1, y))
                    p.addLine(to: pt(x2, y))
                }
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .alignright:
                var p = Path()
                for (y, startX) in [(6.0, 4.0), (10.0, 10.0), (14.0, 4.0), (18.0, 9.0)] {
                    p.move(to: pt(startX, y))
                    p.addLine(to: pt(20, y))
                }
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .valignauto:
                var p = Path()
                p.move(to: pt(4, 5))
                p.addLine(to: pt(20, 5))
                p.move(to: pt(4, 19))
                p.addLine(to: pt(20, 19))
                p.move(to: pt(12, 8))
                p.addLine(to: pt(12, 16))
                p.move(to: pt(9.5, 10.5))
                p.addLine(to: pt(12, 8))
                p.addLine(to: pt(14.5, 10.5))
                p.move(to: pt(9.5, 13.5))
                p.addLine(to: pt(12, 16))
                p.addLine(to: pt(14.5, 13.5))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .aligntop:
                var p = Path()
                p.move(to: pt(4, 5))
                p.addLine(to: pt(20, 5))
                p.move(to: pt(12, 9))
                p.addLine(to: pt(12, 19))
                p.move(to: pt(8.5, 12.5))
                p.addLine(to: pt(12, 9))
                p.addLine(to: pt(15.5, 12.5))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .alignmiddle:
                var p = Path()
                p.move(to: pt(4, 12))
                p.addLine(to: pt(20, 12))
                p.move(to: pt(12, 4))
                p.addLine(to: pt(12, 9.5))
                p.move(to: pt(9.5, 7))
                p.addLine(to: pt(12, 9.5))
                p.addLine(to: pt(14.5, 7))
                p.move(to: pt(12, 20))
                p.addLine(to: pt(12, 14.5))
                p.move(to: pt(9.5, 17))
                p.addLine(to: pt(12, 14.5))
                p.addLine(to: pt(14.5, 17))
                ctx.stroke(p, with: shading, style: strokeStyle)

            case .alignbottom:
                var p = Path()
                p.move(to: pt(4, 19))
                p.addLine(to: pt(20, 19))
                p.move(to: pt(12, 5))
                p.addLine(to: pt(12, 15))
                p.move(to: pt(8.5, 11.5))
                p.addLine(to: pt(12, 15))
                p.addLine(to: pt(15.5, 11.5))
                ctx.stroke(p, with: shading, style: strokeStyle)
            }
        }
        .frame(width: size, height: size)
        .allowsHitTesting(false)
    }
}

// MARK: - Reusable `.tool`, `.segments .tool`, and `.panel-button` Controls (`style.css` lines 74–129)

struct WorkbenchToolButton: View {
    let icon: WorkbenchIconKind
    var caption: String? = nil
    var tooltip: String = ""
    var pressed: Bool = false
    var mixed: Bool = false
    var disabled: Bool = false
    var segmented: Bool = false
    var width: CGFloat = 30
    var height: CGFloat = 30
    var iconSize: CGFloat = 18
    let action: (_ recursive: Bool) -> Void

    @State private var isHovered: Bool = false

    private var foregroundColor: Color {
        if pressed || mixed {
            return WorkbenchPalette.accent
        }
        return WorkbenchPalette.text
    }

    private var backgroundFill: Color {
        if segmented {
            if pressed {
                return WorkbenchPalette.surface
            }
            if mixed {
                return WorkbenchPalette.tint.opacity(0.6)
            }
            if isHovered && !disabled {
                return WorkbenchPalette.hover
            }
            return Color.clear
        } else {
            if pressed || mixed {
                return WorkbenchPalette.tint
            }
            if isHovered && !disabled {
                return WorkbenchPalette.hover
            }
            return Color.clear
        }
    }

    var body: some View {
        Button {
            let recursive = NSEvent.modifierFlags.contains(.shift)
            action(recursive)
        } label: {
            ZStack(alignment: .bottomTrailing) {
                HStack(spacing: 5) {
                    ToolIconView(icon: icon, size: iconSize)
                    if let caption, !caption.isEmpty {
                        Text(caption)
                            .font(.system(size: segmented ? 12 : 13, weight: .medium))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(foregroundColor)
                .padding(.horizontal, caption == nil ? 0 : 8)
                .frame(
                    minWidth: caption == nil ? width : nil,
                    maxWidth: segmented ? .infinity : nil,
                    minHeight: height,
                    maxHeight: height
                )
                .background(
                    RoundedRectangle(cornerRadius: segmented ? 4 : 6)
                        .fill(backgroundFill)
                        .shadow(color: (segmented && pressed) ? Color.black.opacity(0.12) : .clear, radius: 1.5, x: 0, y: 1)
                )

                if mixed {
                    Circle()
                        .fill(WorkbenchPalette.accent)
                        .frame(width: 4.5, height: 4.5)
                        .padding(3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1.0)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(tooltip)
    }
}

struct WorkbenchPanelButton: View {
    let title: String
    var expanded: Bool = false
    var primary: Bool = false
    var disabled: Bool = false
    var fullWidth: Bool = false
    let action: () -> Void

    @State private var isHovered: Bool = false

    private var backgroundFill: Color {
        if primary {
            return WorkbenchPalette.primaryActionBlue
        }
        if expanded {
            return WorkbenchPalette.tint
        }
        if isHovered && !disabled {
            return WorkbenchPalette.hover
        }
        return WorkbenchPalette.surface
    }

    private var foregroundColor: Color {
        if primary {
            return .white
        }
        if expanded {
            return WorkbenchPalette.accent
        }
        return WorkbenchPalette.text
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: primary ? .medium : .regular))
                .foregroundStyle(foregroundColor)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(minHeight: 27)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(backgroundFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(primary ? Color.clear : WorkbenchPalette.line, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1.0)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Reliable First-Responder Canvas Focus Restoration Helper

@MainActor
enum WorkbenchFocusHelper {
    /// Restores keyboard first-responder status in `window` (or `NSApp.keyWindow`) to the active pane's `MetalCanvasView`
    /// (any `NSView` conforming to `NSTextInputClient` matching `activeDocumentID`).
    private static func collectCanvases(
        from view: NSView,
        metalCanvases: inout [MetalCanvasView],
        fallbackTextClients: inout [NSView]
    ) {
        if let mc = view as? MetalCanvasView {
            metalCanvases.append(mc)
        } else if view is NSTextInputClient, !(view is NSTextView) {
            fallbackTextClients.append(view)
        }
        for sub in view.subviews {
            collectCanvases(from: sub, metalCanvases: &metalCanvases, fallbackTextClients: &fallbackTextClients)
        }
    }

    static func restoreCanvasFocus(in explicitWindow: NSWindow? = nil, activeDocumentID: String? = nil) {
        let performFocus: @MainActor () -> Void = {
            guard let window = explicitWindow ?? NSApp.keyWindow ?? NSApp.mainWindow,
                  let root = window.contentView else {
                return
            }
            var metalCanvases: [MetalCanvasView] = []
            var fallbackTextClients: [NSView] = []
            collectCanvases(from: root, metalCanvases: &metalCanvases, fallbackTextClients: &fallbackTextClients)

            let target: NSView? =
                metalCanvases.first(where: { $0.configuration.isFocusedPane && (activeDocumentID == nil || $0.document.id == activeDocumentID) })
                ?? metalCanvases.first(where: { activeDocumentID != nil && $0.document.id == activeDocumentID })
                ?? metalCanvases.first(where: { $0.configuration.isFocusedPane })
                ?? metalCanvases.first
                ?? fallbackTextClients.first

            if let target, window.firstResponder !== target {
                window.makeFirstResponder(target)
            }
        }

        performFocus()
        DispatchQueue.main.async {
            performFocus()
        }
    }
}

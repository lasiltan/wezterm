import CoreText
import UIKit

struct CellMetrics {
    let width: CGFloat
    let height: CGFloat
    let ascent: CGFloat
}

func cellMetrics(font: UIFont) -> CellMetrics {
    let width = ("M" as NSString).size(withAttributes: [.font: font]).width
    return CellMetrics(width: ceil(width), height: ceil(font.lineHeight), ascent: ceil(font.ascender))
}

func gridSize(view: CGSize, metrics: CellMetrics) -> (cols: Int, rows: Int) {
    (max(10, Int(view.width / metrics.width)), max(4, Int(view.height / metrics.height)))
}

/// JetBrains Mono in four styles, each falling back to the Nerd Font symbols.
/// One per font size, so its line cache never mixes sizes.
final class TerminalFonts {
    let regular, bold, italic, boldItalic: UIFont
    /// Glyph lines by style + grapheme. The color comes from the context, so it is not in the key.
    private var lines: [String: CTLine] = [:]

    init(size: CGFloat) {
        func load(_ name: String) -> UIFont {
            let symbols = UIFontDescriptor(name: "SymbolsNFM", size: size)
            let desc = UIFontDescriptor(name: name, size: size)
                .addingAttributes([.cascadeList: [symbols]])
            // UIFont(descriptor:) never fails; check the bundled font is really there.
            return UIFont(name: name, size: size) != nil
                ? UIFont(descriptor: desc, size: size)
                : .monospacedSystemFont(ofSize: size, weight: .regular)
        }
        regular = load("JetBrainsMono-Regular")
        bold = load("JetBrainsMono-Bold")
        italic = load("JetBrainsMono-Italic")
        boldItalic = load("JetBrainsMono-BoldItalic")
    }

    func font(flags: UInt8) -> UIFont {
        switch (flags & 1 != 0, flags & 2 != 0) {
        case (true, true): boldItalic
        case (true, false): bold
        case (false, true): italic
        case (false, false): regular
        }
    }

    func line(_ text: String, flags: UInt8) -> CTLine {
        let key = "\(flags & 3)\(text)"
        if let line = lines[key] { return line }
        if lines.count >= 4096 { lines.removeAll() }  // simple bound
        let attrs: [NSAttributedString.Key: Any] = [
            kCTFontAttributeName as NSAttributedString.Key: font(flags: flags),
            kCTForegroundColorFromContextAttributeName as NSAttributedString.Key: true,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        lines[key] = line
        return line
    }
}

private func color(_ rgba: UInt32, alpha: CGFloat = 1) -> CGColor {
    func c(_ shift: UInt32) -> CGFloat { CGFloat((rgba >> shift) & 0xff) / 255 }
    return CGColor(srgbRed: c(24), green: c(16), blue: c(8), alpha: c(0) * alpha)
}

private let UNDERLINE: UInt8 = 4, STRIKE: UInt8 = 8, WIDE: UInt8 = 16, DIM: UInt8 = 32

/// Start column of each grapheme, per run. A WIDE run's graphemes take 2 columns each.
func glyphColumns(_ row: Row) -> [[Int]] {
    var col = 0
    return row.runs.map { run in
        let span = run.f & WIDE != 0 ? 2 : 1
        return run.t.map { _ in
            defer { col += span }
            return col
        }
    }
}

/// Draws the snapshot rows from the top of the context (UIKit, y down).
func drawSnapshot(_ snap: Snapshot, in ctx: CGContext, fonts: TerminalFonts, metrics m: CellMetrics) {
    // Runs end at a line's last cell; the rest of the view takes the default bg.
    ctx.setFillColor(color(snap.bg))
    ctx.fill(ctx.boundingBoxOfClipPath)
    ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    let cursorRow = Int(snap.cursor.y - snap.top)
    for (r, row) in snap.rows.enumerated() {
        let y = CGFloat(r) * m.height
        // Cell under the cursor: (text, fg, bg, flags).
        var cursorCell: (String, UInt32, UInt32, UInt8)?
        for (run, cols) in zip(row.runs, glyphColumns(row)) {
            guard let first = cols.first else { continue }
            let span = run.f & WIDE != 0 ? 2 : 1
            let x = CGFloat(first) * m.width
            let width = CGFloat(cols.count * span) * m.width
            ctx.setFillColor(color(run.bg))
            ctx.fill(CGRect(x: x, y: y, width: width, height: m.height))
            let fg = color(run.fg, alpha: run.f & DIM != 0 ? 0.5 : 1)
            // One line per grapheme keeps it on its cell (the font advance is not
            // the cell width) and draws no ligatures.
            ctx.setFillColor(fg)
            for (ch, col) in zip(run.t, cols) where ch != " " {
                ctx.textPosition = CGPoint(x: CGFloat(col) * m.width, y: y + m.ascent)
                CTLineDraw(fonts.line(String(ch), flags: run.f), ctx)
            }
            if run.f & (UNDERLINE | STRIKE) != 0 {
                if run.f & UNDERLINE != 0 {
                    ctx.fill(CGRect(x: x, y: y + m.ascent + 1, width: width, height: 1))
                }
                if run.f & STRIKE != 0 {
                    ctx.fill(CGRect(x: x, y: y + m.ascent - fonts.font(flags: run.f).xHeight / 2, width: width, height: 1))
                }
            }
            if r == cursorRow, cursorCell == nil,
                let i = cols.lastIndex(where: { $0 <= snap.cursor.x }),
                snap.cursor.x < cols[i] + span
            {
                cursorCell = (String(run.t[run.t.index(run.t.startIndex, offsetBy: i)]), run.fg, run.bg, run.f)
            }
        }
        if r == cursorRow, snap.cursor.visible {
            drawCursor(snap.cursor, cell: cursorCell, y: y, in: ctx, fonts: fonts, metrics: m)
        }
    }
}

private func drawCursor(
    _ cursor: Cursor, cell: (String, UInt32, UInt32, UInt8)?, y: CGFloat,
    in ctx: CGContext, fonts: TerminalFonts, metrics m: CellMetrics
) {
    let x = CGFloat(cursor.x) * m.width
    // Past the end of the line there is no cell, so no colors to invert.
    let fg = cell.map { color($0.1) } ?? CGColor(gray: 0.85, alpha: 1)
    ctx.setFillColor(fg)
    switch cursor.shape {
    case .block:
        ctx.fill(CGRect(x: x, y: y, width: m.width, height: m.height))
        if let (text, _, bg, flags) = cell {
            ctx.setFillColor(color(bg))
            ctx.textPosition = CGPoint(x: x, y: y + m.ascent)
            CTLineDraw(fonts.line(text, flags: flags), ctx)
        }
    case .bar:
        ctx.fill(CGRect(x: x, y: y, width: 2, height: m.height))
    case .underline:
        ctx.fill(CGRect(x: x, y: y + m.height - 2, width: m.width, height: 2))
    }
}

import AppKit
import Combine
import CoreText
import SwiftUI

/// Draws a `TerminalFrame` with CoreText.
///
/// The view owns its `TerminalEmulator` and subscribes to the console byte
/// stream directly, so guest output becomes terminal state without a pty, a
/// temporary file, or a helper process in between.
///
/// Rendering uses libghostty-vt's per-row dirty tracking to invalidate only
/// changed bands, clips `draw(_:)` to `dirtyRect`, renders ASCII runs directly
/// through precomputed glyph tables and `CTFontDrawGlyphs`, and coalesces
/// continuous output bursts to display refresh rate (~60 Hz).
final class TerminalView: NSView {
    private let emulator: TerminalEmulator
    private let metrics: Metrics
    private var cancellable: AnyCancellable?
    private var scrollRowsPending: CGFloat = 0
    private var scaleApplied: CGFloat = 0

    private var latestFrame: TerminalFrame
    private var hasPendingChanges = false
    private var lastFlushTimeNs: UInt64 = 0
    private var pendingRedrawWorkItem: DispatchWorkItem?

    private var glyphBuffer: [CGGlyph] = []
    private var positionBuffer: [CGPoint] = []
    private var colorCache: [UInt32: CGColor] = [:]
    private var ctLineCache: [CTLineCacheKey: CTLine] = [:]

    private static let fontSizePoints: CGFloat = 12
    private static let minFrameIntervalNs: UInt64 = 16_000_000
    private static let maxColorCacheEntries = 512
    private static let maxLineCacheEntries = 512

    /// Thickness of underlines, strikethroughs, and bar cursors.
    private static let rulePoints: CGFloat = 1

    private struct CTLineCacheKey: Hashable {
        let text: String
        let styleMask: UInt8
        let colorKey: UInt32
    }

    init(initialOutput: Data, events: AnyPublisher<ConsoleEvent, Never>) {
        self.metrics = Metrics(fontSizePoints: Self.fontSizePoints)
        self.emulator = TerminalEmulator(cols: 80, rows: 24)
        self.latestFrame = TerminalFrame.empty(
            background: TerminalEmulator.defaultBackground,
            foreground: TerminalEmulator.defaultForeground
        )
        super.init(frame: .zero)

        glyphBuffer.reserveCapacity(128)
        positionBuffer.reserveCapacity(128)

        emulator.write(initialOutput)
        latestFrame = emulator.updateFrame().frame

        // Console events are published from `@MainActor` `VM`; sink directly to
        // avoid a redundant DispatchQueue.main.async hop on every chunk.
        cancellable = events.sink { [weak self] event in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.apply(event) }
            } else {
                DispatchQueue.main.async { self?.apply(event) }
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        pendingRedrawWorkItem?.cancel()
    }

    override var isFlipped: Bool { true }

    override var isOpaque: Bool { true }

    override func layout() {
        super.layout()
        resizeGrid()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resizeGrid()
    }

    override func scrollWheel(with event: NSEvent) {
        // Precise deltas are in points; legacy wheels already report lines.
        let rows =
            event.hasPreciseScrollingDeltas
            ? event.scrollingDeltaY / metrics.cellHeight
            : event.scrollingDeltaY
        scrollRowsPending += rows

        let whole = scrollRowsPending.rounded(.towardZero)
        guard whole != 0 else { return }
        scrollRowsPending -= whole

        // A positive delta means the content moves down, which walks back into
        // scrollback; libghostty-vt counts that direction as negative.
        emulator.scroll(rows: -Int(whole))
        hasPendingChanges = true
        flushPendingChanges()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        let frame = latestFrame
        context.setFillColor(cgColor(frame.background))
        context.fill(dirtyRect)

        guard !frame.rowRuns.isEmpty else { return }
        let firstRow = max(0, Int(floor(dirtyRect.minY / metrics.cellHeight)))
        let maxRow = min(
            frame.rowRuns.count - 1,
            Int(floor(max(0, dirtyRect.maxY - 0.001) / metrics.cellHeight))
        )
        guard firstRow <= maxRow else { return }

        for row in firstRow...maxRow {
            let top = CGFloat(row) * metrics.cellHeight
            guard top < bounds.height else { break }
            for run in frame.rowRuns[row] where run.background != nil {
                context.setFillColor(cgColor(run.background!))
                context.fill(rect(column: run.column, columns: run.columns, top: top))
            }
        }

        for row in firstRow...maxRow {
            let top = CGFloat(row) * metrics.cellHeight
            guard top < bounds.height else { break }
            for run in frame.rowRuns[row] {
                draw(run: run, top: top, in: context)
            }
        }

        if let cursor = frame.cursor, cursor.row >= firstRow, cursor.row <= maxRow {
            draw(cursor: cursor, foreground: frame.foreground, in: context)
        }
    }

    private func apply(_ event: ConsoleEvent) {
        switch event {
        case .output(let data):
            emulator.write(data)
        case .clear:
            emulator.reset()
        }
        hasPendingChanges = true
        scheduleRedraw()
    }

    private func scheduleRedraw() {
        guard pendingRedrawWorkItem == nil else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now &- lastFlushTimeNs
        if elapsed >= Self.minFrameIntervalNs {
            flushPendingChanges()
            return
        }

        let delayNs = Self.minFrameIntervalNs - elapsed
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRedrawWorkItem = nil
            guard self.hasPendingChanges else { return }
            self.flushPendingChanges()
        }
        pendingRedrawWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .nanoseconds(Int(delayNs)),
            execute: item
        )
    }

    private func flushPendingChanges() {
        hasPendingChanges = false
        lastFlushTimeNs = DispatchTime.now().uptimeNanoseconds
        let update = emulator.updateFrame()
        latestFrame = update.frame

        if update.fullRedraw {
            needsDisplay = true
            return
        }

        guard !update.dirtyRows.isEmpty else { return }
        for range in update.dirtyRows.rangeView {
            let dirty = CGRect(
                x: 0,
                y: CGFloat(range.lowerBound) * metrics.cellHeight,
                width: bounds.width,
                height: CGFloat(range.count) * metrics.cellHeight
            )
            setNeedsDisplay(dirty)
        }
    }

    private func resizeGrid() {
        let cols = Int(floor(bounds.width / metrics.cellWidth))
        let rows = Int(floor(bounds.height / metrics.cellHeight))
        guard cols > 0, rows > 0 else { return }
        let scale = window?.backingScaleFactor ?? 1
        guard cols != emulator.cols || rows != emulator.rows || scale != scaleApplied else {
            return
        }

        scaleApplied = scale
        emulator.resize(
            cols: cols,
            rows: rows,
            cellWidthPx: Int((metrics.cellWidth * scale).rounded()),
            cellHeightPx: Int((metrics.cellHeight * scale).rounded())
        )
        pendingRedrawWorkItem?.cancel()
        pendingRedrawWorkItem = nil
        latestFrame = emulator.updateFrame().frame
        hasPendingChanges = false
        lastFlushTimeNs = DispatchTime.now().uptimeNanoseconds
        needsDisplay = true
    }

    private func rect(column: Int, columns: Int, top: CGFloat) -> CGRect {
        CGRect(
            x: CGFloat(column) * metrics.cellWidth,
            y: top,
            width: CGFloat(columns) * metrics.cellWidth,
            height: metrics.cellHeight
        )
    }

    private func draw(run: TerminalFrame.Run, top: CGFloat, in context: CGContext) {
        let x = CGFloat(run.column) * metrics.cellWidth

        if !run.text.isEmpty {
            let alphaByte: UInt8 = run.attributes.contains(.faint) ? 153 : 255
            let colorKey = Self.colorKey(run.foreground, alphaByte: alphaByte)
            let color = cgColor(run.foreground, alphaByte: alphaByte, key: colorKey)

            if run.isASCII,
                drawASCIIRun(
                    run.text,
                    attributes: run.attributes,
                    color: color,
                    x: x,
                    baselineY: top + metrics.ascent,
                    in: context
                )
            {
                // Rendered via precomputed glyph table without CoreText shaping.
            } else {
                drawFallbackRun(
                    run.text,
                    attributes: run.attributes,
                    color: color,
                    colorKey: colorKey,
                    x: x,
                    baselineY: top + metrics.ascent,
                    in: context
                )
            }
        }

        let width = CGFloat(run.columns) * metrics.cellWidth
        if run.attributes.contains(.underline) {
            context.setFillColor(cgColor(run.foreground))
            context.fill(
                CGRect(
                    x: x,
                    y: top + metrics.underlinePosition,
                    width: width,
                    height: Self.rulePoints
                ))
        }
        if run.attributes.contains(.strikethrough) {
            context.setFillColor(cgColor(run.foreground))
            context.fill(
                CGRect(
                    x: x,
                    y: top + metrics.ascent * 0.65,
                    width: width,
                    height: Self.rulePoints
                ))
        }
    }

    private func drawASCIIRun(
        _ text: String,
        attributes: TerminalFrame.Attributes,
        color: CGColor,
        x: CGFloat,
        baselineY: CGFloat,
        in context: CGContext
    ) -> Bool {
        let variant = metrics.variant(for: attributes)
        glyphBuffer.removeAll(keepingCapacity: true)
        positionBuffer.removeAll(keepingCapacity: true)

        var offsetX: CGFloat = 0
        for byte in text.utf8 {
            if byte == 0x20 {
                offsetX += metrics.cellWidth
                continue
            }
            guard byte >= Metrics.asciiFirst, byte <= Metrics.asciiLast else {
                return false
            }
            let glyph = variant.asciiGlyphs[Int(byte - Metrics.asciiFirst)]
            guard glyph != 0 else { return false }
            glyphBuffer.append(glyph)
            positionBuffer.append(CGPoint(x: offsetX, y: 0))
            offsetX += metrics.cellWidth
        }

        guard !glyphBuffer.isEmpty else { return true }
        // In a flipped view, a text matrix with d = -1 and translation (x, baselineY)
        // places text-space (offsetX, 0) at (x + offsetX, baselineY) with upright glyphs.
        context.setFillColor(color)
        context.textMatrix = CGAffineTransform(
            a: 1,
            b: 0,
            c: 0,
            d: -1,
            tx: x,
            ty: baselineY
        )
        CTFontDrawGlyphs(variant.ctFont, glyphBuffer, positionBuffer, glyphBuffer.count, context)
        return true
    }

    private func drawFallbackRun(
        _ text: String,
        attributes: TerminalFrame.Attributes,
        color: CGColor,
        colorKey: UInt32,
        x: CGFloat,
        baselineY: CGFloat,
        in context: CGContext
    ) {
        let styleMask =
            attributes.rawValue
            & (TerminalFrame.Attributes.bold.rawValue | TerminalFrame.Attributes.italic.rawValue)
        let cacheKey = CTLineCacheKey(text: text, styleMask: styleMask, colorKey: colorKey)
        let line: CTLine
        if let cached = ctLineCache[cacheKey] {
            line = cached
        } else {
            let attributed = NSAttributedString(
                string: text,
                attributes: [
                    .font: metrics.font(for: attributes),
                    .foregroundColor: color,
                    // Ligatures would merge glyphs across cell boundaries.
                    .ligature: 0,
                ]
            )
            line = CTLineCreateWithAttributedString(attributed)
            if ctLineCache.count >= Self.maxLineCacheEntries {
                ctLineCache.removeAll(keepingCapacity: true)
            }
            ctLineCache[cacheKey] = line
        }

        // A flipped view puts the CTM's y axis the opposite way round from the
        // one glyph outlines are defined in; the text matrix cancels that out.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(line, context)
    }

    private func draw(
        cursor: TerminalFrame.Cursor,
        foreground: TerminalColor,
        in context: CGContext
    ) {
        let cell = rect(
            column: cursor.column,
            columns: 1,
            top: CGFloat(cursor.row) * metrics.cellHeight
        )
        guard cell.minY < bounds.height else { return }

        let cursorColor = cgColor(foreground, alphaByte: 179)
        context.setFillColor(cursorColor)
        switch cursor.style {
        case .block:
            context.fill(cell)
        case .blockHollow:
            context.setStrokeColor(cursorColor)
            context.setLineWidth(Self.rulePoints)
            context.stroke(cell.insetBy(dx: Self.rulePoints / 2, dy: Self.rulePoints / 2))
        case .bar:
            context.fill(
                CGRect(x: cell.minX, y: cell.minY, width: Self.rulePoints * 2, height: cell.height))
        case .underline:
            context.fill(
                CGRect(
                    x: cell.minX,
                    y: cell.maxY - Self.rulePoints * 2,
                    width: cell.width,
                    height: Self.rulePoints * 2
                ))
        }
    }

    private static func colorKey(_ color: TerminalColor, alphaByte: UInt8) -> UInt32 {
        (UInt32(color.r) << 24)
            | (UInt32(color.g) << 16)
            | (UInt32(color.b) << 8)
            | UInt32(alphaByte)
    }

    private func cgColor(
        _ color: TerminalColor,
        alphaByte: UInt8 = 255,
        key: UInt32? = nil
    ) -> CGColor {
        let resolvedKey = key ?? Self.colorKey(color, alphaByte: alphaByte)
        if let cached = colorCache[resolvedKey] {
            return cached
        }
        let created = CGColor(
            srgbRed: CGFloat(color.r) / 255,
            green: CGFloat(color.g) / 255,
            blue: CGFloat(color.b) / 255,
            alpha: CGFloat(alphaByte) / 255
        )
        if colorCache.count >= Self.maxColorCacheEntries {
            colorCache.removeAll(keepingCapacity: true)
        }
        colorCache[resolvedKey] = created
        return created
    }

    /// Cell geometry and the four font faces a terminal cell can ask for.
    ///
    /// The cell is the font's own advance and line height, not a rounded version
    /// of them. Rounding up would make every drawn run creep left of the grid
    /// that background fills and the cursor use, and would open hairlines
    /// between the box-drawing glyphs a console uses to draw tables. Taking the
    /// font's metrics verbatim keeps text, fills, and box drawing on one grid at
    /// the cost of cell edges that can land between pixels.
    ///
    /// Glyphs the face does not have are served by a fallback font whose advance
    /// need not be a whole number of cells. `TerminalFrame` keeps those cells in
    /// runs of their own so such a glyph can overhang its neighbour but cannot
    /// push the rest of the row out of the grid.
    private struct Metrics {
        static let asciiFirst: UInt8 = 0x20
        static let asciiLast: UInt8 = 0x7E
        static let asciiCount: Int = Int(asciiLast - asciiFirst) + 1

        struct FontVariant {
            let nsFont: NSFont
            let ctFont: CTFont
            let asciiGlyphs: [CGGlyph]

            init(nsFont: NSFont) {
                self.nsFont = nsFont
                let ctFont = nsFont as CTFont
                self.ctFont = ctFont

                var chars = [UniChar](repeating: 0, count: Metrics.asciiCount)
                for i in 0..<Metrics.asciiCount {
                    chars[i] = UniChar(Metrics.asciiFirst) + UniChar(i)
                }
                var glyphs = [CGGlyph](repeating: 0, count: Metrics.asciiCount)
                _ = CTFontGetGlyphsForCharacters(ctFont, chars, &glyphs, Metrics.asciiCount)
                self.asciiGlyphs = glyphs
            }
        }

        let cellWidth: CGFloat
        let cellHeight: CGFloat
        let ascent: CGFloat
        let underlinePosition: CGFloat

        private let regular: FontVariant
        private let bold: FontVariant
        private let italic: FontVariant
        private let boldItalic: FontVariant

        init(fontSizePoints: CGFloat) {
            let regularFont = NSFont.monospacedSystemFont(ofSize: fontSizePoints, weight: .regular)
            let boldFont = NSFont.monospacedSystemFont(ofSize: fontSizePoints, weight: .bold)
            let manager = NSFontManager.shared
            self.regular = FontVariant(nsFont: regularFont)
            self.bold = FontVariant(nsFont: boldFont)
            self.italic = FontVariant(
                nsFont: manager.convert(regularFont, toHaveTrait: .italicFontMask)
            )
            self.boldItalic = FontVariant(
                nsFont: manager.convert(boldFont, toHaveTrait: .italicFontMask)
            )

            let ctFont = regular.ctFont
            var character: UniChar = 0x4D  // "M"
            var glyph = CGGlyph()
            var advance = CGSize.zero
            if CTFontGetGlyphsForCharacters(ctFont, &character, &glyph, 1) {
                CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &advance, 1)
            }

            let ascent = CTFontGetAscent(ctFont)
            let descent = CTFontGetDescent(ctFont)
            let leading = CTFontGetLeading(ctFont)
            self.cellWidth = max(1, advance.width)
            self.cellHeight = max(1, ascent + descent + leading)
            self.ascent = ascent
            self.underlinePosition = min(
                self.cellHeight - TerminalView.rulePoints,
                ascent + descent * 0.5
            )
        }

        func variant(for attributes: TerminalFrame.Attributes) -> FontVariant {
            switch (attributes.contains(.bold), attributes.contains(.italic)) {
            case (true, true): return boldItalic
            case (true, false): return bold
            case (false, true): return italic
            case (false, false): return regular
            }
        }

        func font(for attributes: TerminalFrame.Attributes) -> NSFont {
            variant(for: attributes).nsFont
        }
    }
}

struct TerminalConsoleView: NSViewRepresentable {
    let initialOutput: Data
    let events: AnyPublisher<ConsoleEvent, Never>

    func makeNSView(context: Context) -> TerminalView {
        TerminalView(initialOutput: initialOutput, events: events)
    }

    func updateNSView(_ nsView: TerminalView, context: Context) {
        _ = nsView
        _ = context
    }
}

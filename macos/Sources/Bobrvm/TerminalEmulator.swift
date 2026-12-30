import Foundation
import GhosttyVt

/// An immutable snapshot of the terminal viewport.
///
/// Rows are lists of style runs rather than lists of cells: consecutive cells
/// that agree on color and attributes draw as one CoreText line, which keeps a
/// console row down to a handful of draw calls even though the guest writes it
/// one cell at a time.
///
/// `columns` is the run's width in cells and is authoritative for background
/// fills and hit testing. It can exceed the glyph count in `text` because a
/// wide character occupies two cells.
struct TerminalFrame {
    var cols: Int
    var rows: Int
    var background: TerminalColor
    var foreground: TerminalColor
    var rowRuns: [[Run]]
    var cursor: Cursor?

    struct Attributes: OptionSet, Hashable {
        let rawValue: UInt8

        static let bold = Attributes(rawValue: 1 << 0)
        static let italic = Attributes(rawValue: 1 << 1)
        static let faint = Attributes(rawValue: 1 << 2)
        static let underline = Attributes(rawValue: 1 << 3)
        static let strikethrough = Attributes(rawValue: 1 << 4)
    }

    struct Run {
        var column: Int
        var columns: Int
        var text: String
        var foreground: TerminalColor
        var background: TerminalColor?
        var attributes: Attributes
        var isASCII: Bool = true
    }

    struct Cursor: Equatable {
        var column: Int
        var row: Int
        var style: Style

        enum Style: Equatable {
            case bar
            case block
            case blockHollow
            case underline
        }
    }

    static func empty(background: TerminalColor, foreground: TerminalColor) -> TerminalFrame {
        TerminalFrame(
            cols: 0,
            rows: 0,
            background: background,
            foreground: foreground,
            rowRuns: [],
            cursor: nil
        )
    }
}

struct TerminalFrameUpdate {
    let frame: TerminalFrame
    let dirtyRows: IndexSet
    let fullRedraw: Bool
}

struct TerminalColor: Equatable, Hashable {
    var r: UInt8
    var g: UInt8
    var b: UInt8

    init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    init(_ rgb: GhosttyColorRgb) {
        self.init(r: rgb.r, g: rgb.g, b: rgb.b)
    }

    var ghostty: GhosttyColorRgb {
        GhosttyColorRgb(r: r, g: g, b: b)
    }
}

/// Bobrvm's owner of the libghostty-vt terminal.
///
/// libghostty-vt's C API is documented as unstable, so every call into it lives
/// in this file: guest bytes go in through `write(_:)` and the renderer reads
/// back plain Swift values through `frame()` / `updateFrame()`.
///
/// The terminal is output-only. No `write_pty` callback is installed, so device
/// queries the guest emits are parsed and discarded rather than answered; the
/// guest console is a log, not an interactive session.
///
/// Not thread-safe. Console events, writes, and drawing all happen on the main
/// thread.
/// `GhosttyStyleFlags` bits from ghostty/vt/style.h. Swift does not import
/// those cast macros, so they are mirrored here.
private enum StyleFlag {
    static let bold: GhosttyStyleFlags = 1 << 0
    static let italic: GhosttyStyleFlags = 1 << 1
    static let faint: GhosttyStyleFlags = 1 << 2
    static let inverse: GhosttyStyleFlags = 1 << 4
    static let invisible: GhosttyStyleFlags = 1 << 5
    static let strikethrough: GhosttyStyleFlags = 1 << 6
    static let underlineMask: GhosttyStyleFlags = 0x7 << 8
}

final class TerminalEmulator {
    private(set) var cols: Int
    private(set) var rows: Int

    private let terminal: GhosttyTerminal
    private let renderState: GhosttyRenderState
    private var rowIterator: GhosttyRenderStateRowIterator
    private var rowCells: GhosttyRenderStateRowCells
    private var utf8Scratch: [UInt8]
    private var asciiScratch: [UInt8]
    private var cellFastValues: [UnsafeMutableRawPointer?]
    private var cachedFrame: TerminalFrame
    private var cacheValid = false

    /// Ghostty's default palette, so the console looks like a terminal rather
    /// than inheriting whatever libghostty-vt happens to default to.
    static let defaultBackground = TerminalColor(r: 0x28, g: 0x2C, b: 0x34)
    static let defaultForeground = TerminalColor(r: 0xFF, g: 0xFF, b: 0xFF)

    /// A guest console exists to show boot logs, so retain enough history to
    /// hold one. libghostty prunes at page granularity, so the effective limit
    /// is somewhat higher than this.
    private static let scrollbackLinesMax = 10_000

    /// Grapheme clusters are bounded well below this; a cluster that does not
    /// fit is dropped rather than growing the scratch buffer mid-frame.
    private static let utf8ScratchBytes = 128

    /// Reusable key list for batch-reading core cell fields from GhosttyCell.
    private static let cellFastKeys: [GhosttyCellData] = [
        GHOSTTY_CELL_DATA_WIDE,
        GHOSTTY_CELL_DATA_CONTENT_TAG,
        GHOSTTY_CELL_DATA_CODEPOINT,
        GHOSTTY_CELL_DATA_HAS_STYLING,
    ]

    init(cols: Int, rows: Int) {
        self.cols = max(1, cols)
        self.rows = max(1, rows)
        self.utf8Scratch = [UInt8](repeating: 0, count: Self.utf8ScratchBytes)
        self.asciiScratch = []
        self.asciiScratch.reserveCapacity(self.cols)
        self.cellFastValues = [UnsafeMutableRawPointer?](
            repeating: nil,
            count: Self.cellFastKeys.count
        )
        self.cachedFrame = TerminalFrame.empty(
            background: Self.defaultBackground,
            foreground: Self.defaultForeground
        )

        var terminal: GhosttyTerminal?
        let terminalResult = ghostty_terminal_new(
            nil,
            &terminal,
            UInt16(self.cols),
            UInt16(self.rows)
        )
        guard terminalResult == GHOSTTY_SUCCESS, let terminal else {
            preconditionFailure("ghostty_terminal_new failed: \(terminalResult)")
        }
        self.terminal = terminal

        var renderState: GhosttyRenderState?
        let stateResult = ghostty_render_state_new(nil, &renderState)
        guard stateResult == GHOSTTY_SUCCESS, let renderState else {
            preconditionFailure("ghostty_render_state_new failed: \(stateResult)")
        }
        self.renderState = renderState

        // The iterator and cell cursor are allocated once and rebound to the
        // current frame by the render state on every query.
        var iterator: GhosttyRenderStateRowIterator?
        let iteratorResult = ghostty_render_state_row_iterator_new(nil, &iterator)
        guard iteratorResult == GHOSTTY_SUCCESS, let iterator else {
            preconditionFailure("ghostty_render_state_row_iterator_new failed: \(iteratorResult)")
        }
        self.rowIterator = iterator

        var cells: GhosttyRenderStateRowCells?
        let cellsResult = ghostty_render_state_row_cells_new(nil, &cells)
        guard cellsResult == GHOSTTY_SUCCESS, let cells else {
            preconditionFailure("ghostty_render_state_row_cells_new failed: \(cellsResult)")
        }
        self.rowCells = cells

        var scrollbackLines = Self.scrollbackLinesMax
        _ = ghostty_terminal_set(
            terminal,
            GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES,
            &scrollbackLines
        )

        var background = Self.defaultBackground.ghostty
        var foreground = Self.defaultForeground.ghostty
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &background)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &foreground)
    }

    deinit {
        ghostty_render_state_row_cells_free(rowCells)
        ghostty_render_state_row_iterator_free(rowIterator)
        ghostty_render_state_free(renderState)
        ghostty_terminal_free(terminal)
    }

    /// Feed guest bytes through the VT parser.
    ///
    /// This never fails: malformed input is the normal case for a console
    /// attached to an untrusted guest, and libghostty-vt is responsible for
    /// keeping its own state consistent.
    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            ghostty_terminal_vt_write(
                terminal,
                base.assumingMemoryBound(to: UInt8.self),
                raw.count
            )
        }
    }

    /// Resize the grid. Cell pixel dimensions are reported to the guest through
    /// in-band size reports and image protocols, so they are passed through even
    /// when the cell count is unchanged.
    func resize(cols: Int, rows: Int, cellWidthPx: Int, cellHeightPx: Int) {
        let cols = max(1, cols)
        let rows = max(1, rows)
        _ = ghostty_terminal_resize(
            terminal,
            UInt16(clamping: cols),
            UInt16(clamping: rows),
            UInt32(clamping: cellWidthPx),
            UInt32(clamping: cellHeightPx)
        )
        self.cols = cols
        self.rows = rows
        self.cacheValid = false
    }

    /// Scroll the viewport by whole rows. Negative scrolls toward scrollback.
    func scroll(rows delta: Int) {
        guard delta != 0 else { return }
        ghostty_terminal_scroll_viewport(
            terminal,
            GhosttyTerminalScrollViewport(
                tag: GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA,
                value: .init(delta: delta)
            )
        )
        self.cacheValid = false
    }

    func scrollToBottom() {
        ghostty_terminal_scroll_viewport(
            terminal,
            GhosttyTerminalScrollViewport(tag: GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM, value: .init(delta: 0))
        )
        self.cacheValid = false
    }

    /// Full reset (RIS). Clears the screen, the scrollback, and any mode the
    /// guest left set, which is what "clear console" should mean.
    func reset() {
        ghostty_terminal_reset(terminal)
        self.cacheValid = false
    }

    /// Snapshot the viewport for rendering.
    func frame() -> TerminalFrame {
        updateFrame().frame
    }

    /// Incrementally update the cached viewport snapshot using libghostty-vt's
    /// frame and per-row dirty tracking, returning the frame and dirty rows.
    func updateFrame() -> TerminalFrameUpdate {
        guard ghostty_render_state_update(renderState, terminal) == GHOSTTY_SUCCESS else {
            return TerminalFrameUpdate(frame: cachedFrame, dirtyRows: IndexSet(), fullRedraw: false)
        }

        var dirty = GHOSTTY_RENDER_STATE_DIRTY_FULL
        var cols: UInt16 = 0
        var rows: UInt16 = 0
        var background = GhosttyColorRgb()
        var foreground = GhosttyColorRgb()
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty)
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_COLS, &cols)
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_ROWS, &rows)
        _ = ghostty_render_state_get(
            renderState,
            GHOSTTY_RENDER_STATE_DATA_COLOR_BACKGROUND,
            &background
        )
        _ = ghostty_render_state_get(
            renderState,
            GHOSTTY_RENDER_STATE_DATA_COLOR_FOREGROUND,
            &foreground
        )

        let newCols = Int(cols)
        let newRows = Int(rows)
        let newBackground = TerminalColor(background)
        let newForeground = TerminalColor(foreground)
        let previousCursor = cachedFrame.cursor
        let newCursor = cursor()

        let fullRedraw =
            !cacheValid
            || dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL
            || newCols != cachedFrame.cols
            || newRows != cachedFrame.rows
            || newBackground != cachedFrame.background
            || newForeground != cachedFrame.foreground
            || cachedFrame.rowRuns.count != newRows

        if !fullRedraw && dirty == GHOSTTY_RENDER_STATE_DIRTY_FALSE {
            var dirtyRows = IndexSet()
            if previousCursor != newCursor {
                if let prev = previousCursor, prev.row < newRows {
                    dirtyRows.insert(prev.row)
                }
                if let next = newCursor, next.row < newRows {
                    dirtyRows.insert(next.row)
                }
                cachedFrame.cursor = newCursor
            }
            return TerminalFrameUpdate(frame: cachedFrame, dirtyRows: dirtyRows, fullRedraw: false)
        }

        cachedFrame.cols = newCols
        cachedFrame.rows = newRows
        cachedFrame.background = newBackground
        cachedFrame.foreground = newForeground
        cachedFrame.cursor = newCursor

        var iterator: GhosttyRenderStateRowIterator? = rowIterator
        guard
            ghostty_render_state_get(
                renderState,
                GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                &iterator
            ) == GHOSTTY_SUCCESS,
            let iterator
        else {
            return TerminalFrameUpdate(frame: cachedFrame, dirtyRows: IndexSet(), fullRedraw: true)
        }
        rowIterator = iterator

        var dirtyRows = IndexSet()
        if fullRedraw {
            cachedFrame.rowRuns.removeAll(keepingCapacity: true)
            cachedFrame.rowRuns.reserveCapacity(newRows)
            var rowIndex = 0
            while ghostty_render_state_row_iterator_next(iterator) {
                cachedFrame.rowRuns.append(
                    runs(
                        iterator: iterator,
                        foreground: newForeground,
                        background: newBackground
                    ))
                var cleanRow = false
                _ = ghostty_render_state_row_set(
                    iterator,
                    GHOSTTY_RENDER_STATE_ROW_OPT_DIRTY,
                    &cleanRow
                )
                dirtyRows.insert(rowIndex)
                rowIndex += 1
            }
        } else {
            var rowIndex = 0
            while ghostty_render_state_row_iterator_next(iterator) {
                var rowDirty = false
                _ = ghostty_render_state_row_get(
                    iterator,
                    GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY,
                    &rowDirty
                )
                if rowDirty {
                    cachedFrame.rowRuns[rowIndex] = runs(
                        iterator: iterator,
                        foreground: newForeground,
                        background: newBackground
                    )
                    var cleanRow = false
                    _ = ghostty_render_state_row_set(
                        iterator,
                        GHOSTTY_RENDER_STATE_ROW_OPT_DIRTY,
                        &cleanRow
                    )
                    dirtyRows.insert(rowIndex)
                }
                rowIndex += 1
            }
        }

        if previousCursor != newCursor {
            if let prev = previousCursor, prev.row < cachedFrame.rowRuns.count {
                dirtyRows.insert(prev.row)
            }
            if let next = newCursor, next.row < cachedFrame.rowRuns.count {
                dirtyRows.insert(next.row)
            }
        }

        var cleanDirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE
        _ = ghostty_render_state_set(
            renderState,
            GHOSTTY_RENDER_STATE_OPT_DIRTY,
            &cleanDirty
        )
        cacheValid = true

        return TerminalFrameUpdate(
            frame: cachedFrame,
            dirtyRows: dirtyRows,
            fullRedraw: fullRedraw
        )
    }

    private func cursor() -> TerminalFrame.Cursor? {
        var visible = false
        var inViewport = false
        _ = ghostty_render_state_get(
            renderState,
            GHOSTTY_RENDER_STATE_DATA_CURSOR_VISIBLE,
            &visible
        )
        _ = ghostty_render_state_get(
            renderState,
            GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_HAS_VALUE,
            &inViewport
        )
        guard visible, inViewport else { return nil }

        var x: UInt16 = 0
        var y: UInt16 = 0
        var style = GHOSTTY_CURSOR_STYLE_BLOCK
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_X, &x)
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_Y, &y)
        _ = ghostty_render_state_get(
            renderState,
            GHOSTTY_RENDER_STATE_DATA_CURSOR_VISUAL_STYLE,
            &style
        )

        let cursorStyle: TerminalFrame.Cursor.Style
        switch style {
        case GHOSTTY_CURSOR_STYLE_BAR: cursorStyle = .bar
        case GHOSTTY_CURSOR_STYLE_UNDERLINE: cursorStyle = .underline
        case GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW: cursorStyle = .blockHollow
        default: cursorStyle = .block
        }
        return TerminalFrame.Cursor(column: Int(x), row: Int(y), style: cursorStyle)
    }

    private func runs(
        iterator: GhosttyRenderStateRowIterator,
        foreground defaultForeground: TerminalColor,
        background defaultBackground: TerminalColor
    ) -> [TerminalFrame.Run] {
        var rawRow: GhosttyRow = 0
        var rowStyled = true
        if ghostty_render_state_row_get(
            iterator,
            GHOSTTY_RENDER_STATE_ROW_DATA_RAW,
            &rawRow
        ) == GHOSTTY_SUCCESS {
            _ = ghostty_row_get(rawRow, GHOSTTY_ROW_DATA_STYLED, &rowStyled)
        }

        var cells: GhosttyRenderStateRowCells? = rowCells
        guard
            ghostty_render_state_row_get(
                iterator,
                GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                &cells
            ) == GHOSTTY_SUCCESS,
            let cells
        else {
            return []
        }
        rowCells = cells

        var runs: [TerminalFrame.Run] = []
        var hasActiveASCII = false
        var asciiColumn = 0
        var asciiColumns = 0
        var asciiForeground = defaultForeground
        var asciiBackground: TerminalColor?
        var asciiAttributes: TerminalFrame.Attributes = []
        asciiScratch.removeAll(keepingCapacity: true)

        var pendingNonASCII: TerminalFrame.Run?
        var column = 0

        func flushASCII() {
            guard hasActiveASCII else { return }
            hasActiveASCII = false
            var end = asciiScratch.count
            var cols = asciiColumns
            if asciiBackground == nil
                && asciiAttributes.isDisjoint(with: [.underline, .strikethrough])
            {
                while end > 0, cols > 0, asciiScratch[end - 1] == 0x20 {
                    end -= 1
                    cols -= 1
                }
            }
            if end > 0 {
                let text = String(decoding: asciiScratch[0..<end], as: UTF8.self)
                runs.append(
                    TerminalFrame.Run(
                        column: asciiColumn,
                        columns: cols,
                        text: text,
                        foreground: asciiForeground,
                        background: asciiBackground,
                        attributes: asciiAttributes,
                        isASCII: true
                    ))
            }
            asciiScratch.removeAll(keepingCapacity: true)
        }

        func flushNonASCII() {
            if let run = pendingNonASCII {
                runs.append(run)
                pendingNonASCII = nil
            }
        }

        while ghostty_render_state_row_cells_next(cells) {
            var raw: GhosttyCell = 0
            var wide = GHOSTTY_CELL_WIDE_NARROW
            var contentTag = GHOSTTY_CELL_CONTENT_CODEPOINT
            var codepoint: UInt32 = 0
            var hasStyling = false

            if ghostty_render_state_row_cells_get(
                cells,
                GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW,
                &raw
            ) == GHOSTTY_SUCCESS {
                withUnsafeMutablePointer(to: &wide) { widePtr in
                    withUnsafeMutablePointer(to: &contentTag) { tagPtr in
                        withUnsafeMutablePointer(to: &codepoint) { cpPtr in
                            withUnsafeMutablePointer(to: &hasStyling) { stylePtr in
                                cellFastValues[0] = UnsafeMutableRawPointer(widePtr)
                                cellFastValues[1] = UnsafeMutableRawPointer(tagPtr)
                                cellFastValues[2] = UnsafeMutableRawPointer(cpPtr)
                                cellFastValues[3] = UnsafeMutableRawPointer(stylePtr)
                                cellFastValues.withUnsafeMutableBufferPointer { valueBuf in
                                    _ = ghostty_cell_get_multi(
                                        raw,
                                        Self.cellFastKeys.count,
                                        Self.cellFastKeys,
                                        valueBuf.baseAddress,
                                        nil
                                    )
                                }
                            }
                        }
                    }
                }
            }

            // The tail half of a wide character carries no glyph of its own:
            // for visible wide glyphs the preceding cell already spans it, while
            // invisible wide cells occupy an ASCII space run that needs a matching
            // second space byte so asciiScratch.count stays equal to asciiColumns.
            if wide == GHOSTTY_CELL_WIDE_SPACER_TAIL {
                if pendingNonASCII != nil {
                    pendingNonASCII?.columns += 1
                } else if hasActiveASCII {
                    asciiScratch.append(0x20)
                    asciiColumns += 1
                }
                column += 1
                continue
            }

            var attributes: TerminalFrame.Attributes = []
            var foreground = defaultForeground
            var background: TerminalColor?
            var invisible = false

            let needsStyleLookup = rowStyled && hasStyling
            let needsBgLookup =
                needsStyleLookup
                || contentTag == GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE
                || contentTag == GHOSTTY_CELL_CONTENT_BG_COLOR_RGB

            if needsStyleLookup || needsBgLookup {
                var inverse = false
                if needsStyleLookup {
                    var style = GhosttyStyle()
                    if ghostty_render_state_row_cells_get(
                        cells,
                        GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE,
                        &style
                    ) == GHOSTTY_SUCCESS {
                        let flags = style.flags
                        if flags & StyleFlag.bold != 0 { attributes.insert(.bold) }
                        if flags & StyleFlag.italic != 0 { attributes.insert(.italic) }
                        if flags & StyleFlag.faint != 0 { attributes.insert(.faint) }
                        if flags & StyleFlag.strikethrough != 0 { attributes.insert(.strikethrough) }
                        if flags & StyleFlag.underlineMask != 0 { attributes.insert(.underline) }
                        inverse = flags & StyleFlag.inverse != 0
                        invisible = flags & StyleFlag.invisible != 0
                    }

                    var cellForeground = GhosttyColorRgb()
                    if ghostty_render_state_row_cells_get(
                        cells,
                        GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR,
                        &cellForeground
                    ) == GHOSTTY_SUCCESS {
                        foreground = TerminalColor(cellForeground)
                    }
                }

                if needsBgLookup {
                    var cellBackground = GhosttyColorRgb()
                    if ghostty_render_state_row_cells_get(
                        cells,
                        GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR,
                        &cellBackground
                    ) == GHOSTTY_SUCCESS {
                        background = TerminalColor(cellBackground)
                    }
                }

                // Inverse has to be resolved here rather than at draw time:
                // swapping turns implicit defaults into explicit colors.
                if inverse {
                    let swapped = foreground
                    foreground = background ?? defaultBackground
                    background = swapped
                }
            }

            let asciiByte: UInt8?
            var nonASCIIText: String?

            if invisible
                || contentTag == GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE
                || contentTag == GHOSTTY_CELL_CONTENT_BG_COLOR_RGB
                || (contentTag == GHOSTTY_CELL_CONTENT_CODEPOINT && codepoint == 0)
            {
                asciiByte = 0x20
            } else if contentTag == GHOSTTY_CELL_CONTENT_CODEPOINT && codepoint < 0x80 {
                asciiByte = UInt8(codepoint)
            } else if contentTag == GHOSTTY_CELL_CONTENT_CODEPOINT,
                let scalar = UnicodeScalar(codepoint)
            {
                asciiByte = nil
                nonASCIIText = String(scalar)
            } else {
                // Multi-codepoint grapheme cluster: fetch UTF-8 directly.
                if let grapheme = utf8(cells: cells), !grapheme.isEmpty {
                    if grapheme.utf8.count == 1, let first = grapheme.utf8.first, first < 0x80 {
                        asciiByte = first
                    } else {
                        asciiByte = nil
                        nonASCIIText = grapheme
                    }
                } else {
                    asciiByte = 0x20
                }
            }

            if let byte = asciiByte {
                flushNonASCII()
                if hasActiveASCII,
                    asciiColumn + asciiColumns == column,
                    asciiForeground == foreground,
                    asciiBackground == background,
                    asciiAttributes == attributes
                {
                    asciiScratch.append(byte)
                    asciiColumns += 1
                } else {
                    flushASCII()
                    hasActiveASCII = true
                    asciiColumn = column
                    asciiColumns = 1
                    asciiForeground = foreground
                    asciiBackground = background
                    asciiAttributes = attributes
                    asciiScratch.append(byte)
                }
            } else if let text = nonASCIIText {
                // Keep non-ASCII glyphs in runs of their own so fallback
                // font advances cannot shift subsequent columns off the grid.
                flushASCII()
                flushNonASCII()
                pendingNonASCII = TerminalFrame.Run(
                    column: column,
                    columns: 1,
                    text: text,
                    foreground: foreground,
                    background: background,
                    attributes: attributes,
                    isASCII: false
                )
            }

            column += 1
        }

        flushASCII()
        flushNonASCII()
        return runs
    }

    private func utf8(cells: GhosttyRenderStateRowCells) -> String? {
        utf8Scratch.withUnsafeMutableBufferPointer { scratch in
            guard let base = scratch.baseAddress else { return nil }
            var buffer = GhosttyBuffer(ptr: base, cap: scratch.count, len: 0)
            guard
                ghostty_render_state_row_cells_get(
                    cells,
                    GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8,
                    &buffer
                ) == GHOSTTY_SUCCESS,
                buffer.len > 0
            else {
                return nil
            }
            return String(
                decoding: UnsafeBufferPointer(start: base, count: buffer.len),
                as: UTF8.self
            )
        }
    }
}

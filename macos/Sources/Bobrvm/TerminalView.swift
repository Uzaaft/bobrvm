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
enum TerminalPreferences {
    static let didChangeNotification = Notification.Name("bobrvm.terminalPreferencesDidChange")
    static let optionAsMetaKey = "bobrvm.terminal.optionAsMeta"
    static let fontSizePointsKey = "bobrvm.terminal.fontSizePoints"

    static var optionAsMeta: Bool {
        get { UserDefaults.standard.bool(forKey: optionAsMetaKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: optionAsMetaKey)
            NotificationCenter.default.post(name: didChangeNotification, object: nil)
        }
    }

    static var savedFontSizePoints: CGFloat {
        let value = UserDefaults.standard.double(forKey: fontSizePointsKey)
        guard value > 0 else { return TerminalView.defaultFontSizePoints }
        return TerminalView.clampedFontSize(CGFloat(value))
    }

    static func saveFontSizePoints(_ size: CGFloat) {
        UserDefaults.standard.set(Double(size), forKey: fontSizePointsKey)
    }
}

final class TerminalView: NSView, NSMenuItemValidation {
    /// Stateful DEC private mode 2004 (bracketed paste) tracker.
    struct BracketedPasteTracker {
        private enum ParseState {
            case ground
            case escape
            case csiStart
            case csiPrivateParams
        }

        private var state: ParseState = .ground
        private var currentParam: Int = 0
        private var hasParamDigit = false
        private var matched2004 = false
        private(set) var isEnabled = false

        mutating func reset() {
            state = .ground
            currentParam = 0
            hasParamDigit = false
            matched2004 = false
            isEnabled = false
        }

        mutating func feed(_ data: Data) {
            for byte in data {
                switch state {
                case .ground:
                    if byte == 0x1B {
                        state = .escape
                    }
                case .escape:
                    if byte == 0x5B {  // '['
                        state = .csiStart
                    } else if byte == 0x63 {  // 'c' (RIS full reset)
                        reset()
                    } else if byte == 0x1B {
                        state = .escape
                    } else {
                        state = .ground
                    }
                case .csiStart:
                    if byte == 0x3F {  // '?'
                        state = .csiPrivateParams
                        currentParam = 0
                        hasParamDigit = false
                        matched2004 = false
                    } else if byte == 0x1B {
                        state = .escape
                    } else {
                        state = .ground
                    }
                case .csiPrivateParams:
                    if byte >= 0x30 && byte <= 0x39 {
                        currentParam = min(99_999, currentParam * 10 + Int(byte - 0x30))
                        hasParamDigit = true
                    } else if byte == 0x3B {  // ';'
                        if hasParamDigit && currentParam == 2004 {
                            matched2004 = true
                        }
                        currentParam = 0
                        hasParamDigit = false
                    } else if byte == 0x68 || byte == 0x6C {  // 'h' or 'l'
                        if hasParamDigit && currentParam == 2004 {
                            matched2004 = true
                        }
                        if matched2004 {
                            isEnabled = (byte == 0x68)
                        }
                        state = .ground
                    } else if byte == 0x1B {
                        state = .escape
                    } else {
                        state = .ground
                    }
                }
            }
        }
    }

    private let emulator: TerminalEmulator
    private var metrics: Metrics
    private(set) var fontSizePoints: CGFloat
    private var bracketedPasteTracker = BracketedPasteTracker()
    var optionAsMeta: Bool = TerminalPreferences.optionAsMeta
    private var preferencesObserver: NSObjectProtocol?
    private var cancellable: AnyCancellable?
    private var scrollRowsPending: CGFloat = 0
    private var scaleApplied: CGFloat = 0

    var onInput: ((Data) -> Void)?
    var onResize: ((UInt16, UInt16) -> Void)?

    private var latestFrame: TerminalFrame
    private var hasPendingChanges = false
    private var lastFlushTimeNs: UInt64 = 0
    private var pendingRedrawWorkItem: DispatchWorkItem?

    private var selection: SelectionRange?
    private var dragAnchorCell: GridPoint?
    private var dragOriginPoint: CGPoint = .zero
    private var isDraggingSelection = false

    private var glyphBuffer: [CGGlyph] = []
    private var positionBuffer: [CGPoint] = []
    private var colorCache: [UInt32: CGColor] = [:]
    private var ctLineCache: [CTLineCacheKey: CTLine] = [:]

    static let defaultFontSizePoints: CGFloat = 12
    static let minFontSizePoints: CGFloat = 8
    static let maxFontSizePoints: CGFloat = 32
    private static let fontSizeStepPoints: CGFloat = 1
    private static let minFrameIntervalNs: UInt64 = 16_000_000
    private static let maxColorCacheEntries = 512
    private static let maxLineCacheEntries = 512

    static func clampedFontSize(_ size: CGFloat) -> CGFloat {
        guard size.isFinite else { return defaultFontSizePoints }
        return min(maxFontSizePoints, max(minFontSizePoints, size.rounded()))
    }

    /// Thickness of underlines, strikethroughs, and bar cursors.
    private static let rulePoints: CGFloat = 1

    private struct CTLineCacheKey: Hashable {
        let text: String
        let styleMask: UInt8
        let colorKey: UInt32
    }

    private struct GridPoint: Equatable, Comparable {
        var row: Int
        var col: Int

        static func < (lhs: GridPoint, rhs: GridPoint) -> Bool {
            lhs.row != rhs.row ? lhs.row < rhs.row : lhs.col < rhs.col
        }
    }

    private struct SelectionRange: Equatable {
        var anchor: GridPoint
        var focus: GridPoint

        var normalized: (start: GridPoint, end: GridPoint) {
            anchor <= focus ? (anchor, focus) : (focus, anchor)
        }
    }

    init(
        initialOutput: Data,
        events: AnyPublisher<ConsoleEvent, Never>,
        onInput: ((Data) -> Void)? = nil,
        onResize: ((UInt16, UInt16) -> Void)? = nil,
        fontSizePoints: CGFloat = TerminalPreferences.savedFontSizePoints,
        optionAsMeta: Bool = TerminalPreferences.optionAsMeta
    ) {
        let clampedFontSize = Self.clampedFontSize(fontSizePoints)
        self.fontSizePoints = clampedFontSize
        self.metrics = Metrics(fontSizePoints: clampedFontSize)
        self.optionAsMeta = optionAsMeta
        self.emulator = TerminalEmulator(cols: 80, rows: 24)
        self.onInput = onInput
        self.onResize = onResize
        self.latestFrame = TerminalFrame.empty(
            background: TerminalEmulator.defaultBackground,
            foreground: TerminalEmulator.defaultForeground
        )
        super.init(frame: .zero)

        glyphBuffer.reserveCapacity(128)
        positionBuffer.reserveCapacity(128)

        bracketedPasteTracker.feed(initialOutput)
        emulator.write(initialOutput)
        latestFrame = emulator.updateFrame().frame

        preferencesObserver = NotificationCenter.default.addObserver(
            forName: TerminalPreferences.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.optionAsMeta = TerminalPreferences.optionAsMeta
            }
        }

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
        if let preferencesObserver {
            NotificationCenter.default.removeObserver(preferencesObserver)
        }
    }

    func zoomIn() {
        setFontSize(fontSizePoints + Self.fontSizeStepPoints)
    }

    func zoomOut() {
        setFontSize(fontSizePoints - Self.fontSizeStepPoints)
    }

    func resetZoom() {
        setFontSize(Self.defaultFontSizePoints)
    }

    func setFontSize(_ size: CGFloat, persist: Bool = true) {
        let clamped = Self.clampedFontSize(size)
        guard clamped != fontSizePoints else { return }
        fontSizePoints = clamped
        if persist {
            TerminalPreferences.saveFontSizePoints(clamped)
        }
        metrics = Metrics(fontSizePoints: clamped)
        ctLineCache.removeAll(keepingCapacity: true)
        clearSelection()
        scaleApplied = 0
        resizeGrid()
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override var isOpaque: Bool { true }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window, window.firstResponder === window {
            window.makeFirstResponder(self)
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .iBeam)
    }

    override func layout() {
        super.layout()
        resizeGrid()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resizeGrid()
    }

    // MARK: - Keyboard Input & Clipboard

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased()
            switch key {
            case "c":
                if selection != nil {
                    copy(nil)
                    return
                }
            case "v":
                paste(nil)
                return
            case "a":
                selectAll(nil)
                return
            case "+", "=":
                zoomIn()
                return
            case "-", "_":
                zoomOut()
                return
            case "0":
                resetZoom()
                return
            default:
                break
            }
            super.keyDown(with: event)
            return
        }

        guard let payload = Self.encodeKeyEvent(event, optionAsMeta: optionAsMeta),
            !payload.isEmpty
        else {
            return
        }
        sendUserInput(payload)
    }

    static func encodedPastePayload(for raw: String, bracketedPasteEnabled: Bool) -> Data? {
        guard !raw.isEmpty else { return nil }
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        if bracketedPasteEnabled {
            let sanitized =
                normalized
                .replacingOccurrences(of: "\u{1B}[200~", with: "")
                .replacingOccurrences(of: "\u{1B}[201~", with: "")
            let wrapped = "\u{1B}[200~" + sanitized + "\u{1B}[201~"
            return wrapped.data(using: .utf8)
        }
        return normalized.data(using: .utf8)
    }

    @objc func copy(_ sender: Any?) {
        _ = sender
        guard let selection else { return }
        let text = extractSelectedText(selection)
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        _ = sender
        guard onInput != nil,
            let raw = NSPasteboard.general.string(forType: .string),
            let data = Self.encodedPastePayload(
                for: raw,
                bracketedPasteEnabled: bracketedPasteTracker.isEnabled
            ),
            !data.isEmpty
        else { return }
        sendUserInput(data)
    }

    @objc override func selectAll(_ sender: Any?) {
        _ = sender
        guard !latestFrame.rowRuns.isEmpty, latestFrame.cols > 0 else { return }
        dragAnchorCell = nil
        isDraggingSelection = false
        let lastRow = latestFrame.rowRuns.count - 1
        let lastCol = latestFrame.cols - 1
        updateSelection(
            SelectionRange(
                anchor: GridPoint(row: 0, col: 0),
                focus: GridPoint(row: lastRow, col: lastCol)
            )
        )
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copy(_:)):
            return selection != nil
        case #selector(paste(_:)):
            return onInput != nil && NSPasteboard.general.string(forType: .string) != nil
        case #selector(selectAll(_:)):
            return !latestFrame.rowRuns.isEmpty && latestFrame.cols > 0
        default:
            return true
        }
    }

    private func sendUserInput(_ data: Data) {
        clearSelection()
        emulator.scrollToBottom()
        hasPendingChanges = true
        scheduleRedraw()
        onInput?(data)
    }

    static func encodeKeyEvent(_ event: NSEvent, optionAsMeta: Bool = false) -> Data? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if flags.contains(.control), let raw = event.charactersIgnoringModifiers, raw.count == 1,
            let scalar = raw.unicodeScalars.first
        {
            switch scalar.value {
            case 0x41...0x5A, 0x61...0x7A:
                return Data([UInt8((scalar.value | 0x20) - 0x60)])
            case 0x20, 0x40:
                return Data([0x00])
            case 0x5B:
                return Data([0x1B])
            case 0x5C:
                return Data([0x1C])
            case 0x5D:
                return Data([0x1D])
            case 0x5E:
                return Data([0x1E])
            case 0x5F:
                return Data([0x1F])
            case 0x3F:
                return Data([0x7F])
            default:
                break
            }
        }

        if optionAsMeta && flags.contains(.option) && !flags.contains(.command)
            && !flags.contains(.control)
        {
            if let special = event.specialKey {
                switch special {
                case .leftArrow:
                    return Data([0x1B, 0x62])
                case .rightArrow:
                    return Data([0x1B, 0x66])
                default:
                    break
                }
            }
            switch event.keyCode {
            case 51:  // Option+Backspace -> ESC DEL
                return Data([0x1B, 0x7F])
            case 123:  // Option+Left -> ESC b
                return Data([0x1B, 0x62])
            case 124:  // Option+Right -> ESC f
                return Data([0x1B, 0x66])
            default:
                if let raw = event.charactersIgnoringModifiers, !raw.isEmpty,
                    !raw.unicodeScalars.allSatisfy({ $0.value >= 0xF700 && $0.value <= 0xF8FF }),
                    let utf8 = raw.data(using: .utf8)
                {
                    var prefixed = Data([0x1B])
                    prefixed.append(utf8)
                    return prefixed
                }
            }
        }

        if let special = event.specialKey {
            switch special {
            case .upArrow:
                return Data([0x1B, 0x5B, 0x41])
            case .downArrow:
                return Data([0x1B, 0x5B, 0x42])
            case .rightArrow:
                return Data([0x1B, 0x5B, 0x43])
            case .leftArrow:
                return Data([0x1B, 0x5B, 0x44])
            case .home:
                return Data([0x1B, 0x5B, 0x48])
            case .end:
                return Data([0x1B, 0x5B, 0x46])
            case .pageUp:
                return Data([0x1B, 0x5B, 0x35, 0x7E])
            case .pageDown:
                return Data([0x1B, 0x5B, 0x36, 0x7E])
            case .deleteForward:
                return Data([0x1B, 0x5B, 0x33, 0x7E])
            case .backTab:
                return Data([0x1B, 0x5B, 0x5A])
            default:
                break
            }
        }

        switch event.keyCode {
        case 36, 76:  // Return / Keypad Enter
            return Data([0x0D])
        case 51:  // Backspace
            return Data([0x7F])
        case 48:  // Tab / Shift+Tab
            return flags.contains(.shift) ? Data([0x1B, 0x5B, 0x5A]) : Data([0x09])
        case 53:  // Escape
            return Data([0x1B])
        case 117:  // Forward Delete
            return Data([0x1B, 0x5B, 0x33, 0x7E])
        case 126:  // Up Arrow
            return Data([0x1B, 0x5B, 0x41])
        case 125:  // Down Arrow
            return Data([0x1B, 0x5B, 0x42])
        case 124:  // Right Arrow
            return Data([0x1B, 0x5B, 0x43])
        case 123:  // Left Arrow
            return Data([0x1B, 0x5B, 0x44])
        case 115:  // Home
            return Data([0x1B, 0x5B, 0x48])
        case 119:  // End
            return Data([0x1B, 0x5B, 0x46])
        case 116:  // Page Up
            return Data([0x1B, 0x5B, 0x35, 0x7E])
        case 121:  // Page Down
            return Data([0x1B, 0x5B, 0x36, 0x7E])
        default:
            break
        }

        guard let chars = event.characters, !chars.isEmpty else { return nil }
        if chars.unicodeScalars.allSatisfy({ $0.value >= 0xF700 && $0.value <= 0xF8FF }) {
            return nil
        }
        return chars.data(using: .utf8)
    }

    // MARK: - Mouse Text Selection

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let local = convert(event.locationInWindow, from: nil)
        guard let cell = gridPoint(for: local) else {
            clearSelection()
            return
        }

        if event.clickCount == 2 {
            isDraggingSelection = false
            dragAnchorCell = nil
            updateSelection(wordSelection(at: cell))
        } else if event.clickCount >= 3 {
            isDraggingSelection = false
            dragAnchorCell = nil
            let lastCol = max(0, latestFrame.cols - 1)
            updateSelection(
                SelectionRange(
                    anchor: GridPoint(row: cell.row, col: 0),
                    focus: GridPoint(row: cell.row, col: lastCol)
                )
            )
        } else {
            dragOriginPoint = local
            dragAnchorCell = cell
            isDraggingSelection = false
            updateSelection(nil)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor = dragAnchorCell else { return }
        let local = convert(event.locationInWindow, from: nil)
        guard let cell = gridPoint(for: local) else { return }

        if !isDraggingSelection {
            let dx = local.x - dragOriginPoint.x
            let dy = local.y - dragOriginPoint.y
            if cell == anchor && hypot(dx, dy) < 3 {
                return
            }
            isDraggingSelection = true
        }
        updateSelection(SelectionRange(anchor: anchor, focus: cell))
    }

    override func mouseUp(with event: NSEvent) {
        _ = event
        dragAnchorCell = nil
        isDraggingSelection = false
    }

    private func gridPoint(for localPoint: CGPoint) -> GridPoint? {
        let rowCount = latestFrame.rowRuns.count
        let colCount = latestFrame.cols
        guard rowCount > 0, colCount > 0 else { return nil }
        let row = max(0, min(rowCount - 1, Int(floor(localPoint.y / metrics.cellHeight))))
        let col = max(0, min(colCount - 1, Int(floor(localPoint.x / metrics.cellWidth))))
        return GridPoint(row: row, col: col)
    }

    private func clearSelection() {
        dragAnchorCell = nil
        isDraggingSelection = false
        updateSelection(nil)
    }

    private func updateSelection(_ next: SelectionRange?) {
        guard selection != next else { return }
        let previous = selection
        selection = next
        invalidateSelectionRows(previous: previous, current: next)
    }

    private func invalidateSelectionRows(previous: SelectionRange?, current: SelectionRange?) {
        var dirtyRows = IndexSet()
        if let previous {
            let (start, end) = previous.normalized
            dirtyRows.insert(integersIn: start.row...end.row)
        }
        if let current {
            let (start, end) = current.normalized
            dirtyRows.insert(integersIn: start.row...end.row)
        }
        for range in dirtyRows.rangeView {
            let dirty = CGRect(
                x: 0,
                y: CGFloat(range.lowerBound) * metrics.cellHeight,
                width: bounds.width,
                height: CGFloat(range.count) * metrics.cellHeight
            )
            setNeedsDisplay(dirty)
        }
    }

    private func rowCellStrings(row: Int) -> [String] {
        let cols = latestFrame.cols
        guard row >= 0, row < latestFrame.rowRuns.count, cols > 0 else { return [] }
        var cells = [String](repeating: " ", count: cols)
        for run in latestFrame.rowRuns[row] {
            if run.isASCII {
                var col = run.column
                for byte in run.text.utf8 {
                    guard col >= 0, col < cols else { break }
                    cells[col] = String(UnicodeScalar(byte))
                    col += 1
                }
            } else if run.column >= 0, run.column < cols {
                cells[run.column] = run.text
                if run.columns > 1 {
                    let endCol = min(cols, run.column + run.columns)
                    for spacer in (run.column + 1)..<endCol {
                        cells[spacer] = ""
                    }
                }
            }
        }
        return cells
    }

    static func wordColumnBounds(in cells: [String], at col: Int) -> ClosedRange<Int> {
        guard !cells.isEmpty, col >= 0, col < cells.count else {
            return col...col
        }

        func classify(_ text: String) -> Int {
            if text.isEmpty || text == " " { return 0 }
            let isWord = text.unicodeScalars.allSatisfy { scalar in
                CharacterSet.alphanumerics.contains(scalar)
                    || scalar == "_" || scalar == "-" || scalar == "."
                    || scalar == "/" || scalar == ":" || scalar == "~"
            }
            return isWord ? 1 : 2
        }

        // If user double-clicked a trailing spacer cell of a wide character, step back to head.
        var anchorCol = col
        while anchorCol > 0 && cells[anchorCol].isEmpty {
            anchorCol -= 1
        }
        let targetClass = classify(cells[anchorCol])

        var startCol = anchorCol
        while startCol > 0 {
            var candidate = startCol - 1
            while candidate > 0 && cells[candidate].isEmpty {
                candidate -= 1
            }
            if cells[candidate].isEmpty || classify(cells[candidate]) != targetClass {
                break
            }
            startCol = candidate
        }

        var endCol = anchorCol
        while endCol + 1 < cells.count {
            let next = cells[endCol + 1]
            if next.isEmpty {
                endCol += 1
                continue
            }
            if classify(next) != targetClass { break }
            endCol += 1
        }

        return startCol...endCol
    }

    private func wordSelection(at cell: GridPoint) -> SelectionRange {
        let cells = rowCellStrings(row: cell.row)
        guard !cells.isEmpty, cell.col < cells.count else {
            return SelectionRange(anchor: cell, focus: cell)
        }
        let bounds = Self.wordColumnBounds(in: cells, at: cell.col)
        return SelectionRange(
            anchor: GridPoint(row: cell.row, col: bounds.lowerBound),
            focus: GridPoint(row: cell.row, col: bounds.upperBound)
        )
    }

    private func extractSelectedText(_ selection: SelectionRange) -> String {
        let rowCount = latestFrame.rowRuns.count
        let colCount = latestFrame.cols
        guard rowCount > 0, colCount > 0 else { return "" }

        let (start, end) = selection.normalized
        let firstRow = max(0, min(rowCount - 1, start.row))
        let lastRow = max(firstRow, min(rowCount - 1, end.row))

        var lines: [String] = []
        lines.reserveCapacity(lastRow - firstRow + 1)

        for row in firstRow...lastRow {
            let cells = rowCellStrings(row: row)
            guard !cells.isEmpty else {
                lines.append("")
                continue
            }
            let colStart = (row == firstRow) ? max(0, min(colCount - 1, start.col)) : 0
            let colEnd = (row == lastRow) ? max(colStart, min(colCount - 1, end.col)) : colCount - 1
            var line = cells[colStart...colEnd].joined()
            while line.last == " " {
                line.removeLast()
            }
            lines.append(line)
        }

        return lines.joined(separator: "\n")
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

        clearSelection()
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

        if let selection, frame.cols > 0 {
            let (start, end) = selection.normalized
            let selFirst = max(firstRow, start.row)
            let selLast = min(maxRow, end.row)
            if selFirst <= selLast {
                let highlightColor = NSColor.selectedTextBackgroundColor
                    .withAlphaComponent(0.45)
                    .cgColor
                context.setFillColor(highlightColor)
                for row in selFirst...selLast {
                    let top = CGFloat(row) * metrics.cellHeight
                    guard top < bounds.height else { break }
                    let colStart = (row == start.row) ? max(0, start.col) : 0
                    let colEnd = (row == end.row) ? min(frame.cols - 1, end.col) : frame.cols - 1
                    if colStart <= colEnd {
                        context.fill(
                            rect(
                                column: colStart,
                                columns: colEnd - colStart + 1,
                                top: top
                            ))
                    }
                }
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
            bracketedPasteTracker.feed(data)
            emulator.write(data)
        case .clear:
            clearSelection()
            bracketedPasteTracker.reset()
            emulator.reset()
        }
        hasPendingChanges = true
        scheduleRedraw()
    }

    /// Decode a raw VT/ANSI console byte stream into readable plain text,
    /// stripping CSI/OSC/DCS/ESC control sequences and applying carriage-return
    /// overwrites and backspaces cleanly.
    static func decodePlainText(from data: Data) -> String {
        guard !data.isEmpty else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        enum State {
            case ground
            case escape
            case csi
            case osc
            case oscEscape
            case stringSkip
            case stringSkipEscape
        }

        var state: State = .ground
        var lines: [String] = []
        var currentLine: [UnicodeScalar] = []
        var column = 0

        func flushLine() {
            var end = currentLine.count
            while end > 0 && currentLine[end - 1] == " " {
                end -= 1
            }
            lines.append(String(String.UnicodeScalarView(currentLine[0..<end])))
            currentLine.removeAll(keepingCapacity: true)
            column = 0
        }

        func putScalar(_ scalar: UnicodeScalar) {
            if column < currentLine.count {
                currentLine[column] = scalar
            } else {
                if column > currentLine.count {
                    currentLine.append(
                        contentsOf: repeatElement(UnicodeScalar(0x20)!, count: column - currentLine.count)
                    )
                }
                currentLine.append(scalar)
            }
            column += 1
        }

        for scalar in text.unicodeScalars {
            let value = scalar.value
            switch state {
            case .ground:
                switch value {
                case 0x1B:
                    state = .escape
                case 0x0A:  // LF
                    flushLine()
                case 0x0D:  // CR
                    column = 0
                case 0x08:  // BS
                    if column > 0 { column -= 1 }
                case 0x09:  // TAB
                    let nextStop = ((column / 8) + 1) * 8
                    while column < nextStop { putScalar(UnicodeScalar(0x20)!) }
                case 0x00...0x1F, 0x7F:
                    break
                default:
                    putScalar(scalar)
                }
            case .escape:
                switch value {
                case 0x5B:  // '[' CSI
                    state = .csi
                case 0x5D:  // ']' OSC
                    state = .osc
                case 0x50, 0x58, 0x5E, 0x5F:  // DCS, SOS, PM, APC
                    state = .stringSkip
                case 0x20...0x2F:  // Intermediate bytes in 2+ byte ESC sequence
                    state = .escape
                default:
                    state = .ground
                }
            case .csi:
                if value >= 0x40 && value <= 0x7E {
                    state = .ground
                } else if value == 0x1B {
                    state = .escape
                }
            case .osc:
                if value == 0x07 {
                    state = .ground
                } else if value == 0x1B {
                    state = .oscEscape
                }
            case .oscEscape:
                if value == 0x5C {  // '\' (ST)
                    state = .ground
                } else {
                    state = .osc
                }
            case .stringSkip:
                if value == 0x1B {
                    state = .stringSkipEscape
                }
            case .stringSkipEscape:
                if value == 0x5C {  // '\' (ST)
                    state = .ground
                } else {
                    state = .stringSkip
                }
            }
        }

        if !currentLine.isEmpty || lines.isEmpty {
            flushLine()
        }
        return lines.joined(separator: "\n")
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
        let gridChanged = cols != emulator.cols || rows != emulator.rows
        guard gridChanged || scale != scaleApplied else {
            return
        }

        scaleApplied = scale
        if gridChanged {
            dragAnchorCell = nil
            isDraggingSelection = false
            selection = nil
        }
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
        if gridChanged {
            onResize?(UInt16(clamping: cols), UInt16(clamping: rows))
        }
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
    var optionAsMeta: Bool = TerminalPreferences.optionAsMeta
    var onInput: ((Data) -> Void)? = nil
    var onResize: ((UInt16, UInt16) -> Void)? = nil

    func makeNSView(context: Context) -> TerminalView {
        TerminalView(
            initialOutput: initialOutput,
            events: events,
            onInput: onInput,
            onResize: onResize,
            optionAsMeta: optionAsMeta
        )
    }

    func updateNSView(_ nsView: TerminalView, context: Context) {
        _ = context
        nsView.optionAsMeta = optionAsMeta
        nsView.onInput = onInput
        nsView.onResize = onResize
    }
}

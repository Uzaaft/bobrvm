import AppKit
import Metal
import QuartzCore
import SwiftUI

private let logger = BobrvmLogging.logger(for: VMSurfaceView.self)

public final class VMSurfaceView: NSView {
    private static let guestCursor = NSCursor(
        image: NSImage(
            size: NSSize(width: 1, height: 1),
            flipped: false,
            drawingHandler: { _ in true }
        ),
        hotSpot: .zero
    )

    private struct TelemetrySample: Equatable {
        var fps: Int
        var frameTimeUs: Int
        var refreshHz: Int
    }

    private static let maxDisplayScale: CGFloat = 8.0

    private var metalLayer: CAMetalLayer!
    private var device: MTLDevice!
    private var commandQueue: MTLCommandQueue!
    private var surface: Surface?
    private weak var vmInstance: VMInstance?
    private var guestResizeWorkItem: DispatchWorkItem?
    private var lastGuestDisplaySize = CGSize.zero
    private var lastAppliedScale: CGFloat = 0
    private var lastAppliedDrawableSize = CGSize.zero
    private var lastAppliedFpsLimit: UInt32?
    private var scrollPendingX: Double = 0
    private var scrollPendingY: Double = 0
    private var telemetryTimer: DispatchSourceTimer?
    private var lastReportedTelemetry: TelemetrySample?
    private var pendingTelemetryResetWorkItem: DispatchWorkItem?
    private var telemetryResetGeneration: UInt64 = 0
    private var pendingDetachTelemetryResetWorkItem: DispatchWorkItem?
    private var detachTelemetryResetGeneration: UInt64 = 0
    private var windowObservers: [NSObjectProtocol] = []
    private var hostRefreshRate: Int = 60

    public var fpsLimit: Int = 0 {
        didSet {
            if oldValue != fpsLimit {
                applyEffectiveFpsLimit()
            }
        }
    }

    public var throttleInBackground: Bool = false {
        didSet {
            if oldValue != throttleInBackground {
                applyEffectiveFpsLimit()
            }
        }
    }

    public var fixedDisplaySize: CGSize? {
        didSet {
            if oldValue != fixedDisplaySize {
                refreshDisplayPreferences()
            }
        }
    }

    public var fixedDisplayScale: CGFloat? {
        didSet {
            if oldValue != fixedDisplayScale {
                refreshDisplayPreferences()
            }
        }
    }

    /// When non-nil, an AI agent is actively controlling the VM and direct human input
    /// into this canvas is blocked until dismissed via "Take Control".
    public var agentMaskMessage: String? {
        didSet {
            guard oldValue != agentMaskMessage else { return }
            if isInputBlocked {
                if window?.firstResponder === self {
                    window?.makeFirstResponder(nil)
                }
                surface?.setFocus(false)
            } else if oldValue != nil, let window, window.isKeyWindow {
                _ = window.makeFirstResponder(self)
                surface?.setFocus(true)
            }
            window?.invalidateCursorRects(for: self)
        }
    }

    public var isInputBlocked: Bool {
        agentMaskMessage != nil
    }

    public var onRefreshRateChange: ((Int) -> Void)?
    public var onSurfaceReady: ((Surface?) -> Void)?
    public var onTelemetry: ((_ fps: Int, _ frameTimeUs: Int, _ refreshHz: Int) -> Void)? {
        didSet {
            cancelPendingTelemetryReset()
            cancelPendingDetachTelemetryReset()
            if onTelemetry == nil {
                lastReportedTelemetry = nil
            }
            updateTelemetryTimer()
        }
    }

    static func sanitizedDisplayScale(_ value: CGFloat?) -> CGFloat? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return min(value, maxDisplayScale)
    }

    static func clampedPixelDimension(_ value: CGFloat) -> UInt32? {
        guard value.isFinite else { return nil }
        let rounded = value.rounded()
        guard rounded >= 1 else { return nil }
        return UInt32(min(rounded, CGFloat(UInt32.max)))
    }

    /// Clean integer divisors of the host display's refresh rate suitable for
    /// frame-rate capping (e.g. 120 -> [120, 60, 40, 30, 24], 60 -> [60, 30, 20]).
    public static func fpsLimitOptions(for refreshRate: Int) -> [Int] {
        guard refreshRate >= 24 else { return [60, 30] }
        var options: [Int] = []
        for divisor in 1...5 where refreshRate % divisor == 0 {
            let fps = refreshRate / divisor
            if fps >= 20 {
                options.append(fps)
            }
        }
        return options.count >= 2 ? options : [60, 30]
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        wantsLayer = true

        guard let mtlDevice = MTLCreateSystemDefaultDevice() else {
            fatalError("Metal is not supported on this device")
        }
        device = mtlDevice

        guard let queue = device.makeCommandQueue() else {
            fatalError("Failed to create Metal command queue")
        }
        commandQueue = queue

        metalLayer = CAMetalLayer()
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.displaySyncEnabled = true
        metalLayer.contentsScale = 1.0
        layer = metalLayer
    }

    deinit {
        guestResizeWorkItem?.cancel()
        pendingTelemetryResetWorkItem?.cancel()
        telemetryTimer?.cancel()
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        removeWindowObservers()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installWindowObservers()
        updateHostRefreshRate(notifyUnchanged: true)
        applyEffectiveFpsLimit()
        updateContentScale()
        updateTelemetryTimer()
    }

    // MARK: - VM Surface Management

    @MainActor
    public func attach(to vmInstance: VMInstance) throws {
        if BobrvmLogging.infoEnabled {
            logger.info("Attaching surface to VM: \(vmInstance.name)")
        }
        let newSurface = try vmInstance.requireVM().createSurface(
            device: device,
            layer: metalLayer,
            queue: commandQueue
        )
        cancelPendingTelemetryReset()
        cancelPendingDetachTelemetryReset()
        self.vmInstance = vmInstance
        lastAppliedScale = 0
        lastAppliedDrawableSize = .zero
        lastAppliedFpsLimit = nil
        scrollPendingX = 0
        scrollPendingY = 0

        surface = newSurface
        vmInstance.surface = newSurface
        if BobrvmLogging.infoEnabled {
            logger.info("Surface created successfully")
        }

        updateHostRefreshRate(notifyUnchanged: true)
        applyEffectiveFpsLimit()
        updateContentScale()
        updateTelemetryTimer()
        onSurfaceReady?(newSurface)
        window?.invalidateCursorRects(for: self)

        // Trigger one initial draw to start the renderer thread; subsequent frames
        // are pushed directly from virtio-gpu's frame callback on the Zig side.
        newSurface.draw()
    }

    public func detach() {
        guestResizeWorkItem?.cancel()
        guestResizeWorkItem = nil
        let wasPolling = telemetryTimer != nil
        let hadPendingReset =
            pendingTelemetryResetWorkItem != nil || pendingDetachTelemetryResetWorkItem != nil
        let callback = onTelemetry
        let refresh = hostRefreshRate
        let previousTelemetry = lastReportedTelemetry
        cancelPendingTelemetryReset()
        cancelPendingDetachTelemetryReset()
        stopTelemetryTimer()
        lastGuestDisplaySize = .zero
        lastAppliedScale = 0
        lastAppliedDrawableSize = .zero
        lastAppliedFpsLimit = nil
        scrollPendingX = 0
        scrollPendingY = 0
        surface = nil
        vmInstance?.surface = nil
        vmInstance = nil
        let zeroSample = TelemetrySample(fps: 0, frameTimeUs: 0, refreshHz: refresh)
        let shouldReset =
            wasPolling || hadPendingReset
            || (previousTelemetry != nil && previousTelemetry != zeroSample)
        if let callback, shouldReset, previousTelemetry != zeroSample {
            let generation = detachTelemetryResetGeneration
            let workItem = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    if let self {
                        guard self.detachTelemetryResetGeneration == generation else { return }
                        self.pendingDetachTelemetryResetWorkItem = nil
                        guard self.lastReportedTelemetry != zeroSample else { return }
                        self.lastReportedTelemetry = zeroSample
                    }
                    callback(zeroSample.fps, zeroSample.frameTimeUs, zeroSample.refreshHz)
                }
            }
            pendingDetachTelemetryResetWorkItem = workItem
            DispatchQueue.main.async(execute: workItem)
        }
        onSurfaceReady?(nil)
        window?.invalidateCursorRects(for: self)
    }

    // MARK: - Window, Refresh Rate & Telemetry

    private func installWindowObservers() {
        removeWindowObservers()
        guard let window else { return }
        let center = NotificationCenter.default
        let names: [NSNotification.Name] = [
            NSWindow.didChangeScreenNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didResignMainNotification,
            NSWindow.didChangeOcclusionStateNotification,
        ]
        for name in names {
            let observer = center.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateHostRefreshRate(notifyUnchanged: false)
                    self.applyEffectiveFpsLimit()
                }
            }
            windowObservers.append(observer)
        }
    }

    private func removeWindowObservers() {
        guard !windowObservers.isEmpty else { return }
        let center = NotificationCenter.default
        for observer in windowObservers {
            center.removeObserver(observer)
        }
        windowObservers.removeAll()
    }

    private func updateHostRefreshRate(notifyUnchanged: Bool) {
        let detected = window?.screen?.maximumFramesPerSecond ?? 60
        let resolved = detected > 0 ? detected : 60
        let changed = resolved != hostRefreshRate
        hostRefreshRate = resolved
        if changed || notifyUnchanged {
            onRefreshRateChange?(resolved)
        }
    }

    private var isWindowBackgrounded: Bool {
        guard let window else { return false }
        let isActive = window.isKeyWindow || window.isMainWindow
        let isVisible = window.occlusionState.contains(.visible)
        return !isActive || !isVisible
    }

    private func applyEffectiveFpsLimit() {
        guard let surface else { return }
        let baseLimit = max(0, fpsLimit)
        let effectiveLimit: Int
        if throttleInBackground && isWindowBackgrounded {
            effectiveLimit = min(baseLimit > 0 ? baseLimit : 30, 15)
        } else {
            effectiveLimit = baseLimit
        }
        let target = UInt32(clamping: effectiveLimit)
        guard lastAppliedFpsLimit != target else { return }
        lastAppliedFpsLimit = target
        surface.setFpsLimit(target)
    }

    private func emitTelemetry(_ sample: TelemetrySample) {
        guard let onTelemetry else { return }
        guard lastReportedTelemetry != sample else { return }
        lastReportedTelemetry = sample
        onTelemetry(sample.fps, sample.frameTimeUs, sample.refreshHz)
    }

    private func cancelPendingTelemetryReset() {
        telemetryResetGeneration &+= 1
        pendingTelemetryResetWorkItem?.cancel()
        pendingTelemetryResetWorkItem = nil
    }

    private func cancelPendingDetachTelemetryReset() {
        detachTelemetryResetGeneration &+= 1
        pendingDetachTelemetryResetWorkItem?.cancel()
        pendingDetachTelemetryResetWorkItem = nil
    }

    private func scheduleZeroTelemetryReset(wasPolling: Bool) {
        guard onTelemetry != nil, vmInstance?.state != .running else { return }
        guard pendingDetachTelemetryResetWorkItem == nil else { return }
        let zeroSample = TelemetrySample(fps: 0, frameTimeUs: 0, refreshHz: hostRefreshRate)
        let shouldEmit =
            wasPolling || (lastReportedTelemetry != nil && lastReportedTelemetry != zeroSample)
        guard shouldEmit, lastReportedTelemetry != zeroSample else { return }
        cancelPendingTelemetryReset()
        let generation = telemetryResetGeneration
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.telemetryResetGeneration == generation else { return }
                self.pendingTelemetryResetWorkItem = nil
                guard self.telemetryTimer == nil, self.vmInstance?.state != .running else { return }
                self.emitTelemetry(
                    TelemetrySample(fps: 0, frameTimeUs: 0, refreshHz: self.hostRefreshRate)
                )
            }
        }
        pendingTelemetryResetWorkItem = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    private func updateTelemetryTimer() {
        let shouldPoll = surface != nil && onTelemetry != nil && vmInstance?.state == .running
        if !shouldPoll {
            let wasPolling = telemetryTimer != nil
            stopTelemetryTimer()
            scheduleZeroTelemetryReset(wasPolling: wasPolling)
            return
        }
        cancelPendingTelemetryReset()
        cancelPendingDetachTelemetryReset()
        guard telemetryTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(500), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let surface = self.surface, self.vmInstance?.state == .running else {
                    self.stopTelemetryTimer()
                    self.emitTelemetry(
                        TelemetrySample(fps: 0, frameTimeUs: 0, refreshHz: self.hostRefreshRate)
                    )
                    return
                }
                self.emitTelemetry(
                    TelemetrySample(
                        fps: Int(surface.currentFPS),
                        frameTimeUs: Int(surface.frameTimeMicroseconds),
                        refreshHz: self.hostRefreshRate
                    )
                )
            }
        }
        telemetryTimer = timer
        timer.resume()
    }

    private func stopTelemetryTimer() {
        telemetryTimer?.cancel()
        telemetryTimer = nil
    }

    // MARK: - Layer

    public override func makeBackingLayer() -> CALayer {
        metalLayer ?? CAMetalLayer()
    }

    public override var wantsUpdateLayer: Bool { true }

    public override func updateLayer() {
        updateSurfaceSize()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateSurfaceSize()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentScale()
    }

    public func refreshDisplayPreferences() {
        guard vmInstance != nil else { return }
        applyEffectiveFpsLimit()
        updateContentScale()
        updateTelemetryTimer()
        scheduleGuestResize()
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
        guard surface != nil, !isInputBlocked else { return }
        addCursorRect(bounds, cursor: Self.guestCursor)
    }

    private func updateSurfaceSize() {
        guard let metalLayer else { return }
        let scale = Self.sanitizedDisplayScale(
            lastAppliedScale > 0 ? lastAppliedScale : metalLayer.contentsScale
        ) ?? 1.0
        guard bounds.width.isFinite, bounds.height.isFinite,
            let pixelWidth = Self.clampedPixelDimension(bounds.width * scale),
            let pixelHeight = Self.clampedPixelDimension(bounds.height * scale)
        else { return }
        let targetSize = CGSize(width: CGFloat(pixelWidth), height: CGFloat(pixelHeight))
        guard targetSize != lastAppliedDrawableSize else { return }

        lastAppliedDrawableSize = targetSize
        if metalLayer.drawableSize != targetSize {
            metalLayer.drawableSize = targetSize
        }
        surface?.setSize(width: pixelWidth, height: pixelHeight)
        surface?.draw()
        scheduleGuestResize()
    }

    private func updateContentScale() {
        let scale: CGFloat
        if let fixedScale = Self.sanitizedDisplayScale(fixedDisplayScale) {
            scale = fixedScale
        } else if vmInstance?.retinaEnabled == true {
            scale = Self.sanitizedDisplayScale(window?.backingScaleFactor) ?? 2.0
        } else {
            scale = 1.0
        }
        if scale != lastAppliedScale {
            lastAppliedScale = scale
            if metalLayer.contentsScale != scale {
                metalLayer.contentsScale = scale
            }
            surface?.setContentScale(x: scale, y: scale)
        }
        updateSurfaceSize()
    }

    private func scheduleGuestResize() {
        // Cancel any pending resize up front so rapid A->B->A or A->B->tiny
        // transitions do not let a stale B work item fire later.
        guestResizeWorkItem?.cancel()
        guestResizeWorkItem = nil

        guard surface != nil, let vmInstance else { return }

        let requestedSize: CGSize
        if let fixed = fixedDisplaySize,
            fixed.width.isFinite, fixed.height.isFinite,
            fixed.width >= 320, fixed.height >= 240
        {
            let scale = max(1.0, Self.sanitizedDisplayScale(fixedDisplayScale) ?? 1.0)
            let rawWidth = min(7680, (fixed.width * scale).rounded())
            let rawHeight = min(4320, (fixed.height * scale).rounded())
            requestedSize = CGSize(
                width: max(320, floor(rawWidth / 2) * 2),
                height: max(240, floor(rawHeight / 2) * 2)
            )
        } else {
            let drawableSize = metalLayer.drawableSize
            guard drawableSize.width.isFinite, drawableSize.height.isFinite,
                drawableSize.width >= 320, drawableSize.height >= 240
            else { return }

            let maximumSize = CGSize(
                width: CGFloat(vmInstance.config.displayWidth),
                height: CGFloat(vmInstance.config.displayHeight)
            )
            let scale = min(
                1,
                maximumSize.width / drawableSize.width,
                maximumSize.height / drawableSize.height
            )
            let width = floor(drawableSize.width * scale / 2) * 2
            let height = floor(drawableSize.height * scale / 2) * 2
            requestedSize = CGSize(width: width, height: height)
        }

        guard requestedSize != lastGuestDisplaySize else { return }

        guard let requestWidth = Self.clampedPixelDimension(requestedSize.width),
            let requestHeight = Self.clampedPixelDimension(requestedSize.height)
        else { return }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, let surface = self.surface else { return }
            self.guestResizeWorkItem = nil
            surface.requestDisplaySize(
                width: requestWidth,
                height: requestHeight
            )
            self.lastGuestDisplaySize = requestedSize
        }
        guestResizeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: workItem)
    }

    // MARK: - First Responder

    public override var acceptsFirstResponder: Bool { !isInputBlocked }

    public override func becomeFirstResponder() -> Bool {
        guard !isInputBlocked else { return false }
        surface?.setFocus(true)
        return super.becomeFirstResponder()
    }

    public override func resignFirstResponder() -> Bool {
        surface?.setFocus(false)
        return super.resignFirstResponder()
    }

    // MARK: - Keyboard Input

    public override func keyDown(with event: NSEvent) {
        guard !isInputBlocked else { return }
        let keyEvent = KeyEvent(
            keycode: UInt32(event.keyCode),
            modifiers: UInt32(event.modifierFlags.rawValue),
            pressed: true
        )
        surface?.sendKey(keyEvent)
    }

    public override func keyUp(with event: NSEvent) {
        guard !isInputBlocked else { return }
        let keyEvent = KeyEvent(
            keycode: UInt32(event.keyCode),
            modifiers: UInt32(event.modifierFlags.rawValue),
            pressed: false
        )
        surface?.sendKey(keyEvent)
    }

    public override func flagsChanged(with event: NSEvent) {
        guard !isInputBlocked else { return }
        let keyEvent = KeyEvent(
            keycode: UInt32(event.keyCode),
            modifiers: UInt32(event.modifierFlags.rawValue),
            pressed: event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.control)
                || event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command)
        )
        surface?.sendKey(keyEvent)
    }

    // MARK: - Mouse Input

    public override func mouseDown(with event: NSEvent) {
        guard !isInputBlocked else { return }
        window?.makeFirstResponder(self)
        sendMousePosition(event)
        surface?.sendMouseButton(.left, pressed: true)
    }

    public override func mouseUp(with event: NSEvent) {
        guard !isInputBlocked else { return }
        surface?.sendMouseButton(.left, pressed: false)
    }

    public override func rightMouseDown(with event: NSEvent) {
        guard !isInputBlocked else { return }
        sendMousePosition(event)
        surface?.sendMouseButton(.right, pressed: true)
    }

    public override func rightMouseUp(with event: NSEvent) {
        guard !isInputBlocked else { return }
        surface?.sendMouseButton(.right, pressed: false)
    }

    public override func otherMouseDown(with event: NSEvent) {
        guard !isInputBlocked else { return }
        sendMousePosition(event)
        surface?.sendMouseButton(.middle, pressed: true)
    }

    public override func otherMouseUp(with event: NSEvent) {
        guard !isInputBlocked else { return }
        surface?.sendMouseButton(.middle, pressed: false)
    }

    private func sendMousePosition(_ event: NSEvent) {
        guard !isInputBlocked else { return }
        let location = convert(event.locationInWindow, from: nil)
        surface?.sendMousePos(x: location.x, y: bounds.height - location.y)
    }

    public override func mouseMoved(with event: NSEvent) {
        guard !isInputBlocked else { return }
        sendMousePosition(event)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard !isInputBlocked else { return }
        sendMousePosition(event)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        guard !isInputBlocked else { return }
        mouseDragged(with: event)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        guard !isInputBlocked else { return }
        mouseDragged(with: event)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard !isInputBlocked else { return }
        if event.phase == .ended || event.phase == .cancelled
            || event.momentumPhase == .ended
        {
            scrollPendingX = 0
            scrollPendingY = 0
        }
        scrollPendingX += Double(event.scrollingDeltaX)
        scrollPendingY += Double(event.scrollingDeltaY)

        let wholeX = scrollPendingX.rounded(.towardZero)
        let wholeY = scrollPendingY.rounded(.towardZero)
        guard wholeX != 0 || wholeY != 0 else { return }
        scrollPendingX -= wholeX
        scrollPendingY -= wholeY
        surface?.sendMouseScroll(dx: wholeX, dy: wholeY)
    }

    // MARK: - Tracking Area

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()

        for area in trackingAreas {
            removeTrackingArea(area)
        }

        let options: NSTrackingArea.Options = [.mouseMoved, .activeInKeyWindow, .inVisibleRect]
        let trackingArea = NSTrackingArea(
            rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(trackingArea)
    }
}

// MARK: - Agent Control Mask Preferences & Overlay

public enum AgentMaskPreferences {
    public static let didChangeNotification = Notification.Name(
        "bobrvm.agentMaskPreferencesDidChange"
    )
    public static let vmIDUserInfoKey = "vmID"
    public static let enabledUserInfoKey = "enabled"

    public static func key(for vmID: UUID) -> String {
        "bobrvm.vm.\(vmID.uuidString).showAgentControlMask"
    }

    public static func showsControlMask(for vmID: UUID) -> Bool {
        let defaults = UserDefaults.standard
        let storageKey = key(for: vmID)
        guard defaults.object(forKey: storageKey) != nil else { return true }
        return defaults.bool(forKey: storageKey)
    }

    public static func setShowsControlMask(_ enabled: Bool, for vmID: UUID) {
        UserDefaults.standard.set(enabled, forKey: key(for: vmID))
        NotificationCenter.default.post(
            name: didChangeNotification,
            object: nil,
            userInfo: [
                vmIDUserInfoKey: vmID,
                enabledUserInfoKey: enabled,
            ]
        )
    }
}

/// Placed ahead of a `VZVirtualMachineView` in subview order so AppKit's
/// forward `NSWindow.performKeyEquivalent(with:)` traversal is intercepted
/// before Command shortcuts can reach the guest display view.
public final class AgentMaskShortcutInterceptorView: NSView {
    public var isBlockingInput: Bool = true

    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isBlockingInput {
            if AgentMaskInputShieldView.isAllowedHostShortcut(event) {
                _ = NSApp?.mainMenu?.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

public struct AgentMaskShortcutInterceptorRepresentable: NSViewRepresentable {
    public var isBlocking: Bool

    public init(isBlocking: Bool = true) {
        self.isBlocking = isBlocking
    }

    public func makeNSView(context: Context) -> AgentMaskShortcutInterceptorView {
        let view = AgentMaskShortcutInterceptorView(frame: .zero)
        view.isBlockingInput = isBlocking
        return view
    }

    public func updateNSView(_ nsView: AgentMaskShortcutInterceptorView, context: Context) {
        nsView.isBlockingInput = isBlocking
    }
}

/// AppKit input-absorbing shield overlaid over Virtualization (`VZVirtualMachineView`)
/// displays while the Agent Control Mask is active. Resigns first responder from the
/// underlying display view, claims first responder itself, swallows keyboard, shortcut,
/// and pointer events so nothing leaks to the guest, and restores prior focus on dismiss.
public final class AgentMaskInputShieldView: NSView {
    private var windowKeyObserver: NSObjectProtocol?
    nonisolated(unsafe) private var localEventMonitor: Any?
    private weak var previousFirstResponder: NSResponder?
    private var allowedMouseDragButtons: Set<Int> = []
    private var swallowedMouseDragButtons: Set<Int> = []

    static func isAllowedHostShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if modifiers == .command {
            switch key {
            case "q", "w", "h", "m", ",":
                return true
            default:
                return false
            }
        }
        if modifiers == [.command, .option], key == "h" {
            return true
        }
        return false
    }

    public var isBlockingInput: Bool = true {
        didSet {
            guard oldValue != isBlockingInput else { return }
            updateEventMonitor()
            updateFirstResponderClaim()
        }
    }

    deinit {
        if let observer = windowKeyObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    public override var acceptsFirstResponder: Bool { isBlockingInput }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        removeWindowKeyObserver()
        removeEventMonitor()
        if newWindow == nil, let currentWindow = window {
            restorePreviousFirstResponder(in: currentWindow)
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installWindowKeyObserver()
        updateEventMonitor()
        updateFirstResponderClaim()
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard isBlockingInput else { return nil }
        let localPoint = superview?.convert(point, to: self) ?? point
        return bounds.contains(localPoint) ? self : nil
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isBlockingInput {
            if Self.isAllowedHostShortcut(event) {
                _ = NSApp?.mainMenu?.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    public func claimFirstResponderIfNeeded() {
        updateEventMonitor()
        updateFirstResponderClaim()
    }

    private func installWindowKeyObserver() {
        removeWindowKeyObserver()
        guard let window else { return }
        windowKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateFirstResponderClaim()
            }
        }
    }

    private func removeWindowKeyObserver() {
        if let observer = windowKeyObserver {
            NotificationCenter.default.removeObserver(observer)
            windowKeyObserver = nil
        }
    }

    private func updateEventMonitor() {
        guard isBlockingInput, window != nil else {
            removeEventMonitor()
            return
        }
        guard localEventMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .keyDown, .keyUp, .flagsChanged, .mouseMoved,
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseUp, .rightMouseUp, .otherMouseUp,
            .scrollWheel,
        ]
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            let shouldSwallow = MainActor.assumeIsolated {
                self?.shouldSwallowLocalEvent(event) ?? false
            }
            return shouldSwallow ? nil : event
        }
    }

    private func removeEventMonitor() {
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
        allowedMouseDragButtons.removeAll()
        swallowedMouseDragButtons.removeAll()
    }

    private static func mouseButtonKey(for event: NSEvent) -> Int {
        switch event.type {
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp:
            return 0
        case .rightMouseDown, .rightMouseDragged, .rightMouseUp:
            return 1
        default:
            return max(2, event.buttonNumber)
        }
    }

    private func isInteractiveOverlayHit(_ event: NSEvent, in targetWindow: NSWindow) -> Bool {
        guard let contentView = targetWindow.contentView,
            let hitView = contentView.hitTest(event.locationInWindow)
        else {
            return false
        }
        return hitView !== self && !hitView.isDescendant(of: self)
    }

    private func shouldSwallowLocalEvent(_ event: NSEvent) -> Bool {
        guard isBlockingInput, let targetWindow = window, event.window === targetWindow else {
            return false
        }
        switch event.type {
        case .keyDown:
            return !Self.isAllowedHostShortcut(event)
        case .keyUp, .flagsChanged:
            return true
        case .mouseMoved, .scrollWheel:
            let localPoint = convert(event.locationInWindow, from: nil)
            guard bounds.contains(localPoint) else {
                return false
            }
            if event.type == .mouseMoved {
                return true
            }
            return !isInteractiveOverlayHit(event, in: targetWindow)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let buttonKey = Self.mouseButtonKey(for: event)
            swallowedMouseDragButtons.remove(buttonKey)
            let localPoint = convert(event.locationInWindow, from: nil)
            if !bounds.contains(localPoint) || isInteractiveOverlayHit(event, in: targetWindow) {
                allowedMouseDragButtons.insert(buttonKey)
                return false
            }
            allowedMouseDragButtons.remove(buttonKey)
            swallowedMouseDragButtons.insert(buttonKey)
            return true
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let buttonKey = Self.mouseButtonKey(for: event)
            if allowedMouseDragButtons.contains(buttonKey) {
                return false
            }
            let localPoint = convert(event.locationInWindow, from: nil)
            if swallowedMouseDragButtons.contains(buttonKey) || bounds.contains(localPoint) {
                swallowedMouseDragButtons.insert(buttonKey)
                return true
            }
            return false
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            let buttonKey = Self.mouseButtonKey(for: event)
            if allowedMouseDragButtons.remove(buttonKey) != nil {
                return false
            }
            let wasSwallowed = swallowedMouseDragButtons.remove(buttonKey) != nil
            let localPoint = convert(event.locationInWindow, from: nil)
            return wasSwallowed || bounds.contains(localPoint)
        default:
            return false
        }
    }

    private func updateFirstResponderClaim() {
        guard let window else { return }
        if isBlockingInput {
            if window.firstResponder !== self {
                if previousFirstResponder == nil,
                    let current = window.firstResponder,
                    current !== window
                {
                    previousFirstResponder = current
                }
                window.makeFirstResponder(nil)
                _ = window.makeFirstResponder(self)
            }
        } else {
            restorePreviousFirstResponder(in: window)
        }
    }

    private func shouldRestorePreviousFirstResponder(in currentWindow: NSWindow) -> Bool {
        guard let current = currentWindow.firstResponder else { return true }
        if current === self || current === currentWindow {
            return true
        }
        if let responderView = current as? NSView {
            if responderView.window !== currentWindow || responderView.isDescendant(of: self) {
                return true
            }
            let shieldRect = convert(bounds, to: nil)
            let responderRect = responderView.convert(responderView.bounds, to: nil)
            if !shieldRect.isEmpty && shieldRect.intersects(responderRect) {
                return true
            }
        }
        return false
    }

    private func restorePreviousFirstResponder(in currentWindow: NSWindow) {
        let prior = previousFirstResponder
        previousFirstResponder = nil
        guard shouldRestorePreviousFirstResponder(in: currentWindow) else { return }
        if let prior, prior !== self {
            if let priorView = prior as? NSView {
                if priorView.window === currentWindow {
                    _ = currentWindow.makeFirstResponder(priorView)
                    return
                }
            } else {
                _ = currentWindow.makeFirstResponder(prior)
                return
            }
        }
        if currentWindow.firstResponder === self {
            currentWindow.makeFirstResponder(nil)
        }
    }

    public override func keyDown(with event: NSEvent) {}
    public override func keyUp(with event: NSEvent) {}
    public override func flagsChanged(with event: NSEvent) {}
    public override func mouseDown(with event: NSEvent) {
        updateFirstResponderClaim()
    }
    public override func mouseUp(with event: NSEvent) {}
    public override func rightMouseDown(with event: NSEvent) {
        updateFirstResponderClaim()
    }
    public override func rightMouseUp(with event: NSEvent) {}
    public override func otherMouseDown(with event: NSEvent) {
        updateFirstResponderClaim()
    }
    public override func otherMouseUp(with event: NSEvent) {}
    public override func mouseDragged(with event: NSEvent) {}
    public override func rightMouseDragged(with event: NSEvent) {}
    public override func otherMouseDragged(with event: NSEvent) {}
    public override func mouseMoved(with event: NSEvent) {}
    public override func scrollWheel(with event: NSEvent) {}
}

public struct AgentMaskInputShieldRepresentable: NSViewRepresentable {
    public var isBlocking: Bool

    public init(isBlocking: Bool = true) {
        self.isBlocking = isBlocking
    }

    public func makeNSView(context: Context) -> AgentMaskInputShieldView {
        let view = AgentMaskInputShieldView(frame: .zero)
        view.isBlockingInput = isBlocking
        return view
    }

    public func updateNSView(_ nsView: AgentMaskInputShieldView, context: Context) {
        nsView.isBlockingInput = isBlocking
        if isBlocking {
            nsView.claimFirstResponderIfNeeded()
        }
    }
}

/// Translucent Liquid Glass overlay + dimmed accent border displayed over a VM canvas
/// while an AI agent has control, absorbing accidental clicks with a 1-click Take Control escape.
public struct AgentControlMaskOverlay: View {
    public let message: String
    public let onTakeControl: () -> Void

    public init(message: String, onTakeControl: @escaping () -> Void) {
        self.message = message
        self.onTakeControl = onTakeControl
    }

    public var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.16)
                .contentShape(Rectangle())
                .onTapGesture {}

            Rectangle()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.purple.opacity(0.75),
                            Color.indigo.opacity(0.65),
                            Color.blue.opacity(0.65),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 3
                )
                .allowsHitTesting(false)

            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.purple)
                    .frame(width: 28, height: 28)
                    .background(Color.purple.opacity(0.16), in: Circle())
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(message)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Text("Display input is locked to prevent accidental clicks")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Button(action: onTakeControl) {
                    Label("Take Control", systemImage: "hand.raised.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
            .padding(.top, 16)
            .padding(.horizontal, 16)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Agent control mask active: \(message)")
    }
}

// MARK: - SwiftUI Representable

public struct VMSurfaceRepresentable: NSViewRepresentable {
    @ObservedObject var vmInstance: VMInstance
    public var fpsLimit: Int
    public var throttleInBackground: Bool
    public var fixedDisplaySize: CGSize?
    public var fixedDisplayScale: CGFloat?
    public var agentMaskMessage: String?
    public var onRefreshRateChange: ((Int) -> Void)?
    public var onSurfaceReady: ((Surface?) -> Void)?
    public var onTelemetry: ((_ fps: Int, _ frameTimeUs: Int, _ refreshHz: Int) -> Void)?

    public init(
        vmInstance: VMInstance,
        fpsLimit: Int = 0,
        throttleInBackground: Bool = false,
        fixedDisplaySize: CGSize? = nil,
        fixedDisplayScale: CGFloat? = nil,
        agentMaskMessage: String? = nil,
        onRefreshRateChange: ((Int) -> Void)? = nil,
        onSurfaceReady: ((Surface?) -> Void)? = nil,
        onTelemetry: ((_ fps: Int, _ frameTimeUs: Int, _ refreshHz: Int) -> Void)? = nil
    ) {
        self.vmInstance = vmInstance
        self.fpsLimit = fpsLimit
        self.throttleInBackground = throttleInBackground
        self.fixedDisplaySize = fixedDisplaySize
        self.fixedDisplayScale = fixedDisplayScale
        self.agentMaskMessage = agentMaskMessage
        self.onRefreshRateChange = onRefreshRateChange
        self.onSurfaceReady = onSurfaceReady
        self.onTelemetry = onTelemetry
    }

    public func makeNSView(context: Context) -> VMSurfaceView {
        let view = VMSurfaceView(frame: .zero)
        applyConfiguration(to: view)
        return view
    }

    public func updateNSView(_ nsView: VMSurfaceView, context: Context) {
        applyConfiguration(to: nsView)
        if BobrvmLogging.debugEnabled {
            let surfaceState = vmInstance.surface == nil ? "nil" : "exists"
            logger.debug(
                "updateNSView called, surface=\(surfaceState), state=\(vmInstance.state.rawValue)"
            )
        }
        if vmInstance.surface == nil
            && (vmInstance.state == .running || vmInstance.state == .paused)
        {
            Task { @MainActor in
                do {
                    try nsView.attach(to: vmInstance)
                } catch {
                    logger.error("Failed to attach surface: \(error.localizedDescription)")
                }
            }
        } else {
            nsView.refreshDisplayPreferences()
        }
    }

    private func applyConfiguration(to view: VMSurfaceView) {
        view.onRefreshRateChange = onRefreshRateChange
        view.onSurfaceReady = onSurfaceReady
        view.onTelemetry = onTelemetry
        view.fpsLimit = fpsLimit
        view.throttleInBackground = throttleInBackground
        view.fixedDisplaySize = fixedDisplaySize
        view.fixedDisplayScale = fixedDisplayScale
        view.agentMaskMessage = agentMaskMessage
    }

    public static func dismantleNSView(_ nsView: VMSurfaceView, coordinator: Void) {
        nsView.detach()
    }
}

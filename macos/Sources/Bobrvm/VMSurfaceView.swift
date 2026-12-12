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
        guard surface != nil else { return }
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

    public override var acceptsFirstResponder: Bool { true }

    public override func becomeFirstResponder() -> Bool {
        surface?.setFocus(true)
        return super.becomeFirstResponder()
    }

    public override func resignFirstResponder() -> Bool {
        surface?.setFocus(false)
        return super.resignFirstResponder()
    }

    // MARK: - Keyboard Input

    public override func keyDown(with event: NSEvent) {
        let keyEvent = KeyEvent(
            keycode: UInt32(event.keyCode),
            modifiers: UInt32(event.modifierFlags.rawValue),
            pressed: true
        )
        surface?.sendKey(keyEvent)
    }

    public override func keyUp(with event: NSEvent) {
        let keyEvent = KeyEvent(
            keycode: UInt32(event.keyCode),
            modifiers: UInt32(event.modifierFlags.rawValue),
            pressed: false
        )
        surface?.sendKey(keyEvent)
    }

    public override func flagsChanged(with event: NSEvent) {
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
        window?.makeFirstResponder(self)
        sendMousePosition(event)
        surface?.sendMouseButton(.left, pressed: true)
    }

    public override func mouseUp(with event: NSEvent) {
        surface?.sendMouseButton(.left, pressed: false)
    }

    public override func rightMouseDown(with event: NSEvent) {
        sendMousePosition(event)
        surface?.sendMouseButton(.right, pressed: true)
    }

    public override func rightMouseUp(with event: NSEvent) {
        surface?.sendMouseButton(.right, pressed: false)
    }

    public override func otherMouseDown(with event: NSEvent) {
        sendMousePosition(event)
        surface?.sendMouseButton(.middle, pressed: true)
    }

    public override func otherMouseUp(with event: NSEvent) {
        surface?.sendMouseButton(.middle, pressed: false)
    }

    private func sendMousePosition(_ event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        surface?.sendMousePos(x: location.x, y: bounds.height - location.y)
    }

    public override func mouseMoved(with event: NSEvent) {
        sendMousePosition(event)
    }

    public override func mouseDragged(with event: NSEvent) {
        sendMousePosition(event)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        mouseDragged(with: event)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        mouseDragged(with: event)
    }

    public override func scrollWheel(with event: NSEvent) {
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

// MARK: - SwiftUI Representable

public struct VMSurfaceRepresentable: NSViewRepresentable {
    @ObservedObject var vmInstance: VMInstance
    public var fpsLimit: Int
    public var throttleInBackground: Bool
    public var fixedDisplaySize: CGSize?
    public var fixedDisplayScale: CGFloat?
    public var onRefreshRateChange: ((Int) -> Void)?
    public var onSurfaceReady: ((Surface?) -> Void)?
    public var onTelemetry: ((_ fps: Int, _ frameTimeUs: Int, _ refreshHz: Int) -> Void)?

    public init(
        vmInstance: VMInstance,
        fpsLimit: Int = 0,
        throttleInBackground: Bool = false,
        fixedDisplaySize: CGSize? = nil,
        fixedDisplayScale: CGFloat? = nil,
        onRefreshRateChange: ((Int) -> Void)? = nil,
        onSurfaceReady: ((Surface?) -> Void)? = nil,
        onTelemetry: ((_ fps: Int, _ frameTimeUs: Int, _ refreshHz: Int) -> Void)? = nil
    ) {
        self.vmInstance = vmInstance
        self.fpsLimit = fpsLimit
        self.throttleInBackground = throttleInBackground
        self.fixedDisplaySize = fixedDisplaySize
        self.fixedDisplayScale = fixedDisplayScale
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
    }

    public static func dismantleNSView(_ nsView: VMSurfaceView, coordinator: Void) {
        nsView.detach()
    }
}

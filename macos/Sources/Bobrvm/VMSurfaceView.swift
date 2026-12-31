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
    static let maxRetinaGuestWidth: CGFloat = 5120
    static let maxRetinaGuestHeight: CGFloat = 3200
    static let maxFixedGuestWidth: CGFloat = 7680
    static let maxFixedGuestHeight: CGFloat = 4320

    private var containerLayer: CALayer!
    private var metalLayer: CAMetalLayer!
    private var device: MTLDevice!
    private var commandQueue: MTLCommandQueue!
    private var surface: Surface?
    private weak var vmInstance: VMInstance?
    private var guestResizeWorkItem: DispatchWorkItem?
    private var lastGuestDisplaySize = CGSize.zero
    private var lastAppliedScale: CGFloat = 0
    private var lastAppliedDrawableSize = CGSize.zero
    private var lastAppliedContentRect = CGRect.zero
    private var lastAppliedFpsLimit: UInt32?
    private var scrollPendingX: Double = 0
    private var scrollPendingY: Double = 0
    private var pressedKeyCodes: Set<UInt16> = []
    private var lastCapsLockActive = false
    private var swapCommandAndControl = false
    private var naturalScrolling = true
    private var inputPreferencesObserver: NSObjectProtocol?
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
                releaseAllPressedKeys()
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
    public var onFileDropHighlightChanged: ((Bool) -> Void)?
    public var onDropFiles: (([URL]) -> Void)?
    private var isDropTargetHighlighted = false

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

    /// Compute the aspect-ratio-preserving display rect inside `bounds`.
    /// Match Window mode (`fixedDisplaySize == nil`) fills `bounds` directly;
    /// fixed-resolution modes letterbox or pillarbox inside `bounds`.
    static func displayContentRect(in bounds: CGRect, fixedDisplaySize: CGSize?) -> CGRect {
        guard bounds.width.isFinite, bounds.height.isFinite,
            bounds.width > 0, bounds.height > 0
        else {
            return .zero
        }
        guard let fixed = fixedDisplaySize,
            fixed.width.isFinite, fixed.height.isFinite,
            fixed.width > 0, fixed.height > 0
        else {
            return bounds
        }

        let targetAspect = fixed.width / fixed.height
        let boundsAspect = bounds.width / bounds.height
        let width: CGFloat
        let height: CGFloat
        if boundsAspect > targetAspect {
            height = bounds.height
            width = height * targetAspect
        } else {
            width = bounds.width
            height = width / targetAspect
        }
        let originX = bounds.minX + (bounds.width - width) * 0.5
        let originY = bounds.minY + (bounds.height - height) * 0.5
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    /// Map an AppKit view-space point (origin bottom-left) into surface-space
    /// points (origin top-left) relative to the active display `contentRect`.
    static func mapViewPointToSurface(_ point: CGPoint, contentRect: CGRect) -> CGPoint {
        guard contentRect.width > 0, contentRect.height > 0 else { return .zero }
        let x = max(0, min(point.x - contentRect.minX, contentRect.width))
        let y = max(0, min(contentRect.maxY - point.y, contentRect.height))
        return CGPoint(x: x, y: y)
    }

    /// Resolve the guest modeset dimensions (in even pixels) for the active
    /// display mode. In Match Window + Retina mode, native Retina drawables
    /// (such as 2560x1600 or 3024x1964) are preserved up to 5120x3200 instead
    /// of being clamped to the default 1920x1080 cap.
    static func resolveGuestDisplaySize(
        drawableSize: CGSize,
        fixedDisplaySize: CGSize?,
        fixedDisplayScale: CGFloat?,
        retinaEnabled: Bool,
        configuredMaxSize: CGSize,
        gpuMemoryBytes: UInt64 = 0
    ) -> CGSize? {
        var targetWidth: CGFloat
        var targetHeight: CGFloat

        if let fixed = fixedDisplaySize,
            fixed.width.isFinite, fixed.height.isFinite,
            fixed.width >= 320, fixed.height >= 240
        {
            let scale = max(1.0, sanitizedDisplayScale(fixedDisplayScale) ?? 1.0)
            targetWidth = min(maxFixedGuestWidth, (fixed.width * scale).rounded())
            targetHeight = min(maxFixedGuestHeight, (fixed.height * scale).rounded())
        } else {
            guard drawableSize.width.isFinite, drawableSize.height.isFinite,
                drawableSize.width >= 320, drawableSize.height >= 240
            else {
                return nil
            }
            let maxWidth: CGFloat
            let maxHeight: CGFloat
            if retinaEnabled {
                maxWidth = min(maxFixedGuestWidth, max(configuredMaxSize.width, maxRetinaGuestWidth))
                maxHeight = min(
                    maxFixedGuestHeight,
                    max(configuredMaxSize.height, maxRetinaGuestHeight)
                )
            } else {
                maxWidth = configuredMaxSize.width > 0 ? configuredMaxSize.width : maxRetinaGuestWidth
                maxHeight =
                    configuredMaxSize.height > 0 ? configuredMaxSize.height : maxRetinaGuestHeight
            }
            let scale = min(
                1.0,
                maxWidth / drawableSize.width,
                maxHeight / drawableSize.height
            )
            targetWidth = drawableSize.width * scale
            targetHeight = drawableSize.height * scale
        }

        if gpuMemoryBytes > 0 {
            let maxPixels = Double(gpuMemoryBytes / 4)
            let requestedPixels = Double(targetWidth) * Double(targetHeight)
            if requestedPixels > maxPixels, requestedPixels > 0 {
                let budgetScale = CGFloat(sqrt(maxPixels / requestedPixels))
                targetWidth *= budgetScale
                targetHeight *= budgetScale
            }
        }

        let evenWidth = max(320, floor(targetWidth / 2) * 2)
        let evenHeight = max(240, floor(targetHeight / 2) * 2)
        return CGSize(width: evenWidth, height: evenHeight)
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

        containerLayer = CALayer()
        containerLayer.backgroundColor = NSColor.black.cgColor
        containerLayer.masksToBounds = true

        metalLayer = CAMetalLayer()
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.displaySyncEnabled = true
        metalLayer.contentsScale = 1.0
        metalLayer.frame = bounds
        containerLayer.addSublayer(metalLayer)
        layer = containerLayer
        registerForDraggedTypes([.fileURL])
    }

    deinit {
        guestResizeWorkItem?.cancel()
        pendingTelemetryResetWorkItem?.cancel()
        telemetryTimer?.cancel()
        if let inputPreferencesObserver {
            NotificationCenter.default.removeObserver(inputPreferencesObserver)
        }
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
        lastAppliedContentRect = .zero
        lastAppliedFpsLimit = nil
        scrollPendingX = 0
        scrollPendingY = 0
        pressedKeyCodes.removeAll()
        lastCapsLockActive = NSEvent.modifierFlags.contains(.capsLock)
        syncInputPreferences()
        installInputPreferencesObserver()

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
        lastAppliedContentRect = .zero
        lastAppliedFpsLimit = nil
        scrollPendingX = 0
        scrollPendingY = 0
        releaseAllPressedKeys()
        removeInputPreferencesObserver()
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
                    if name == NSWindow.didResignKeyNotification {
                        self.releaseAllPressedKeys()
                    }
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
        containerLayer ?? CALayer()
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
        let contentRect = Self.displayContentRect(in: bounds, fixedDisplaySize: fixedDisplaySize)
        addCursorRect(contentRect.isEmpty ? bounds : contentRect, cursor: Self.guestCursor)
    }

    private func updateSurfaceSize() {
        guard let metalLayer else { return }
        let contentRect = Self.displayContentRect(in: bounds, fixedDisplaySize: fixedDisplaySize)
        if contentRect != lastAppliedContentRect || metalLayer.frame != contentRect {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalLayer.frame = contentRect
            CATransaction.commit()
            lastAppliedContentRect = contentRect
            window?.invalidateCursorRects(for: self)
        }

        let scale = Self.sanitizedDisplayScale(
            lastAppliedScale > 0 ? lastAppliedScale : metalLayer.contentsScale
        ) ?? 1.0
        guard contentRect.width.isFinite, contentRect.height.isFinite,
            let pixelWidth = Self.clampedPixelDimension(contentRect.width * scale),
            let pixelHeight = Self.clampedPixelDimension(contentRect.height * scale)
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
        let hostScale = Self.sanitizedDisplayScale(window?.backingScaleFactor) ?? 2.0
        let scale: CGFloat
        if let fixedScale = Self.sanitizedDisplayScale(fixedDisplayScale) {
            scale = max(fixedScale, hostScale)
        } else if vmInstance?.retinaEnabled == true {
            scale = hostScale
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

        guard
            let requestedSize = Self.resolveGuestDisplaySize(
                drawableSize: metalLayer.drawableSize,
                fixedDisplaySize: fixedDisplaySize,
                fixedDisplayScale: fixedDisplayScale,
                retinaEnabled: vmInstance.retinaEnabled,
                configuredMaxSize: CGSize(
                    width: CGFloat(vmInstance.config.displayWidth),
                    height: CGFloat(vmInstance.config.displayHeight)
                ),
                gpuMemoryBytes: vmInstance.config.gpuMemoryBytes
            )
        else { return }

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
        lastCapsLockActive = NSEvent.modifierFlags.contains(.capsLock)
        surface?.setFocus(true)
        return super.becomeFirstResponder()
    }

    public override func resignFirstResponder() -> Bool {
        releaseAllPressedKeys()
        surface?.setFocus(false)
        return super.resignFirstResponder()
    }

    // MARK: - Keyboard Input

    static let keyCodeLeftCommand: UInt16 = 0x37
    static let keyCodeRightCommand: UInt16 = 0x36
    static let keyCodeLeftShift: UInt16 = 0x38
    static let keyCodeRightShift: UInt16 = 0x3C
    static let keyCodeCapsLock: UInt16 = 0x39
    static let keyCodeLeftOption: UInt16 = 0x3A
    static let keyCodeRightOption: UInt16 = 0x3D
    static let keyCodeLeftControl: UInt16 = 0x3B
    static let keyCodeRightControl: UInt16 = 0x3E

    private static let deviceLeftControlMask: UInt = 0x0000_0001
    private static let deviceLeftShiftMask: UInt = 0x0000_0002
    private static let deviceRightShiftMask: UInt = 0x0000_0004
    private static let deviceLeftCommandMask: UInt = 0x0000_0008
    private static let deviceRightCommandMask: UInt = 0x0000_0010
    private static let deviceLeftOptionMask: UInt = 0x0000_0020
    private static let deviceRightOptionMask: UInt = 0x0000_0040
    private static let deviceRightControlMask: UInt = 0x0000_2000

    static let hiResUnitsPerPoint: Double = 3.0
    static let hiResUnitsPerDiscreteLine: Double = 120.0

    static func mappedKeyCode(_ keyCode: UInt16, swapCommandAndControl: Bool) -> UInt16 {
        guard swapCommandAndControl else { return keyCode }
        switch keyCode {
        case keyCodeLeftCommand: return keyCodeLeftControl
        case keyCodeLeftControl: return keyCodeLeftCommand
        case keyCodeRightCommand: return keyCodeRightControl
        case keyCodeRightControl: return keyCodeRightCommand
        default: return keyCode
        }
    }

    /// Resolve whether the specific modifier key identified by `keyCode` is
    /// currently pressed according to `flags`. Uses device-dependent left/right
    /// masks when present so simultaneous left+right modifiers never stick, and
    /// falls back to the device-independent modifier flag for synthetic events.
    /// Returns `nil` for non-modifier keys and Caps Lock (`0x39`).
    static func modifierPressedState(
        for keyCode: UInt16,
        flags: NSEvent.ModifierFlags
    ) -> Bool? {
        let raw = flags.rawValue
        let spec: (flag: NSEvent.ModifierFlags, specific: UInt, pair: UInt)
        switch keyCode {
        case keyCodeLeftShift:
            spec = (.shift, deviceLeftShiftMask, deviceLeftShiftMask | deviceRightShiftMask)
        case keyCodeRightShift:
            spec = (.shift, deviceRightShiftMask, deviceLeftShiftMask | deviceRightShiftMask)
        case keyCodeLeftControl:
            spec = (
                .control, deviceLeftControlMask, deviceLeftControlMask | deviceRightControlMask
            )
        case keyCodeRightControl:
            spec = (
                .control, deviceRightControlMask, deviceLeftControlMask | deviceRightControlMask
            )
        case keyCodeLeftOption:
            spec = (.option, deviceLeftOptionMask, deviceLeftOptionMask | deviceRightOptionMask)
        case keyCodeRightOption:
            spec = (.option, deviceRightOptionMask, deviceLeftOptionMask | deviceRightOptionMask)
        case keyCodeLeftCommand:
            spec = (
                .command, deviceLeftCommandMask, deviceLeftCommandMask | deviceRightCommandMask
            )
        case keyCodeRightCommand:
            spec = (
                .command, deviceRightCommandMask, deviceLeftCommandMask | deviceRightCommandMask
            )
        default:
            return nil
        }

        guard flags.contains(spec.flag) else { return false }
        if (raw & spec.pair) != 0 {
            return (raw & spec.specific) != 0
        }
        return true
    }

    /// Scale AppKit scroll deltas to Linux evdev hi-res units (120 units per detent)
    /// while retaining sub-unit remainders in `pendingX`/`pendingY`.
    static func hiResScrollDeltas(
        deltaX: Double,
        deltaY: Double,
        hasPreciseDeltas: Bool,
        isDirectionInverted: Bool,
        naturalScrolling: Bool,
        pendingX: inout Double,
        pendingY: inout Double
    ) -> (dx: Int32, dy: Int32) {
        let signY: Double = (isDirectionInverted == naturalScrolling) ? 1.0 : -1.0
        let signX: Double = -signY
        let scale = hasPreciseDeltas ? hiResUnitsPerPoint : hiResUnitsPerDiscreteLine

        if deltaX.isFinite {
            pendingX += deltaX * signX * scale
        }
        if deltaY.isFinite {
            pendingY += deltaY * signY * scale
        }

        let wholeX = pendingX.rounded(.towardZero)
        let wholeY = pendingY.rounded(.towardZero)
        pendingX -= wholeX
        pendingY -= wholeY

        let clampedX = Int32(
            max(Double(Int32.min), min(Double(Int32.max), wholeX))
        )
        let clampedY = Int32(
            max(Double(Int32.min), min(Double(Int32.max), wholeY))
        )
        return (clampedX, clampedY)
    }

    private func installInputPreferencesObserver() {
        removeInputPreferencesObserver()
        guard let vmID = vmInstance?.id else { return }
        inputPreferencesObserver = NotificationCenter.default.addObserver(
            forName: VMInputPreferences.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let changedID = notification.userInfo?[VMInputPreferences.vmIDUserInfoKey]
                    as? UUID,
                    changedID != vmID
                {
                    return
                }
                self.syncInputPreferences()
            }
        }
    }

    private func removeInputPreferencesObserver() {
        if let observer = inputPreferencesObserver {
            NotificationCenter.default.removeObserver(observer)
            inputPreferencesObserver = nil
        }
    }

    private func syncInputPreferences() {
        guard let vmID = vmInstance?.id else { return }
        let nextSwap = VMInputPreferences.swapCommandAndControl(for: vmID)
        if nextSwap != swapCommandAndControl {
            releaseAllPressedKeys()
            swapCommandAndControl = nextSwap
        }
        naturalScrolling = VMInputPreferences.naturalScrolling(for: vmID)
    }

    private func releaseAllPressedKeys() {
        guard !pressedKeyCodes.isEmpty else { return }
        let codes = pressedKeyCodes.sorted()
        pressedKeyCodes.removeAll()
        for code in codes {
            surface?.sendKey(KeyEvent(keycode: UInt32(code), modifiers: 0, pressed: false))
        }
    }

    public override func keyDown(with event: NSEvent) {
        guard !isInputBlocked else { return }
        let mapped = Self.mappedKeyCode(
            event.keyCode,
            swapCommandAndControl: swapCommandAndControl
        )
        pressedKeyCodes.insert(mapped)
        let keyEvent = KeyEvent(
            keycode: UInt32(mapped),
            modifiers: UInt32(event.modifierFlags.rawValue),
            pressed: true
        )
        surface?.sendKey(keyEvent)
    }

    public override func keyUp(with event: NSEvent) {
        guard !isInputBlocked else { return }
        let mapped = Self.mappedKeyCode(
            event.keyCode,
            swapCommandAndControl: swapCommandAndControl
        )
        pressedKeyCodes.remove(mapped)
        let keyEvent = KeyEvent(
            keycode: UInt32(mapped),
            modifiers: UInt32(event.modifierFlags.rawValue),
            pressed: false
        )
        surface?.sendKey(keyEvent)
    }

    public override func flagsChanged(with event: NSEvent) {
        guard !isInputBlocked else { return }
        let rawModifiers = UInt32(event.modifierFlags.rawValue)

        if event.keyCode == Self.keyCodeCapsLock {
            let capsActive = event.modifierFlags.contains(.capsLock)
            guard capsActive != lastCapsLockActive else { return }
            lastCapsLockActive = capsActive
            surface?.sendKey(
                KeyEvent(
                    keycode: UInt32(Self.keyCodeCapsLock),
                    modifiers: rawModifiers,
                    pressed: true
                )
            )
            surface?.sendKey(
                KeyEvent(
                    keycode: UInt32(Self.keyCodeCapsLock),
                    modifiers: rawModifiers,
                    pressed: false
                )
            )
            return
        }

        guard
            let pressed = Self.modifierPressedState(
                for: event.keyCode,
                flags: event.modifierFlags
            )
        else {
            return
        }

        let mapped = Self.mappedKeyCode(
            event.keyCode,
            swapCommandAndControl: swapCommandAndControl
        )
        if pressed {
            guard pressedKeyCodes.insert(mapped).inserted else { return }
        } else {
            pressedKeyCodes.remove(mapped)
        }
        surface?.sendKey(
            KeyEvent(
                keycode: UInt32(mapped),
                modifiers: rawModifiers,
                pressed: pressed
            )
        )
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
        let contentRect = Self.displayContentRect(in: bounds, fixedDisplaySize: fixedDisplaySize)
        guard !contentRect.isEmpty else { return }
        let mapped = Self.mapViewPointToSurface(location, contentRect: contentRect)
        surface?.sendMousePos(x: mapped.x, y: mapped.y)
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

        let (dx, dy) = Self.hiResScrollDeltas(
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            isDirectionInverted: event.isDirectionInvertedFromDevice,
            naturalScrolling: naturalScrolling,
            pendingX: &scrollPendingX,
            pendingY: &scrollPendingY
        )
        guard dx != 0 || dy != 0 else { return }
        surface?.sendMouseScrollHiRes(dx: dx, dy: dy)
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

    // MARK: - Drag and Drop File Transfer

    static func regularFileURLs(from urls: [URL]) -> [URL] {
        let fm = FileManager.default
        return urls.filter { url in
            guard url.isFileURL else { return false }
            var isDirectory: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && !isDirectory.boolValue
        }
    }

    private static func droppedRegularFiles(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]
        else {
            return []
        }
        return regularFileURLs(from: urls)
    }

    private func setDropTargetHighlighted(_ highlighted: Bool) {
        guard isDropTargetHighlighted != highlighted else { return }
        isDropTargetHighlighted = highlighted
        onFileDropHighlightChanged?(highlighted)
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !isInputBlocked, onDropFiles != nil else {
            setDropTargetHighlighted(false)
            return []
        }
        let files = Self.droppedRegularFiles(from: sender.draggingPasteboard)
        guard !files.isEmpty else {
            setDropTargetHighlighted(false)
            return []
        }
        setDropTargetHighlighted(true)
        return .copy
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !isInputBlocked, onDropFiles != nil else {
            setDropTargetHighlighted(false)
            return []
        }
        return isDropTargetHighlighted ? .copy : []
    }

    public override func draggingExited(_ sender: NSDraggingInfo?) {
        _ = sender
        setDropTargetHighlighted(false)
    }

    public override func draggingEnded(_ sender: NSDraggingInfo) {
        _ = sender
        setDropTargetHighlighted(false)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setDropTargetHighlighted(false)
        guard !isInputBlocked, let onDropFiles else { return false }
        let files = Self.droppedRegularFiles(from: sender.draggingPasteboard)
        guard !files.isEmpty else { return false }
        onDropFiles(files)
        return true
    }
}

// MARK: - Input Preferences

public enum VMInputPreferences {
    public static let didChangeNotification = Notification.Name(
        "bobrvm.vmInputPreferencesDidChange"
    )
    public static let vmIDUserInfoKey = "vmID"

    public static func swapCommandControlKey(for vmID: UUID) -> String {
        "bobrvm.vm.\(vmID.uuidString).swapCommandAndControl"
    }

    public static func naturalScrollingKey(for vmID: UUID) -> String {
        "bobrvm.vm.\(vmID.uuidString).naturalScrolling"
    }

    public static func swapCommandAndControl(for vmID: UUID) -> Bool {
        UserDefaults.standard.bool(forKey: swapCommandControlKey(for: vmID))
    }

    public static func setSwapCommandAndControl(_ enabled: Bool, for vmID: UUID) {
        UserDefaults.standard.set(enabled, forKey: swapCommandControlKey(for: vmID))
        NotificationCenter.default.post(
            name: didChangeNotification,
            object: nil,
            userInfo: [vmIDUserInfoKey: vmID]
        )
    }

    public static func naturalScrolling(for vmID: UUID) -> Bool {
        let key = naturalScrollingKey(for: vmID)
        guard UserDefaults.standard.object(forKey: key) != nil else { return true }
        return UserDefaults.standard.bool(forKey: key)
    }

    public static func setNaturalScrolling(_ enabled: Bool, for vmID: UUID) {
        UserDefaults.standard.set(enabled, forKey: naturalScrollingKey(for: vmID))
        NotificationCenter.default.post(
            name: didChangeNotification,
            object: nil,
            userInfo: [vmIDUserInfoKey: vmID]
        )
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
    public var onFileDropHighlightChanged: ((Bool) -> Void)?
    public var onDropFiles: (([URL]) -> Void)?

    public init(
        vmInstance: VMInstance,
        fpsLimit: Int = 0,
        throttleInBackground: Bool = false,
        fixedDisplaySize: CGSize? = nil,
        fixedDisplayScale: CGFloat? = nil,
        agentMaskMessage: String? = nil,
        onRefreshRateChange: ((Int) -> Void)? = nil,
        onSurfaceReady: ((Surface?) -> Void)? = nil,
        onTelemetry: ((_ fps: Int, _ frameTimeUs: Int, _ refreshHz: Int) -> Void)? = nil,
        onFileDropHighlightChanged: ((Bool) -> Void)? = nil,
        onDropFiles: (([URL]) -> Void)? = nil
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
        self.onFileDropHighlightChanged = onFileDropHighlightChanged
        self.onDropFiles = onDropFiles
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
        view.onFileDropHighlightChanged = onFileDropHighlightChanged
        view.onDropFiles = onDropFiles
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

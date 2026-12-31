import AppKit
import Combine
import Foundation
import Metal
import QuartzCore
import os

#if canImport(Virtualization)
    import Virtualization
#endif

// MARK: - Error Types

public enum BobrvmError: Error, LocalizedError {
    case invalidArgument
    case invalidState
    case outOfMemory
    case hypervisorFailed
    case vmCreateFailed
    case vcpuCreateFailed
    case memoryMapFailed
    case surfaceCreateFailed
    case metalFailed
    case ioError
    case alreadyExists
    case cannotShrink
    case unsupportedFormat
    case hypervisorBusy
    case unknown(Int32)

    init(code: Int32) {
        switch code {
        case 0: self = .invalidArgument
        case 1: self = .invalidArgument
        case 2: self = .outOfMemory
        case 3: self = .hypervisorFailed
        case 4: self = .vmCreateFailed
        case 5: self = .vcpuCreateFailed
        case 6: self = .memoryMapFailed
        case 7: self = .surfaceCreateFailed
        case 8: self = .metalFailed
        case 9: self = .ioError
        case 10: self = .alreadyExists
        case 11: self = .cannotShrink
        case 12: self = .unsupportedFormat
        case 13: self = .invalidState
        case 14: self = .hypervisorBusy
        default: self = .unknown(code)
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidArgument: return "Invalid argument"
        case .invalidState: return "Operation not allowed in current state"
        case .outOfMemory: return "Out of memory"
        case .hypervisorFailed: return "Hypervisor initialization failed"
        case .vmCreateFailed: return "Failed to create VM"
        case .vcpuCreateFailed: return "Failed to create vCPU"
        case .memoryMapFailed: return "Failed to map memory"
        case .surfaceCreateFailed: return "Failed to create surface"
        case .metalFailed: return "Metal error"
        case .ioError: return "I/O error"
        case .alreadyExists: return "The file already exists"
        case .cannotShrink: return "Virtual disks cannot be safely shrunk"
        case .unsupportedFormat: return "The disk format is unsupported"
        case .hypervisorBusy:
            return
                "Only one Bobrvm Hypervisor virtual machine can run at a time on macOS. Stop the other running virtual machine first, or use Apple Virtualization to run multiple VMs simultaneously."
        case .unknown(let code): return "Unknown error (\(code))"
        }
    }
}

// MARK: - GPU Capabilities

public struct GPUCapabilities: Equatable, Sendable {
    public let supports2D: Bool
    public let supportsVirgl: Bool
    public let supportsVenus: Bool
    public let venusAvailable: Bool

    public init(
        supports2D: Bool,
        supportsVirgl: Bool,
        supportsVenus: Bool,
        venusAvailable: Bool
    ) {
        self.supports2D = supports2D
        self.supportsVirgl = supportsVirgl
        self.supportsVenus = supportsVenus
        self.venusAvailable = venusAvailable
    }

    public static var current: GPUCapabilities {
        let raw = bobrvm_gpu_capabilities()
        return GPUCapabilities(
            supports2D: (raw.capabilities & BOBRVM_GPU_CAP_2D.rawValue) != 0,
            supportsVirgl: (raw.capabilities & BOBRVM_GPU_CAP_VIRGL.rawValue) != 0,
            supportsVenus: (raw.capabilities & BOBRVM_GPU_CAP_VENUS.rawValue) != 0,
            venusAvailable: raw.venus_available
        )
    }

    public func displayLabel(gpu3DEnabled: Bool) -> String {
        guard gpu3DEnabled else {
            return "Metal · 2D"
        }
        if venusAvailable {
            return "Metal · Venus (OpenGL 4.3 / Vulkan)"
        }
        if supportsVirgl {
            return "Metal · virgl 3D"
        }
        return "Metal · 2D"
    }

    public var toggleTitle: String {
        if venusAvailable {
            return "3D acceleration (Venus · OpenGL 4.3 / Vulkan)"
        }
        if supportsVirgl {
            return "3D acceleration (virgl · Metal)"
        }
        return "3D acceleration"
    }

    public var toggleDetail: String {
        if venusAvailable {
            return "Enables hardware-accelerated OpenGL 4.3 and Vulkan via Venus on Metal."
        }
        if supportsVirgl {
            return
                "Enables virgl 3D translation on Metal. Venus (OpenGL 4.3 / Vulkan) is not enabled in this build."
        }
        return "Uses 2D Metal scanout presentation."
    }
}

// MARK: - Input Types

public struct KeyEvent {
    public let keycode: UInt32
    public let modifiers: UInt32
    public let pressed: Bool

    public init(keycode: UInt32, modifiers: UInt32, pressed: Bool) {
        self.keycode = keycode
        self.modifiers = modifiers
        self.pressed = pressed
    }

    func toCStruct() -> bobrvm_key_event_s {
        return bobrvm_key_event_s(
            keycode: keycode,
            modifiers: modifiers,
            pressed: pressed
        )
    }
}

public enum MouseButton: Int32 {
    case left = 0
    case right = 1
    case middle = 2
}

public enum TouchIDOperation: UInt32, Sendable {
    case enroll = 1
    case verify = 2

    init?(_ value: bobrvm_authentication_operation_e) {
        self.init(rawValue: value.rawValue)
    }
}

public enum TouchIDResult: UInt32, Sendable {
    case success = 1
    case noMatch = 2
    case cancelled = 3
    case unavailable = 4
    case locked = 5
    case failed = 6

    var cValue: bobrvm_authentication_result_e {
        bobrvm_authentication_result_e(rawValue: rawValue)
    }
}

enum ConsoleEvent: Sendable {
    case output(Data)
    case clear
}

// MARK: - VM Configuration

public struct TCPForward: Codable, Equatable, Identifiable {
    public init() {}
    public var id = UUID()
    public var hostPort: UInt16 = 8080
    public var guestPort: UInt16 = 8080
    public var allowLAN = false
    public var automatic = false

    private enum CodingKeys: String, CodingKey {
        case id, hostPort, guestPort, allowLAN, automatic
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        hostPort = try values.decode(UInt16.self, forKey: .hostPort)
        guestPort = try values.decode(UInt16.self, forKey: .guestPort)
        allowLAN = try values.decode(Bool.self, forKey: .allowLAN)
        automatic = try values.decodeIfPresent(Bool.self, forKey: .automatic) ?? false
    }
}

public struct VMConfig {
    public var memoryBytes: UInt64
    public var vcpuCount: UInt8
    public var displayWidth: UInt32
    public var displayHeight: UInt32
    public var gpuMemoryBytes: UInt64
    public var gpu3DEnabled: Bool
    public var soundEnabled: Bool
    public var sharedFolderReadOnly: Bool
    public var networkEnabled: Bool
    public var sharedNetworking: Bool
    public var networkMAC: [UInt8]
    public var touchIDEnabled: Bool
    public var portForwards: [TCPForward]
    public var sharedFolderPath: String?
    /// UEFI firmware path (e.g., QEMU_EFI.fd). If set, boots via firmware.
    public var firmwarePath: String?
    /// UEFI variables file path. Created if doesn't exist.
    public var varsPath: String?
    public var kernelPath: String?
    public var initrdPath: String?
    public var cmdline: String?
    public var diskPath: String?
    public var diskReadOnly: Bool
    /// Secondary disk path (typically ISO for installation).
    public var isoPath: String?
    /// Whether ISO is read-only (default: true).
    public var isoReadOnly: Bool
    /// UEFI linear framebuffer (ramfb) instead of virtio-gpu; Windows guests.
    public var ramfbEnabled: Bool
    /// Disks as NVMe controllers instead of virtio-blk; Windows guests.
    public var nvmeStorage: Bool
    public var usbEnabled: Bool
    public var opticalMedia: Bool
    public var disk3OpticalPath: String?
    public var disk4OpticalPath: String?

    public init(
        memoryBytes: UInt64? = nil,
        vcpuCount: UInt8? = nil,
        displayWidth: UInt32? = nil,
        displayHeight: UInt32? = nil,
        gpuMemoryBytes: UInt64? = nil,
        gpu3DEnabled: Bool = false,
        soundEnabled: Bool = false,
        sharedFolderReadOnly: Bool = false,
        networkEnabled: Bool? = nil,
        sharedNetworking: Bool = true,
        networkMAC: [UInt8]? = nil,
        touchIDEnabled: Bool = false,
        portForwards: [TCPForward] = [],
        sharedFolderPath: String? = nil,
        firmwarePath: String? = nil,
        varsPath: String? = nil,
        kernelPath: String? = nil,
        initrdPath: String? = nil,
        cmdline: String? = nil,
        diskPath: String? = nil,
        diskReadOnly: Bool = false,
        isoPath: String? = nil,
        isoReadOnly: Bool = true,
        ramfbEnabled: Bool = false,
        nvmeStorage: Bool = false,
        usbEnabled: Bool = false,
        opticalMedia: Bool = false,
        disk3OpticalPath: String? = nil,
        disk4OpticalPath: String? = nil
    ) {
        let defaults = bobrvm_vm_config_defaults()
        self.memoryBytes = memoryBytes ?? defaults.memory_bytes
        self.vcpuCount = vcpuCount ?? defaults.vcpu_count
        self.displayWidth = displayWidth ?? defaults.display_width
        self.displayHeight = displayHeight ?? defaults.display_height
        self.gpuMemoryBytes = gpuMemoryBytes ?? defaults.gpu_memory_bytes
        self.gpu3DEnabled = gpu3DEnabled
        self.soundEnabled = soundEnabled
        self.sharedFolderReadOnly = sharedFolderReadOnly
        self.networkEnabled = networkEnabled ?? defaults.enable_net
        self.sharedNetworking = sharedNetworking
        if let networkMAC {
            self.networkMAC = networkMAC
        } else {
            var identity = UUID().uuid
            var generatedMAC = withUnsafeBytes(of: &identity) { Array($0.prefix(6)) }
            generatedMAC[0] = (generatedMAC[0] & 0xfc) | 2
            self.networkMAC = generatedMAC
        }
        self.touchIDEnabled = touchIDEnabled
        self.portForwards = portForwards
        self.sharedFolderPath = sharedFolderPath
        self.firmwarePath = firmwarePath
        self.varsPath = varsPath
        self.kernelPath = kernelPath
        self.initrdPath = initrdPath
        self.cmdline = cmdline
        self.diskPath = diskPath
        self.diskReadOnly = diskReadOnly
        self.isoPath = isoPath
        self.isoReadOnly = isoReadOnly
        self.ramfbEnabled = ramfbEnabled
        self.nvmeStorage = nvmeStorage
        self.usbEnabled = usbEnabled
        self.opticalMedia = opticalMedia
        self.disk3OpticalPath = disk3OpticalPath
        self.disk4OpticalPath = disk4OpticalPath
    }

    public func validate() throws {
        try withCConfig { pointer in
            let code = bobrvm_vm_config_validate(pointer)
            guard code.rawValue == BOBRVM_OK.rawValue else {
                throw BobrvmError(code: Int32(code.rawValue))
            }
        }
    }

    func withCConfig<T>(_ body: (UnsafePointer<bobrvm_vm_config_s>) throws -> T) throws -> T {
        var config = bobrvm_vm_config_s()
        config.memory_bytes = memoryBytes
        config.vcpu_count = vcpuCount
        config.display_width = displayWidth
        config.display_height = displayHeight
        config.gpu_memory_bytes = gpuMemoryBytes
        config.enable_gpu3d = gpu3DEnabled
        config.enable_snd = soundEnabled
        config.share_read_only = sharedFolderReadOnly
        config.enable_net = networkEnabled
        config.network_shared = sharedNetworking
        guard networkMAC.count == 6 else { throw BobrvmError.invalidArgument }
        withUnsafeMutableBytes(of: &config.network_mac) { $0.copyBytes(from: networkMAC) }
        config.enable_touch_id = touchIDEnabled
        config.disk_read_only = diskReadOnly
        config.disk2_read_only = isoReadOnly
        config.enable_ramfb = ramfbEnabled
        config.storage_nvme = nvmeStorage
        config.enable_usb = usbEnabled
        config.disk2_optical = opticalMedia
        try withUnsafeMutableBytes(of: &config.port_forwards) { bytes in
            let slots = bytes.bindMemory(to: bobrvm_port_forward_s.self)
            guard portForwards.count <= slots.count else { throw BobrvmError.invalidArgument }
            for (index, forward) in portForwards.enumerated() {
                slots[index] = bobrvm_port_forward_s(
                    host_port: forward.hostPort, guest_port: forward.guestPort,
                    allow_lan: forward.allowLAN, automatic: forward.automatic
                )
            }
        }
        config.port_forward_count = UInt8(portForwards.count)

        func withOptionalCString<R>(
            _ string: String?,
            _ body: (UnsafePointer<CChar>?) throws -> R
        ) rethrows -> R {
            if let string = string {
                return try string.withCString { try body($0) }
            } else {
                return try body(nil)
            }
        }

        return try withOptionalCString(firmwarePath) { firmwarePtr in
            config.firmware_path = firmwarePtr
            return try withOptionalCString(varsPath) { varsPtr in
                config.vars_path = varsPtr
                return try withOptionalCString(kernelPath) { kernelPtr in
                    config.kernel_path = kernelPtr
                    return try withOptionalCString(initrdPath) { initrdPtr in
                        config.initrd_path = initrdPtr
                        return try withOptionalCString(cmdline) { cmdlinePtr in
                            config.cmdline = cmdlinePtr
                            return try withOptionalCString(diskPath) { diskPtr in
                                config.disk_path = diskPtr
                                return try withOptionalCString(isoPath) { isoPtr in
                                    config.disk2_path = isoPtr
                                    return try withOptionalCString(sharedFolderPath) { sharePtr in
                                        config.shared_dir = sharePtr
                                        return try withOptionalCString(disk3OpticalPath) { disk3Ptr in
                                            config.disk3_optical_path = disk3Ptr
                                            return try withOptionalCString(disk4OpticalPath) { disk4Ptr in
                                                config.disk4_optical_path = disk4Ptr
                                                return try withUnsafePointer(to: &config) { try body($0) }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Virtual Disks

public enum VirtualDisk {
    public static func createSparse(path: String, sizeBytes: UInt64) throws {
        let code = path.withCString { bobrvm_disk_create_sparse($0, sizeBytes) }
        if code.rawValue != BOBRVM_OK.rawValue {
            throw BobrvmError(code: Int32(code.rawValue))
        }
    }

    public static func growRaw(path: String, sizeBytes: UInt64) throws {
        let code = path.withCString { bobrvm_disk_grow_raw($0, sizeBytes) }
        if code.rawValue != BOBRVM_OK.rawValue {
            throw BobrvmError(code: Int32(code.rawValue))
        }
    }

    public static func logicalSize(path: String) throws -> UInt64 {
        var sizeBytes: UInt64 = 0
        let code = path.withCString { bobrvm_disk_logical_size($0, &sizeBytes) }
        if code.rawValue != BOBRVM_OK.rawValue {
            throw BobrvmError(code: Int32(code.rawValue))
        }
        return sizeBytes
    }
}

public struct LinuxDirectBootInfo: Equatable, Sendable {
    public let kernelPath: String
    public let initrdPath: String?
    public let cmdline: String
    public let kernelSizeBytes: UInt64
    public let initrdSizeBytes: UInt64
    public let bootPartitionIndex: UInt32

    public init(
        kernelPath: String,
        initrdPath: String?,
        cmdline: String,
        kernelSizeBytes: UInt64,
        initrdSizeBytes: UInt64,
        bootPartitionIndex: UInt32
    ) {
        self.kernelPath = kernelPath
        self.initrdPath = initrdPath
        self.cmdline = cmdline
        self.kernelSizeBytes = kernelSizeBytes
        self.initrdSizeBytes = initrdSizeBytes
        self.bootPartitionIndex = bootPartitionIndex
    }
}

public enum BobrvmKit {
    /// Inspects a raw ARM64 Linux disk image (GPT + ext4/FAT + BLS), extracts and
    /// decompresses its kernel Image and optional initrd into `outputDirectory`,
    /// and returns direct-kernel boot metadata. Throws `BobrvmError.unsupportedFormat`
    /// when the image layout is not supported so callers can fall back to UEFI.
    public static func extractLinuxBoot(
        rawDiskPath: String,
        outputDirectory: String,
        filePrefix: String
    ) throws -> LinuxDirectBootInfo {
        var info = bobrvm_linux_boot_info_s()
        let code = rawDiskPath.withCString { diskPtr in
            outputDirectory.withCString { dirPtr in
                filePrefix.withCString { prefixPtr in
                    bobrvm_extract_linux_boot(diskPtr, dirPtr, prefixPtr, &info)
                }
            }
        }
        guard code.rawValue == BOBRVM_OK.rawValue else {
            throw BobrvmError(code: Int32(code.rawValue))
        }

        let kernelPath = cStringFromTuple(&info.kernel_path)
        let initrdRaw = cStringFromTuple(&info.initrd_path)
        let cmdline = cStringFromTuple(&info.cmdline)
        return LinuxDirectBootInfo(
            kernelPath: kernelPath,
            initrdPath: info.has_initrd && !initrdRaw.isEmpty ? initrdRaw : nil,
            cmdline: cmdline,
            kernelSizeBytes: info.kernel_size_bytes,
            initrdSizeBytes: info.initrd_size_bytes,
            bootPartitionIndex: info.boot_partition_index
        )
    }

    private static func cStringFromTuple<T>(_ tuple: inout T) -> String {
        withUnsafeBytes(of: &tuple) { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let length = bytes.firstIndex(of: 0) ?? bytes.count
            return String(decoding: bytes.prefix(length), as: UTF8.self)
        }
    }
}

public enum VMFilename {
    public static func sanitize(_ name: String) -> String {
        name.withCString { input in
            var output = [CChar](repeating: 0, count: Int(strlen(input)) + 1)
            var outputLength = 0
            let code = bobrvm_filename_sanitize(
                input,
                &output,
                output.count - 1,
                &outputLength
            )
            precondition(code.rawValue == BOBRVM_OK.rawValue, "Filename buffer invariant failed")
            return String(decoding: output[0..<outputLength].map(UInt8.init), as: UTF8.self)
        }
    }
}

// MARK: - App

@MainActor
public final class App {
    private var handle: bobrvm_app_t?
    private var runtimeConfig: bobrvm_runtime_config_s
    private var vms: [VM] = []
    private var vmsByHandle: [UnsafeMutableRawPointer: VM] = [:]
    private let clipboardCache = OSAllocatedUnfairLock<ContiguousArray<CChar>?>(initialState: nil)

    public weak var delegate: BobrvmAppDelegate?

    public init() throws {
        runtimeConfig = bobrvm_runtime_config_s()
        runtimeConfig.userdata = Unmanaged.passUnretained(self).toOpaque()
        runtimeConfig.wakeup = { userdata in
            guard let userdata = userdata else { return }
            let app = Unmanaged<App>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async {
                app.tick()
            }
        }
        runtimeConfig.set_title = { userdata, title in
            guard let userdata = userdata, let title = title else { return }
            let app = Unmanaged<App>.fromOpaque(userdata).takeUnretainedValue()
            let titleStr = String(cString: title)
            DispatchQueue.main.async {
                app.delegate?.app(app, didRequestTitleChange: titleStr)
            }
        }
        runtimeConfig.request_close = { userdata in
            guard let userdata = userdata else { return }
            let app = Unmanaged<App>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async {
                app.delegate?.appDidRequestClose(app)
            }
        }
        runtimeConfig.read_clipboard = { userdata, outText in
            guard let userdata = userdata, let outText = outText else { return false }
            let app = Unmanaged<App>.fromOpaque(userdata).takeUnretainedValue()
            guard let cString = app.copyCachedClipboardCString() else { return false }
            outText.pointee = cString
            return true
        }
        runtimeConfig.write_clipboard = { userdata, text in
            guard let userdata = userdata, let text = text else { return }
            let app = Unmanaged<App>.fromOpaque(userdata).takeUnretainedValue()
            let textStr = String(cString: text)
            DispatchQueue.main.async {
                app.delegate?.app(app, didRequestWriteClipboard: textStr)
            }
        }
        runtimeConfig.free_clipboard = { _, text in
            if let text = text {
                free(text)
            }
        }
        runtimeConfig.gpu_frame_ready = { userdata in
            guard let userdata = userdata else { return }
            let app = Unmanaged<App>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async {
                app.delegate?.appGPUFrameReady(app)
            }
        }
        runtimeConfig.console_output = { userdata, vmHandle, data, len in
            guard let userdata = userdata, let vmHandle, let data = data, len > 0 else { return }
            let app = Unmanaged<App>.fromOpaque(userdata).takeUnretainedValue()
            let output = Data(bytes: data, count: len)
            let sendableHandle = SendableVMHandle(value: vmHandle)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let vm = app.vmsByHandle[sendableHandle.value] else { return }
                    vm.appendConsoleOutput(output)
                    app.delegate?.app(app, vm: vm, didReceiveConsoleOutput: output)
                }
            } else {
                DispatchQueue.main.async {
                    guard let vm = app.vmsByHandle[sendableHandle.value] else { return }
                    vm.appendConsoleOutput(output)
                    app.delegate?.app(app, vm: vm, didReceiveConsoleOutput: output)
                }
            }
        }
        runtimeConfig.request_authentication = {
            userdata, vmHandle, requestID, operationValue, username in
            guard let userdata, let vmHandle, let username,
                let operation = TouchIDOperation(operationValue)
            else { return }
            let app = Unmanaged<App>.fromOpaque(userdata).takeUnretainedValue()
            let usernameValue = String(cString: username)
            let sendableHandle = SendableVMHandle(value: vmHandle)
            DispatchQueue.main.async {
                guard let vm = app.vmsByHandle[sendableHandle.value] else { return }
                guard vm.state == .running else {
                    vm.completeTouchID(requestID: requestID, result: .cancelled)
                    return
                }
                guard let delegate = app.delegate else {
                    vm.completeTouchID(requestID: requestID, result: .unavailable)
                    return
                }
                delegate.app(
                    app,
                    vm: vm,
                    didRequestTouchID: operation,
                    username: usernameValue,
                    requestID: requestID
                )
            }
        }
        runtimeConfig.cancel_authentication = { userdata, vmHandle, requestID in
            guard let userdata, let vmHandle else { return }
            let app = Unmanaged<App>.fromOpaque(userdata).takeUnretainedValue()
            let sendableHandle = SendableVMHandle(value: vmHandle)
            DispatchQueue.main.async {
                guard let vm = app.vmsByHandle[sendableHandle.value] else { return }
                app.delegate?.app(app, vm: vm, didCancelTouchIDRequest: requestID)
            }
        }
        runtimeConfig.vm_state_changed = { userdata, vmHandle, stateValue, errorMessagePtr in
            guard let userdata, let vmHandle else { return }
            let app = Unmanaged<App>.fromOpaque(userdata).takeUnretainedValue()
            let errorMessage = errorMessagePtr.map { String(cString: $0) }
            let sendableHandle = SendableVMHandle(value: vmHandle)
            let rawState = stateValue.rawValue
            DispatchQueue.main.async {
                guard let vm = app.vmsByHandle[sendableHandle.value] else { return }
                vm.handleRuntimeStateChange(rawState: rawState, errorMessage: errorMessage)
            }
        }

        guard let h = withUnsafePointer(to: &runtimeConfig, { bobrvm_app_new($0) }) else {
            throw BobrvmError.outOfMemory
        }
        handle = h
    }

    deinit {
        if let h = handle {
            bobrvm_app_destroy(h)
        }
    }

    /// Snapshot the host clipboard string on `@MainActor`. This is the sole
    /// host-to-guest clipboard read contract: the vCPU thread's `read_clipboard`
    /// callback reads the cached UTF-8 bytes in O(1) without touching
    /// `NSPasteboard` off-main.
    public func updateCachedClipboard(_ text: String?) {
        let utf8Buffer: ContiguousArray<CChar>? = text.map { $0.utf8CString }
        clipboardCache.withLock { $0 = utf8Buffer }
    }

    private nonisolated func copyCachedClipboardCString() -> UnsafeMutablePointer<CChar>? {
        let snapshot: ContiguousArray<CChar>? = clipboardCache.withLock { $0 }
        guard let snapshot, !snapshot.isEmpty else { return nil }
        let count = snapshot.count
        guard let raw = malloc(count) else { return nil }
        let destination = raw.assumingMemoryBound(to: CChar.self)
        snapshot.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            memcpy(destination, base, count)
        }
        return destination
    }

    public func tick() {
        guard let h = handle else { return }
        bobrvm_app_tick(h)
        refreshGuestToolsStatus()
    }

    public func refreshGuestToolsStatus() {
        for vm in vms {
            vm.refreshGuestToolsStatus()
        }
    }

    public func createVM(config: VMConfig) throws -> VM {
        guard let appHandle = handle else {
            throw BobrvmError.invalidArgument
        }

        let (vmHandle, vm) = try config.withCConfig { cfgPtr in
            let validationCode = bobrvm_vm_config_validate(cfgPtr)
            guard validationCode.rawValue == BOBRVM_OK.rawValue else {
                throw BobrvmError(code: Int32(validationCode.rawValue))
            }
            guard let vmHandle = bobrvm_vm_new(appHandle, cfgPtr) else {
                throw BobrvmError.vmCreateFailed
            }
            return (vmHandle, VM(handle: vmHandle, app: self, forwardCount: config.portForwards.count))
        }

        vms.append(vm)
        vmsByHandle[vmHandle] = vm
        return vm
    }

    func removeVM(_ vm: VM, handle: bobrvm_vm_t?) {
        if let handle {
            vmsByHandle.removeValue(forKey: handle)
        }
        vms.removeAll { $0 === vm }
    }

    /// Announce a host pasteboard change to every running Linux VM. The
    /// SPICE agent requests the contents lazily when the guest pastes.
    public func notifyHostClipboardChanged() {
        for vm in vms where vm.state == .running {
            vm.hostClipboardChanged()
        }
    }

    func hasActiveVM(excluding target: VM) -> Bool {
        vms.contains { $0 !== target && ($0.state != .stopped || $0.isStopping) }
    }
}

// MARK: - App Delegate Protocol

@MainActor
public protocol BobrvmAppDelegate: AnyObject {
    func app(_ app: App, didRequestTitleChange title: String)
    func appDidRequestClose(_ app: App)
    func app(_ app: App, didRequestWriteClipboard text: String)
    func appGPUFrameReady(_ app: App)
    func app(_ app: App, vm: VM, didReceiveConsoleOutput data: Data)
    func app(
        _ app: App,
        vm: VM,
        didRequestTouchID operation: TouchIDOperation,
        username: String,
        requestID: UInt64
    )
    func app(_ app: App, vm: VM, didCancelTouchIDRequest requestID: UInt64)
    func app(_ app: App, didInvalidateTouchIDRequestsFor vm: VM)
    func app(_ app: App, vm: VM, didFailWithError message: String)
}

extension BobrvmAppDelegate {
    public func app(_ app: App, didRequestTitleChange title: String) {}
    public func appDidRequestClose(_ app: App) {}
    public func app(_ app: App, didRequestWriteClipboard text: String) {}
    public func appGPUFrameReady(_ app: App) {}
    public func app(_ app: App, vm: VM, didReceiveConsoleOutput data: Data) {}
    public func app(
        _ app: App,
        vm: VM,
        didRequestTouchID operation: TouchIDOperation,
        username: String,
        requestID: UInt64
    ) {
        vm.completeTouchID(requestID: requestID, result: .unavailable)
    }
    public func app(_ app: App, vm: VM, didCancelTouchIDRequest requestID: UInt64) {}
    public func app(_ app: App, didInvalidateTouchIDRequestsFor vm: VM) {}
    public func app(_ app: App, vm: VM, didFailWithError message: String) {}
}

// MARK: - VM

@MainActor
public final class VM: ObservableObject {
    @Published public private(set) var state: VMState = .stopped
    @Published public private(set) var isStopping = false
    @Published public private(set) var lastErrorMessage: String?
    @Published public private(set) var guestToolsStatus = GuestToolsStatus.disconnected
    @Published public private(set) var guestIPv4: String?
    @Published public private(set) var forwardedPorts: [UInt16]
    private(set) var consoleOutputData = Data()

    public var consoleOutput: String {
        String(decoding: consoleOutputData, as: UTF8.self)
    }

    private var guestIPv4Value: UInt32 = 0
    private var handle: bobrvm_vm_t?
    private weak var app: App?
    private var surfaces: [Surface] = []
    private var snapshotTask: Task<Int32, Never>?
    private let consoleEventSubject = PassthroughSubject<ConsoleEvent, Never>()

    var consoleEventPublisher: AnyPublisher<ConsoleEvent, Never> {
        consoleEventSubject.eraseToAnyPublisher()
    }

    init(handle: bobrvm_vm_t, app: App, forwardCount: Int) {
        self.handle = handle
        self.app = app
        self.forwardedPorts = Array(repeating: 0, count: forwardCount)
    }

    func matches(_ candidate: bobrvm_vm_t) -> Bool {
        handle == candidate
    }

    func appendConsoleOutput(_ data: Data) {
        consoleOutputData.append(data)
        consoleEventSubject.send(.output(data))

        guard consoleOutputData.count > 125_000 else { return }
        consoleOutputData.removeFirst(consoleOutputData.count - 100_000)
    }

    public func clearConsoleOutput() {
        consoleOutputData.removeAll(keepingCapacity: true)
        consoleEventSubject.send(.clear)
    }

    func updateGuestIPv4(_ address: UInt32) {
        guard address != guestIPv4Value else { return }
        guestIPv4Value = address
        guestIPv4 =
            address == 0 ? nil : "\(address >> 24).\((address >> 16) & 255).\((address >> 8) & 255).\(address & 255)"
    }

    func refreshGuestToolsStatus() {
        guard !isStopping else { return }
        // Device setup publishes asynchronously; listeners keep their ports until stop.
        if let handle, state == .running {
            updateGuestIPv4(bobrvm_vm_guest_ipv4(handle))
            for slot in forwardedPorts.indices where forwardedPorts[slot] == 0 {
                let port = bobrvm_vm_forwarded_port(handle, UInt8(slot))
                if port != 0 { forwardedPorts[slot] = port }
            }
        }
        guard let handle else {
            guestToolsStatus = .disconnected
            return
        }
        let status = GuestToolsStatus(bobrvm_vm_guest_tools_status(handle))
        if status != guestToolsStatus {
            guestToolsStatus = status
        }
    }

    deinit {
        if let h = handle {
            bobrvm_vm_destroy(h)
        }
    }

    public func clearLastError() {
        lastErrorMessage = nil
    }

    func handleRuntimeStateChange(rawState: UInt32, errorMessage: String?) {
        switch rawState {
        case BOBRVM_VM_STATE_FAILED.rawValue:
            let resolved =
                (errorMessage?.isEmpty == false ? errorMessage : nil)
                ?? "The virtual machine stopped unexpectedly."
            lastErrorMessage = resolved
            if let app {
                app.delegate?.app(app, vm: self, didFailWithError: resolved)
            }
            if state != .stopped {
                stop()
            }
        case BOBRVM_VM_STATE_STOPPED.rawValue:
            if state != .stopped {
                stop()
            }
        default:
            break
        }
    }

    public func start() throws {
        guard !isStopping, state == .stopped || state == .paused else {
            return
        }
        if let app, app.hasActiveVM(excluding: self) {
            throw BobrvmError.hypervisorBusy
        }
        guard let h = handle else {
            throw BobrvmError.invalidArgument
        }
        lastErrorMessage = nil
        let result = bobrvm_vm_start(h)
        if result.rawValue != 0 {
            throw BobrvmError(code: Int32(result.rawValue))
        }
        state = .running
    }

    public func restoreSnapshot(from directory: URL) throws {
        guard !isStopping, state == .stopped, let handle else {
            throw BobrvmError.invalidState
        }
        if let app, app.hasActiveVM(excluding: self) {
            throw BobrvmError.hypervisorBusy
        }
        lastErrorMessage = nil
        let code = directory.path.withCString { path in
            bobrvm_vm_restore_snapshot(handle, path)
        }
        guard code.rawValue == BOBRVM_OK.rawValue else {
            throw BobrvmError(code: Int32(code.rawValue))
        }
        state = .running
    }

    public func stop() {
        if snapshotTask != nil {
            Task { await stopAndWait() }
            return
        }
        guard let handle = beginStop() else { return }
        Task { await finishStop(handle) }
    }

    public func stopAndWait() async {
        if let snapshotTask { _ = await snapshotTask.value }
        if isStopping {
            while isStopping {
                try? await Task.sleep(for: .milliseconds(25))
            }
            return
        }
        guard let handle = beginStop() else { return }
        await finishStop(handle)
    }

    public func pause() {
        guard !isStopping, snapshotTask == nil, let h = handle else { return }
        bobrvm_vm_pause(h)
        state = .paused
    }

    public func resume() {
        guard !isStopping, snapshotTask == nil, let h = handle else { return }
        bobrvm_vm_resume(h)
        state = .running
    }

    public func sendConsoleInput(_ data: Data) throws {
        guard let h = handle else { throw BobrvmError.invalidState }
        let result = data.withUnsafeBytes { buffer in
            bobrvm_vm_console_write(
                h,
                buffer.bindMemory(to: UInt8.self).baseAddress,
                buffer.count
            )
        }
        guard result.rawValue == BOBRVM_OK.rawValue else {
            throw BobrvmError(code: Int32(result.rawValue))
        }
    }

    public func writeConsole(_ data: Data) throws {
        try sendConsoleInput(data)
    }

    public func resizeConsole(columns: UInt16, rows: UInt16) throws {
        guard let h = handle else { throw BobrvmError.invalidState }
        let result = bobrvm_vm_console_resize(h, columns, rows)
        guard result.rawValue == BOBRVM_OK.rawValue else {
            throw BobrvmError(code: Int32(result.rawValue))
        }
    }

    public func shutdownGracefully() {
        guard let handle else { return }
        bobrvm_vm_shutdown_graceful(handle)
    }

    public func rebootGuest() {
        guard let handle else { return }
        bobrvm_vm_guest_reboot(handle)
    }

    public func trimGuestFilesystems() {
        guard let handle else { return }
        bobrvm_vm_guest_trim(handle)
    }

    public func synchronizeGuestTime() {
        guard let handle else { return }
        bobrvm_vm_guest_sync_time(handle)
    }

    public func hostClipboardChanged() {
        guard let handle else { return }
        bobrvm_vm_host_clipboard_changed(handle)
    }

    public func completeTouchID(requestID: UInt64, result: TouchIDResult) {
        guard let handle else { return }
        bobrvm_vm_authentication_complete(handle, requestID, result.cValue)
    }

    public var isGuestManagementReady: Bool {
        guard let handle else { return false }
        return bobrvm_vm_guest_management_ready(handle)
    }

    public func snapshotQuiesced(to directory: URL) async throws {
        try await snapshot(to: directory, quiesced: true)
    }

    public func snapshot(to directory: URL, quiesced: Bool = false) async throws {
        guard state == .running, !isStopping, snapshotTask == nil else {
            throw BobrvmError.invalidState
        }
        guard let handle else { throw BobrvmError.invalidState }
        let sendableHandle = SendableVMHandle(value: handle)
        let path = directory.path
        let task = Task.detached(priority: .userInitiated) {
            path.withCString { directoryPath in
                let code =
                    quiesced
                    ? bobrvm_vm_snapshot_quiesced(sendableHandle.value, directoryPath)
                    : bobrvm_vm_snapshot(sendableHandle.value, directoryPath)
                return Int32(code.rawValue)
            }
        }
        snapshotTask = task
        let code = await task.value
        snapshotTask = nil
        guard code == Int32(BOBRVM_OK.rawValue) else {
            throw BobrvmError(code: code)
        }
    }

    public func sendFileToGuest(_ file: URL) throws {
        guard let handle else { throw BobrvmError.invalidState }
        let code = file.path.withCString { path in
            bobrvm_vm_send_file(handle, path)
        }
        guard code.rawValue == BOBRVM_OK.rawValue else {
            throw BobrvmError(code: Int32(code.rawValue))
        }
    }

    public func createSurface(
        device: MTLDevice,
        layer: CAMetalLayer,
        queue: MTLCommandQueue
    ) throws -> Surface {
        guard let vmHandle = handle else {
            throw BobrvmError.invalidArgument
        }

        let devicePtr = Unmanaged.passUnretained(device).toOpaque()
        let layerPtr = Unmanaged.passUnretained(layer).toOpaque()
        let queuePtr = Unmanaged.passUnretained(queue).toOpaque()

        guard let surfaceHandle = bobrvm_surface_new(vmHandle, devicePtr, layerPtr, queuePtr) else {
            throw BobrvmError.surfaceCreateFailed
        }

        let surface = Surface(handle: surfaceHandle, vm: self)
        surfaces.append(surface)
        return surface
    }

    func removeSurface(_ surface: Surface) {
        surfaces.removeAll { $0 === surface }
    }

    func destroy() {
        if snapshotTask != nil {
            // Keep the owning app and C handle alive until the disk capture finishes.
            Task { [app] in
                await stopAndWait()
                destroy()
                withExtendedLifetime(app) {}
            }
            return
        }
        surfaces.removeAll()
        if let app {
            app.delegate?.app(app, didInvalidateTouchIDRequestsFor: self)
        }
        let removedHandle = handle
        if let h = handle {
            bobrvm_vm_destroy(h)
            handle = nil
        }
        app?.removeVM(self, handle: removedHandle)
    }

    private func beginStop() -> SendableVMHandle? {
        guard !isStopping, state != .stopped, let handle else { return nil }
        isStopping = true
        updateGuestIPv4(0)
        forwardedPorts = Array(repeating: 0, count: forwardedPorts.count)
        if let app {
            app.delegate?.app(app, didInvalidateTouchIDRequestsFor: self)
        }
        bobrvm_vm_request_stop(handle)
        return SendableVMHandle(value: handle)
    }

    private func finishStop(_ handle: SendableVMHandle) async {
        await Task.detached(priority: .userInitiated) {
            bobrvm_vm_finish_stop(handle.value)
        }.value
        state = .stopped
        isStopping = false
    }
}

public enum VMState: String, CaseIterable {
    case stopped
    case running
    case paused
}

public struct GuestToolsStatus: Equatable, Sendable {
    public enum Connection: Equatable, Sendable {
        case disconnected
        case connecting
        case ready
        case protocolError
    }

    public let connection: Connection
    public let capabilities: UInt64

    public var supportsClipboard: Bool {
        capabilities & UInt64(BOBRVM_GUEST_TOOLS_CLIPBOARD.rawValue) != 0
    }

    public var supportsFileTransfer: Bool {
        capabilities & UInt64(BOBRVM_GUEST_TOOLS_FILE_TRANSFER.rawValue) != 0
    }

    public var supportsHostAuthentication: Bool {
        capabilities & UInt64(BOBRVM_GUEST_TOOLS_HOST_AUTHENTICATION.rawValue) != 0
    }

    public var supportsFingerprintAuthentication: Bool {
        capabilities & UInt64(BOBRVM_GUEST_TOOLS_AUTH_FINGERPRINT.rawValue) != 0
    }

    @available(*, deprecated, renamed: "supportsHostAuthentication")
    public var supportsBiometric: Bool {
        supportsHostAuthentication
    }

    public var supportsManagement: Bool {
        capabilities & UInt64(BOBRVM_GUEST_TOOLS_MANAGEMENT.rawValue) != 0
    }

    public static let disconnected = GuestToolsStatus(
        connection: .disconnected,
        capabilities: 0
    )

    init(_ status: bobrvm_guest_tools_status_s) {
        connection =
            switch status.connection.rawValue {
            case BOBRVM_GUEST_TOOLS_CONNECTING.rawValue: .connecting
            case BOBRVM_GUEST_TOOLS_READY.rawValue: .ready
            case BOBRVM_GUEST_TOOLS_PROTOCOL_ERROR.rawValue: .protocolError
            default: .disconnected
            }
        capabilities = status.capabilities
    }

    public init(connection: Connection, capabilities: UInt64) {
        self.connection = connection
        self.capabilities = capabilities
    }
}

// MARK: - Virtualization.framework Linux VM

public struct VZLinuxVMConfig {
    public let memoryBytes: UInt64
    public let vcpuCount: UInt8
    public let displayWidth: UInt32
    public let displayHeight: UInt32
    public let networkEnabled: Bool
    public let diskReadOnly: Bool
    public let diskPath: String
    public let installerPath: String?
    public let variableStorePath: String
    public let machineIdentifierPath: String
    public let macAddress: String

    public init(
        memoryBytes: UInt64,
        vcpuCount: UInt8,
        displayWidth: UInt32,
        displayHeight: UInt32,
        networkEnabled: Bool,
        diskReadOnly: Bool,
        diskPath: String,
        installerPath: String?,
        variableStorePath: String,
        machineIdentifierPath: String,
        macAddress: String
    ) {
        self.memoryBytes = memoryBytes
        self.vcpuCount = vcpuCount
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.networkEnabled = networkEnabled
        self.diskReadOnly = diskReadOnly
        self.diskPath = diskPath
        self.installerPath = installerPath
        self.variableStorePath = variableStorePath
        self.machineIdentifierPath = machineIdentifierPath
        self.macAddress = macAddress
    }

    func withCConfig<T>(
        _ body: (UnsafePointer<bobrvm_vz_vm_config_s>) throws -> T
    ) rethrows -> T {
        try diskPath.withCString { disk in
            try variableStorePath.withCString { variableStore in
                try machineIdentifierPath.withCString { machineIdentifier in
                    try macAddress.withCString { macAddress in
                        try withOptionalCString(installerPath) { installer in
                            var config = bobrvm_vz_vm_config_s(
                                memory_bytes: memoryBytes,
                                vcpu_count: vcpuCount,
                                display_width: displayWidth,
                                display_height: displayHeight,
                                enable_net: networkEnabled,
                                disk_read_only: diskReadOnly,
                                disk_path: disk,
                                installer_path: installer,
                                variable_store_path: variableStore,
                                machine_id_path: machineIdentifier,
                                mac_address: macAddress
                            )
                            return try withUnsafePointer(to: &config, body)
                        }
                    }
                }
            }
        }
    }

    private func withOptionalCString<T>(
        _ value: String?,
        _ body: (UnsafePointer<CChar>?) throws -> T
    ) rethrows -> T {
        guard let value else { return try body(nil) }
        return try value.withCString(body)
    }
}

@MainActor
public final class VZLinuxVM: ObservableObject {
    @Published public private(set) var state: VMState = .stopped

    public var displayView: NSView? {
        guard let handle, let pointer = bobrvm_vz_vm_display_view(handle) else { return nil }
        return Unmanaged<NSView>.fromOpaque(pointer).takeUnretainedValue()
    }

    private static let maxPendingTargetPolls = 100 // 5 s at 50 ms cadence

    private var handle: bobrvm_vz_vm_t?
    private var stateTimer: DispatchSourceTimer?
    private var pendingTargetState: VMState?
    private var pendingTargetPollCount = 0
    #if canImport(Virtualization)
        private var stopDelegate: VZStopDelegate?
        private weak var observedVirtualMachine: VZVirtualMachine?
    #endif

    public init(config: VZLinuxVMConfig) throws {
        handle = try config.withCConfig { pointer in
            guard let handle = bobrvm_vz_vm_new(pointer) else {
                throw BobrvmError.vmCreateFailed
            }
            return handle
        }
        installStopDelegate()
    }

    deinit {
        stateTimer?.cancel()
        #if canImport(Virtualization)
            observedVirtualMachine?.delegate = nil
        #endif
        if let handle { bobrvm_vz_vm_destroy(handle) }
    }

    public func start() throws {
        guard let handle else { throw BobrvmError.invalidState }
        let code = bobrvm_vz_vm_start(handle)
        guard code.rawValue == BOBRVM_OK.rawValue else {
            throw BobrvmError(code: Int32(code.rawValue))
        }
        if state != .running { state = .running }
        pendingTargetState = .running
        pendingTargetPollCount = 0
        beginStatePolling()
    }

    public func stop() {
        guard let handle else { return }
        bobrvm_vz_vm_stop(handle)
        pendingTargetState = .stopped
        pendingTargetPollCount = 0
        beginStatePolling()
    }

    public func pause() {
        guard let handle else { return }
        bobrvm_vz_vm_pause(handle)
        pendingTargetState = .paused
        pendingTargetPollCount = 0
        beginStatePolling()
    }

    public func resume() {
        guard let handle else { return }
        bobrvm_vz_vm_resume(handle)
        pendingTargetState = .running
        pendingTargetPollCount = 0
        beginStatePolling()
    }

    public func destroy() {
        pendingTargetState = nil
        pendingTargetPollCount = 0
        stopStatePolling()
        #if canImport(Virtualization)
            observedVirtualMachine?.delegate = nil
            observedVirtualMachine = nil
            stopDelegate = nil
        #endif
        if let handle {
            bobrvm_vz_vm_destroy(handle)
            self.handle = nil
        }
        if state != .stopped { state = .stopped }
    }

    private func installStopDelegate() {
        #if canImport(Virtualization)
            guard let view = displayView as? VZVirtualMachineView,
                let vm = view.virtualMachine
            else { return }
            let delegate = VZStopDelegate { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let handle = self.handle { _ = bobrvm_vz_vm_state(handle) }
                    self.pendingTargetState = nil
                    self.pendingTargetPollCount = 0
                    self.stopStatePolling()
                    if self.state != .stopped { self.state = .stopped }
                }
            }
            vm.delegate = delegate
            stopDelegate = delegate
            observedVirtualMachine = vm
        #endif
    }

    private var hasStopDelegate: Bool {
        #if canImport(Virtualization)
            return stopDelegate != nil
        #else
            return false
        #endif
    }

    private func beginStatePolling() {
        guard stateTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.pollState() }
        }
        stateTimer = timer
        timer.resume()
    }

    private func stopStatePolling() {
        stateTimer?.cancel()
        stateTimer = nil
    }

    private func finishPollIfSettled(current: VMState) {
        guard let target = pendingTargetState else {
            pendingTargetPollCount = 0
            if hasStopDelegate { stopStatePolling() }
            return
        }
        if target == current {
            pendingTargetState = nil
            pendingTargetPollCount = 0
            if hasStopDelegate { stopStatePolling() }
            return
        }
        pendingTargetPollCount += 1
        if pendingTargetPollCount >= Self.maxPendingTargetPolls {
            pendingTargetState = nil
            pendingTargetPollCount = 0
            if hasStopDelegate { stopStatePolling() }
        }
    }

    private func pollState() {
        guard let handle else { return }
        switch bobrvm_vz_vm_state(handle) {
        case BOBRVM_VM_STATE_RUNNING:
            if state != .running { state = .running }
            finishPollIfSettled(current: .running)
        case BOBRVM_VM_STATE_PAUSED:
            if state != .paused { state = .paused }
            finishPollIfSettled(current: .paused)
        case BOBRVM_VM_STATE_STOPPED, BOBRVM_VM_STATE_FAILED:
            if state != .stopped { state = .stopped }
            pendingTargetState = nil
            pendingTargetPollCount = 0
            stopStatePolling()
        default:
            break
        }
    }
}

public struct MacVMConfig {
    public let memoryBytes: UInt64
    public let vcpuCount: UInt8
    public let displayWidth: UInt32
    public let displayHeight: UInt32
    public let retinaEnabled: Bool
    public let diskPath: String
    public let auxiliaryStoragePath: String
    public let hardwareModel: String
    public let machineIdentifier: String
    public let macAddress: String

    public init(
        memoryBytes: UInt64,
        vcpuCount: UInt8,
        displayWidth: UInt32,
        displayHeight: UInt32,
        retinaEnabled: Bool,
        diskPath: String,
        auxiliaryStoragePath: String,
        hardwareModel: String,
        machineIdentifier: String,
        macAddress: String
    ) {
        self.memoryBytes = memoryBytes
        self.vcpuCount = vcpuCount
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.retinaEnabled = retinaEnabled
        self.diskPath = diskPath
        self.auxiliaryStoragePath = auxiliaryStoragePath
        self.hardwareModel = hardwareModel
        self.machineIdentifier = machineIdentifier
        self.macAddress = macAddress
    }

    fileprivate func withCConfig<T>(
        _ body: (UnsafePointer<bobrvm_macos_vm_config_s>) throws -> T
    ) rethrows -> T {
        try diskPath.withCString { disk in
            try auxiliaryStoragePath.withCString { auxiliary in
                try hardwareModel.withCString { hardware in
                    try machineIdentifier.withCString { identifier in
                        try macAddress.withCString { mac in
                            var config = bobrvm_macos_vm_config_s(
                                memory_bytes: memoryBytes,
                                vcpu_count: vcpuCount,
                                display_width: displayWidth,
                                display_height: displayHeight,
                                retina: retinaEnabled,
                                disk_path: disk,
                                auxiliary_storage_path: auxiliary,
                                hardware_model_base64: hardware,
                                machine_identifier_base64: identifier,
                                mac_address: mac
                            )
                            return try withUnsafePointer(to: &config, body)
                        }
                    }
                }
            }
        }
    }
}

@MainActor
public final class MacVM: ObservableObject {
    @Published public private(set) var state: VMState = .stopped
    public var displayView: NSView? {
        guard let handle, let pointer = bobrvm_macos_vm_display_view(handle) else { return nil }
        return Unmanaged<NSView>.fromOpaque(pointer).takeUnretainedValue()
    }

    private static let maxPendingTargetPolls = 100 // 5 s at 50 ms cadence

    private var handle: bobrvm_macos_vm_t?
    private var stateTimer: DispatchSourceTimer?
    private var pendingTargetState: VMState?
    private var pendingTargetPollCount = 0
    #if canImport(Virtualization)
        private var stopDelegate: VZStopDelegate?
        private weak var observedVirtualMachine: VZVirtualMachine?
    #endif

    public init(config: MacVMConfig) throws {
        handle = try config.withCConfig { pointer in
            guard let handle = bobrvm_macos_vm_new(pointer) else {
                throw BobrvmError.vmCreateFailed
            }
            return handle
        }
        installStopDelegate()
    }

    deinit {
        stateTimer?.cancel()
        #if canImport(Virtualization)
            observedVirtualMachine?.delegate = nil
        #endif
        if let handle { bobrvm_macos_vm_destroy(handle) }
    }

    public func start() throws {
        guard let handle else { throw BobrvmError.invalidState }
        let code = bobrvm_macos_vm_start(handle)
        guard code.rawValue == BOBRVM_OK.rawValue else {
            throw BobrvmError(code: Int32(code.rawValue))
        }
        if state != .running { state = .running }
        pendingTargetState = .running
        pendingTargetPollCount = 0
        beginStatePolling()
    }

    public func stop() {
        guard let handle else { return }
        bobrvm_macos_vm_stop(handle)
        pendingTargetState = .stopped
        pendingTargetPollCount = 0
        beginStatePolling()
    }

    public func pause() {
        guard let handle else { return }
        bobrvm_macos_vm_pause(handle)
        pendingTargetState = .paused
        pendingTargetPollCount = 0
        beginStatePolling()
    }

    public func resume() {
        guard let handle else { return }
        bobrvm_macos_vm_resume(handle)
        pendingTargetState = .running
        pendingTargetPollCount = 0
        beginStatePolling()
    }

    public func install(
        restorePath: String,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws {
        guard let handle else { throw BobrvmError.invalidState }
        let progressTask = Task { @MainActor in
            while !Task.isCancelled {
                progress(bobrvm_macos_vm_install_progress(handle))
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { progressTask.cancel() }

        try await withCheckedThrowingContinuation { continuation in
            let box = MacInstallContinuation(continuation)
            let userdata = Unmanaged.passRetained(box).toOpaque()
            let code = restorePath.withCString {
                bobrvm_macos_vm_install(handle, $0, userdata, macInstallCompletion)
            }
            guard code.rawValue != BOBRVM_OK.rawValue else { return }
            Unmanaged<MacInstallContinuation>.fromOpaque(userdata).release()
            continuation.resume(throwing: BobrvmError(code: Int32(code.rawValue)))
        }
        progress(1)
    }

    public func destroy() {
        pendingTargetState = nil
        pendingTargetPollCount = 0
        stopStatePolling()
        #if canImport(Virtualization)
            observedVirtualMachine?.delegate = nil
            observedVirtualMachine = nil
            stopDelegate = nil
        #endif
        if let handle {
            bobrvm_macos_vm_destroy(handle)
            self.handle = nil
        }
        if state != .stopped { state = .stopped }
    }

    private func installStopDelegate() {
        #if canImport(Virtualization)
            guard let view = displayView as? VZVirtualMachineView,
                let vm = view.virtualMachine
            else { return }
            let delegate = VZStopDelegate { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let handle = self.handle { _ = bobrvm_macos_vm_state(handle) }
                    self.pendingTargetState = nil
                    self.pendingTargetPollCount = 0
                    self.stopStatePolling()
                    if self.state != .stopped { self.state = .stopped }
                }
            }
            vm.delegate = delegate
            stopDelegate = delegate
            observedVirtualMachine = vm
        #endif
    }

    private var hasStopDelegate: Bool {
        #if canImport(Virtualization)
            return stopDelegate != nil
        #else
            return false
        #endif
    }

    private func beginStatePolling() {
        guard stateTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.pollState() }
        }
        stateTimer = timer
        timer.resume()
    }

    private func stopStatePolling() {
        stateTimer?.cancel()
        stateTimer = nil
    }

    private func finishPollIfSettled(current: VMState) {
        guard let target = pendingTargetState else {
            pendingTargetPollCount = 0
            if hasStopDelegate { stopStatePolling() }
            return
        }
        if target == current {
            pendingTargetState = nil
            pendingTargetPollCount = 0
            if hasStopDelegate { stopStatePolling() }
            return
        }
        pendingTargetPollCount += 1
        if pendingTargetPollCount >= Self.maxPendingTargetPolls {
            pendingTargetState = nil
            pendingTargetPollCount = 0
            if hasStopDelegate { stopStatePolling() }
        }
    }

    private func pollState() {
        guard let handle else { return }
        switch bobrvm_macos_vm_state(handle) {
        case BOBRVM_VM_STATE_RUNNING:
            if state != .running { state = .running }
            finishPollIfSettled(current: .running)
        case BOBRVM_VM_STATE_PAUSED:
            if state != .paused { state = .paused }
            finishPollIfSettled(current: .paused)
        case BOBRVM_VM_STATE_STOPPED, BOBRVM_VM_STATE_FAILED:
            if state != .stopped { state = .stopped }
            pendingTargetState = nil
            pendingTargetPollCount = 0
            stopStatePolling()
        default:
            break
        }
    }
}

#if canImport(Virtualization)
    private final class VZStopDelegate: NSObject, VZVirtualMachineDelegate {
        private let onStop: @Sendable () -> Void

        init(onStop: @escaping @Sendable () -> Void) {
            self.onStop = onStop
        }

        func guestDidStop(_ virtualMachine: VZVirtualMachine) {
            _ = virtualMachine
            onStop()
        }

        func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
            _ = virtualMachine
            _ = error
            onStop()
        }
    }
#endif

private final class MacInstallContinuation: @unchecked Sendable {
    let value: CheckedContinuation<Void, Error>

    init(_ value: CheckedContinuation<Void, Error>) {
        self.value = value
    }
}

private func macInstallCompletion(_ userdata: UnsafeMutableRawPointer?, _ success: Bool) {
    guard let userdata else { return }
    let box = Unmanaged<MacInstallContinuation>.fromOpaque(userdata).takeRetainedValue()
    if success {
        box.value.resume()
    } else {
        box.value.resume(throwing: BobrvmError.vmCreateFailed)
    }
}

private struct SendableVMHandle: @unchecked Sendable {
    let value: bobrvm_vm_t
}

// MARK: - Surface

@MainActor
public final class Surface {
    private var handle: bobrvm_surface_t?
    private weak var vm: VM?

    init(handle: bobrvm_surface_t, vm: VM) {
        self.handle = handle
        self.vm = vm
    }

    deinit {
        if let h = handle {
            bobrvm_surface_destroy(h)
        }
    }

    public func setSize(width: UInt32, height: UInt32) {
        guard let h = handle else { return }
        bobrvm_surface_set_size(h, width, height)
    }

    public func setContentScale(x: Double, y: Double) {
        guard let h = handle else { return }
        bobrvm_surface_set_content_scale(h, x, y)
    }

    public func requestDisplaySize(width: UInt32, height: UInt32) {
        guard let h = handle else { return }
        bobrvm_surface_request_display_size(h, width, height)
    }

    public func setFocus(_ focused: Bool) {
        guard let h = handle else { return }
        bobrvm_surface_set_focus(h, focused)
    }

    public func draw() {
        guard let h = handle else { return }
        bobrvm_surface_draw(h)
    }

    public func setFpsLimit(_ maxFps: UInt32) {
        guard let h = handle else { return }
        bobrvm_surface_set_fps_limit(h, maxFps)
    }

    public var currentFPS: UInt32 {
        guard let h = handle else { return 0 }
        return bobrvm_surface_fps(h)
    }

    public var frameTimeMicroseconds: UInt32 {
        guard let h = handle else { return 0 }
        return bobrvm_surface_frame_time_us(h)
    }

    public func captureScreenshot() -> CGImage? {
        guard let h = handle else { return nil }
        var width: UInt32 = 0
        var height: UInt32 = 0
        for _ in 0..<2 {
            guard bobrvm_surface_copy_rgba(h, nil, 0, &width, &height),
                width > 0, height > 0
            else {
                return nil
            }
            let (pixelCount, overflow1) = Int(width).multipliedReportingOverflow(by: Int(height))
            guard !overflow1 else { return nil }
            let (byteCount, overflow2) = pixelCount.multipliedReportingOverflow(by: 4)
            guard !overflow2, byteCount > 0 else { return nil }

            var rgba = Data(count: byteCount)
            var actualWidth: UInt32 = 0
            var actualHeight: UInt32 = 0
            let copied = rgba.withUnsafeMutableBytes { rawBuffer -> Bool in
                guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return false
                }
                return bobrvm_surface_copy_rgba(h, base, byteCount, &actualWidth, &actualHeight)
            }
            if copied, actualWidth > 0, actualHeight > 0 {
                let bytesPerRow = Int(actualWidth) * 4
                let actualBytes = bytesPerRow * Int(actualHeight)
                guard actualBytes <= rgba.count else { continue }
                let imageData = actualBytes == rgba.count ? rgba : Data(rgba.prefix(actualBytes))
                guard let provider = CGDataProvider(data: imageData as CFData) else {
                    return nil
                }
                let colorSpace =
                    CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
                let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
                return CGImage(
                    width: Int(actualWidth),
                    height: Int(actualHeight),
                    bitsPerComponent: 8,
                    bitsPerPixel: 32,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo,
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: true,
                    intent: .defaultIntent
                )
            }
        }
        return nil
    }

    public func sendKey(_ event: KeyEvent) {
        guard let h = handle else { return }
        let cEvent = event.toCStruct()
        bobrvm_surface_key(h, cEvent)
    }

    public func sendMouseButton(_ button: MouseButton, pressed: Bool) {
        guard let h = handle else { return }
        bobrvm_surface_mouse_button(
            h, bobrvm_mouse_button_e(rawValue: UInt32(button.rawValue)), pressed)
    }

    public func sendMousePos(x: Double, y: Double) {
        guard let h = handle else { return }
        bobrvm_surface_mouse_pos(h, x, y)
    }

    public func sendMouseScroll(dx: Double, dy: Double) {
        guard let h = handle else { return }
        bobrvm_surface_mouse_scroll(h, dx, dy)
    }

    public func sendMouseScrollHiRes(dx: Int32, dy: Int32) {
        guard let h = handle else { return }
        bobrvm_surface_mouse_scroll_hi_res(h, dx, dy)
    }

    func destroy() {
        if let h = handle {
            bobrvm_surface_destroy(h)
            handle = nil
        }
        vm?.removeSurface(self)
    }
}

// MARK: - Version

public func bobrvmVersion() -> String {
    guard let version = bobrvm_version() else {
        return "unknown"
    }
    return String(cString: version)
}

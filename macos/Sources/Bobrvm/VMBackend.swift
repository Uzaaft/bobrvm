import AppKit
import Combine
import Foundation
import SwiftUI
import os

public enum VMBackend: String, Codable, CaseIterable, Identifiable {
    case hypervisor
    case virtualization

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .hypervisor: return "Bobrvm Hypervisor"
        case .virtualization: return "Apple Virtualization"
        }
    }

    var frameworkName: String {
        switch self {
        case .hypervisor: return "Hypervisor.framework"
        case .virtualization: return "Virtualization.framework"
        }
    }

    var gpuTitle: String {
        switch self {
        case .hypervisor: return "Best GPU support"
        case .virtualization: return "Compatibility display"
        }
    }

    var gpuDescription: String {
        switch self {
        case .hypervisor:
            return "Accelerated OpenGL and Vulkan through Bobrvm’s Metal renderer."
        case .virtualization:
            return "Apple-managed display without Bobrvm’s OpenGL or Vulkan acceleration."
        }
    }

    var selectionDescription: String {
        switch self {
        case .hypervisor:
            return "Custom virtio devices, guest tools, shared folders, and accelerated graphics."
        case .virtualization:
            return "Apple-managed EFI, devices, networking, display, and lifecycle."
        }
    }

    static func defaultValue(for guestSystem: GuestSystem) -> VMBackend {
        guestSystem == .macOS ? .virtualization : .hypervisor
    }

    func supports(_ guestSystem: GuestSystem) -> Bool {
        switch (self, guestSystem) {
        case (.hypervisor, .linux), (.hypervisor, .windows),
            (.virtualization, .linux), (.virtualization, .macOS):
            return true
        case (.hypervisor, .macOS), (.virtualization, .windows):
            return false
        }
    }

    func validate(guestSystem: GuestSystem, config: VMConfig) throws {
        guard supports(guestSystem) else {
            throw VMBackendError.unsupportedGuest(backend: self, guest: guestSystem)
        }
        if config.kernelPath != nil && (self != .hypervisor || guestSystem != .linux) {
            throw VMBackendError.directBootRequiresLinuxHypervisor
        }
        if config.gpu3DEnabled && self != .hypervisor {
            throw VMBackendError.gpu3DRequiresHypervisor
        }
        if config.soundEnabled && self != .hypervisor {
            throw VMBackendError.soundRequiresHypervisor
        }
        if !config.portForwards.isEmpty {
            guard self == .hypervisor else { throw VMBackendError.invalidForwarding }
            do { try config.validate() } catch { throw VMBackendError.invalidForwarding }
        }
        guard !config.touchIDEnabled || (self == .hypervisor && guestSystem == .linux) else {
            throw VMBackendError.touchIDRequiresLinuxHypervisor
        }
        guard self == .virtualization, guestSystem == .linux else { return }
        guard let diskPath = config.diskPath else {
            throw VMBackendError.diskRequired
        }
        let pathExtension = URL(fileURLWithPath: diskPath).pathExtension.lowercased()
        guard pathExtension == "raw" || pathExtension == "img" else {
            throw VMBackendError.rawDiskRequired
        }
    }
}

enum VMBackendError: LocalizedError {
    case unsupportedGuest(backend: VMBackend, guest: GuestSystem)
    case diskRequired
    case directBootRequiresLinuxHypervisor
    case gpu3DRequiresHypervisor
    case soundRequiresHypervisor
    case bootImageRequired
    case rawDiskRequired
    case touchIDRequiresLinuxHypervisor
    case invalidForwarding
    case invalidSSHUsername

    var errorDescription: String? {
        switch self {
        case .invalidSSHUsername:
            return "Enter a valid guest SSH username."
        case .invalidForwarding:
            return "Forwarding requires Bobrvm Hypervisor, networking, "
                + "and distinct host ports from 1024 to 65535. Guest ports must be nonzero."
        case .unsupportedGuest(let backend, let guest):
            return "\(backend.displayName) does not support \(guest.displayName) guests."
        case .directBootRequiresLinuxHypervisor:
            return "Direct kernel boot requires Linux with Bobrvm Hypervisor."
        case .gpu3DRequiresHypervisor:
            return "This 3D acceleration setting requires Bobrvm Hypervisor."
        case .soundRequiresHypervisor:
            return "This sound playback setting requires Bobrvm Hypervisor."
        case .bootImageRequired:
            return "Choose a kernel for direct boot or firmware for UEFI boot."
        case .diskRequired:
            return "Apple Virtualization requires a boot disk."
        case .rawDiskRequired:
            return "Apple Virtualization supports raw Linux disk images only."
        case .touchIDRequiresLinuxHypervisor:
            return "Mac Touch ID requires a Linux VM using Bobrvm Hypervisor."
        }
    }
}

extension GuestSystem {
    var supportedBackends: [VMBackend] {
        VMBackend.allCases.filter { $0.supports(self) }
    }
}

struct VMBackendSelectionView: View {
    @Binding var selection: VMBackend
    let guestSystem: GuestSystem
    var disabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Backend", selection: $selection) {
                ForEach(guestSystem.supportedBackends) { backend in
                    Text(backend.displayName).tag(backend)
                }
            }
            .pickerStyle(.segmented)
            .disabled(disabled || guestSystem.supportedBackends.count == 1)

            VStack(alignment: .leading, spacing: 6) {
                Label(gpuTitle, systemImage: "cpu")
                    .font(.headline)
                    .foregroundStyle(selection == .hypervisor ? Color.green : Color.orange)
                Text(gpuDescription)
                    .font(.callout)
                    .foregroundStyle(.primary)
                Text(selection.selectionDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(
                (selection == .hypervisor ? Color.green : Color.orange).opacity(0.09),
                in: RoundedRectangle(cornerRadius: 10)
            )
        }
        .accessibilityElement(children: .contain)
    }

    private var gpuTitle: String {
        if guestSystem == .macOS { return "Apple accelerated graphics" }
        if guestSystem == .windows { return "Bobrvm virtual GPU" }
        return selection.gpuTitle
    }

    private var gpuDescription: String {
        if guestSystem == .macOS {
            return "Apple provides the supported accelerated display for virtual Macs."
        }
        if guestSystem == .windows {
            return "Uses Bobrvm’s custom GPU device; acceleration depends on guest drivers."
        }
        return selection.gpuDescription
    }
}

@MainActor
final class LinuxVirtualMachine: ObservableObject {
    @Published private(set) var state: VMState = .stopped

    var displayView: NSView? { runtime?.displayView }

    private let id: UUID
    private let config: VMConfig
    private var runtime: VZLinuxVM?
    private var stateCancellable: AnyCancellable?

    init(id: UUID, config: VMConfig) {
        self.id = id
        self.config = config
    }

    func start() throws {
        guard state == .stopped else { return }
        let runtime = try runtime ?? makeRuntime()
        self.runtime = runtime
        stateCancellable = runtime.$state
            .removeDuplicates()
            .sink { [weak self] state in
                guard let self, self.state != state else { return }
                self.state = state
            }
        try runtime.start()
    }

    func stop() {
        runtime?.stop()
    }

    func pause() {
        runtime?.pause()
    }

    func resume() {
        runtime?.resume()
    }

    func destroy() {
        runtime?.destroy()
        runtime = nil
        stateCancellable = nil
        state = .stopped
    }

    private func makeRuntime() throws -> VZLinuxVM {
        guard let diskPath = config.diskPath else { throw VMBackendError.diskRequired }
        let directory = DiskManager.appSupportDir
            .appendingPathComponent("virtualization", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        return try VZLinuxVM(
            config: VZLinuxVMConfig(
                memoryBytes: config.memoryBytes,
                vcpuCount: config.vcpuCount,
                displayWidth: config.displayWidth,
                displayHeight: config.displayHeight,
                networkEnabled: config.networkEnabled,
                diskReadOnly: config.diskReadOnly,
                diskPath: diskPath,
                installerPath: config.isoPath,
                variableStorePath: directory.appendingPathComponent("efi-variable-store").path,
                machineIdentifierPath: directory.appendingPathComponent("machine-id").path,
                macAddress: Self.macAddress(for: id)
            )
        )
    }

    static func macAddress(for id: UUID) -> String {
        var value = id.uuid
        let bytes = withUnsafeBytes(of: &value) { Array($0.prefix(5)) }
        return ([UInt8(0x02)] + bytes).map { String(format: "%02x", $0) }.joined(separator: ":")
    }
}

struct LinuxVirtualMachineView: NSViewRepresentable {
    @ObservedObject var machine: LinuxVirtualMachine

    func makeNSView(context: Context) -> NSView {
        machine.displayView ?? NSView()
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

public struct SSHSettings: Codable, Equatable {
    public init() {}
    public var enabled = false
    public var automatic = true
    public var port: UInt16 = 0
    public var username = "user"

    public var validUsername: Bool {
        !username.isEmpty && username.utf8.count <= 64
            && username.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0)
                    || (48...57).contains($0) || $0 == 45 || $0 == 46 || $0 == 95
            }
            && username.first != "-"
    }

    func applying(to config: VMConfig) throws -> VMConfig {
        guard enabled || config.sharedNetworking else { return config }
        guard validUsername else { throw VMBackendError.invalidSSHUsername }
        if config.sharedNetworking { return config }
        var result = config
        var forward = TCPForward()
        forward.hostPort = port
        forward.guestPort = 22
        forward.automatic = automatic
        result.portForwards.insert(forward, at: 0)
        return result
    }
}

/// Editable boot inputs; applying a mode clears inputs for the other boot path.
public struct BootConfiguration {
    enum Mode: String, CaseIterable, Identifiable {
        case uefi = "UEFI"
        case kernel = "Linux kernel"
        var id: Self { self }
    }

    var mode: Mode
    var firmware: String
    var variables: String
    var kernel: String
    var initrd: String
    var arguments: String

    init(config: VMConfig) {
        mode = config.kernelPath == nil ? .uefi : .kernel
        firmware =
            config.firmwarePath ?? Bundle.main.path(forResource: "QEMU_EFI", ofType: "fd") ?? ""
        variables = config.varsPath ?? ""
        kernel = config.kernelPath ?? ""
        initrd = config.initrdPath ?? ""
        arguments = config.cmdline ?? "console=hvc0 earlycon=pl011,0x09000000"
    }

    func applying(to config: VMConfig) throws -> VMConfig {
        guard !(mode == .kernel ? kernel : firmware).isEmpty else {
            throw VMBackendError.bootImageRequired
        }
        var result = config
        result.firmwarePath = mode == .uefi ? firmware : nil
        result.varsPath = mode == .uefi && !variables.isEmpty ? variables : nil
        result.kernelPath = mode == .kernel ? kernel : nil
        result.initrdPath = mode == .kernel && !initrd.isEmpty ? initrd : nil
        result.cmdline = mode == .kernel ? arguments : nil
        return result
    }
}

struct BootConfigurationFields: View {
    @Binding var boot: BootConfiguration
    var allowsModeChange = true

    var body: some View {
        if allowsModeChange {
            Picker("Boot method", selection: $boot.mode) {
                ForEach(BootConfiguration.Mode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
        }
        if boot.mode == .kernel {
            FilePickerField(label: "Kernel image", path: $boot.kernel, types: [])
            FilePickerField(label: "Initrd (optional)", path: $boot.initrd, types: [])
            TextField("Kernel arguments", text: $boot.arguments, axis: .vertical)
                .lineLimit(2...6)
            Text("Use an ARM64 Linux kernel. Set root= for disk-backed guests.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            FilePickerField(label: "UEFI firmware", path: $boot.firmware, types: [])
            FilePickerField(label: "UEFI variables", path: $boot.variables, types: [])
        }
    }
}

/// Installation is the only privileged app operation. The daemon authenticates
/// packet clients using the installing user's kernel-provided UID.
@MainActor
struct NetworkHelperControls: View {
    @State private var installed = FileManager.default.fileExists(
        atPath: "/Library/PrivilegedHelperTools/as.polymath.bobrvm.network")
    @Environment(\.scenePhase) private var scenePhase
    @State private var helperStatus: bobrvm_network_helper_status_e?
    @State private var statusGeneration = 0
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(statusMessage)
                .font(.caption)
                .foregroundStyle(needsUpdate ? Color.orange : Color.secondary)
            HStack {
                Button(installed ? "Update networking…" : "Install networking…") {
                    manage(remove: false)
                }
                if installed {
                    Button("Remove networking…") { manage(remove: true) }
                }
            }
            .disabled(working)
            Text(
                "Administrator approval is required. Updating or removing networking disconnects shared VMs."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await refreshStatus() }
        }
    }

    private var needsUpdate: Bool {
        helperStatus == BOBRVM_NETWORK_HELPER_MISMATCH
            || helperStatus == BOBRVM_NETWORK_HELPER_UNVERIFIED
    }

    private var statusMessage: String {
        switch helperStatus {
        case BOBRVM_NETWORK_HELPER_CURRENT:
            return "Shared networking is running the version included with this app."
        case BOBRVM_NETWORK_HELPER_MISMATCH:
            return "The running networking helper differs from this app. Update networking."
        case BOBRVM_NETWORK_HELPER_UNVERIFIED:
            return "The networking helper version could not be verified. Update networking."
        case BOBRVM_NETWORK_HELPER_UNAVAILABLE:
            return installed
                ? "Shared networking is installed but unavailable. Try updating networking."
                : "Install shared networking to connect this Mac directly to guest IP addresses."
        default:
            return "Checking the running networking helper…"
        }
    }

    private func refreshStatus() async {
        guard !working else { return }
        statusGeneration += 1
        let generation = statusGeneration
        let status = await Task.detached { bobrvm_network_helper_status() }.value
        guard !working, generation == statusGeneration, !Task.isCancelled else { return }
        helperStatus = status
        installed = FileManager.default.fileExists(
            atPath: "/Library/PrivilegedHelperTools/as.polymath.bobrvm.network")
    }

    private func manage(remove: Bool) {
        guard let script = Bundle.main.path(forResource: "manage-network-helper", ofType: "sh"),
            let helper = Bundle.main.path(forResource: "bobrvm-network-helper", ofType: nil)
        else {
            failure =
                "This build does not include the networking helper. Rebuild the app dependencies."
            return
        }
        let command =
            "/bin/sh \(Self.shellQuote(script)) "
            + (remove ? "remove" : "install \(Self.shellQuote(helper)) \(getuid())")
        let appleScript =
            "do shell script \""
            + command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\" with administrator privileges"
        statusGeneration += 1
        working = true
        failure = nil
        Task {
            let result = await Task.detached {
                let process = Process()
                let errors = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", appleScript]
                process.standardError = errors
                do {
                    try process.run()
                    let data = errors.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    return process.terminationStatus == 0
                        ? nil
                        : String(data: data, encoding: .utf8) ?? "Networking installation failed."
                } catch { return error.localizedDescription }
            }.value
            working = false
            failure = result
            await refreshStatus()
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Guest defaults select hardware; device implementations do not depend on the guest OS.
struct GuestHardwareDefaults {
    enum Storage { case virtio, nvme }
    enum Display { case virtio, ramfb }
    enum Input { case virtio, usb }
    enum InstallationMedia { case block, usbOptical }

    let storage: Storage
    let display: Display
    let input: Input
    let installationMedia: InstallationMedia

    static func resolve(for guest: GuestSystem) -> Self {
        switch guest {
        case .windows:
            return Self(
                storage: .nvme, display: .ramfb, input: .usb,
                installationMedia: .usbOptical
            )
        case .linux, .macOS:
            return Self(
                storage: .virtio, display: .virtio, input: .virtio,
                installationMedia: .block
            )
        }
    }

    /// Applies the app's defaults without changing boot paths or user resource settings.
    /// Apple Virtualization selects its own devices and does not consume these flags.
    func applying(to config: VMConfig) -> VMConfig {
        var result = config
        result.nvmeStorage = storage == .nvme
        result.ramfbEnabled = display == .ramfb
        result.usbEnabled = input == .usb
        result.opticalMedia = installationMedia == .usbOptical
        return result
    }
}

// MARK: - Display Sizing & App Preferences

public enum DisplaySizingMode: Codable, Equatable, Hashable, Identifiable, Sendable {
    case matchWindow
    case fixed(width: Int, height: Int, scale: Int)

    public struct DisplayPreset: Identifiable, Equatable, Hashable, Sendable {
        public let width: Int
        public let height: Int
        public let scale: Int

        public init(width: Int, height: Int, scale: Int) {
            self.width = width
            self.height = height
            self.scale = scale
        }

        public var id: String { "\(width)x\(height)@\(scale)x" }
        public var displayName: String { "\(width)×\(height) @\(scale)x" }
        public var mode: DisplaySizingMode {
            .fixed(width: width, height: height, scale: scale)
        }
        public var pixelSize: CGSize {
            CGSize(width: width, height: height)
        }
    }

    public static let presets: [DisplayPreset] = [
        DisplayPreset(width: 1280, height: 800, scale: 2),
        DisplayPreset(width: 1440, height: 900, scale: 2),
        DisplayPreset(width: 1920, height: 1080, scale: 2),
        DisplayPreset(width: 1920, height: 1080, scale: 1),
    ]

    public var id: String {
        switch self {
        case .matchWindow:
            return "matchWindow"
        case .fixed(let width, let height, let scale):
            return "fixed-\(width)x\(height)@\(scale)x"
        }
    }

    public var displayName: String {
        switch self {
        case .matchWindow:
            return "Match Window"
        case .fixed(let width, let height, let scale):
            return "\(width)×\(height) @\(scale)x"
        }
    }

    public var isMatchWindow: Bool {
        if case .matchWindow = self { return true }
        return false
    }

    public var fixedSize: CGSize? {
        switch self {
        case .matchWindow:
            return nil
        case .fixed(let width, let height, _):
            return CGSize(width: width, height: height)
        }
    }

    public var fixedScale: CGFloat? {
        switch self {
        case .matchWindow:
            return nil
        case .fixed(_, _, let scale):
            return CGFloat(scale)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case width
        case height
        case scale
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "matchWindow"
        switch kind {
        case "fixed":
            let width = try container.decodeIfPresent(Int.self, forKey: .width) ?? 0
            let height = try container.decodeIfPresent(Int.self, forKey: .height) ?? 0
            let scale = try container.decodeIfPresent(Int.self, forKey: .scale) ?? 2
            if width >= 320, width <= 7680, height >= 200, height <= 4320, scale >= 1, scale <= 3 {
                self = .fixed(width: width, height: height, scale: scale)
            } else {
                self = .matchWindow
            }
        default:
            self = .matchWindow
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .matchWindow:
            try container.encode("matchWindow", forKey: .kind)
        case .fixed(let width, let height, let scale):
            try container.encode("fixed", forKey: .kind)
            try container.encode(width, forKey: .width)
            try container.encode(height, forKey: .height)
            try container.encode(scale, forKey: .scale)
        }
    }
}

public enum LibraryLayoutMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case list
    case grid

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .list: return "List"
        case .grid: return "Grid"
        }
    }

    public var symbolName: String {
        switch self {
        case .list: return "list.bullet"
        case .grid: return "square.grid.2x2"
        }
    }
}

public enum AppPreferences {
    public enum Keys {
        public static let defaultMemoryGB = "defaultMemoryGB"
        /// Keeps the legacy UserDefaults key so existing user preferences migrate seamlessly.
        public static let defaultCPUCores = "defaultVCPUs"
        public static let defaultFpsLimit = "defaultFpsLimit"
        public static let defaultThrottleBackgroundFps = "defaultThrottleBackgroundFps"
        public static let defaultRetinaDisplay = "defaultRetinaDisplay"
        public static let libraryLayoutMode = "libraryLayoutMode"
    }

    private static var defaults: UserDefaults { .standard }

    public static var defaultMemoryGB: Int {
        get {
            guard defaults.object(forKey: Keys.defaultMemoryGB) != nil else { return 4 }
            return max(1, defaults.integer(forKey: Keys.defaultMemoryGB))
        }
        set {
            defaults.set(max(1, newValue), forKey: Keys.defaultMemoryGB)
        }
    }

    public static var defaultCPUCores: Int {
        get {
            guard defaults.object(forKey: Keys.defaultCPUCores) != nil else { return 2 }
            return max(1, defaults.integer(forKey: Keys.defaultCPUCores))
        }
        set {
            defaults.set(max(1, newValue), forKey: Keys.defaultCPUCores)
        }
    }

    public static var defaultFpsLimit: Int {
        get {
            guard defaults.object(forKey: Keys.defaultFpsLimit) != nil else { return 0 }
            return max(0, defaults.integer(forKey: Keys.defaultFpsLimit))
        }
        set {
            defaults.set(max(0, newValue), forKey: Keys.defaultFpsLimit)
        }
    }

    public static var defaultThrottleBackgroundFps: Bool {
        get {
            guard defaults.object(forKey: Keys.defaultThrottleBackgroundFps) != nil else {
                return false
            }
            return defaults.bool(forKey: Keys.defaultThrottleBackgroundFps)
        }
        set {
            defaults.set(newValue, forKey: Keys.defaultThrottleBackgroundFps)
        }
    }

    public static var defaultRetinaDisplay: Bool {
        get {
            guard defaults.object(forKey: Keys.defaultRetinaDisplay) != nil else { return true }
            return defaults.bool(forKey: Keys.defaultRetinaDisplay)
        }
        set {
            defaults.set(newValue, forKey: Keys.defaultRetinaDisplay)
        }
    }

    public static var libraryLayoutMode: LibraryLayoutMode {
        get {
            guard let raw = defaults.string(forKey: Keys.libraryLayoutMode),
                let mode = LibraryLayoutMode(rawValue: raw)
            else {
                return .list
            }
            return mode
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.libraryLayoutMode)
        }
    }
}

// MARK: - Consistent Binary Disk & Size Formatting

/// Formats byte counts using consistent binary (1024-based) thresholds so a 64 GiB
/// sparse image is displayed as "64 GB" rather than decimal "68.72 GB".
public enum ByteFormatting {
    private static let units = ["B", "KB", "MB", "GB", "TB", "PB"]

    public static func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 B" }
        return formatBytes(UInt64(bytes))
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        if bytes < 1024 {
            return "\(bytes) B"
        }

        var value = Double(bytes)
        var unitIndex = 0
        while value >= 1024.0 && unitIndex < units.count - 1 {
            value /= 1024.0
            unitIndex += 1
        }

        let unit = units[unitIndex]
        let roundedInt = value.rounded()
        if abs(value - roundedInt) < 0.05 || value >= 100.0 {
            return "\(Int(roundedInt)) \(unit)"
        }
        return String(format: "%.1f %@", value, unit)
    }

    public static func formatDiskUsage(allocatedBytes: Int64?, capacityBytes: Int64) -> String {
        let capacityText = formatBytes(capacityBytes)
        guard let allocatedBytes, allocatedBytes >= 0 else {
            return capacityText
        }
        let clampedAllocated = min(allocatedBytes, max(0, capacityBytes))
        return "\(formatBytes(clampedAllocated)) of \(capacityText)"
    }

    public static func formatGB(_ gb: Int) -> String {
        "\(gb) GB"
    }
}

// MARK: - Base OS Provisioning Catalog & Store

public enum LinuxEdition: String, Codable, CaseIterable, Identifiable, Sendable {
    case desktop
    case terminal

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .desktop: return "Desktop"
        case .terminal: return "Terminal only"
        }
    }
}

public enum OSProvisionPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case alpineAgentOS
    case ubuntuARM64
    case fedoraARM64
    case debianARM64
    case customLinux
    case windows11ARM64
    case macOS

    public var id: Self { self }

    public static let linuxPresets: [OSProvisionPreset] = [
        .alpineAgentOS,
        .ubuntuARM64,
        .fedoraARM64,
        .debianARM64,
        .customLinux,
    ]

    public static let windowsPresets: [OSProvisionPreset] = [.windows11ARM64]
    public static let macOSPresets: [OSProvisionPreset] = [.macOS]

    public var guestSystem: GuestSystem {
        switch self {
        case .alpineAgentOS, .ubuntuARM64, .fedoraARM64, .debianARM64, .customLinux:
            return .linux
        case .windows11ARM64:
            return .windows
        case .macOS:
            return .macOS
        }
    }

    public var displayName: String {
        switch self {
        case .alpineAgentOS: return "Agent OS (Alpine Linux)"
        case .ubuntuARM64: return "Ubuntu 24.04 LTS"
        case .fedoraARM64: return "Fedora Workstation / Server"
        case .debianARM64: return "Debian 12"
        case .customLinux: return "Linux from ISO, Disk, or Kernel…"
        case .windows11ARM64: return "Windows 11 (ARM64)"
        case .macOS: return "macOS (Apple Virtualization)"
        }
    }

    public var defaultVMBaseName: String {
        switch self {
        case .alpineAgentOS: return "Agent OS"
        case .ubuntuARM64: return "Ubuntu 24.04"
        case .fedoraARM64: return "Fedora"
        case .debianARM64: return "Debian 12"
        case .customLinux: return "Linux"
        case .windows11ARM64: return "Windows 11"
        case .macOS: return "macOS"
        }
    }

    public var supportsEditionChoice: Bool {
        switch self {
        case .ubuntuARM64, .fedoraARM64, .debianARM64:
            return true
        case .alpineAgentOS, .customLinux, .windows11ARM64, .macOS:
            return false
        }
    }

    public var isTerminalOnly: Bool {
        self == .alpineAgentOS
    }

    public var supportsDirectDownload: Bool {
        switch self {
        case .alpineAgentOS, .ubuntuARM64, .fedoraARM64, .debianARM64:
            return true
        case .customLinux, .windows11ARM64, .macOS:
            return false
        }
    }

    public var defaultVCPUs: Int {
        switch self {
        case .alpineAgentOS, .debianARM64: return 2
        case .ubuntuARM64, .fedoraARM64, .customLinux, .windows11ARM64, .macOS: return 4
        }
    }

    public var defaultMemoryGB: Int {
        switch self {
        case .alpineAgentOS, .debianARM64: return 2
        case .ubuntuARM64, .fedoraARM64, .customLinux: return 4
        case .windows11ARM64, .macOS: return 8
        }
    }

    public var defaultDiskGB: Int {
        switch self {
        case .alpineAgentOS: return 16
        case .debianARM64: return 32
        case .ubuntuARM64, .fedoraARM64, .customLinux, .windows11ARM64, .macOS: return 64
        }
    }

    public func clampedDefaults(
        hostCPUCount: Int,
        hostMaxMemoryGB: Int
    ) -> (vcpus: Int, memoryGB: Int, diskGB: Int) {
        let clampedCPUs = min(max(1, defaultVCPUs), max(1, hostCPUCount))
        let clampedMemory = min(max(1, defaultMemoryGB), max(1, hostMaxMemoryGB))
        return (vcpus: clampedCPUs, memoryGB: clampedMemory, diskGB: defaultDiskGB)
    }

    public func downloadURL(edition: LinuxEdition = .desktop) -> URL? {
        switch self {
        case .alpineAgentOS:
            return URL(
                string:
                    "https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/alpine-virt-3.21.3-aarch64.iso"
            )
        case .ubuntuARM64:
            switch edition {
            case .desktop:
                return URL(
                    string:
                        "https://cdimage.ubuntu.com/ubuntu/releases/24.04.5/release/ubuntu-24.04.5-desktop-arm64.iso"
                )
            case .terminal:
                return URL(
                    string:
                        "https://cdimage.ubuntu.com/ubuntu/releases/24.04.5/release/ubuntu-24.04.5-live-server-arm64.iso"
                )
            }
        case .fedoraARM64:
            switch edition {
            case .desktop:
                return URL(
                    string:
                        "https://archives.fedoraproject.org/pub/archive/fedora/linux/releases/42/Workstation/aarch64/iso/Fedora-Workstation-Live-42-1.1.aarch64.iso"
                )
            case .terminal:
                return URL(
                    string:
                        "https://archives.fedoraproject.org/pub/archive/fedora/linux/releases/42/Server/aarch64/iso/Fedora-Server-dvd-aarch64-42-1.1.iso"
                )
            }
        case .debianARM64:
            return URL(
                string:
                    "https://cdimage.debian.org/cdimage/archive/12.13.0/arm64/iso-cd/debian-12.13.0-arm64-netinst.iso"
            )
        case .customLinux, .windows11ARM64, .macOS:
            return nil
        }
    }

    public func cacheFilename(edition: LinuxEdition = .desktop) -> String? {
        downloadURL(edition: edition)?.lastPathComponent
    }

    public func estimatedDownloadSizeText(edition: LinuxEdition = .desktop) -> String? {
        switch self {
        case .alpineAgentOS: return "~76 MB"
        case .ubuntuARM64: return edition == .desktop ? "~3.7 GB" : "~3.6 GB"
        case .fedoraARM64: return edition == .desktop ? "~2.2 GB" : "~2.7 GB"
        case .debianARM64: return "~530 MB"
        case .macOS: return "~14 GB"
        case .customLinux, .windows11ARM64: return nil
        }
    }

    public func sourceSummary(edition: LinuxEdition = .desktop) -> String {
        if let cachedSize = BaseOSStore.cachedSizeText(for: self, edition: edition) {
            return "Already cached on this Mac · \(cachedSize)"
        }
        switch self {
        case .alpineAgentOS:
            return "Downloads Alpine Linux ARM64 · \(estimatedDownloadSizeText(edition: edition) ?? "~62 MB")"
        case .ubuntuARM64:
            return "Downloads from Ubuntu · \(estimatedDownloadSizeText(edition: edition) ?? "~2.6 GB")"
        case .fedoraARM64:
            return "Downloads from Fedora · \(estimatedDownloadSizeText(edition: edition) ?? "~2.3 GB")"
        case .debianARM64:
            return "Downloads from Debian · \(estimatedDownloadSizeText(edition: edition) ?? "~650 MB")"
        case .customLinux:
            return "Select an ARM64 .iso, existing disk image, or Linux kernel"
        case .windows11ARM64:
            return "Use a Windows 11 ARM64 .iso or download official media"
        case .macOS:
            return "Downloads the latest Apple-supported macOS restore image"
        }
    }
}

public struct CachedBaseImage: Identifiable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case linuxBaseImage
        case macOSRestoreImage

        public var displayName: String {
            switch self {
            case .linuxBaseImage: return "Linux Base Image"
            case .macOSRestoreImage: return "macOS Restore Image"
            }
        }
    }

    public let url: URL
    public let name: String
    public let kind: Kind
    public let sizeBytes: Int64
    public let modifiedAt: Date?

    public var id: String { url.path }
    public var formattedSize: String { ByteFormatting.formatBytes(sizeBytes) }
}

public enum BaseOSStoreError: LocalizedError {
    case downloadNotSupported(OSProvisionPreset)
    case httpFailure(Int)
    case insecureRedirect
    case incompleteDownload
    case invalidDeletePath

    public var errorDescription: String? {
        switch self {
        case .downloadNotSupported(let preset):
            return "\(preset.displayName) does not support automatic base image downloads."
        case .httpFailure(let status):
            return "Base image download failed with HTTP status \(status)."
        case .insecureRedirect:
            return "Base image download redirected to a non-HTTPS URL."
        case .incompleteDownload:
            return "Base image download was empty or incomplete."
        case .invalidDeletePath:
            return "Refused to delete a file outside the Bobrvm image cache."
        }
    }
}

public enum BaseOSStore {
    public static var baseImagesDirectory: URL {
        DiskManager.appSupportDir.appendingPathComponent("BaseImages", isDirectory: true)
    }

    public static var restoreImagesDirectory: URL {
        DiskManager.appSupportDir.appendingPathComponent("RestoreImages", isDirectory: true)
    }

    public static func cachedImageURL(
        for preset: OSProvisionPreset,
        edition: LinuxEdition = .desktop
    ) -> URL? {
        let fm = FileManager.default
        if preset == .macOS {
            guard fm.fileExists(atPath: restoreImagesDirectory.path),
                let files = try? fm.contentsOfDirectory(
                    at: restoreImagesDirectory,
                    includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                )
            else {
                return nil
            }
            let ipsws = files.filter { $0.pathExtension.lowercased() == "ipsw" }
            let sorted = ipsws.sorted { lhs, rhs in
                let lhsDate =
                    (try? lhs.resourceValues(forKeys: [.contentModificationDateKey])
                        .contentModificationDate) ?? .distantPast
                let rhsDate =
                    (try? rhs.resourceValues(forKeys: [.contentModificationDateKey])
                        .contentModificationDate) ?? .distantPast
                return lhsDate > rhsDate
            }
            return sorted.first
        }

        guard let filename = preset.cacheFilename(edition: edition) else { return nil }
        let candidate = baseImagesDirectory.appendingPathComponent(filename)
        guard fm.fileExists(atPath: candidate.path) else { return nil }
        return candidate
    }

    public static func isCached(
        preset: OSProvisionPreset,
        edition: LinuxEdition = .desktop
    ) -> Bool {
        cachedImageURL(for: preset, edition: edition) != nil
    }

    public static func cachedSizeBytes(
        for preset: OSProvisionPreset,
        edition: LinuxEdition = .desktop
    ) -> Int64? {
        guard let url = cachedImageURL(for: preset, edition: edition) else { return nil }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey])
        guard let size = values?.fileSize ?? values?.totalFileAllocatedSize else { return nil }
        return Int64(size)
    }

    public static func cachedSizeText(
        for preset: OSProvisionPreset,
        edition: LinuxEdition = .desktop
    ) -> String? {
        guard let bytes = cachedSizeBytes(for: preset, edition: edition) else { return nil }
        return ByteFormatting.formatBytes(bytes)
    }

    public static func listCachedBaseImages() -> [CachedBaseImage] {
        var images: [CachedBaseImage] = []
        images.append(contentsOf: scanDirectory(baseImagesDirectory, kind: .linuxBaseImage))
        images.append(contentsOf: scanDirectory(restoreImagesDirectory, kind: .macOSRestoreImage))
        return images.sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
    }

    public static func deleteCachedBaseImage(at url: URL) throws {
        let target = url.standardizedFileURL.resolvingSymlinksInPath()
        let allowedRoots = [baseImagesDirectory, restoreImagesDirectory].map {
            $0.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        }
        guard allowedRoots.contains(where: { target.path.hasPrefix($0) }) else {
            throw BaseOSStoreError.invalidDeletePath
        }
        try FileManager.default.removeItem(at: target)
    }

    public static func downloadBaseImage(
        for preset: OSProvisionPreset,
        edition: LinuxEdition = .desktop,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        if let existing = cachedImageURL(for: preset, edition: edition) {
            await progress(1.0)
            return existing
        }
        guard let sourceURL = preset.downloadURL(edition: edition),
            let filename = preset.cacheFilename(edition: edition)
        else {
            throw BaseOSStoreError.downloadNotSupported(preset)
        }

        try FileManager.default.createDirectory(
            at: baseImagesDirectory,
            withIntermediateDirectories: true
        )
        let destination = baseImagesDirectory.appendingPathComponent(filename)
        return try await BaseImageDownloader.download(
            from: sourceURL,
            to: destination,
            progress: progress
        )
    }

    private static func scanDirectory(
        _ directory: URL,
        kind: CachedBaseImage.Kind
    ) -> [CachedBaseImage] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path),
            let entries = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [
                    .fileSizeKey, .totalFileAllocatedSizeKey, .contentModificationDateKey,
                    .isRegularFileKey,
                ],
                options: [.skipsHiddenFiles]
            )
        else {
            return []
        }

        return entries.compactMap { url in
            let values = try? url.resourceValues(forKeys: [
                .fileSizeKey, .totalFileAllocatedSizeKey, .contentModificationDateKey,
                .isRegularFileKey,
            ])
            guard values?.isRegularFile == true else { return nil }
            let size = Int64(values?.fileSize ?? values?.totalFileAllocatedSize ?? 0)
            return CachedBaseImage(
                url: url,
                name: url.lastPathComponent,
                kind: kind,
                sizeBytes: size,
                modifiedAt: values?.contentModificationDate
            )
        }
    }
}

final class BaseImageDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<URL, Error>?
        var session: URLSession?
        var finished = false
        var cancelled = false
    }

    private let destination: URL
    private let progress: @MainActor (Double) -> Void
    private let sessionConfiguration: URLSessionConfiguration
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var progressTimeNsLast: UInt64 = 0

    private static let progressIntervalNs: UInt64 = 100_000_000

    init(
        destination: URL,
        configuration: URLSessionConfiguration? = nil,
        progress: @escaping @MainActor (Double) -> Void
    ) {
        self.destination = destination
        if let configuration {
            self.sessionConfiguration = configuration
        } else {
            let defaultConfig = URLSessionConfiguration.default
            defaultConfig.timeoutIntervalForRequest = 120
            defaultConfig.timeoutIntervalForResource = 6 * 60 * 60
            self.sessionConfiguration = defaultConfig
        }
        self.progress = progress
    }

    static func download(
        from source: URL,
        to destination: URL,
        configuration: URLSessionConfiguration? = nil,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        guard source.scheme?.lowercased() == "https" else {
            throw BaseOSStoreError.insecureRedirect
        }
        let downloader = BaseImageDownloader(
            destination: destination,
            configuration: configuration,
            progress: progress
        )
        return try await downloader.start(source: source)
    }

    private func start(source: URL) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldCancel = state.withLock { s -> Bool in
                    if s.cancelled {
                        s.finished = true
                        return true
                    }
                    s.continuation = continuation
                    let queue = OperationQueue()
                    queue.maxConcurrentOperationCount = 1
                    let session = URLSession(
                        configuration: sessionConfiguration,
                        delegate: self,
                        delegateQueue: queue
                    )
                    s.session = session
                    session.downloadTask(with: source).resume()
                    return false
                }
                if shouldCancel {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let sessionToCancel = self.state.withLock { s -> URLSession? in
                s.cancelled = true
                return s.session
            }
            sessionToCancel?.invalidateAndCancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard request.url?.scheme?.lowercased() == "https" else {
            finish(.failure(BaseOSStoreError.insecureRedirect))
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        let nowNs = DispatchTime.now().uptimeNanoseconds
        guard fraction >= 1.0 || nowNs &- progressTimeNsLast >= Self.progressIntervalNs else {
            return
        }
        progressTimeNsLast = nowNs
        Task { @MainActor in
            progress(fraction)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if state.withLock({ $0.cancelled }) {
            finish(.failure(CancellationError()))
            return
        }
        if let http = downloadTask.response as? HTTPURLResponse,
            !(200..<300).contains(http.statusCode)
        {
            finish(.failure(BaseOSStoreError.httpFailure(http.statusCode)))
            return
        }

        let fm = FileManager.default
        do {
            let attributes = try fm.attributesOfItem(atPath: location.path)
            let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let expectedLength = downloadTask.response?.expectedContentLength ?? -1
            guard fileSize > 0, expectedLength <= 0 || fileSize == expectedLength else {
                finish(.failure(BaseOSStoreError.incompleteDownload))
                return
            }
            if state.withLock({ $0.cancelled }) {
                finish(.failure(CancellationError()))
                return
            }
            try fm.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: location, to: destination)
            Task { @MainActor in
                progress(1.0)
            }
            finish(.success(destination))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            let isCancelled =
                state.withLock { $0.cancelled }
                || (error as? URLError)?.code == .cancelled
                || (error as NSError).code == NSURLErrorCancelled
            finish(.failure(isCancelled ? CancellationError() : error))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        let pair: (URLSession?, CheckedContinuation<URL, Error>?)? = state.withLock { s in
            guard !s.finished else { return nil }
            s.finished = true
            let session = s.session
            let continuation = s.continuation
            s.session = nil
            s.continuation = nil
            return (session, continuation)
        }
        guard let (session, continuation) = pair else { return }
        session?.finishTasksAndInvalidate()
        continuation?.resume(with: result)
    }
}

// MARK: - Windows 11 ARM64 Unattended Setup Builder

public struct WindowsUnattendedConfig: Equatable, Sendable {
    public var username: String
    public var password: String
    public var autoLogon: Bool
    public var computerName: String
    public var locale: String
    public var bypassChecks: Bool

    public init(
        username: String = NSUserName(),
        password: String = "",
        autoLogon: Bool = true,
        computerName: String = "BOBRVM-WIN11",
        locale: String = "en-US",
        bypassChecks: Bool = true
    ) {
        self.username = username
        self.password = password
        self.autoLogon = autoLogon
        self.computerName = computerName
        self.locale = locale
        self.bypassChecks = bypassChecks
    }
}

public enum WindowsUnattendedError: LocalizedError {
    case isoCreationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .isoCreationFailed(let detail):
            return "Could not build Windows unattended setup ISO: \(detail)"
        }
    }
}

public enum WindowsUnattendedBuilder {
    public static var unattendedDirectory: URL {
        DiskManager.appSupportDir.appendingPathComponent("unattended", isDirectory: true)
    }

    /// Escapes XML special characters and removes XML 1.0 illegal control characters.
    public static func xmlEscape(_ string: String) -> String {
        var result = ""
        result.reserveCapacity(string.count)
        for scalar in string.unicodeScalars {
            let v = scalar.value
            let isValidXML10 =
                v == 0x09 || v == 0x0A || v == 0x0D
                || (v >= 0x20 && v <= 0xD7FF)
                || (v >= 0xE000 && v <= 0xFFFD)
                || (v >= 0x10000 && v <= 0x10FFFF)
            guard isValidXML10 else { continue }
            switch scalar {
            case "&": result.append("&amp;")
            case "<": result.append("&lt;")
            case ">": result.append("&gt;")
            case "\"": result.append("&quot;")
            case "'": result.append("&apos;")
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    public static func generateXML(config: WindowsUnattendedConfig) -> String {
        let escapedRawUser = xmlEscape(config.username)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let escapedUser = escapedRawUser.isEmpty ? "User" : escapedRawUser
        let escapedPassword = xmlEscape(config.password)
        let escapedRawLocale = xmlEscape(config.locale)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let escapedLocale = escapedRawLocale.isEmpty ? "en-US" : escapedRawLocale
        let sanitizedComputer = sanitizeComputerName(config.computerName)

        let labConfigSection: String
        if config.bypassChecks {
            labConfigSection = """
                        <RunSynchronous>
                            <RunSynchronousCommand wcm:action="add">
                                <Order>1</Order>
                                <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassTPMCheck /t REG_DWORD /d 1 /f</Path>
                            </RunSynchronousCommand>
                            <RunSynchronousCommand wcm:action="add">
                                <Order>2</Order>
                                <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassSecureBootCheck /t REG_DWORD /d 1 /f</Path>
                            </RunSynchronousCommand>
                            <RunSynchronousCommand wcm:action="add">
                                <Order>3</Order>
                                <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassRAMCheck /t REG_DWORD /d 1 /f</Path>
                            </RunSynchronousCommand>
                            <RunSynchronousCommand wcm:action="add">
                                <Order>4</Order>
                                <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassCPUCheck /t REG_DWORD /d 1 /f</Path>
                            </RunSynchronousCommand>
                            <RunSynchronousCommand wcm:action="add">
                                <Order>5</Order>
                                <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassStorageCheck /t REG_DWORD /d 1 /f</Path>
                            </RunSynchronousCommand>
                        </RunSynchronous>
            """
        } else {
            labConfigSection = ""
        }

        let autoLogonSection: String
        if config.autoLogon {
            autoLogonSection = """
                        <AutoLogon>
                            <Enabled>true</Enabled>
                            <Username>\(escapedUser)</Username>
                            <Password>
                                <Value>\(escapedPassword)</Value>
                                <PlainText>true</PlainText>
                            </Password>
                            <LogonCount>9999999</LogonCount>
                        </AutoLogon>
            """
        } else {
            autoLogonSection = ""
        }

        return """
        <?xml version="1.0" encoding="utf-8"?>
        <unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
            <settings pass="windowsPE">
                <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
                    <SetupUILanguage>
                        <UILanguage>\(escapedLocale)</UILanguage>
                    </SetupUILanguage>
                    <InputLocale>\(escapedLocale)</InputLocale>
                    <SystemLocale>\(escapedLocale)</SystemLocale>
                    <UILanguage>\(escapedLocale)</UILanguage>
                    <UserLocale>\(escapedLocale)</UserLocale>
                </component>
                <component name="Microsoft-Windows-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
        \(labConfigSection)
                    <UserData>
                        <AcceptEula>true</AcceptEula>
                        <ProductKey>
                            <Key></Key>
                            <WillShowUI>Never</WillShowUI>
                        </ProductKey>
                    </UserData>
                </component>
            </settings>
            <settings pass="specialize">
                <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
                    <ComputerName>\(sanitizedComputer)</ComputerName>
                </component>
                <component name="Microsoft-Windows-Deployment" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
                    <RunSynchronous>
                        <RunSynchronousCommand wcm:action="add">
                            <Order>1</Order>
                            <Path>reg add HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\OOBE /v BypassNRO /t REG_DWORD /d 1 /f</Path>
                        </RunSynchronousCommand>
                    </RunSynchronous>
                </component>
            </settings>
            <settings pass="oobeSystem">
                <component name="Microsoft-Windows-International-Core" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
                    <InputLocale>\(escapedLocale)</InputLocale>
                    <SystemLocale>\(escapedLocale)</SystemLocale>
                    <UILanguage>\(escapedLocale)</UILanguage>
                    <UserLocale>\(escapedLocale)</UserLocale>
                </component>
                <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
                    <OOBE>
                        <HideEULAPage>true</HideEULAPage>
                        <HideLocalAccountScreen>true</HideLocalAccountScreen>
                        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
                        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
                        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
                        <ProtectYourPC>3</ProtectYourPC>
                        <SkipMachineOOBE>true</SkipMachineOOBE>
                        <SkipUserOOBE>true</SkipUserOOBE>
                    </OOBE>
        \(autoLogonSection)
                    <UserAccounts>
                        <LocalAccounts>
                            <LocalAccount wcm:action="add">
                                <Name>\(escapedUser)</Name>
                                <DisplayName>\(escapedUser)</DisplayName>
                                <Group>Administrators</Group>
                                <Password>
                                    <Value>\(escapedPassword)</Value>
                                    <PlainText>true</PlainText>
                                </Password>
                            </LocalAccount>
                        </LocalAccounts>
                    </UserAccounts>
                </component>
            </settings>
        </unattend>
        """
    }

    public static func buildISO(
        config: WindowsUnattendedConfig,
        vmName: String,
        vmID: UUID = UUID()
    ) async throws -> URL {
        let xml = generateXML(config: config)
        let outputDir = unattendedDirectory
        let safePrefix = DiskManager.safeFilename(vmName)
        let outputURL = outputDir.appendingPathComponent(
            "\(safePrefix)-\(vmID.uuidString.prefix(8))-autounattend.iso"
        )

        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

            let stagingDir = fm.temporaryDirectory.appendingPathComponent(
                "bobrvm-unattend-\(UUID().uuidString)",
                isDirectory: true
            )
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stagingDir) }

            let xmlURL = stagingDir.appendingPathComponent("autounattend.xml")
            try xml.write(to: xmlURL, atomically: true, encoding: .utf8)

            if fm.fileExists(atPath: outputURL.path) {
                try fm.removeItem(at: outputURL)
            }

            let process = Process()
            let stderrPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = [
                "makehybrid",
                "-iso",
                "-joliet",
                "-default-volume-name", "OEMDRV",
                "-o", outputURL.path,
                stagingDir.path,
            ]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderrPipe

            try process.run()
            let errorData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            guard process.terminationStatus == 0, fm.fileExists(atPath: outputURL.path) else {
                let message =
                    String(data: errorData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? "hdiutil exited with status \(process.terminationStatus)"
                try? fm.removeItem(at: outputURL)
                throw WindowsUnattendedError.isoCreationFailed(message)
            }

            return outputURL
        }.value
    }

    static func sanitizeComputerName(_ name: String) -> String {
        var filtered = ""
        filtered.reserveCapacity(name.utf8.count)
        for scalar in name.unicodeScalars {
            let value = scalar.value
            if (0x41...0x5A).contains(value)
                || (0x30...0x39).contains(value)
                || value == 0x2D
            {
                filtered.unicodeScalars.append(scalar)
            } else if (0x61...0x7A).contains(value),
                let upper = UnicodeScalar(value - 0x20)
            {
                filtered.unicodeScalars.append(upper)
            }
        }
        let trimmed = String(
            filtered.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(15)
        ).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard !trimmed.isEmpty,
            !trimmed.allSatisfy({ $0.isASCII && $0.isNumber })
        else {
            return "BOBRVM-WIN"
        }
        return trimmed
    }
}

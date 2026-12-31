import AppKit
import Combine
import Compression
import CryptoKit
import Foundation
import Security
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

    /// Returns true only when the privileged shared-networking helper is installed
    /// and matches this app build.
    nonisolated static func isHelperCurrent() -> Bool {
        bobrvm_network_helper_status() == BOBRVM_NETWORK_HELPER_CURRENT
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

public enum ChecksumAlgorithm: String, Codable, Equatable, Sendable {
    case none
    case sha256
    case sha512

    public var hexLength: Int {
        switch self {
        case .none: return 0
        case .sha256: return 64
        case .sha512: return 128
        }
    }
}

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

public enum LinuxProvisionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case expressCloud
    case installerISO
    case localISO

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .expressCloud: return "Express Cloud"
        case .installerISO: return "Installer ISO"
        case .localISO: return "Local ISO"
        }
    }
}

public enum OSProvisionPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case ubuntuARM64
    case ubuntuLatestARM64
    case fedoraARM64
    case debianTrixieARM64
    case debianARM64
    case archARM64
    case nixosARM64
    case alpineAgentOS
    case openSUSETumbleweedARM64
    case customLinux
    case windows11ARM64
    case macOS

    public var id: Self { self }

    public static let linuxPresets: [OSProvisionPreset] = [
        .ubuntuARM64,
        .ubuntuLatestARM64,
        .fedoraARM64,
        .debianTrixieARM64,
        .debianARM64,
        .archARM64,
        .nixosARM64,
        .alpineAgentOS,
        .openSUSETumbleweedARM64,
        .customLinux,
    ]

    public static let windowsPresets: [OSProvisionPreset] = [.windows11ARM64]
    public static let macOSPresets: [OSProvisionPreset] = [.macOS]

    public var guestSystem: GuestSystem {
        switch self {
        case .ubuntuARM64, .ubuntuLatestARM64, .fedoraARM64, .debianTrixieARM64,
            .debianARM64, .archARM64, .nixosARM64, .alpineAgentOS,
            .openSUSETumbleweedARM64, .customLinux:
            return .linux
        case .windows11ARM64:
            return .windows
        case .macOS:
            return .macOS
        }
    }

    public var displayName: String {
        switch self {
        case .ubuntuARM64: return "Ubuntu 24.04 LTS"
        case .ubuntuLatestARM64: return "Ubuntu 25.10 (Mesa 25.2+)"
        case .fedoraARM64: return "Fedora 42 Workstation / Cloud"
        case .debianTrixieARM64: return "Debian 13 (Trixie)"
        case .debianARM64: return "Debian 12 (Bookworm)"
        case .archARM64: return "Arch Linux ARM"
        case .nixosARM64: return "NixOS 25.05"
        case .alpineAgentOS: return "Alpine Linux 3.21"
        case .openSUSETumbleweedARM64: return "openSUSE Tumbleweed"
        case .customLinux: return "Linux from ISO, Disk, or Kernel…"
        case .windows11ARM64: return "Windows 11 (ARM64)"
        case .macOS: return "macOS (Apple Virtualization)"
        }
    }

    public var defaultVMBaseName: String {
        switch self {
        case .ubuntuARM64: return "Ubuntu 24.04"
        case .ubuntuLatestARM64: return "Ubuntu 25.10"
        case .fedoraARM64: return "Fedora 42"
        case .debianTrixieARM64: return "Debian 13"
        case .debianARM64: return "Debian 12"
        case .archARM64: return "Arch Linux"
        case .nixosARM64: return "NixOS"
        case .alpineAgentOS: return "Alpine Linux"
        case .openSUSETumbleweedARM64: return "openSUSE Tumbleweed"
        case .customLinux: return "Linux"
        case .windows11ARM64: return "Windows 11"
        case .macOS: return "macOS"
        }
    }

    public var supportsEditionChoice: Bool {
        switch self {
        case .ubuntuARM64, .ubuntuLatestARM64, .fedoraARM64, .debianTrixieARM64,
            .debianARM64, .nixosARM64, .openSUSETumbleweedARM64:
            return true
        case .archARM64, .alpineAgentOS, .customLinux, .windows11ARM64, .macOS:
            return false
        }
    }

    public var supportsExpressCloud: Bool {
        cloudImageURL != nil
    }

    public var defaultProvisionMode: LinuxProvisionMode {
        supportsExpressCloud ? .expressCloud : .installerISO
    }

    public var availableProvisionModes: [LinuxProvisionMode] {
        var modes: [LinuxProvisionMode] = []
        if supportsExpressCloud { modes.append(.expressCloud) }
        if downloadURL(edition: .desktop) != nil { modes.append(.installerISO) }
        if isCatalogLinuxDistro { modes.append(.localISO) }
        return modes
    }

    public var isCatalogLinuxDistro: Bool {
        switch self {
        case .ubuntuARM64, .ubuntuLatestARM64, .fedoraARM64, .debianTrixieARM64,
            .debianARM64, .archARM64, .nixosARM64, .alpineAgentOS, .openSUSETumbleweedARM64:
            return true
        case .customLinux, .windows11ARM64, .macOS:
            return false
        }
    }

    public var mesaOpenGL43Ready: Bool {
        switch self {
        case .ubuntuLatestARM64, .fedoraARM64, .debianTrixieARM64,
            .archARM64, .nixosARM64, .openSUSETumbleweedARM64:
            return true
        default:
            return false
        }
    }

    public var isTerminalOnly: Bool {
        self == .alpineAgentOS
    }

    /// Default login shell for cloud-init provisioning (Alpine ships /bin/ash, not /bin/bash).
    public var defaultLoginShell: String? {
        switch self {
        case .alpineAgentOS:
            return "/bin/ash"
        case .ubuntuARM64, .ubuntuLatestARM64, .fedoraARM64, .debianTrixieARM64,
            .debianARM64, .archARM64, .nixosARM64, .openSUSETumbleweedARM64:
            return "/bin/bash"
        case .customLinux, .windows11ARM64, .macOS:
            return nil
        }
    }

    /// Alpine's cloud-init ENI renderer writes YAML interface keys literally to
    /// `/etc/network/interfaces`, so it requires a plain `eth0` DHCP config.
    public var usesEth0NetworkConfig: Bool {
        self == .alpineAgentOS
    }

    public var supportsDirectDownload: Bool {
        isCatalogLinuxDistro
    }

    public var defaultVCPUs: Int {
        switch self {
        case .alpineAgentOS, .debianARM64, .debianTrixieARM64: return 2
        case .ubuntuARM64, .ubuntuLatestARM64, .fedoraARM64, .archARM64,
            .nixosARM64, .openSUSETumbleweedARM64, .customLinux, .windows11ARM64, .macOS:
            return 4
        }
    }

    public var defaultMemoryGB: Int {
        switch self {
        case .alpineAgentOS, .debianARM64, .debianTrixieARM64: return 2
        case .ubuntuARM64, .ubuntuLatestARM64, .fedoraARM64, .archARM64,
            .nixosARM64, .openSUSETumbleweedARM64, .customLinux:
            return 4
        case .windows11ARM64, .macOS: return 8
        }
    }

    public var defaultDiskGB: Int {
        switch self {
        case .alpineAgentOS: return 16
        case .debianARM64, .debianTrixieARM64, .archARM64: return 32
        case .nixosARM64: return 40
        case .ubuntuARM64, .ubuntuLatestARM64, .fedoraARM64, .openSUSETumbleweedARM64,
            .customLinux, .windows11ARM64, .macOS:
            return 64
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

    public var cloudImageURL: URL? {
        switch self {
        case .ubuntuARM64:
            return URL(
                string:
                    "https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-arm64.img"
            )
        case .ubuntuLatestARM64:
            return URL(
                string:
                    "https://cloud-images.ubuntu.com/releases/25.10/release/ubuntu-25.10-server-cloudimg-arm64.img"
            )
        case .fedoraARM64:
            return URL(
                string:
                    "https://download.fedoraproject.org/pub/fedora/linux/releases/42/Cloud/aarch64/images/Fedora-Cloud-Base-Generic-42-1.1.aarch64.qcow2"
            )
        case .debianTrixieARM64:
            return URL(
                string:
                    "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-arm64.qcow2"
            )
        case .debianARM64:
            return URL(
                string:
                    "https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-arm64.qcow2"
            )
        case .alpineAgentOS:
            return URL(
                string:
                    "https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/cloud/alpine-3.21.10-aarch64-uefi-cloudinit-r0.qcow2"
            )
        case .openSUSETumbleweedARM64:
            return URL(
                string:
                    "https://download.opensuse.org/ports/aarch64/tumbleweed/appliances/openSUSE-Tumbleweed-Minimal-VM.aarch64-Cloud.qcow2"
            )
        case .archARM64, .nixosARM64, .customLinux, .windows11ARM64, .macOS:
            return nil
        }
    }

    public var cloudChecksumURL: URL? {
        switch self {
        case .ubuntuARM64:
            return URL(string: "https://cloud-images.ubuntu.com/releases/24.04/release/SHA256SUMS")
        case .ubuntuLatestARM64:
            return URL(string: "https://cloud-images.ubuntu.com/releases/25.10/release/SHA256SUMS")
        case .fedoraARM64:
            return URL(
                string:
                    "https://download.fedoraproject.org/pub/fedora/linux/releases/42/Cloud/aarch64/images/Fedora-Cloud-42-1.1-aarch64-CHECKSUM"
            )
        case .debianTrixieARM64:
            return URL(
                string: "https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS"
            )
        case .debianARM64:
            return URL(
                string: "https://cloud.debian.org/images/cloud/bookworm/latest/SHA512SUMS"
            )
        case .openSUSETumbleweedARM64:
            return URL(
                string:
                    "https://download.opensuse.org/ports/aarch64/tumbleweed/appliances/openSUSE-Tumbleweed-Minimal-VM.aarch64-Cloud.qcow2.sha256"
            )
        default:
            return nil
        }
    }

    public var cloudChecksumAlgorithm: ChecksumAlgorithm {
        switch self {
        case .ubuntuARM64, .ubuntuLatestARM64, .fedoraARM64, .openSUSETumbleweedARM64:
            return .sha256
        case .debianTrixieARM64, .debianARM64:
            return .sha512
        default:
            return .none
        }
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
        case .ubuntuLatestARM64:
            switch edition {
            case .desktop:
                return URL(
                    string:
                        "https://cdimage.ubuntu.com/releases/25.10/release/ubuntu-25.10-desktop-arm64.iso"
                )
            case .terminal:
                return URL(
                    string:
                        "https://cdimage.ubuntu.com/releases/25.10/release/ubuntu-25.10-live-server-arm64.iso"
                )
            }
        case .fedoraARM64:
            switch edition {
            case .desktop:
                return URL(
                    string:
                        "https://download.fedoraproject.org/pub/fedora/linux/releases/42/Workstation/aarch64/iso/Fedora-Workstation-Live-42-1.1.aarch64.iso"
                )
            case .terminal:
                return URL(
                    string:
                        "https://download.fedoraproject.org/pub/fedora/linux/releases/42/Server/aarch64/iso/Fedora-Server-dvd-aarch64-42-1.1.iso"
                )
            }
        case .debianTrixieARM64:
            return URL(
                string:
                    "https://cdimage.debian.org/debian-cd/current/arm64/iso-cd/debian-13.8.0-arm64-netinst.iso"
            )
        case .debianARM64:
            return URL(
                string:
                    "https://cdimage.debian.org/cdimage/archive/12.13.0/arm64/iso-cd/debian-12.13.0-arm64-netinst.iso"
            )
        case .archARM64:
            return URL(string: "https://release.archboot.com/aarch64/latest/iso/")
        case .nixosARM64:
            switch edition {
            case .desktop:
                return URL(
                    string:
                        "https://channels.nixos.org/nixos-25.05/latest-nixos-graphical-aarch64-linux.iso"
                )
            case .terminal:
                return URL(
                    string:
                        "https://channels.nixos.org/nixos-25.05/latest-nixos-minimal-aarch64-linux.iso"
                )
            }
        case .openSUSETumbleweedARM64:
            return URL(
                string:
                    "https://download.opensuse.org/ports/aarch64/tumbleweed/iso/openSUSE-Tumbleweed-DVD-aarch64-Current.iso"
            )
        case .customLinux, .windows11ARM64, .macOS:
            return nil
        }
    }

    public func isoChecksumURL(edition: LinuxEdition = .desktop) -> URL? {
        switch self {
        case .alpineAgentOS:
            return URL(
                string:
                    "https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/alpine-virt-3.21.3-aarch64.iso.sha256"
            )
        case .ubuntuARM64:
            return URL(
                string: "https://cdimage.ubuntu.com/ubuntu/releases/24.04.5/release/SHA256SUMS"
            )
        case .ubuntuLatestARM64:
            return URL(string: "https://cdimage.ubuntu.com/releases/25.10/release/SHA256SUMS")
        case .fedoraARM64:
            switch edition {
            case .desktop:
                return URL(
                    string:
                        "https://download.fedoraproject.org/pub/fedora/linux/releases/42/Workstation/aarch64/iso/Fedora-Workstation-42-1.1-aarch64-CHECKSUM"
                )
            case .terminal:
                return URL(
                    string:
                        "https://download.fedoraproject.org/pub/fedora/linux/releases/42/Server/aarch64/iso/Fedora-Server-42-1.1-aarch64-CHECKSUM"
                )
            }
        case .debianTrixieARM64:
            return URL(
                string: "https://cdimage.debian.org/debian-cd/current/arm64/iso-cd/SHA256SUMS"
            )
        case .debianARM64:
            return URL(
                string:
                    "https://cdimage.debian.org/cdimage/archive/12.13.0/arm64/iso-cd/SHA256SUMS"
            )
        case .nixosARM64:
            switch edition {
            case .desktop:
                return URL(
                    string:
                        "https://channels.nixos.org/nixos-25.05/latest-nixos-graphical-aarch64-linux.iso.sha256"
                )
            case .terminal:
                return URL(
                    string:
                        "https://channels.nixos.org/nixos-25.05/latest-nixos-minimal-aarch64-linux.iso.sha256"
                )
            }
        case .openSUSETumbleweedARM64:
            return URL(
                string:
                    "https://download.opensuse.org/ports/aarch64/tumbleweed/iso/openSUSE-Tumbleweed-DVD-aarch64-Current.iso.sha256"
            )
        default:
            return nil
        }
    }

    public func downloadURL(mode: LinuxProvisionMode, edition: LinuxEdition = .desktop) -> URL? {
        switch mode {
        case .expressCloud:
            return cloudImageURL
        case .installerISO:
            return downloadURL(edition: edition)
        case .localISO:
            return nil
        }
    }

    public func checksumURL(mode: LinuxProvisionMode, edition: LinuxEdition = .desktop) -> URL? {
        switch mode {
        case .expressCloud:
            return cloudChecksumURL
        case .installerISO:
            return isoChecksumURL(edition: edition)
        case .localISO:
            return nil
        }
    }

    public func checksumAlgorithm(mode: LinuxProvisionMode) -> ChecksumAlgorithm {
        switch mode {
        case .expressCloud:
            return cloudChecksumAlgorithm
        case .installerISO:
            return isoChecksumURL(edition: .desktop) != nil ? .sha256 : .none
        case .localISO:
            return .none
        }
    }

    public func cacheFilename(edition: LinuxEdition = .desktop) -> String? {
        if self == .archARM64 { return "archboot-aarch64-latest.iso" }
        return downloadURL(edition: edition)?.lastPathComponent
    }

    public func cacheFilename(
        mode: LinuxProvisionMode,
        edition: LinuxEdition = .desktop
    ) -> String? {
        switch mode {
        case .expressCloud:
            return cloudImageURL?.lastPathComponent
        case .installerISO:
            return cacheFilename(edition: edition)
        case .localISO:
            return nil
        }
    }

    public func estimatedDownloadSizeText(
        mode: LinuxProvisionMode = .installerISO,
        edition: LinuxEdition = .desktop
    ) -> String? {
        if mode == .expressCloud {
            switch self {
            case .ubuntuARM64: return "~620 MB"
            case .ubuntuLatestARM64: return "~640 MB"
            case .fedoraARM64: return "~460 MB"
            case .debianTrixieARM64: return "~350 MB"
            case .debianARM64: return "~310 MB"
            case .alpineAgentOS: return "~95 MB"
            case .openSUSETumbleweedARM64: return "~380 MB"
            default: return nil
            }
        }
        switch self {
        case .alpineAgentOS: return "~76 MB"
        case .ubuntuARM64: return edition == .desktop ? "~3.7 GB" : "~3.6 GB"
        case .ubuntuLatestARM64: return edition == .desktop ? "~3.8 GB" : "~2.8 GB"
        case .fedoraARM64: return edition == .desktop ? "~2.2 GB" : "~2.7 GB"
        case .debianTrixieARM64: return "~620 MB"
        case .debianARM64: return "~530 MB"
        case .archARM64: return "~980 MB"
        case .nixosARM64: return edition == .desktop ? "~2.4 GB" : "~1.1 GB"
        case .openSUSETumbleweedARM64: return "~4.4 GB"
        case .macOS: return "~14 GB"
        case .customLinux, .windows11ARM64: return nil
        }
    }

    public func sourceSummary(
        mode: LinuxProvisionMode = .installerISO,
        edition: LinuxEdition = .desktop
    ) -> String {
        if let cachedSize = BaseOSStore.cachedSizeText(for: self, mode: mode, edition: edition) {
            return "Already cached on this Mac · \(cachedSize)"
        }
        if mode == .expressCloud && supportsExpressCloud {
            let size = estimatedDownloadSizeText(mode: .expressCloud, edition: edition) ?? ""
            return "Instant cloud image with auto account & guest tools · \(size)"
        }
        switch self {
        case .alpineAgentOS:
            return "Downloads Alpine Linux ARM64 · \(estimatedDownloadSizeText(edition: edition) ?? "~76 MB")"
        case .ubuntuARM64, .ubuntuLatestARM64:
            return "Downloads from Ubuntu · \(estimatedDownloadSizeText(edition: edition) ?? "~3.7 GB")"
        case .fedoraARM64:
            return "Downloads from Fedora · \(estimatedDownloadSizeText(edition: edition) ?? "~2.2 GB")"
        case .debianTrixieARM64, .debianARM64:
            return "Downloads from Debian · \(estimatedDownloadSizeText(edition: edition) ?? "~600 MB")"
        case .archARM64:
            return "Downloads Archboot ARM64 UEFI installer · ~980 MB"
        case .nixosARM64:
            return "Downloads from NixOS · \(estimatedDownloadSizeText(edition: edition) ?? "~1.1 GB")"
        case .openSUSETumbleweedARM64:
            return "Downloads from openSUSE · \(estimatedDownloadSizeText(edition: edition) ?? "~4.4 GB")"
        case .customLinux:
            return "Select an ARM64 .iso, existing raw disk image, or Linux kernel"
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
    case checksumMismatch(expected: String, actual: String)
    case checksumNotFound(String)
    case directoryResolveFailed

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
        case .checksumMismatch(let expected, let actual):
            return "Downloaded image failed integrity verification (expected \(expected.prefix(12))…, got \(actual.prefix(12))…)."
        case .checksumNotFound(let filename):
            return "Could not find checksum entry for \(filename) in upstream manifest."
        case .directoryResolveFailed:
            return "Could not resolve the latest ARM64 image from the upstream release directory."
        }
    }
}

public enum ChecksumManifestParser {
    /// Parses GNU (`<hex>  <filename>` / `<hex> *<filename>`), BSD/Fedora
    /// (`SHA256 (<filename>) = <hex>`), and single-digest checksum files.
    public static func parse(
        manifest: String,
        filename: String,
        algorithm: ChecksumAlgorithm
    ) -> String? {
        let expectedLen = algorithm.hexLength
        guard expectedLen > 0 else { return nil }

        var soleDigest: String?
        var nonCommentLines = 0

        for rawLine in manifest.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            nonCommentLines += 1

            // BSD / Fedora format: SHA256 (filename) = <hex>
            if let eqRange = line.range(of: ") = "),
                let openIdx = line.firstIndex(of: "("),
                openIdx < eqRange.lowerBound
            {
                let entryName = String(line[line.index(after: openIdx)..<eqRange.lowerBound])
                let digest = String(line[eqRange.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if isValidHex(digest, expectedLength: expectedLen),
                    entryName == filename || entryName.hasSuffix("/\(filename)")
                        || entryName.hasSuffix(filename)
                {
                    return digest.lowercased()
                }
                continue
            }

            // GNU format: <hex> [* ]<filename> or bare <hex>
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { continue }
            let token = String(first)
            guard isValidHex(token, expectedLength: expectedLen) else { continue }

            if parts.count == 2 {
                let rest = String(parts[1])
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \t*"))
                let base = URL(fileURLWithPath: rest).lastPathComponent
                if rest == filename || base == filename {
                    return token.lowercased()
                }
            }
            if soleDigest == nil { soleDigest = token.lowercased() }
        }

        return nonCommentLines == 1 ? soleDigest : nil
    }

    public static func verifyFile(at url: URL, expectedHex: String, algorithm: ChecksumAlgorithm) throws {
        guard algorithm != .none else { return }
        let normalizedExpected = expectedHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidHex(normalizedExpected, expectedLength: algorithm.hexLength) else {
            throw BaseOSStoreError.checksumMismatch(expected: normalizedExpected, actual: "<invalid>")
        }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let actual: String
        switch algorithm {
        case .none:
            return
        case .sha256:
            var hasher = SHA256()
            while true {
                let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        case .sha512:
            var hasher = SHA512()
            while true {
                let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }

        guard actual == normalizedExpected else {
            throw BaseOSStoreError.checksumMismatch(expected: normalizedExpected, actual: actual)
        }
    }

    static func isValidHex(_ string: String, expectedLength: Int) -> Bool {
        guard string.utf8.count == expectedLength else { return false }
        return string.utf8.allSatisfy { b in
            (0x30...0x39).contains(b) || (0x41...0x46).contains(b) || (0x61...0x66).contains(b)
        }
    }

    static func findLatestArchbootISO(in html: String) -> String? {
        let pattern = #"href="([^"]+-aarch64\.iso)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsHTML = html as NSString
        let matches = regex.matches(
            in: html,
            range: NSRange(location: 0, length: nsHTML.length)
        )
        let hrefs = matches.compactMap { match -> String? in
            guard match.numberOfRanges >= 2 else { return nil }
            return nsHTML.substring(with: match.range(at: 1))
        }
        return hrefs.first(where: { !$0.contains("latest") && !$0.contains("local") })
            ?? hrefs.first
    }
}

public enum BaseOSStore {
    public static var baseImagesDirectory: URL {
        DiskManager.appSupportDir.appendingPathComponent("BaseImages", isDirectory: true)
    }

    public static var resumeDirectory: URL {
        baseImagesDirectory.appendingPathComponent(".resume", isDirectory: true)
    }

    public static var restoreImagesDirectory: URL {
        DiskManager.appSupportDir.appendingPathComponent("RestoreImages", isDirectory: true)
    }

    public static func cachedImageURL(
        for preset: OSProvisionPreset,
        mode: LinuxProvisionMode = .installerISO,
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

        guard let filename = preset.cacheFilename(mode: mode, edition: edition) else { return nil }
        let candidate = baseImagesDirectory.appendingPathComponent(filename)
        guard fm.fileExists(atPath: candidate.path) else { return nil }
        return candidate
    }

    public static func isCached(
        preset: OSProvisionPreset,
        mode: LinuxProvisionMode = .installerISO,
        edition: LinuxEdition = .desktop
    ) -> Bool {
        cachedImageURL(for: preset, mode: mode, edition: edition) != nil
    }

    public static func hasResumeData(
        for preset: OSProvisionPreset,
        mode: LinuxProvisionMode = .installerISO,
        edition: LinuxEdition = .desktop
    ) -> Bool {
        guard let filename = preset.cacheFilename(mode: mode, edition: edition) else { return false }
        let path = resumeDirectory.appendingPathComponent("\(filename).resume").path
        return FileManager.default.fileExists(atPath: path)
    }

    public static func cachedSizeBytes(
        for preset: OSProvisionPreset,
        mode: LinuxProvisionMode = .installerISO,
        edition: LinuxEdition = .desktop
    ) -> Int64? {
        guard let url = cachedImageURL(for: preset, mode: mode, edition: edition) else { return nil }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey])
        guard let size = values?.fileSize ?? values?.totalFileAllocatedSize else { return nil }
        return Int64(size)
    }

    public static func cachedSizeText(
        for preset: OSProvisionPreset,
        mode: LinuxProvisionMode = .installerISO,
        edition: LinuxEdition = .desktop
    ) -> String? {
        guard let bytes = cachedSizeBytes(for: preset, mode: mode, edition: edition) else { return nil }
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
        mode: LinuxProvisionMode = .installerISO,
        edition: LinuxEdition = .desktop,
        statusUpdate: (@MainActor (String) -> Void)? = nil,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        if let existing = cachedImageURL(for: preset, mode: mode, edition: edition) {
            await progress(1.0)
            return existing
        }
        guard var sourceURL = preset.downloadURL(mode: mode, edition: edition),
            let cacheName = preset.cacheFilename(mode: mode, edition: edition)
        else {
            throw BaseOSStoreError.downloadNotSupported(preset)
        }

        var upstreamFilename = sourceURL.lastPathComponent
        if sourceURL.absoluteString.hasSuffix("/") {
            await statusUpdate?("Resolving latest \(preset.displayName) release…")
            let listing = try await fetchHTTPSString(from: sourceURL)
            guard let href = ChecksumManifestParser.findLatestArchbootISO(in: listing) else {
                throw BaseOSStoreError.directoryResolveFailed
            }
            let base = URL(fileURLWithPath: href).lastPathComponent
            upstreamFilename = base
            guard let resolved = URL(string: base, relativeTo: sourceURL)?.absoluteURL else {
                throw BaseOSStoreError.directoryResolveFailed
            }
            sourceURL = resolved
        }

        try FileManager.default.createDirectory(
            at: baseImagesDirectory,
            withIntermediateDirectories: true
        )
        let destination = baseImagesDirectory.appendingPathComponent(cacheName)
        let resumeFileURL = resumeDirectory.appendingPathComponent("\(cacheName).resume")
        let checksumURL = preset.checksumURL(mode: mode, edition: edition)
        let checksumAlgo = preset.checksumAlgorithm(mode: mode)

        var expectedDigest: String?
        if let checksumURL, checksumAlgo != .none {
            await statusUpdate?("Fetching checksum manifest…")
            let manifest = try await fetchHTTPSString(from: checksumURL)
            expectedDigest = try resolveExpectedChecksum(
                manifest: manifest,
                filename: upstreamFilename,
                algorithm: checksumAlgo
            )
        }

        let resuming = FileManager.default.fileExists(atPath: resumeFileURL.path)
        await statusUpdate?(
            resuming
                ? "Resuming \(preset.displayName) download…"
                : "Downloading \(preset.displayName)…"
        )

        return try await BaseImageDownloader.download(
            from: sourceURL,
            to: destination,
            resumeDataURL: resumeFileURL,
            expectedChecksum: expectedDigest,
            checksumAlgorithm: checksumURL != nil ? checksumAlgo : .none,
            statusUpdate: statusUpdate,
            progress: progress
        )
    }

    public static func resolveExpectedChecksum(
        manifest: String,
        filename: String,
        algorithm: ChecksumAlgorithm
    ) throws -> String {
        guard let digest = ChecksumManifestParser.parse(
            manifest: manifest,
            filename: filename,
            algorithm: algorithm
        ) else {
            throw BaseOSStoreError.checksumNotFound(filename)
        }
        return digest
    }

    private static func fetchHTTPSString(from url: URL) async throws -> String {
        guard url.scheme?.lowercased() == "https" else {
            throw BaseOSStoreError.insecureRedirect
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw BaseOSStoreError.httpFailure(http.statusCode)
        }
        return String(decoding: data, as: UTF8.self)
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
        var task: URLSessionDownloadTask?
        var finished = false
        var cancelled = false
    }

    private let destination: URL
    private let resumeDataURL: URL?
    private let expectedChecksum: String?
    private let checksumAlgorithm: ChecksumAlgorithm
    private let statusUpdate: (@MainActor (String) -> Void)?
    private let progress: @MainActor (Double) -> Void
    private let sessionConfiguration: URLSessionConfiguration
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var progressTimeNsLast: UInt64 = 0

    private static let progressIntervalNs: UInt64 = 100_000_000

    init(
        destination: URL,
        resumeDataURL: URL? = nil,
        expectedChecksum: String? = nil,
        checksumAlgorithm: ChecksumAlgorithm = .none,
        configuration: URLSessionConfiguration? = nil,
        statusUpdate: (@MainActor (String) -> Void)? = nil,
        progress: @escaping @MainActor (Double) -> Void
    ) {
        self.destination = destination
        self.resumeDataURL = resumeDataURL
        self.expectedChecksum = expectedChecksum
        self.checksumAlgorithm = checksumAlgorithm
        self.statusUpdate = statusUpdate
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
        resumeDataURL: URL? = nil,
        expectedChecksum: String? = nil,
        checksumAlgorithm: ChecksumAlgorithm = .none,
        configuration: URLSessionConfiguration? = nil,
        statusUpdate: (@MainActor (String) -> Void)? = nil,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        guard source.scheme?.lowercased() == "https" else {
            throw BaseOSStoreError.insecureRedirect
        }
        let downloader = BaseImageDownloader(
            destination: destination,
            resumeDataURL: resumeDataURL,
            expectedChecksum: expectedChecksum,
            checksumAlgorithm: checksumAlgorithm,
            configuration: configuration,
            statusUpdate: statusUpdate,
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

                    let downloadTask: URLSessionDownloadTask
                    if let resumeDataURL,
                        let resumeData = try? Data(contentsOf: resumeDataURL),
                        !resumeData.isEmpty
                    {
                        downloadTask = session.downloadTask(withResumeData: resumeData)
                    } else {
                        downloadTask = session.downloadTask(with: source)
                    }
                    s.task = downloadTask
                    downloadTask.resume()
                    return false
                }
                if shouldCancel {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let pair = self.state.withLock { s -> (URLSession?, URLSessionDownloadTask?) in
                s.cancelled = true
                return (s.session, s.task)
            }
            if let task = pair.1, let resumeDataURL = self.resumeDataURL {
                task.cancel { data in
                    if let data, !data.isEmpty {
                        Self.saveResumeData(data, to: resumeDataURL)
                    }
                    pair.0?.invalidateAndCancel()
                }
            } else {
                pair.0?.invalidateAndCancel()
            }
        }
    }

    private static func saveResumeData(_ data: Data, to url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }

    private func clearResumeData() {
        guard let resumeDataURL else { return }
        try? FileManager.default.removeItem(at: resumeDataURL)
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
            clearResumeData()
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

            if let expectedChecksum, checksumAlgorithm != .none {
                if let statusUpdate {
                    Task { @MainActor in
                        statusUpdate("Verifying image integrity…")
                    }
                }
                do {
                    try ChecksumManifestParser.verifyFile(
                        at: location,
                        expectedHex: expectedChecksum,
                        algorithm: checksumAlgorithm
                    )
                } catch {
                    clearResumeData()
                    try? fm.removeItem(at: location)
                    finish(.failure(error))
                    return
                }
            }

            try fm.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: location, to: destination)
            clearResumeData()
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
            let nsError = error as NSError
            if let resumeDataURL,
                let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
                !resumeData.isEmpty
            {
                Self.saveResumeData(resumeData, to: resumeDataURL)
            }
            let isCancelled =
                state.withLock { $0.cancelled }
                || (error as? URLError)?.code == .cancelled
                || nsError.code == NSURLErrorCancelled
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
            s.task = nil
            s.continuation = nil
            return (session, continuation)
        }
        guard let (session, continuation) = pair else { return }
        session?.finishTasksAndInvalidate()
        continuation?.resume(with: result)
    }
}

// MARK: - Pure-Swift QCOW2 v2/v3 -> Sparse Raw Converter

public enum QCOW2ConverterError: LocalizedError {
    case invalidMagic
    case unsupportedVersion(UInt32)
    case backingFileUnsupported
    case encryptedImageUnsupported
    case invalidClusterBits(UInt32)
    case corruptImage
    case unsupportedFeature
    case unsupportedCompression(UInt8)
    case outOfBoundsOffset
    case decompressionFailed
    case ioError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidMagic: return "The image is not a valid QCOW2 file."
        case .unsupportedVersion(let v): return "Unsupported QCOW2 version \(v)."
        case .backingFileUnsupported: return "QCOW2 images with external backing files are not supported."
        case .encryptedImageUnsupported: return "Encrypted QCOW2 images are not supported."
        case .invalidClusterBits(let b): return "Invalid QCOW2 cluster size (\(b) bits)."
        case .corruptImage: return "The QCOW2 image header is marked corrupt."
        case .unsupportedFeature: return "The QCOW2 image uses an unsupported incompatible feature."
        case .unsupportedCompression(let c): return "Unsupported QCOW2 compression type (\(c))."
        case .outOfBoundsOffset: return "QCOW2 table or cluster offset exceeds file bounds."
        case .decompressionFailed: return "Failed to decompress a QCOW2 cluster."
        case .ioError(let msg): return "Disk conversion failed: \(msg)"
        }
    }
}

public enum QCOW2Converter {
    private static let magic: [UInt8] = [0x51, 0x46, 0x49, 0xFB] // "QFI\xfb"
    private static let incompatDirty: UInt64 = 1 << 0
    private static let incompatCorrupt: UInt64 = 1 << 1
    private static let incompatExternalData: UInt64 = 1 << 2
    private static let incompatCompressionType: UInt64 = 1 << 3
    private static let incompatExtendedL2: UInt64 = 1 << 4
    private static let incompatSupportedMask: UInt64 = incompatDirty | incompatCompressionType
    private static let l2CompressedFlag: UInt64 = 1 << 62
    private static let l2ZeroFlag: UInt64 = 1 << 0
    private static let l2OffsetMask: UInt64 = 0x00FF_FFFF_FFFF_FE00

    public static func isQCOW2File(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 4), prefix.count == 4 else { return false }
        return Array(prefix) == magic
    }

    /// Converts a QCOW2 v2/v3 image at `sourceURL` into a sparse raw disk at `destinationURL`,
    /// growing the logical size to at least `minSizeBytes`.
    public static func convertToRaw(
        from sourceURL: URL,
        to destinationURL: URL,
        minSizeBytes: UInt64 = 0,
        progress: (@MainActor (Double) -> Void)? = nil
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try convertToRawSync(
                from: sourceURL,
                to: destinationURL,
                minSizeBytes: minSizeBytes,
                progress: progress
            )
        }.value
    }

    public static func convertToRawSync(
        from sourceURL: URL,
        to destinationURL: URL,
        minSizeBytes: UInt64 = 0,
        progress: (@MainActor (Double) -> Void)? = nil
    ) throws {
        let inFD = open(sourceURL.path, O_RDONLY)
        guard inFD >= 0 else {
            throw QCOW2ConverterError.ioError("Unable to open \(sourceURL.lastPathComponent)")
        }
        defer { close(inFD) }

        var st = stat()
        guard fstat(inFD, &st) == 0, st.st_size >= 72 else {
            throw QCOW2ConverterError.invalidMagic
        }
        let fileSize = UInt64(st.st_size)

        var header = [UInt8](repeating: 0, count: min(128, Int(fileSize)))
        try readExact(fd: inFD, buffer: &header, offset: 0)

        guard Array(header[0..<4]) == magic else { throw QCOW2ConverterError.invalidMagic }
        let version = readBE32(header, 4)
        guard version == 2 || version == 3 else {
            throw QCOW2ConverterError.unsupportedVersion(version)
        }
        if readBE64(header, 8) != 0 || readBE32(header, 16) != 0 {
            throw QCOW2ConverterError.backingFileUnsupported
        }
        let clusterBits = readBE32(header, 20)
        guard clusterBits >= 9 && clusterBits <= 21 else {
            throw QCOW2ConverterError.invalidClusterBits(clusterBits)
        }
        let clusterSize = 1 << Int(clusterBits)
        let virtualSize = readBE64(header, 24)
        if readBE32(header, 32) != 0 {
            throw QCOW2ConverterError.encryptedImageUnsupported
        }
        let l1Size = Int(readBE32(header, 36))
        let l1Offset = readBE64(header, 40)

        var compressionType: UInt8 = 0
        if version == 3 {
            guard header.count >= 104 else { throw QCOW2ConverterError.invalidMagic }
            let incompat = readBE64(header, 72)
            if (incompat & incompatCorrupt) != 0 { throw QCOW2ConverterError.corruptImage }
            if (incompat & incompatExternalData) != 0 || (incompat & incompatExtendedL2) != 0
                || (incompat & ~incompatSupportedMask) != 0
            {
                throw QCOW2ConverterError.unsupportedFeature
            }
            let headerLen = readBE32(header, 100)
            guard headerLen >= 104 && UInt64(headerLen) <= fileSize else {
                throw QCOW2ConverterError.invalidMagic
            }
            if (incompat & incompatCompressionType) != 0 {
                guard headerLen >= 105 && header.count >= 105 else {
                    throw QCOW2ConverterError.invalidMagic
                }
                compressionType = header[104]
                guard compressionType == 0 else {
                    throw QCOW2ConverterError.unsupportedCompression(compressionType)
                }
            }
        }

        if l1Size > 0 {
            let l1Bytes = UInt64(l1Size) * 8
            guard l1Offset != 0,
                (l1Offset & UInt64(clusterSize - 1)) == 0,
                l1Offset <= fileSize,
                l1Bytes <= fileSize - l1Offset
            else {
                throw QCOW2ConverterError.outOfBoundsOffset
            }
        }

        let fm = FileManager.default
        try fm.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let outFD = open(destinationURL.path, O_RDWR | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard outFD >= 0 else {
            throw QCOW2ConverterError.ioError("Could not create \(destinationURL.lastPathComponent)")
        }
        var succeeded = false
        defer {
            close(outFD)
            if !succeeded { try? fm.removeItem(at: destinationURL) }
        }

        let outputSize = max(virtualSize, minSizeBytes)
        guard ftruncate(outFD, off_t(outputSize)) == 0 else {
            throw QCOW2ConverterError.ioError("Could not resize output raw disk")
        }

        let totalClusters: UInt64 =
            virtualSize == 0 ? 0 : (virtualSize - 1) / UInt64(clusterSize) + 1
        if totalClusters == 0 || l1Size == 0 {
            fsync(outFD)
            succeeded = true
            if let progress { Task { @MainActor in progress(1.0) } }
            return
        }

        let l2EntriesPerTable = clusterSize / 8
        let maxL1Needed = Int((totalClusters - 1) / UInt64(l2EntriesPerTable) + 1)
        let l1Count = min(l1Size, maxL1Needed)
        var l1Buf = [UInt8](repeating: 0, count: l1Count * 8)
        try readExact(fd: inFD, buffer: &l1Buf, offset: l1Offset)

        var l2Buf = [UInt8](repeating: 0, count: clusterSize)
        var clusterBuf = [UInt8](repeating: 0, count: clusterSize)
        var compBuf = [UInt8](repeating: 0, count: clusterSize + 4096)
        let csizeShift = UInt64(62 - (Int(clusterBits) - 8))
        let offsetMask = (UInt64(1) << csizeShift) - 1
        let csizeMask = (UInt64(1) << (62 - csizeShift)) - 1

        var doneClusters: UInt64 = 0
        var lastProgressNs: UInt64 = 0

        for l1Idx in 0..<l1Count {
            if Task.isCancelled { throw CancellationError() }
            let l1Entry = readBE64(l1Buf, l1Idx * 8)
            let l2Offset = l1Entry & l2OffsetMask
            let baseCluster = UInt64(l1Idx) * UInt64(l2EntriesPerTable)
            let tableClusters = Int(min(totalClusters - baseCluster, UInt64(l2EntriesPerTable)))

            if l2Offset == 0 {
                doneClusters += UInt64(tableClusters)
                reportProgress(progress, done: doneClusters, total: totalClusters, lastNs: &lastProgressNs)
                continue
            }

            guard (l2Offset & UInt64(clusterSize - 1)) == 0,
                l2Offset <= fileSize,
                UInt64(clusterSize) <= fileSize - l2Offset
            else {
                throw QCOW2ConverterError.outOfBoundsOffset
            }
            try readExact(fd: inFD, buffer: &l2Buf, offset: l2Offset)

            for l2Idx in 0..<tableClusters {
                let entry = readBE64(l2Buf, l2Idx * 8)
                let virtOffset = (baseCluster + UInt64(l2Idx)) * UInt64(clusterSize)
                let validBytes = Int(min(UInt64(clusterSize), virtualSize - virtOffset))

                if (entry & l2CompressedFlag) != 0 {
                    let hostOffset = entry & offsetMask
                    let nbCSectors = ((entry >> csizeShift) & csizeMask) + 1
                    guard hostOffset < fileSize else { throw QCOW2ConverterError.outOfBoundsOffset }
                    let rawSpan = nbCSectors * 512
                    let sectorOffset = hostOffset & 511
                    guard rawSpan > sectorOffset else { throw QCOW2ConverterError.outOfBoundsOffset }
                    let maxCompBytes = rawSpan - sectorOffset
                    let readLen = Int(min(min(maxCompBytes, fileSize - hostOffset), UInt64(compBuf.count)))
                    guard readLen > 0 else { throw QCOW2ConverterError.decompressionFailed }

                    try readExact(fd: inFD, buffer: &compBuf, count: readLen, offset: hostOffset)
                    let decodedCount = clusterBuf.withUnsafeMutableBufferPointer { dst in
                        compBuf.withUnsafeBufferPointer { src in
                            compression_decode_buffer(
                                dst.baseAddress!,
                                clusterSize,
                                src.baseAddress!,
                                readLen,
                                nil,
                                COMPRESSION_ZLIB
                            )
                        }
                    }
                    guard decodedCount == clusterSize else {
                        throw QCOW2ConverterError.decompressionFailed
                    }
                    if !isAllZero(clusterBuf, count: validBytes) {
                        try writeExact(fd: outFD, buffer: clusterBuf, count: validBytes, offset: virtOffset)
                    }
                    continue
                }

                if (entry & l2ZeroFlag) != 0 { continue }
                let hostOffset = entry & l2OffsetMask
                if hostOffset == 0 { continue }
                guard (hostOffset & UInt64(clusterSize - 1)) == 0, hostOffset < fileSize else {
                    throw QCOW2ConverterError.outOfBoundsOffset
                }
                let avail = Int(min(UInt64(validBytes), fileSize - hostOffset))
                try readExact(fd: inFD, buffer: &clusterBuf, count: avail, offset: hostOffset)
                if avail < validBytes {
                    for i in avail..<validBytes { clusterBuf[i] = 0 }
                }
                if !isAllZero(clusterBuf, count: validBytes) {
                    try writeExact(fd: outFD, buffer: clusterBuf, count: validBytes, offset: virtOffset)
                }
            }

            doneClusters += UInt64(tableClusters)
            reportProgress(progress, done: doneClusters, total: totalClusters, lastNs: &lastProgressNs)
        }

        fsync(outFD)
        succeeded = true
        if let progress { Task { @MainActor in progress(1.0) } }
    }

    private static func reportProgress(
        _ progress: (@MainActor (Double) -> Void)?,
        done: UInt64,
        total: UInt64,
        lastNs: inout UInt64
    ) {
        guard let progress, total > 0 else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard done >= total || now &- lastNs >= 100_000_000 else { return }
        lastNs = now
        let fraction = min(1.0, Double(done) / Double(total))
        Task { @MainActor in progress(fraction) }
    }

    private static func isAllZero(_ buf: [UInt8], count: Int) -> Bool {
        for i in 0..<count where buf[i] != 0 { return false }
        return true
    }

    private static func readExact(
        fd: Int32,
        buffer: inout [UInt8],
        count: Int? = nil,
        offset: UInt64
    ) throws {
        let target = count ?? buffer.count
        var done = 0
        while done < target {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                let ptr = raw.baseAddress!.advanced(by: done)
                return pread(fd, ptr, target - done, off_t(offset) + off_t(done))
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw QCOW2ConverterError.ioError("pread failed (errno \(errno))")
            }
            if n == 0 { throw QCOW2ConverterError.outOfBoundsOffset }
            done += n
        }
    }

    private static func writeExact(
        fd: Int32,
        buffer: [UInt8],
        count: Int,
        offset: UInt64
    ) throws {
        var done = 0
        while done < count {
            let n = buffer.withUnsafeBytes { raw -> Int in
                let ptr = raw.baseAddress!.advanced(by: done)
                return pwrite(fd, ptr, count - done, off_t(offset) + off_t(done))
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw QCOW2ConverterError.ioError("pwrite failed (errno \(errno))")
            }
            done += n
        }
    }

    private static func readBE32(_ buf: [UInt8], _ off: Int) -> UInt32 {
        (UInt32(buf[off]) << 24) | (UInt32(buf[off + 1]) << 16)
            | (UInt32(buf[off + 2]) << 8) | UInt32(buf[off + 3])
    }

    private static func readBE64(_ buf: [UInt8], _ off: Int) -> UInt64 {
        (UInt64(readBE32(buf, off)) << 32) | UInt64(readBE32(buf, off + 4))
    }
}

// MARK: - macOS Keychain Guest Account Credential Store

public struct GuestCredentials: Codable, Equatable, Sendable {
    public var username: String
    public var password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

public enum GuestCredentialStore {
    private static let service = "as.polymath.bobrvm.guest-account"

    public static func generatePassword() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        var chars: [Character] = []
        chars.reserveCapacity(19)
        for (idx, b) in bytes.enumerated() {
            if idx > 0 && idx % 4 == 0 { chars.append("-") }
            chars.append(alphabet[Int(b) % alphabet.count])
        }
        return String(chars)
    }

    public static func discoverHostSSHPublicKeys() -> [String] {
        let sshDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        let names = ["id_ed25519.pub", "id_ecdsa.pub", "id_rsa.pub"]
        var keys: [String] = []
        for name in names {
            let url = sshDir.appendingPathComponent(name)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { keys.append(trimmed) }
        }
        return keys
    }

    public static func save(_ credentials: GuestCredentials, for vmID: UUID) {
        guard let data = try? JSONEncoder().encode(credentials) else { return }
        let account = vmID.uuidString
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            _ = SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    public static func load(for vmID: UUID) -> GuestCredentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: vmID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(GuestCredentials.self, from: data)
    }

    public static func delete(for vmID: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: vmID.uuidString,
        ]
        _ = SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Linux NoCloud (`cidata`) Seed ISO & Guest Tools Setup Builder

public struct LinuxCloudInitConfig: Equatable, Sendable {
    public var instanceID: String
    public var hostname: String
    public var username: String
    public var shell: String?
    public var password: String?
    public var sshAuthorizedKeys: [String]
    public var enableSharedFolder: Bool
    public var sharedMountPoint: String
    public var installGuestTools: Bool
    public var enableVenusShim: Bool
    public var headless: Bool
    public var useEth0NetworkConfig: Bool

    public init(
        instanceID: String,
        hostname: String,
        username: String,
        shell: String? = nil,
        password: String? = nil,
        sshAuthorizedKeys: [String] = [],
        enableSharedFolder: Bool = true,
        sharedMountPoint: String = "/mnt/shared",
        installGuestTools: Bool = true,
        enableVenusShim: Bool = false,
        headless: Bool = true,
        useEth0NetworkConfig: Bool = false
    ) {
        self.instanceID = instanceID
        self.hostname = hostname
        self.username = username
        self.shell = shell
        self.password = password
        self.sshAuthorizedKeys = sshAuthorizedKeys
        self.enableSharedFolder = enableSharedFolder
        self.sharedMountPoint = sharedMountPoint
        self.installGuestTools = installGuestTools
        self.enableVenusShim = enableVenusShim
        self.headless = headless
        self.useEth0NetworkConfig = useEth0NetworkConfig
    }
}

public enum LinuxCloudInitBuilder {
    public static var cloudInitDirectory: URL {
        DiskManager.appSupportDir.appendingPathComponent("cloud-init", isDirectory: true)
    }

    public static var guestToolsDirectory: URL {
        DiskManager.appSupportDir.appendingPathComponent("guest-tools", isDirectory: true)
    }

    public static var directBootDirectory: URL {
        DiskManager.appSupportDir.appendingPathComponent("boot", isDirectory: true)
    }

    /// Applies extracted direct-kernel boot metadata to a Linux Hypervisor `VMConfig`
    /// (clearing UEFI firmware and variable paths). When `bootInfo` is nil or `backend`
    /// is not `.hypervisor`, preserves Fast-UEFI configuration unchanged.
    public static func applyingDirectBoot(
        _ bootInfo: LinuxDirectBootInfo?,
        to config: VMConfig,
        backend: VMBackend
    ) -> VMConfig {
        guard backend == .hypervisor, let bootInfo else { return config }
        var updated = config
        updated.firmwarePath = nil
        updated.varsPath = nil
        updated.kernelPath = bootInfo.kernelPath
        updated.initrdPath = bootInfo.initrdPath
        updated.cmdline = bootInfo.cmdline
        return updated
    }

    /// Attempts direct-kernel extraction for an Express Linux Cloud disk image on
    /// Bobrvm Hypervisor, returning `nil` so callers fall back cleanly to Fast-UEFI
    /// when the image layout is unsupported or extraction fails.
    public static func tryExtractDirectBoot(
        rawDiskPath: String,
        outputDirectory: URL? = nil,
        filePrefix: String
    ) -> LinuxDirectBootInfo? {
        let directory = outputDirectory ?? directBootDirectory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return try BobrvmKit.extractLinuxBoot(
                rawDiskPath: rawDiskPath,
                outputDirectory: directory.path,
                filePrefix: filePrefix
            )
        } catch {
            return nil
        }
    }

    public static let fastBootScript: String = #"""
    #!/bin/sh
    set -eu
    if [ -f /etc/default/grub ]; then
      for kv in GRUB_TIMEOUT=0 GRUB_TIMEOUT_STYLE=hidden GRUB_RECORDFAIL_TIMEOUT=0; do
        k="${kv%%=*}"
        if grep -q "^[[:space:]]*#*${k}=" /etc/default/grub 2>/dev/null; then
          sed -i "s/^[[:space:]]*#*${k}=.*/${kv}/" /etc/default/grub 2>/dev/null || true
        else
          printf '%s\n' "$kv" >>/etc/default/grub
        fi
      done
    fi
    if [ -d /etc/default/grub.d ]; then
      printf 'GRUB_TIMEOUT=0\nGRUB_TIMEOUT_STYLE=hidden\nGRUB_RECORDFAIL_TIMEOUT=0\n' \
        >/etc/default/grub.d/99-bobrvm-fastboot.cfg
    fi
    for cfg in /boot/grub/grub.cfg /boot/grub2/grub.cfg /boot/efi/EFI/*/grub.cfg; do
      if [ -f "$cfg" ]; then
        sed -i \
          -e 's/^\([[:space:]]*set[[:space:]][[:space:]]*timeout=\).*/\10/' \
          -e 's/^\([[:space:]]*timeout=\).*/\10/' \
          -e 's/^\([[:space:]]*set[[:space:]][[:space:]]*timeout_style=\).*/\1hidden/' \
          -e 's/^\([[:space:]]*timeout_style=\).*/\1hidden/' \
          "$cfg" 2>/dev/null || true
      fi
    done
    for cfg in /boot/extlinux.conf /boot/syslinux/syslinux.cfg /boot/syslinux.cfg; do
      if [ -f "$cfg" ]; then
        sed -i \
          -e 's/^[[:space:]]*[Tt][Ii][Mm][Ee][Oo][Uu][Tt][[:space:]].*/TIMEOUT 1/' \
          -e 's/^[[:space:]]*[Pp][Rr][Oo][Mm][Pp][Tt][[:space:]].*/PROMPT 0/' \
          "$cfg" 2>/dev/null || true
      fi
    done
    for cfg in /boot/efi/loader/loader.conf /boot/loader/loader.conf; do
      if [ -f "$cfg" ]; then
        sed -i 's/^[[:space:]]*timeout[[:space:]].*/timeout 0/' "$cfg" 2>/dev/null || true
      fi
    done
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
      for u in systemd-networkd-wait-online.service NetworkManager-wait-online.service; do
        if [ -e "/usr/lib/systemd/system/$u" ] || [ -e "/lib/systemd/system/$u" ] ||
          [ -e "/etc/systemd/system/$u" ]; then
          systemctl mask "$u" >/dev/null 2>&1 || systemctl disable "$u" >/dev/null 2>&1 || true
        fi
      done
    fi
    if command -v doas >/dev/null 2>&1 || [ -d /etc/doas.d ]; then
      mkdir -p /etc/doas.d
      printf 'permit nopass :wheel\n' >/etc/doas.d/bobrvm.conf
      chmod 0640 /etc/doas.d/bobrvm.conf || true
    fi
    if [ -f /etc/dhcpcd.conf ] || [ -f /etc/alpine-release ]; then
      touch /etc/dhcpcd.conf 2>/dev/null || true
      for opt in noarp ipv4only noipv6rs noipv4ll nodelay background; do
        grep -q "^${opt}$" /etc/dhcpcd.conf 2>/dev/null || printf '%s\n' "$opt" >>/etc/dhcpcd.conf
      done
    fi
    if [ -f /etc/rc.conf ] && command -v rc-update >/dev/null 2>&1; then
      if grep -q '^[[:space:]]*#*rc_parallel=' /etc/rc.conf 2>/dev/null; then
        sed -i 's/^[[:space:]]*#*rc_parallel=.*/rc_parallel="YES"/' /etc/rc.conf 2>/dev/null || true
      else
        printf 'rc_parallel="YES"\n' >>/etc/rc.conf
      fi
    fi
    """#

    public static let guestToolsInstallScript: String = #"""
    #!/bin/sh
    set -eu
    SHARED_MOUNT="${BOBRVM_SHARED_MOUNT:-/mnt/shared}"
    INSTALL_VENUS_SHIM="${BOBRVM_VENUS_SHIM:-0}"
    INSTALL_DESKTOP="${BOBRVM_DESKTOP:-auto}"
    RUN_BACKGROUND="${BOBRVM_BACKGROUND:-0}"
    PACKAGES_ONLY=0
    LOG_FILE="${BOBRVM_GUEST_TOOLS_LOG:-/var/log/bobrvm-guest-tools.log}"
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --venus-shim) INSTALL_VENUS_SHIM=1 ;;
            --desktop) INSTALL_DESKTOP=1 ;;
            --headless) INSTALL_DESKTOP=0 ;;
            --background) RUN_BACKGROUND=1 ;;
            --packages-only) PACKAGES_ONLY=1 ;;
            --log-file) shift; [ "$#" -gt 0 ] && LOG_FILE="$1" ;;
            --shared-mount) shift; [ "$#" -gt 0 ] && SHARED_MOUNT="$1" ;;
        esac
        shift
    done
    has_cmd() { command -v "$1" >/dev/null 2>&1; }
    is_desktop_guest() {
        [ "$INSTALL_DESKTOP" = "1" ] && return 0
        [ "$INSTALL_DESKTOP" = "0" ] && return 1
        [ -n "${WAYLAND_DISPLAY:-}" ] || [ -n "${DISPLAY:-}" ] ||
            [ -d /usr/share/wayland-sessions ] || [ -d /usr/share/xsessions ]
    }
    enable_svc() {
        svc="$1"
        if has_cmd systemctl && [ -d /run/systemd/system ]; then
            if [ ! -e "/usr/lib/systemd/system/${svc}.service" ] &&
                [ ! -e "/lib/systemd/system/${svc}.service" ] &&
                [ ! -e "/etc/systemd/system/${svc}.service" ]; then
                return 1
            fi
            systemctl enable "$svc" >/dev/null 2>&1 || true
            systemctl start --no-block "$svc" >/dev/null 2>&1 || true
            return 0
        elif has_cmd rc-update; then
            [ -x "/etc/init.d/${svc}" ] || return 1
            rc-update add "$svc" default >/dev/null 2>&1 || true
            rc-service "$svc" start >/dev/null 2>&1 || true
            return 0
        fi
        return 0
    }
    configure_alpine_doas() {
        if has_cmd doas || [ -d /etc/doas.d ]; then
            mkdir -p /etc/doas.d
            printf 'permit nopass :wheel\n' >/etc/doas.d/bobrvm.conf
            chmod 0640 /etc/doas.d/bobrvm.conf || true
        fi
    }
    configure_shared_folder() {
        mkdir -p "$SHARED_MOUNT"
        FS_TYPE="9p"
        FS_OPTS="trans=virtio,version=9p2000.L,msize=1048576,nofail"
        if grep -q virtiofs /proc/filesystems 2>/dev/null || modprobe virtiofs 2>/dev/null; then
            if mount -t virtiofs host "$SHARED_MOUNT" 2>/dev/null; then
                FS_TYPE="virtiofs"
                FS_OPTS="defaults,nofail"
            fi
        fi
        if [ "$FS_TYPE" = "9p" ]; then
            modprobe 9p 2>/dev/null || true
            modprobe 9pnet_virtio 2>/dev/null || true
            mount -t 9p -o "$FS_OPTS" host "$SHARED_MOUNT" 2>/dev/null || true
        fi
        if [ -w /etc/fstab ] && ! grep -q "[[:space:]]${SHARED_MOUNT}[[:space:]]" /etc/fstab; then
            FSTAB_OPTS="$FS_OPTS"
            [ -d /run/systemd/system ] && FSTAB_OPTS="${FSTAB_OPTS},x-systemd.automount"
            printf 'host %s %s %s 0 0\n' "$SHARED_MOUNT" "$FS_TYPE" "$FSTAB_OPTS" >> /etc/fstab
        fi
    }
    install_packages() {
        [ -f /etc/NIXOS ] && return 0
        desktop_wanted=0
        if is_desktop_guest; then desktop_wanted=1; fi
        if has_cmd qemu-ga && { [ "$desktop_wanted" != "1" ] || has_cmd spice-vdagentd; }; then
            if ! has_cmd apk || has_cmd sudo || has_cmd doas; then
                enable_svc qemu-guest-agent || true
                if [ "$desktop_wanted" = "1" ]; then
                    enable_svc spice-vdagentd || enable_svc spice-vdagent || true
                fi
                return 0
            fi
        fi
        if has_cmd apt-get; then
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq || true
            pkgs="qemu-guest-agent"
            [ "$desktop_wanted" = "1" ] && pkgs="$pkgs spice-vdagent"
            apt-get install -y -qq $pkgs || apt-get install -y -qq qemu-guest-agent || true
            enable_svc qemu-guest-agent || true
            if [ "$desktop_wanted" = "1" ]; then
                enable_svc spice-vdagentd || enable_svc spice-vdagent || true
            fi
        elif has_cmd dnf; then
            pkgs="qemu-guest-agent"
            [ "$desktop_wanted" = "1" ] && pkgs="$pkgs spice-vdagent"
            dnf install -y -q $pkgs || dnf install -y -q qemu-guest-agent || true
            enable_svc qemu-guest-agent || true
            [ "$desktop_wanted" = "1" ] && enable_svc spice-vdagentd || true
        elif has_cmd zypper; then
            pkgs="qemu-guest-agent"
            [ "$desktop_wanted" = "1" ] && pkgs="$pkgs spice-vdagent"
            zypper --non-interactive install -y $pkgs ||
                zypper --non-interactive install -y qemu-guest-agent || true
            enable_svc qemu-guest-agent || true
            [ "$desktop_wanted" = "1" ] && enable_svc spice-vdagentd || true
        elif has_cmd pacman; then
            pkgs="qemu-guest-agent"
            [ "$desktop_wanted" = "1" ] && pkgs="$pkgs spice-vdagent"
            pacman -Sy --noconfirm --needed $pkgs || true
            enable_svc qemu-guest-agent || true
            [ "$desktop_wanted" = "1" ] && enable_svc spice-vdagentd || true
        elif has_cmd apk; then
            apk add --no-cache qemu-guest-agent sudo || apk add --no-cache qemu-guest-agent || true
            enable_svc qemu-guest-agent || true
        fi
    }
    install_venus_shim() {
        if [ "$INSTALL_VENUS_SHIM" = "1" ] && [ "$(getconf PAGESIZE 2>/dev/null || echo 4096)" = "4096" ]; then
            for cc_bin in cc gcc clang; do
                if has_cmd "$cc_bin"; then
                    mkdir -p /usr/local/lib/bobrvm /usr/local/bin
                    src="$(mktemp /tmp/bobrvm-venus.XXXXXX.c)"
                    cat >"$src" <<'CEOF'
    #define _GNU_SOURCE
    #include <stdarg.h>
    #include <stdint.h>
    #include <sys/syscall.h>
    #include <unistd.h>
    #define APPLE_PAGE 0x4000UL
    #define SHIM_IOC(d,t,n,s) (((unsigned)(d)<<30)|((unsigned)(s)<<16)|((unsigned)(t)<<8)|(unsigned)(n))
    struct drm_virtgpu_resource_create_blob {
        uint32_t blob_mem, blob_flags, bo_handle, res_handle;
        uint64_t size; uint32_t pad, cmd_size; uint64_t cmd, blob_id;
    };
    #define DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB SHIM_IOC(3U,'d',0x4a,sizeof(struct drm_virtgpu_resource_create_blob))
    static int fds[16], cnt;
    int ioctl(int fd, unsigned long req, ...) {
        va_list ap; va_start(ap, req); void *arg = va_arg(ap, void *); va_end(ap);
        if (req == DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB && arg) {
            struct drm_virtgpu_resource_create_blob *b = arg;
            int seen = 0; for (int i = 0; i < cnt; i++) if (fds[i] == fd) seen = 1;
            if (!seen && cnt < 16) fds[cnt++] = fd;
            if (b->blob_mem == 2u) b->size = (b->size + APPLE_PAGE - 1) & ~(APPLE_PAGE - 1);
        }
        return (int)syscall(SYS_ioctl, fd, req, arg);
    }
    void *mmap(void *a, size_t len, int p, int fl, int fd, off_t off) {
        if (fd >= 0) for (int i = 0; i < cnt; i++) if (fds[i] == fd) { len = (len + APPLE_PAGE - 1) & ~(APPLE_PAGE - 1); break; }
        return (void *)syscall(SYS_mmap, a, len, p, fl, fd, off);
    }
    void *mmap64(void *a, size_t len, int p, int fl, int fd, off_t off) __attribute__((alias("mmap")));
    CEOF
                    if "$cc_bin" -shared -fPIC -O2 -o /usr/local/lib/bobrvm/venus_align_shim.so "$src" 2>/dev/null; then
                        printf '#!/bin/sh\nexport MESA_LOADER_DRIVER_OVERRIDE="${MESA_LOADER_DRIVER_OVERRIDE:-zink}"\nexport GALLIUM_DRIVER="${GALLIUM_DRIVER:-zink}"\nexport LD_PRELOAD="/usr/local/lib/bobrvm/venus_align_shim.so${LD_PRELOAD:+:$LD_PRELOAD}"\nexec "$@"\n' >/usr/local/bin/bobrvm-venus-run
                        chmod 0755 /usr/local/bin/bobrvm-venus-run
                    fi
                    rm -f "$src"
                    break
                fi
            done
        fi
    }
    launch_background_setup() {
        case "$0" in
            /*) script_path="$0" ;;
            *) script_path="$(pwd)/$0" ;;
        esac
        if [ ! -r "$script_path" ] && [ -r /usr/local/bin/bobrvm-setup-guest-tools.sh ]; then
            script_path="/usr/local/bin/bobrvm-setup-guest-tools.sh"
        fi
        set -- /bin/sh "$script_path" --packages-only --log-file "$LOG_FILE"
        [ "$INSTALL_VENUS_SHIM" = "1" ] && set -- "$@" --venus-shim
        if [ "$INSTALL_DESKTOP" = "1" ]; then
            set -- "$@" --desktop
        elif [ "$INSTALL_DESKTOP" = "0" ]; then
            set -- "$@" --headless
        fi
        if has_cmd systemd-run && [ -d /run/systemd/system ]; then
            if has_cmd systemctl &&
                systemctl is-active --quiet bobrvm-guest-tools-setup.service 2>/dev/null; then
                return 0
            fi
            if systemd-run --no-block --collect --unit=bobrvm-guest-tools-setup "$@" >/dev/null 2>&1; then
                return 0
            fi
        fi
        (
            trap '' HUP
            exec "$@"
        ) </dev/null >/dev/null 2>&1 &
    }
    if [ "$PACKAGES_ONLY" = "1" ]; then
        if [ -n "$LOG_FILE" ]; then
            mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
            exec >>"$LOG_FILE" 2>&1 </dev/null
        fi
        install_packages
        install_venus_shim
    elif [ "$RUN_BACKGROUND" = "1" ]; then
        configure_alpine_doas
        configure_shared_folder
        launch_background_setup
    else
        configure_alpine_doas
        configure_shared_folder
        install_packages
        install_venus_shim
    fi
    """#

    public static func yamlSingleQuoted(_ value: String) -> String {
        let cleaned = value.unicodeScalars.filter { $0.value != 0 && $0.value != 0x0A && $0.value != 0x0D }
        let escaped = String(String.UnicodeScalarView(cleaned)).replacingOccurrences(of: "'", with: "''")
        return "'\(escaped)'"
    }

    public static func sanitizeHostname(_ name: String) -> String {
        var out = ""
        for scalar in name.lowercased().unicodeScalars {
            if out.count >= 48 { break }
            let v = scalar.value
            if (0x61...0x7A).contains(v) || (0x30...0x39).contains(v) {
                out.unicodeScalars.append(scalar)
            } else if !out.isEmpty && !out.hasSuffix("-") {
                out.append("-")
            }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "bobrvm-vm" : trimmed
    }

    public static func sanitizeUsername(_ name: String) -> String {
        var out = ""
        for scalar in name.lowercased().unicodeScalars {
            if out.count >= 32 { break }
            let v = scalar.value
            if (0x61...0x7A).contains(v) || (0x30...0x39).contains(v) || v == 0x5F || v == 0x2D {
                out.unicodeScalars.append(scalar)
            }
        }
        while out.hasPrefix("-") { out.removeFirst() }
        return out.isEmpty ? "bobrvm" : out
    }

    public static func sanitizeMountPoint(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), trimmed.count <= 255, !trimmed.contains("..") else {
            return "/mnt/shared"
        }
        let valid = trimmed.utf8.allSatisfy { b in
            (0x61...0x7A).contains(b) || (0x41...0x5A).contains(b)
                || (0x30...0x39).contains(b) || b == 0x2F || b == 0x5F || b == 0x2D || b == 0x2E
        }
        return valid ? trimmed : "/mnt/shared"
    }

    public static func generateMetaData(config: LinuxCloudInitConfig) -> String {
        let host = sanitizeHostname(config.hostname)
        return """
        instance-id: \(yamlSingleQuoted(config.instanceID))
        local-hostname: \(yamlSingleQuoted(host))

        """
    }

    public static func generateNetworkConfig(useEth0Only: Bool = false) -> String {
        if useEth0Only {
            return """
            version: 2
            ethernets:
              eth0:
                dhcp4: true
                dhcp6: false
                accept-ra: false

            """
        }
        return """
        version: 2
        ethernets:
          id0:
            match:
              name: "en*"
            dhcp4: true
            dhcp6: false
            accept-ra: false
            optional: true
          eth0:
            match:
              name: "eth*"
            dhcp4: true
            dhcp6: false
            accept-ra: false
            optional: true

        """
    }

    public static func generateUserData(config: LinuxCloudInitConfig) -> String {
        let user = sanitizeUsername(config.username)
        let host = sanitizeHostname(config.hostname)
        let hasPassword = !(config.password ?? "").isEmpty

        var lines: [String] = [
            "#cloud-config",
            "hostname: \(yamlSingleQuoted(host))",
            "manage_etc_hosts: true",
            "growpart:",
            "  mode: auto",
            "  devices: ['/']",
            "resize_rootfs: true",
            "ssh_genkeytypes: [ed25519]",
            "ssh_pwauth: \(hasPassword ? "true" : "false")",
            "users:",
            "  - default",
            "  - name: \(yamlSingleQuoted(user))",
            "    groups: [sudo, wheel, adm, video, render]",
            "    sudo: ALL=(ALL) NOPASSWD:ALL",
        ]
        if let rawShell = config.shell {
            let trimmedShell = rawShell.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedShell.hasPrefix("/"),
                !trimmedShell.contains(".."),
                trimmedShell.utf8.allSatisfy({
                    (0x61...0x7A).contains($0) || (0x41...0x5A).contains($0)
                        || (0x30...0x39).contains($0) || $0 == 0x2F || $0 == 0x5F
                        || $0 == 0x2D || $0 == 0x2E
                })
            {
                lines.append("    shell: \(yamlSingleQuoted(trimmedShell))")
            }
        }
        lines.append("    lock_passwd: \(hasPassword ? "false" : "true")")

        let trimmedKeys = config.sshAuthorizedKeys
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !trimmedKeys.isEmpty {
            lines.append("    ssh_authorized_keys:")
            for key in trimmedKeys {
                lines.append("      - \(yamlSingleQuoted(key))")
            }
        }

        if let password = config.password, !password.isEmpty {
            lines.append("chpasswd:")
            lines.append("  expire: false")
            lines.append("  list:")
            lines.append("    - \(yamlSingleQuoted("\(user):\(password)"))")
        }

        lines.append("write_files:")
        lines.append("  - path: /etc/cloud/cloud.cfg.d/99-bobrvm-fastboot.cfg")
        lines.append("    permissions: '0644'")
        lines.append("    content: |")
        lines.append("      datasource_list: [NoCloud, None]")
        lines.append("  - path: /usr/local/bin/bobrvm-fastboot.sh")
        lines.append("    permissions: '0755'")
        lines.append("    content: |")
        for scriptLine in fastBootScript.split(separator: "\n", omittingEmptySubsequences: false) {
            lines.append("      \(scriptLine)")
        }

        if config.installGuestTools {
            let b64 = Data(guestToolsInstallScript.utf8).base64EncodedString()
            lines.append("  - path: /usr/local/bin/bobrvm-setup-guest-tools.sh")
            lines.append("    permissions: '0755'")
            lines.append("    encoding: b64")
            lines.append("    content: |")
            var idx = b64.startIndex
            while idx < b64.endIndex {
                let end = b64.index(idx, offsetBy: 76, limitedBy: b64.endIndex) ?? b64.endIndex
                lines.append("      \(b64[idx..<end])")
                idx = end
            }
        }

        lines.append("runcmd:")
        lines.append("  - [sh, /usr/local/bin/bobrvm-fastboot.sh]")
        if !hasPassword {
            lines.append(
                "  - [sh, -c, '[ -f /etc/alpine-release ] && [ -f /etc/shadow ] && "
                    + "sed -i \"s/^$1:!!*:/$1:*:/\" /etc/shadow || true', _, \(yamlSingleQuoted(user))]"
            )
        }
        let safeMountPoint = sanitizeMountPoint(config.sharedMountPoint)
        if config.installGuestTools {
            var cmd = "[sh, /usr/local/bin/bobrvm-setup-guest-tools.sh, --background"
            if config.headless { cmd += ", --headless" }
            if config.enableVenusShim { cmd += ", --venus-shim" }
            if config.enableSharedFolder && !config.sharedMountPoint.isEmpty {
                cmd += ", --shared-mount, \(yamlSingleQuoted(safeMountPoint))"
            }
            cmd += "]"
            lines.append("  - \(cmd)")
        } else if config.enableSharedFolder && !config.sharedMountPoint.isEmpty {
            let mp = yamlSingleQuoted(safeMountPoint)
            lines.append("  - [mkdir, -p, \(mp)]")
            lines.append(
                "  - [sh, -c, 'mount -t virtiofs host \"$1\" 2>/dev/null || "
                    + "mount -t 9p -o trans=virtio,version=9p2000.L,msize=1048576 host \"$1\" || true', _, \(mp)]"
            )
        }
        lines.append(
            "  - [sh, -c, 'mkdir -p /etc/cloud && touch /etc/cloud/cloud-init.disabled; "
                + "if command -v rc-update >/dev/null 2>&1; then "
                + "for s in cloud-init-local cloud-init cloud-config cloud-final; do "
                + "rc-update del \"$s\" boot >/dev/null 2>&1 || true; "
                + "rc-update del \"$s\" default >/dev/null 2>&1 || true; "
                + "done; fi']"
        )

        return lines.joined(separator: "\n") + "\n"
    }

    /// Builds an in-memory ISO9660 + Joliet + Rock Ridge NoCloud `cidata` image.
    public static func buildCloudInitISOData(config: LinuxCloudInitConfig) throws -> Data {
        let files: [(String, Data)] = [
            ("install-guest-tools.sh", Data(guestToolsInstallScript.utf8)),
            ("meta-data", Data(generateMetaData(config: config).utf8)),
            ("network-config", Data(generateNetworkConfig(useEth0Only: config.useEth0NetworkConfig).utf8)),
            ("user-data", Data(generateUserData(config: config).utf8)),
        ]
        return try PureISO9660Writer.build(volumeLabel: "cidata", files: files)
    }

    /// Writes a NoCloud `cidata` seed ISO to Bobrvm's managed cloud-init directory.
    public static func writeSeedISO(
        config: LinuxCloudInitConfig,
        vmName: String,
        vmID: UUID = UUID()
    ) throws -> URL {
        let data = try buildCloudInitISOData(config: config)
        let fm = FileManager.default
        try fm.createDirectory(at: cloudInitDirectory, withIntermediateDirectories: true)
        let safePrefix = DiskManager.safeFilename(vmName)
        let outputURL = cloudInitDirectory.appendingPathComponent(
            "\(safePrefix)-\(vmID.uuidString.prefix(8))-cidata.iso"
        )
        try data.write(to: outputURL, options: .atomic)
        return outputURL
    }

    /// Writes a standalone Linux Guest Tools setup ISO (`BOBRVM_TOOLS`) mountable on any Linux VM.
    public static func writeGuestToolsISO(vmID: UUID = UUID()) throws -> URL {
        let readme = """
        Bobrvm Linux Guest Tools Setup
        ==============================
        Run inside the Linux guest:
          sudo mkdir -p /mnt/bobrvm-tools && sudo mount -o ro /dev/sr0 /mnt/bobrvm-tools
          sudo sh /mnt/bobrvm-tools/install-guest-tools.sh
        (Use /dev/vdb if mounted as a virtio block device.)
        """
        let files: [(String, Data)] = [
            ("README.txt", Data(readme.utf8)),
            ("install-guest-tools.sh", Data(guestToolsInstallScript.utf8)),
        ]
        let data = try PureISO9660Writer.build(volumeLabel: "BOBRVM_TOOLS", files: files)
        let fm = FileManager.default
        try fm.createDirectory(at: guestToolsDirectory, withIntermediateDirectories: true)
        let outputURL = guestToolsDirectory.appendingPathComponent(
            "bobrvm-guest-tools-\(vmID.uuidString.prefix(8)).iso"
        )
        try data.write(to: outputURL, options: .atomic)
        return outputURL
    }
}

/// Pure-Swift ECMA-119 ISO9660 + Joliet Level 3 + Rock Ridge (`SP`/`NM`) writer.
enum PureISO9660Writer {
    private static let sectorSize = 2048
    private static let pvdLBA: UInt32 = 16
    private static let svdLBA: UInt32 = 17
    private static let termLBA: UInt32 = 18
    private static let primaryLPathLBA: UInt32 = 19
    private static let primaryMPathLBA: UInt32 = 20
    private static let primaryRootLBA: UInt32 = 21
    private static let jolietLPathLBA: UInt32 = 22
    private static let jolietMPathLBA: UInt32 = 23
    private static let jolietRootLBA: UInt32 = 24
    private static let firstDataLBA: UInt32 = 25

    static func build(volumeLabel: String, files: [(String, Data)]) throws -> Data {
        var fileLBAs: [UInt32] = []
        var nextLBA = firstDataLBA
        for (_, data) in files {
            fileLBAs.append(nextLBA)
            let sectors = data.isEmpty ? 0 : UInt32((data.count + sectorSize - 1) / sectorSize)
            nextLBA += sectors
        }

        var image = [UInt8](repeating: 0, count: Int(nextLBA) * sectorSize)

        writePVD(&image, lba: pvdLBA, label: volumeLabel, totalSectors: nextLBA)
        writeJolietSVD(&image, lba: svdLBA, label: volumeLabel, totalSectors: nextLBA)

        let termOff = Int(termLBA) * sectorSize
        image[termOff] = 0xFF
        copyASCII(&image, at: termOff + 1, "CD001")
        image[termOff + 6] = 0x01

        writePathTable(&image, lba: primaryLPathLBA, rootLBA: primaryRootLBA, bigEndian: false)
        writePathTable(&image, lba: primaryMPathLBA, rootLBA: primaryRootLBA, bigEndian: true)
        writePathTable(&image, lba: jolietLPathLBA, rootLBA: jolietRootLBA, bigEndian: false)
        writePathTable(&image, lba: jolietMPathLBA, rootLBA: jolietRootLBA, bigEndian: true)

        writePrimaryRootDir(&image, files: files, lbas: fileLBAs)
        writeJolietRootDir(&image, files: files, lbas: fileLBAs)

        for (idx, (_, data)) in files.enumerated() where !data.isEmpty {
            let start = Int(fileLBAs[idx]) * sectorSize
            image.replaceSubrange(start..<(start + data.count), with: data)
        }

        return Data(image)
    }

    private static func writePVD(
        _ img: inout [UInt8],
        lba: UInt32,
        label: String,
        totalSectors: UInt32
    ) {
        let base = Int(lba) * sectorSize
        img[base] = 0x01
        copyASCII(&img, at: base + 1, "CD001")
        img[base + 6] = 0x01
        writeSpacePadded(&img, at: base + 8, length: 32, "LINUX")
        writeSpacePadded(&img, at: base + 40, length: 32, label)
        writeBoth32(&img, at: base + 80, totalSectors)
        writeBoth16(&img, at: base + 120, 1)
        writeBoth16(&img, at: base + 124, 1)
        writeBoth16(&img, at: base + 128, UInt16(sectorSize))
        writeBoth32(&img, at: base + 132, 10)
        writeLE32(&img, at: base + 140, primaryLPathLBA)
        writeBE32(&img, at: base + 148, primaryMPathLBA)
        writeRootRecord(&img, at: base + 156, rootLBA: primaryRootLBA)
        writeSpacePadded(&img, at: base + 190, length: 128, label)
        writeSpacePadded(&img, at: base + 318, length: 128, "BOBRVM")
        writeSpacePadded(&img, at: base + 446, length: 128, "BOBRVM")
        writeSpacePadded(&img, at: base + 574, length: 128, "BOBRVM CLOUD-INIT")
        writeTimestamp(&img, at: base + 813)
        writeTimestamp(&img, at: base + 830)
        img[base + 881] = 0x01
    }

    private static func writeJolietSVD(
        _ img: inout [UInt8],
        lba: UInt32,
        label: String,
        totalSectors: UInt32
    ) {
        let base = Int(lba) * sectorSize
        img[base] = 0x02
        copyASCII(&img, at: base + 1, "CD001")
        img[base + 6] = 0x01
        writeUCS2SpacePadded(&img, at: base + 8, length: 32, "LINUX")
        writeUCS2SpacePadded(&img, at: base + 40, length: 32, label)
        writeBoth32(&img, at: base + 80, totalSectors)
        img[base + 88] = 0x25
        img[base + 89] = 0x2F
        img[base + 90] = 0x45
        writeBoth16(&img, at: base + 120, 1)
        writeBoth16(&img, at: base + 124, 1)
        writeBoth16(&img, at: base + 128, UInt16(sectorSize))
        writeBoth32(&img, at: base + 132, 10)
        writeLE32(&img, at: base + 140, jolietLPathLBA)
        writeBE32(&img, at: base + 148, jolietMPathLBA)
        writeRootRecord(&img, at: base + 156, rootLBA: jolietRootLBA)
        writeUCS2SpacePadded(&img, at: base + 190, length: 128, label)
        writeUCS2SpacePadded(&img, at: base + 318, length: 128, "BOBRVM")
        writeUCS2SpacePadded(&img, at: base + 446, length: 128, "BOBRVM")
        writeUCS2SpacePadded(&img, at: base + 574, length: 128, "BOBRVM CLOUD-INIT")
        writeTimestamp(&img, at: base + 813)
        writeTimestamp(&img, at: base + 830)
        img[base + 881] = 0x01
    }

    private static func writePathTable(
        _ img: inout [UInt8],
        lba: UInt32,
        rootLBA: UInt32,
        bigEndian: Bool
    ) {
        let base = Int(lba) * sectorSize
        img[base] = 1
        img[base + 1] = 0
        if bigEndian {
            writeBE32(&img, at: base + 2, rootLBA)
            writeBE16(&img, at: base + 6, 1)
        } else {
            writeLE32(&img, at: base + 2, rootLBA)
            writeLE16(&img, at: base + 6, 1)
        }
    }

    private static func writePrimaryRootDir(
        _ img: inout [UInt8],
        files: [(String, Data)],
        lbas: [UInt32]
    ) {
        var cursor = Int(primaryRootLBA) * sectorSize
        let suspSP: [UInt8] = [0x53, 0x50, 7, 1, 0xBE, 0xEF, 0]
        cursor += writeDirEntry(
            &img, at: cursor, fileID: [0x00], lba: primaryRootLBA,
            size: UInt32(sectorSize), flags: 0x02, systemUse: suspSP
        )
        cursor += writeDirEntry(
            &img, at: cursor, fileID: [0x01], lba: primaryRootLBA,
            size: UInt32(sectorSize), flags: 0x02, systemUse: []
        )
        for (idx, (name, data)) in files.enumerated() {
            let shortID = Array(makeShortName(name, index: idx).utf8)
            let nameBytes = Array(name.utf8)
            let nmEntry: [UInt8] = [0x4E, 0x4D, UInt8(5 + nameBytes.count), 1, 0] + nameBytes
            cursor += writeDirEntry(
                &img, at: cursor, fileID: shortID, lba: lbas[idx],
                size: UInt32(data.count), flags: 0x00, systemUse: nmEntry
            )
        }
    }

    private static func writeJolietRootDir(
        _ img: inout [UInt8],
        files: [(String, Data)],
        lbas: [UInt32]
    ) {
        var cursor = Int(jolietRootLBA) * sectorSize
        cursor += writeDirEntry(
            &img, at: cursor, fileID: [0x00], lba: jolietRootLBA,
            size: UInt32(sectorSize), flags: 0x02, systemUse: []
        )
        cursor += writeDirEntry(
            &img, at: cursor, fileID: [0x01], lba: jolietRootLBA,
            size: UInt32(sectorSize), flags: 0x02, systemUse: []
        )
        for (idx, (name, data)) in files.enumerated() {
            var ucs2: [UInt8] = []
            for ch in "\(name);1".utf8 {
                ucs2.append(0)
                ucs2.append(ch)
            }
            cursor += writeDirEntry(
                &img, at: cursor, fileID: ucs2, lba: lbas[idx],
                size: UInt32(data.count), flags: 0x00, systemUse: []
            )
        }
    }

    private static func writeRootRecord(_ img: inout [UInt8], at off: Int, rootLBA: UInt32) {
        img[off] = 34
        writeBoth32(&img, at: off + 2, rootLBA)
        writeBoth32(&img, at: off + 10, UInt32(sectorSize))
        writeDirTimestamp(&img, at: off + 18)
        img[off + 25] = 0x02
        writeBoth16(&img, at: off + 28, 1)
        img[off + 32] = 1
        img[off + 33] = 0x00
    }

    private static func writeDirEntry(
        _ img: inout [UInt8],
        at off: Int,
        fileID: [UInt8],
        lba: UInt32,
        size: UInt32,
        flags: UInt8,
        systemUse: [UInt8]
    ) -> Int {
        let padAfterID = (fileID.count & 1) == 0 ? 1 : 0
        var total = 33 + fileID.count + padAfterID + systemUse.count
        if (total & 1) != 0 { total += 1 }
        img[off] = UInt8(total)
        writeBoth32(&img, at: off + 2, lba)
        writeBoth32(&img, at: off + 10, size)
        writeDirTimestamp(&img, at: off + 18)
        img[off + 25] = flags
        writeBoth16(&img, at: off + 28, 1)
        img[off + 32] = UInt8(fileID.count)
        img.replaceSubrange((off + 33)..<(off + 33 + fileID.count), with: fileID)
        if !systemUse.isEmpty {
            let suOff = off + 33 + fileID.count + padAfterID
            img.replaceSubrange(suOff..<(suOff + systemUse.count), with: systemUse)
        }
        return total
    }

    private static func makeShortName(_ name: String, index: Int) -> String {
        var chars: [Character] = []
        for ch in name.uppercased() {
            if chars.count >= 8 || ch == "." { break }
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                chars.append(ch)
            } else {
                chars.append("_")
            }
        }
        if chars.isEmpty { chars = ["F"] }
        if name.count > 8 && chars.count >= 7 {
            chars = Array(chars.prefix(6)) + ["~", Character("\(index % 10)")]
        }
        return String(chars) + ";1"
    }

    private static func copyASCII(_ img: inout [UInt8], at off: Int, _ s: String) {
        let bytes = Array(s.utf8)
        img.replaceSubrange(off..<(off + bytes.count), with: bytes)
    }

    private static func writeSpacePadded(_ img: inout [UInt8], at off: Int, length: Int, _ s: String) {
        for i in 0..<length { img[off + i] = 0x20 }
        let bytes = Array(s.utf8.prefix(length))
        img.replaceSubrange(off..<(off + bytes.count), with: bytes)
    }

    private static func writeUCS2SpacePadded(_ img: inout [UInt8], at off: Int, length: Int, _ s: String) {
        var i = 0
        while i + 1 < length {
            img[off + i] = 0x00
            img[off + i + 1] = 0x20
            i += 2
        }
        let maxChars = length / 2
        for (idx, b) in s.utf8.prefix(maxChars).enumerated() {
            img[off + idx * 2] = 0x00
            img[off + idx * 2 + 1] = b
        }
    }

    private static func writeTimestamp(_ img: inout [UInt8], at off: Int) {
        copyASCII(&img, at: off, "2026010100000000")
        img[off + 16] = 0
    }

    private static func writeDirTimestamp(_ img: inout [UInt8], at off: Int) {
        img[off] = 126
        img[off + 1] = 1
        img[off + 2] = 1
    }

    private static func writeLE16(_ img: inout [UInt8], at off: Int, _ v: UInt16) {
        img[off] = UInt8(v & 0xFF)
        img[off + 1] = UInt8(v >> 8)
    }

    private static func writeBE16(_ img: inout [UInt8], at off: Int, _ v: UInt16) {
        img[off] = UInt8(v >> 8)
        img[off + 1] = UInt8(v & 0xFF)
    }

    private static func writeBoth16(_ img: inout [UInt8], at off: Int, _ v: UInt16) {
        writeLE16(&img, at: off, v)
        writeBE16(&img, at: off + 2, v)
    }

    private static func writeLE32(_ img: inout [UInt8], at off: Int, _ v: UInt32) {
        img[off] = UInt8(v & 0xFF)
        img[off + 1] = UInt8((v >> 8) & 0xFF)
        img[off + 2] = UInt8((v >> 16) & 0xFF)
        img[off + 3] = UInt8((v >> 24) & 0xFF)
    }

    private static func writeBE32(_ img: inout [UInt8], at off: Int, _ v: UInt32) {
        img[off] = UInt8((v >> 24) & 0xFF)
        img[off + 1] = UInt8((v >> 16) & 0xFF)
        img[off + 2] = UInt8((v >> 8) & 0xFF)
        img[off + 3] = UInt8(v & 0xFF)
    }

    private static func writeBoth32(_ img: inout [UInt8], at off: Int, _ v: UInt32) {
        writeLE32(&img, at: off, v)
        writeBE32(&img, at: off + 4, v)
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

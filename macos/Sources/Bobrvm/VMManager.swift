import AppKit
import Combine
import Foundation

public enum VMManagerError: LocalizedError {
    case diskMissing(String)
    case cannotDuplicateMacOS
    case vmMustBeStopped
    case snapshotsRequireHypervisor
    case snapshotsUnsupportedForUSB
    case snapshotRequiresRunningVM
    case snapshotRestoreRequiresStoppedVM
    case snapshotNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .diskMissing(let path):
            let filename = URL(fileURLWithPath: path).lastPathComponent
            return "The virtual disk \"\(filename)\" could not be found at \(path)."
        case .cannotDuplicateMacOS:
            return "Duplicating macOS virtual machines is not supported."
        case .vmMustBeStopped:
            return "Stop the virtual machine before performing this operation."
        case .snapshotsRequireHypervisor:
            return "Managed snapshots are supported only on Bobrvm Hypervisor virtual machines."
        case .snapshotsUnsupportedForUSB:
            return "Snapshots are not supported when USB devices are attached."
        case .snapshotRequiresRunningVM:
            return "Start the virtual machine before taking a snapshot."
        case .snapshotRestoreRequiresStoppedVM:
            return "Stop the virtual machine before restoring a snapshot."
        case .snapshotNotFound(let name):
            return "The snapshot \"\(name)\" could not be found on disk."
        }
    }
}

public struct VMSnapshotRecord: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let vmID: UUID
    public let name: String
    public let createdAt: Date
    public let quiesced: Bool
    public let sizeBytes: Int64

    public var formattedSize: String {
        ByteFormatting.formatBytes(sizeBytes)
    }

    public init(
        id: UUID,
        vmID: UUID,
        name: String,
        createdAt: Date,
        quiesced: Bool,
        sizeBytes: Int64
    ) {
        self.id = id
        self.vmID = vmID
        self.name = name
        self.createdAt = createdAt
        self.quiesced = quiesced
        self.sizeBytes = sizeBytes
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case vmID
        case name
        case createdAt
        case quiesced
        case sizeBytes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        vmID = try container.decodeIfPresent(UUID.self, forKey: .vmID) ?? UUID()
        name = try container.decode(String.self, forKey: .name)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        quiesced = try container.decodeIfPresent(Bool.self, forKey: .quiesced) ?? false
        sizeBytes = try container.decodeIfPresent(Int64.self, forKey: .sizeBytes) ?? 0
    }
}

@MainActor
public final class VMManager: ObservableObject {
    private static let logger = BobrvmLogging.logger(for: VMManager.self)

    @Published public var vms: [VMInstance] = []
    @Published public private(set) var snapshotsByVM: [UUID: [VMSnapshotRecord]] = [:]
    @Published public var showingCreateVM = false
    @Published public var vmPendingEdit: VMInstance?

    weak var app: App?

    private let frameReadySubject = PassthroughSubject<Void, Never>()
    private var restartingVMIDs: Set<UUID> = []
    public var frameReadyPublisher: AnyPublisher<Void, Never> {
        frameReadySubject.eraseToAnyPublisher()
    }

    public init() {}

    public func loadExistingVMs() {
        guard let app else {
            if BobrvmLogging.warningEnabled {
                Self.logger.warning("Cannot load VMs: app not initialized")
            }
            return
        }

        let storedConfigs = VMStorage.loadAllVMs()
        if BobrvmLogging.infoEnabled {
            Self.logger.info("Found \(storedConfigs.count) stored VM(s)")
        }

        for stored in storedConfigs {
            let instance = VMInstance(
                id: stored.id,
                name: stored.name,
                config: stored.vmConfig,
                ssh: stored.ssh ?? SSHSettings(),
                app: app,
                isoPath: stored.isoPath,
                retinaEnabled: stored.retinaEnabled ?? true,
                guestSystem: stored.effectiveGuestSystem,
                backend: stored.effectiveBackend,
                creationDate: stored.effectiveCreationDate,
                macOSPlatform: stored.macOSPlatform,
                fpsLimit: stored.effectiveFpsLimit,
                throttleBackgroundFps: stored.effectiveThrottleBackgroundFps,
                displaySizingMode: stored.effectiveDisplaySizingMode,
                virtioDriversISOPath: Self.existingOptionalPath(stored.virtioDriversISOPath),
                unattendedISOPath: Self.existingOptionalPath(stored.unattendedISOPath),
                cloudInitSeedISOPath: Self.existingOptionalPath(stored.cloudInitSeedISOPath),
                prefersConsoleWindow: stored.prefersConsoleWindow ?? false,
                distroPresetID: stored.distroPresetID
            )
            vms.append(instance)
            snapshotsByVM[instance.id] = Self.loadSnapshotsFromDisk(for: instance.id)
            if BobrvmLogging.infoEnabled {
                Self.logger.info("Loaded VM: \(stored.name)")
            }
        }
    }

    public func uniqueVMName(base: String) -> String {
        Self.uniqueName(base: base, existingNames: vms.map(\.name))
    }

    public static func uniqueName(base: String, existingNames: [String]) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = trimmed.isEmpty ? "Virtual Machine" : trimmed
        let taken = Set(existingNames.map { $0.lowercased() })
        if !taken.contains(root.lowercased()) {
            return root
        }
        var suffix = 2
        while taken.contains("\(root) \(suffix)".lowercased()) {
            suffix += 1
        }
        return "\(root) \(suffix)"
    }

    @discardableResult
    public func createVM(
        id: UUID = UUID(),
        name: String,
        config: VMConfig,
        ssh: SSHSettings = SSHSettings(),
        isoPath: String? = nil,
        retinaEnabled: Bool = true,
        guestSystem: GuestSystem = .linux,
        backend: VMBackend? = nil,
        fpsLimit: Int = AppPreferences.defaultFpsLimit,
        throttleBackgroundFps: Bool = AppPreferences.defaultThrottleBackgroundFps,
        displaySizingMode: DisplaySizingMode = .matchWindow,
        virtioDriversISOPath: String? = nil,
        unattendedISOPath: String? = nil,
        cloudInitSeedISOPath: String? = nil,
        prefersConsoleWindow: Bool = false,
        distroPresetID: String? = nil
    ) throws -> VMInstance {
        guard guestSystem != .macOS, let app else {
            throw BobrvmError.invalidArgument
        }

        let resolvedVirtioISO = Self.existingOptionalPath(virtioDriversISOPath)
        let resolvedUnattendedISO = Self.existingOptionalPath(unattendedISOPath)
        let resolvedCloudInitISO = Self.existingOptionalPath(cloudInitSeedISOPath)
        let config = Self.applyingAuxiliaryOpticalMedia(
            to: GuestHardwareDefaults.resolve(for: guestSystem).applying(to: config),
            guestSystem: guestSystem,
            unattendedISOPath: resolvedUnattendedISO,
            virtioDriversISOPath: resolvedVirtioISO
        )
        let selectedBackend = backend ?? VMBackend.defaultValue(for: guestSystem)
        let runtimeConfig = try ssh.applying(to: config)
        try selectedBackend.validate(guestSystem: guestSystem, config: runtimeConfig)
        let vm = selectedBackend == .hypervisor ? try app.createVM(config: runtimeConfig) : nil
        do {
            let instance = VMInstance(
                id: id,
                name: name,
                config: config,
                ssh: ssh,
                app: app,
                vm: vm,
                isoPath: isoPath,
                retinaEnabled: retinaEnabled,
                guestSystem: guestSystem,
                backend: selectedBackend,
                fpsLimit: max(0, fpsLimit),
                throttleBackgroundFps: throttleBackgroundFps,
                displaySizingMode: displaySizingMode,
                virtioDriversISOPath: resolvedVirtioISO,
                unattendedISOPath: resolvedUnattendedISO,
                cloudInitSeedISOPath: resolvedCloudInitISO,
                prefersConsoleWindow: prefersConsoleWindow,
                distroPresetID: distroPresetID
            )
            try VMStorage.saveVM(instance)
            vms.append(instance)
            snapshotsByVM[instance.id] = []
            if BobrvmLogging.infoEnabled {
                Self.logger.info("Saved VM configuration: \(name)")
            }
            return instance
        } catch {
            vm?.destroy()
            throw error
        }
    }

    @discardableResult
    public func createMacOSVM(
        name: String,
        ipswPath: String?,
        memoryBytes: UInt64,
        vcpuCount: UInt8,
        displayWidth: UInt32,
        displayHeight: UInt32,
        diskSizeGB: Int,
        retinaEnabled: Bool,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> VMInstance {
        guard let app else { throw BobrvmError.invalidArgument }

        let id = UUID()
        let bundleURL = DiskManager.macOSBundleURL(id: id)
        do {
            let assets = try DiskManager.createMacOSAssets(
                id: id,
                diskSizeGB: diskSizeGB
            )
            let result = try await MacOSRestoreService.install(
                ipswURL: ipswPath.map(URL.init(fileURLWithPath:)),
                diskURL: assets.disk,
                auxiliaryStorageURL: assets.auxiliaryStorage,
                memoryBytes: memoryBytes,
                vcpuCount: vcpuCount,
                displayWidth: displayWidth,
                displayHeight: displayHeight,
                retinaEnabled: retinaEnabled,
                progress: progress
            )
            let instance = VMInstance(
                id: id,
                name: name,
                config: result.config,
                app: app,
                retinaEnabled: retinaEnabled,
                guestSystem: .macOS,
                backend: .virtualization,
                macOSPlatform: result.metadata,
                fpsLimit: AppPreferences.defaultFpsLimit,
                throttleBackgroundFps: AppPreferences.defaultThrottleBackgroundFps,
                displaySizingMode: .matchWindow
            )
            try VMStorage.saveVM(instance)
            vms.append(instance)
            snapshotsByVM[instance.id] = []
            if BobrvmLogging.infoEnabled {
                Self.logger.info("Installed macOS virtual machine: \(name)")
            }
            return instance
        } catch {
            try? FileManager.default.removeItem(at: bundleURL)
            throw error
        }
    }

    /// Duplicates a stopped non-macOS VM with an APFS copy-on-write clone of its disk and NVRAM.
    @discardableResult
    public func duplicateVM(_ instance: VMInstance) throws -> VMInstance {
        guard instance.guestSystem != .macOS else {
            throw VMManagerError.cannotDuplicateMacOS
        }
        guard instance.state == .stopped else {
            throw VMManagerError.vmMustBeStopped
        }
        guard let app else {
            throw BobrvmError.invalidArgument
        }
        if instance.isDiskMissing, let missingPath = instance.config.diskPath {
            throw VMManagerError.diskMissing(missingPath)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: DiskManager.appSupportDir, withIntermediateDirectories: true)

        let newID = UUID()
        let newName = uniqueVMName(base: instance.name)
        var newConfig = instance.config
        newConfig.networkMAC = VMConfig().networkMAC
        var newSSH = instance.ssh
        if newSSH.automatic {
            newSSH.port = 0
        }

        var createdFiles: [URL] = []
        do {
            if let sourceDiskPath = instance.config.diskPath, !sourceDiskPath.isEmpty {
                let sourceURL = URL(fileURLWithPath: sourceDiskPath)
                let ext = sourceURL.pathExtension.isEmpty ? "raw" : sourceURL.pathExtension
                let clonedDiskURL = DiskManager.appSupportDir.appendingPathComponent(
                    "\(newID.uuidString).\(ext)"
                )
                try fm.copyItem(at: sourceURL, to: clonedDiskURL)
                createdFiles.append(clonedDiskURL)
                newConfig.diskPath = clonedDiskURL.path
            }

            if let sourceVarsPath = instance.config.varsPath, !sourceVarsPath.isEmpty {
                let clonedVarsURL = DiskManager.appSupportDir.appendingPathComponent(
                    "\(newID.uuidString)_vars.fd"
                )
                if fm.fileExists(atPath: sourceVarsPath) {
                    try fm.copyItem(
                        at: URL(fileURLWithPath: sourceVarsPath),
                        to: clonedVarsURL
                    )
                    createdFiles.append(clonedVarsURL)
                }
                newConfig.varsPath = clonedVarsURL.path
            }

            var clonedUnattendedPath: String? = nil
            if let sourceUnattended = Self.existingOptionalPath(instance.unattendedISOPath) {
                let unattendedDir = WindowsUnattendedBuilder.unattendedDirectory
                try fm.createDirectory(at: unattendedDir, withIntermediateDirectories: true)
                let clonedISO = unattendedDir.appendingPathComponent(
                    "\(newID.uuidString)-autounattend.iso"
                )
                try fm.copyItem(at: URL(fileURLWithPath: sourceUnattended), to: clonedISO)
                createdFiles.append(clonedISO)
                clonedUnattendedPath = clonedISO.path
            }
            let resolvedVirtioISO = Self.existingOptionalPath(instance.virtioDriversISOPath)

            newConfig = Self.applyingAuxiliaryOpticalMedia(
                to: GuestHardwareDefaults.resolve(for: instance.guestSystem).applying(
                    to: newConfig
                ),
                guestSystem: instance.guestSystem,
                unattendedISOPath: clonedUnattendedPath,
                virtioDriversISOPath: resolvedVirtioISO
            )
            let runtimeConfig = try newSSH.applying(to: newConfig)
            try instance.backend.validate(guestSystem: instance.guestSystem, config: runtimeConfig)
            let vm =
                instance.backend == .hypervisor ? try app.createVM(config: runtimeConfig) : nil

            let duplicated = VMInstance(
                id: newID,
                name: newName,
                config: newConfig,
                ssh: newSSH,
                app: app,
                vm: vm,
                isoPath: instance.isoPath,
                retinaEnabled: instance.retinaEnabled,
                guestSystem: instance.guestSystem,
                backend: instance.backend,
                fpsLimit: instance.fpsLimit,
                throttleBackgroundFps: instance.throttleBackgroundFps,
                displaySizingMode: instance.displaySizingMode,
                virtioDriversISOPath: resolvedVirtioISO,
                unattendedISOPath: clonedUnattendedPath,
                cloudInitSeedISOPath: nil,
                prefersConsoleWindow: instance.prefersConsoleWindow,
                distroPresetID: instance.distroPresetID
            )
            do {
                try VMStorage.saveVM(duplicated)
            } catch {
                vm?.destroy()
                throw error
            }
            vms.append(duplicated)
            snapshotsByVM[duplicated.id] = []
            if BobrvmLogging.infoEnabled {
                Self.logger.info("Duplicated VM \(instance.name) -> \(newName)")
            }
            return duplicated
        } catch {
            for file in createdFiles {
                try? fm.removeItem(at: file)
            }
            throw error
        }
    }

    /// Returns whether `path` is inside Bobrvm's managed application support directory
    /// and outside the shared base/restore image caches.
    public nonisolated static func isManagedVMArtifactPath(_ path: String) -> Bool {
        let candidate = URL(fileURLWithPath: path)
            .standardizedFileURL.resolvingSymlinksInPath().path
        let appSupportRoot =
            DiskManager.appSupportDir
            .standardizedFileURL.resolvingSymlinksInPath().path + "/"
        guard candidate.hasPrefix(appSupportRoot) else { return false }

        let protectedRoots = [
            BaseOSStore.baseImagesDirectory,
            BaseOSStore.restoreImagesDirectory,
        ].map { $0.standardizedFileURL.resolvingSymlinksInPath().path + "/" }
        return !protectedRoots.contains(where: { candidate.hasPrefix($0) })
    }

    /// Returns managed on-disk VM artifacts (`.raw` disk, `_vars.fd`, macOS bundle,
    /// Apple Virtualization state dir) owned exclusively by `instance`.
    public func managedDiskArtifacts(for instance: VMInstance) -> [URL] {
        let fm = FileManager.default
        let otherVMs = vms.filter { $0.id != instance.id }
        let sharedPaths = Set(
            otherVMs.flatMap { vm -> [String] in
                [vm.config.diskPath, vm.config.varsPath]
                    .compactMap { $0 }
                    .map {
                        URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path
                    }
            }
        )

        var urls: [URL] = []
        var seen = Set<String>()

        func appendIfOwned(_ path: String?) {
            guard let path, !path.isEmpty, Self.isManagedVMArtifactPath(path) else { return }
            let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            guard !sharedPaths.contains(resolved.path),
                fm.fileExists(atPath: resolved.path),
                seen.insert(resolved.path).inserted
            else { return }
            urls.append(resolved)
        }

        if instance.guestSystem == .macOS {
            let bundleURL = DiskManager.macOSBundleURL(id: instance.id)
            if fm.fileExists(atPath: bundleURL.path) {
                urls.append(bundleURL)
                seen.insert(bundleURL.standardizedFileURL.resolvingSymlinksInPath().path)
            }
        } else {
            appendIfOwned(instance.config.diskPath)
            appendIfOwned(instance.config.varsPath)
            let vzDir = DiskManager.appSupportDir
                .appendingPathComponent("virtualization", isDirectory: true)
                .appendingPathComponent(instance.id.uuidString, isDirectory: true)
            if fm.fileExists(atPath: vzDir.path) {
                urls.append(vzDir)
            }
        }

        return urls
    }

    public func deleteVM(_ instance: VMInstance, deleteDiskFiles: Bool = true) async {
        let artifactsToDelete = deleteDiskFiles ? managedDiskArtifacts(for: instance) : []

        vms.removeAll { $0.id == instance.id }
        snapshotsByVM.removeValue(forKey: instance.id)
        VMStorage.deleteVM(id: instance.id)
        GuestCredentialStore.delete(for: instance.id)
        await instance.destroyForDeletion()

        let fm = FileManager.default
        let vmSnapshotsDir = Self.snapshotsDirectory(for: instance.id)
        if fm.fileExists(atPath: vmSnapshotsDir.path) {
            try? fm.removeItem(at: vmSnapshotsDir)
        }

        let managedSeedDirs = [
            WindowsUnattendedBuilder.unattendedDirectory,
            LinuxCloudInitBuilder.cloudInitDirectory,
            LinuxCloudInitBuilder.guestToolsDirectory,
        ]
        for candidate in [
            instance.unattendedISOPath,
            instance.cloudInitSeedISOPath,
            instance.isoPath,
        ].compactMap({ $0 }) {
            let url = URL(fileURLWithPath: candidate).standardizedFileURL.resolvingSymlinksInPath()
            let inSeedDir = managedSeedDirs.contains { dir in
                let root = dir.standardizedFileURL.resolvingSymlinksInPath().path + "/"
                return url.path.hasPrefix(root)
            }
            if inSeedDir {
                try? fm.removeItem(at: url)
            }
        }

        for artifactURL in artifactsToDelete {
            try? fm.removeItem(at: artifactURL)
        }
    }

    public func updateVM(
        _ instance: VMInstance,
        name: String,
        memoryGB: Int,
        vcpuCount: Int,
        vramMB: Int,
        isoPath: String?,
        displayWidth: Int,
        displayHeight: Int,
        retinaEnabled: Bool,
        networkEnabled: Bool,
        sharedNetworking: Bool,
        touchIDEnabled: Bool,
        ssh: SSHSettings,
        portForwards: [TCPForward],
        sharedFolderPath: String?,
        diskSizeGB: Int?,
        backend: VMBackend,
        boot: BootConfiguration? = nil,
        gpu3DEnabled: Bool? = nil,
        diskReadOnly: Bool? = nil,
        soundEnabled: Bool? = nil,
        sharedFolderReadOnly: Bool? = nil,
        fpsLimit: Int? = nil,
        throttleBackgroundFps: Bool? = nil,
        displaySizingMode: DisplaySizingMode? = nil,
        virtioDriversISOPath: String? = nil,
        unattendedISOPath: String? = nil
    ) throws {
        guard instance.state == .stopped else {
            throw BobrvmError.invalidState
        }

        if let diskSizeGB, let diskPath = instance.config.diskPath {
            try DiskManager.growRawDisk(path: diskPath, sizeGB: diskSizeGB)
        }

        let effectiveSharedFolder = backend == .hypervisor ? sharedFolderPath : nil
        let isVirtualization = backend == .virtualization
        var newConfig = VMConfig(
            memoryBytes: UInt64(memoryGB) * 1024 * 1024 * 1024,
            vcpuCount: UInt8(vcpuCount),
            displayWidth: UInt32(displayWidth),
            displayHeight: UInt32(displayHeight),
            gpuMemoryBytes: UInt64(vramMB) * 1024 * 1024,
            gpu3DEnabled: backend == .hypervisor
                && (gpu3DEnabled ?? instance.config.gpu3DEnabled),
            soundEnabled: backend == .hypervisor && (soundEnabled ?? instance.config.soundEnabled),
            sharedFolderReadOnly: sharedFolderReadOnly ?? instance.config.sharedFolderReadOnly,
            networkEnabled: networkEnabled,
            sharedNetworking: sharedNetworking,
            networkMAC: instance.config.networkMAC,
            touchIDEnabled: touchIDEnabled && backend == .hypervisor
                && instance.guestSystem == .linux,
            portForwards: portForwards,
            sharedFolderPath: effectiveSharedFolder,
            firmwarePath: instance.config.firmwarePath,
            varsPath: instance.config.varsPath,
            kernelPath: isVirtualization ? nil : instance.config.kernelPath,
            initrdPath: isVirtualization ? nil : instance.config.initrdPath,
            cmdline: isVirtualization ? nil : instance.config.cmdline,
            diskPath: instance.config.diskPath,
            diskReadOnly: diskReadOnly ?? instance.config.diskReadOnly,
            isoPath: isoPath,
            isoReadOnly: true
        )

        newConfig = GuestHardwareDefaults.resolve(for: instance.guestSystem).applying(to: newConfig)
        if let boot, !isVirtualization { newConfig = try boot.applying(to: newConfig) }

        let resolvedVirtioISO: String? =
            if let virtioDriversISOPath {
                Self.normalizedOptionalPath(virtioDriversISOPath)
            } else {
                instance.virtioDriversISOPath
            }
        let resolvedUnattendedISO: String? =
            if let unattendedISOPath {
                Self.normalizedOptionalPath(unattendedISOPath)
            } else {
                instance.unattendedISOPath
            }

        try replaceVM(
            instance,
            name: name,
            config: newConfig,
            ssh: ssh,
            isoPath: isoPath,
            retinaEnabled: retinaEnabled,
            backend: backend,
            fpsLimit: max(0, fpsLimit ?? instance.fpsLimit),
            throttleBackgroundFps: throttleBackgroundFps ?? instance.throttleBackgroundFps,
            displaySizingMode: displaySizingMode ?? instance.displaySizingMode,
            virtioDriversISOPath: resolvedVirtioISO,
            unattendedISOPath: resolvedUnattendedISO
        )

        if BobrvmLogging.infoEnabled {
            Self.logger.info("Updated VM configuration: \(name)")
        }
    }

    public func updateISO(_ instance: VMInstance, path: String?) throws {
        guard instance.guestSystem != .macOS else {
            throw BobrvmError.invalidArgument
        }

        var newConfig = instance.config
        newConfig.isoPath = path
        newConfig.isoReadOnly = true

        try replaceVM(
            instance,
            name: instance.name,
            config: newConfig,
            ssh: instance.ssh,
            isoPath: path,
            retinaEnabled: instance.retinaEnabled,
            backend: instance.backend,
            fpsLimit: instance.fpsLimit,
            throttleBackgroundFps: instance.throttleBackgroundFps,
            displaySizingMode: instance.displaySizingMode,
            virtioDriversISOPath: instance.virtioDriversISOPath,
            unattendedISOPath: instance.unattendedISOPath
        )

        if BobrvmLogging.infoEnabled {
            Self.logger.info("Updated ISO media for VM: \(instance.name)")
        }
    }

    public func updateVirtioDriversISO(_ instance: VMInstance, path: String?) throws {
        guard instance.guestSystem != .macOS else {
            throw BobrvmError.invalidArgument
        }
        try replaceVM(
            instance,
            name: instance.name,
            config: instance.config,
            ssh: instance.ssh,
            isoPath: instance.isoPath,
            retinaEnabled: instance.retinaEnabled,
            backend: instance.backend,
            fpsLimit: instance.fpsLimit,
            throttleBackgroundFps: instance.throttleBackgroundFps,
            displaySizingMode: instance.displaySizingMode,
            virtioDriversISOPath: Self.normalizedOptionalPath(path),
            unattendedISOPath: instance.unattendedISOPath
        )
    }

    public func clearUnattendedISO(for instance: VMInstance) throws {
        guard instance.guestSystem != .macOS else {
            throw BobrvmError.invalidArgument
        }
        try replaceVM(
            instance,
            name: instance.name,
            config: instance.config,
            ssh: instance.ssh,
            isoPath: instance.isoPath,
            retinaEnabled: instance.retinaEnabled,
            backend: instance.backend,
            fpsLimit: instance.fpsLimit,
            throttleBackgroundFps: instance.throttleBackgroundFps,
            displaySizingMode: instance.displaySizingMode,
            virtioDriversISOPath: instance.virtioDriversISOPath,
            unattendedISOPath: nil
        )
    }

    /// Detaches and removes a managed NoCloud `cidata` seed ISO after initial provisioning.
    public func ejectCloudInitSeed(for instance: VMInstance) throws {
        guard instance.guestSystem == .linux else {
            throw BobrvmError.invalidArgument
        }
        let seedPath = instance.cloudInitSeedISOPath
        var newConfig = instance.config
        let nextISOPath: String?
        if let seedPath, instance.isoPath == seedPath || newConfig.isoPath == seedPath {
            newConfig.isoPath = nil
            nextISOPath = nil
        } else {
            nextISOPath = instance.isoPath
        }
        try replaceVM(
            instance,
            name: instance.name,
            config: newConfig,
            ssh: instance.ssh,
            isoPath: nextISOPath,
            retinaEnabled: instance.retinaEnabled,
            backend: instance.backend,
            fpsLimit: instance.fpsLimit,
            throttleBackgroundFps: instance.throttleBackgroundFps,
            displaySizingMode: instance.displaySizingMode,
            virtioDriversISOPath: instance.virtioDriversISOPath,
            unattendedISOPath: instance.unattendedISOPath,
            cloudInitSeedISOPath: nil
        )
        if let seedPath {
            let url = URL(fileURLWithPath: seedPath).standardizedFileURL.resolvingSymlinksInPath()
            let root =
                LinuxCloudInitBuilder.cloudInitDirectory
                .standardizedFileURL.resolvingSymlinksInPath().path + "/"
            if url.path.hasPrefix(root) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Generates and attaches a `BOBRVM_TOOLS` ISO containing `install-guest-tools.sh`.
    @discardableResult
    public func mountGuestToolsISO(for instance: VMInstance) throws -> URL {
        guard instance.guestSystem == .linux else {
            throw BobrvmError.invalidArgument
        }
        let isoURL = try LinuxCloudInitBuilder.writeGuestToolsISO(vmID: instance.id)
        try updateISO(instance, path: isoURL.path)
        return isoURL
    }

    @discardableResult
    public func restartVM(_ vm: VMInstance) async throws -> Bool {
        guard vms.contains(where: { $0 === vm }) else { return false }
        guard restartingVMIDs.insert(vm.id).inserted else { return false }
        defer { restartingVMIDs.remove(vm.id) }

        await vm.stopAndWait()
        guard !Task.isCancelled else { return false }
        guard vms.contains(where: { $0 === vm }) else { return false }
        guard vm.state == .stopped else { throw BobrvmError.invalidState }
        try vm.start()
        return true
    }

    /// Updates FPS limit, background throttling, display sizing mode, and/or Retina in any VM state.
    public func updateDisplayPerformance(
        _ instance: VMInstance,
        fpsLimit: Int? = nil,
        throttleBackgroundFps: Bool? = nil,
        displaySizingMode: DisplaySizingMode? = nil,
        retinaEnabled: Bool? = nil
    ) throws {
        let nextFps = max(0, fpsLimit ?? instance.fpsLimit)
        let nextThrottle = throttleBackgroundFps ?? instance.throttleBackgroundFps
        let nextMode = displaySizingMode ?? instance.displaySizingMode
        let nextRetina = retinaEnabled ?? instance.retinaEnabled

        if instance.backend == .virtualization,
            instance.state != .stopped,
            nextRetina != instance.retinaEnabled
        {
            throw BobrvmError.invalidState
        }

        let previousFps = instance.fpsLimit
        let previousThrottle = instance.throttleBackgroundFps
        let previousMode = instance.displaySizingMode
        let previousRetina = instance.retinaEnabled

        instance.applyDisplayPerformance(
            fpsLimit: nextFps,
            throttleBackgroundFps: nextThrottle,
            displaySizingMode: nextMode,
            retinaEnabled: nextRetina
        )

        do {
            try VMStorage.saveVM(instance)
        } catch {
            instance.applyDisplayPerformance(
                fpsLimit: previousFps,
                throttleBackgroundFps: previousThrottle,
                displaySizingMode: previousMode,
                retinaEnabled: previousRetina
            )
            throw error
        }

        objectWillChange.send()
    }

    public func updateLiveSettings(
        _ instance: VMInstance,
        name: String,
        displayWidth: UInt32,
        displayHeight: UInt32,
        retinaEnabled: Bool
    ) throws {
        guard instance.state != .stopped else {
            throw BobrvmError.invalidState
        }
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty,
            displayWidth > 0,
            displayHeight > 0
        else {
            throw BobrvmError.invalidArgument
        }

        if instance.backend == .virtualization,
            displayWidth != instance.config.displayWidth
                || displayHeight != instance.config.displayHeight
                || retinaEnabled != instance.retinaEnabled
        {
            throw BobrvmError.invalidState
        }

        let previousName = instance.name
        let previousConfig = instance.config
        let previousRetinaEnabled = instance.retinaEnabled
        instance.applyLiveSettings(
            name: name,
            displayWidth: displayWidth,
            displayHeight: displayHeight,
            retinaEnabled: retinaEnabled
        )

        do {
            try VMStorage.saveVM(instance)
        } catch {
            instance.restoreLiveSettings(
                name: previousName,
                config: previousConfig,
                retinaEnabled: previousRetinaEnabled
            )
            throw error
        }

        objectWillChange.send()
        if BobrvmLogging.infoEnabled {
            Self.logger.info("Updated live settings for VM: \(instance.name)")
        }
    }

    // MARK: - Managed Named Snapshots

    public func snapshots(for vm: VMInstance) -> [VMSnapshotRecord] {
        if let cached = snapshotsByVM[vm.id] {
            return cached
        }
        let loaded = Self.loadSnapshotsFromDisk(for: vm.id)
        snapshotsByVM[vm.id] = loaded
        return loaded
    }

    public func createNamedSnapshot(
        for vm: VMInstance,
        name: String,
        quiesced: Bool = false
    ) async throws -> VMSnapshotRecord {
        guard vm.backend == .hypervisor else {
            throw VMManagerError.snapshotsRequireHypervisor
        }
        guard !vm.config.usbEnabled else {
            throw VMManagerError.snapshotsUnsupportedForUSB
        }
        guard vm.state == .running else {
            throw VMManagerError.snapshotRequiresRunningVM
        }

        let snapshotID = UUID()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = trimmed.isEmpty ? Self.defaultSnapshotName() : trimmed
        let directory = Self.snapshotDirectory(vmID: vm.id, snapshotID: snapshotID)

        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        do {
            try await vm.snapshot(to: directory, quiesced: quiesced)
            let sizeBytes = await Task.detached(priority: .utility) {
                Self.directoryAllocatedBytes(at: directory)
            }.value

            let record = VMSnapshotRecord(
                id: snapshotID,
                vmID: vm.id,
                name: effectiveName,
                createdAt: Date(),
                quiesced: quiesced,
                sizeBytes: sizeBytes
            )
            let metadataURL = directory.appendingPathComponent("snapshot.json")
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(record)
            try data.write(to: metadataURL, options: .atomic)

            var list = snapshots(for: vm)
            list.insert(record, at: 0)
            snapshotsByVM[vm.id] = list
            if BobrvmLogging.infoEnabled {
                Self.logger.info("Created named snapshot \(effectiveName) for VM \(vm.name)")
            }
            return record
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    public func restoreNamedSnapshot(
        _ snapshot: VMSnapshotRecord,
        for vm: VMInstance
    ) async throws {
        guard vm.backend == .hypervisor else {
            throw VMManagerError.snapshotsRequireHypervisor
        }
        guard !vm.config.usbEnabled else {
            throw VMManagerError.snapshotsUnsupportedForUSB
        }
        guard vm.state == .stopped else {
            throw VMManagerError.snapshotRestoreRequiresStoppedVM
        }
        let directory = Self.snapshotDirectory(vmID: vm.id, snapshotID: snapshot.id)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            throw VMManagerError.snapshotNotFound(snapshot.name)
        }
        try vm.restoreSnapshot(from: directory)
    }

    public func deleteNamedSnapshot(
        _ snapshot: VMSnapshotRecord,
        for vm: VMInstance
    ) throws {
        let directory = Self.snapshotDirectory(vmID: vm.id, snapshotID: snapshot.id)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        var list = snapshots(for: vm)
        list.removeAll { $0.id == snapshot.id }
        snapshotsByVM[vm.id] = list
    }

    private static var snapshotsRootDir: URL {
        DiskManager.appSupportDir.appendingPathComponent("snapshots", isDirectory: true)
    }

    private static func snapshotsDirectory(for vmID: UUID) -> URL {
        snapshotsRootDir.appendingPathComponent(vmID.uuidString, isDirectory: true)
    }

    private static func snapshotDirectory(vmID: UUID, snapshotID: UUID) -> URL {
        snapshotsDirectory(for: vmID).appendingPathComponent(
            snapshotID.uuidString,
            isDirectory: true
        )
    }

    private static func loadSnapshotsFromDisk(for vmID: UUID) -> [VMSnapshotRecord] {
        let fm = FileManager.default
        let vmDir = snapshotsDirectory(for: vmID)
        guard fm.fileExists(atPath: vmDir.path),
            let subdirs = try? fm.contentsOfDirectory(
                at: vmDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return []
        }

        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        let fallbackDecoder = JSONDecoder()

        var records: [VMSnapshotRecord] = []
        var seenIDs: Set<UUID> = []
        for dir in subdirs {
            let values = try? dir.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            guard let dirID = UUID(uuidString: dir.lastPathComponent) else { continue }
            let metaURL = dir.appendingPathComponent("snapshot.json")
            guard let data = try? Data(contentsOf: metaURL) else { continue }
            let decoded =
                (try? isoDecoder.decode(VMSnapshotRecord.self, from: data))
                ?? (try? fallbackDecoder.decode(VMSnapshotRecord.self, from: data))
            guard let decoded, decoded.id == dirID else { continue }
            guard seenIDs.insert(decoded.id).inserted else { continue }
            let normalized = VMSnapshotRecord(
                id: decoded.id,
                vmID: vmID,
                name: decoded.name,
                createdAt: decoded.createdAt,
                quiesced: decoded.quiesced,
                sizeBytes: decoded.sizeBytes
            )
            records.append(normalized)
        }
        return records.sorted { $0.createdAt > $1.createdAt }
    }

    private nonisolated static func directoryAllocatedBytes(at directory: URL) -> Int64 {
        let fm = FileManager.default
        guard
            let enumerator = fm.enumerator(
                at: directory,
                includingPropertiesForKeys: [
                    .totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey,
                ],
                options: [.skipsHiddenFiles]
            )
        else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard
                let values = try? fileURL.resourceValues(forKeys: [
                    .totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey,
                ]),
                values.isRegularFile == true
            else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }

    private static func defaultSnapshotName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return "Snapshot \(formatter.string(from: Date()))"
    }

    fileprivate nonisolated static func normalizedOptionalPath(_ path: String?) -> String? {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    fileprivate nonisolated static func existingOptionalPath(_ path: String?) -> String? {
        guard let normalized = normalizedOptionalPath(path) else {
            return nil
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir),
            !isDir.boolValue
        else {
            return nil
        }
        return normalized
    }

    nonisolated static func applyingAuxiliaryOpticalMedia(
        to config: VMConfig,
        guestSystem: GuestSystem,
        unattendedISOPath: String?,
        virtioDriversISOPath: String?
    ) -> VMConfig {
        var result = config
        if guestSystem == .windows && result.usbEnabled {
            result.disk3OpticalPath = existingOptionalPath(unattendedISOPath)
            result.disk4OpticalPath = existingOptionalPath(virtioDriversISOPath)
        } else {
            result.disk3OpticalPath = nil
            result.disk4OpticalPath = nil
        }
        return result
    }

    private func replaceVM(
        _ instance: VMInstance,
        name: String,
        config: VMConfig,
        ssh: SSHSettings,
        isoPath: String?,
        retinaEnabled: Bool,
        backend: VMBackend,
        fpsLimit: Int,
        throttleBackgroundFps: Bool,
        displaySizingMode: DisplaySizingMode,
        virtioDriversISOPath: String?,
        unattendedISOPath: String?,
        cloudInitSeedISOPath: String?? = nil
    ) throws {
        guard instance.state == .stopped else {
            throw BobrvmError.invalidState
        }

        guard let index = vms.firstIndex(where: { $0.id == instance.id }) else {
            throw BobrvmError.invalidArgument
        }

        guard let app else { throw BobrvmError.invalidArgument }
        let resolvedVirtioISO = Self.existingOptionalPath(virtioDriversISOPath)
        let resolvedUnattendedISO = Self.existingOptionalPath(unattendedISOPath)
        let resolvedCloudInitISO =
            if let explicit = cloudInitSeedISOPath {
                Self.existingOptionalPath(explicit)
            } else {
                instance.cloudInitSeedISOPath
            }
        let resolvedConfig = Self.applyingAuxiliaryOpticalMedia(
            to: config,
            guestSystem: instance.guestSystem,
            unattendedISOPath: resolvedUnattendedISO,
            virtioDriversISOPath: resolvedVirtioISO
        )
        let runtimeConfig = try ssh.applying(to: resolvedConfig)
        try backend.validate(guestSystem: instance.guestSystem, config: runtimeConfig)
        let newVM =
            backend == .hypervisor
            ? try app.createVM(config: runtimeConfig)
            : nil
        let updatedInstance = VMInstance(
            id: instance.id,
            name: name,
            config: resolvedConfig,
            ssh: ssh,
            app: app,
            vm: newVM,
            isoPath: isoPath,
            retinaEnabled: retinaEnabled,
            guestSystem: instance.guestSystem,
            backend: backend,
            creationDate: instance.creationDate,
            macOSPlatform: instance.macOSPlatform,
            fpsLimit: fpsLimit,
            throttleBackgroundFps: throttleBackgroundFps,
            displaySizingMode: displaySizingMode,
            virtioDriversISOPath: resolvedVirtioISO,
            unattendedISOPath: resolvedUnattendedISO,
            cloudInitSeedISOPath: resolvedCloudInitISO,
            prefersConsoleWindow: instance.prefersConsoleWindow,
            distroPresetID: instance.distroPresetID
        )

        do {
            try VMStorage.saveVM(updatedInstance)
        } catch {
            newVM?.destroy()
            throw error
        }

        instance.destroy()
        vms[index] = updatedInstance
    }

    public func stopAllVMs() {
        for instance in vms {
            instance.stop()
        }
    }

    func notifyFrameReady() {
        frameReadySubject.send()
    }

}

// MARK: - VM Instance

@MainActor
protocol VMRuntime: AnyObject {
    var state: VMState { get }
    var stateChanges: AnyPublisher<Void, Never> { get }

    func start() throws
    func stop()
    func stopAndWait() async
    func pause()
    func resume()
    func destroy()
}

extension VMRuntime {
    func stopAndWait() async {
        await stopAndWait(timeout: .seconds(15))
    }

    func stopAndWait(timeout: Duration) async {
        guard state != .stopped else { return }
        guard !Task.isCancelled else { return }
        stop()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while state != .stopped && !Task.isCancelled && ContinuousClock.now < deadline {
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                break
            }
        }
    }
}

extension VM: VMRuntime {
    var stateChanges: AnyPublisher<Void, Never> {
        objectWillChange.eraseToAnyPublisher()
    }
}

extension MacVirtualMachine: VMRuntime {
    var stateChanges: AnyPublisher<Void, Never> {
        objectWillChange.eraseToAnyPublisher()
    }
}

extension LinuxVirtualMachine: VMRuntime {
    var stateChanges: AnyPublisher<Void, Never> {
        objectWillChange.eraseToAnyPublisher()
    }
}

@MainActor
public final class VMInstance: ObservableObject, Identifiable, Hashable {
    public nonisolated static func == (lhs: VMInstance, rhs: VMInstance) -> Bool {
        lhs.id == rhs.id
    }

    public nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
    public let id: UUID
    @Published public private(set) var name: String
    @Published public private(set) var ssh: SSHSettings
    @Published public private(set) var config: VMConfig
    private let app: App
    private var runtime: (any VMRuntime)?
    public let isoPath: String?
    @Published public private(set) var retinaEnabled: Bool
    @Published public private(set) var fpsLimit: Int
    @Published public private(set) var throttleBackgroundFps: Bool
    @Published public private(set) var displaySizingMode: DisplaySizingMode
    @Published public private(set) var virtioDriversISOPath: String?
    @Published public private(set) var unattendedISOPath: String?
    @Published public private(set) var cloudInitSeedISOPath: String?
    public let prefersConsoleWindow: Bool
    public let distroPresetID: String?
    public let guestSystem: GuestSystem
    public let backend: VMBackend
    public let creationDate: Date
    let macOSPlatform: MacOSPlatformMetadata?

    @Published public var surface: Surface?

    private var runtimeStateCancellable: AnyCancellable?
    private var sshPortCancellable: AnyCancellable?
    private var guestIPCancellable: AnyCancellable?
    @Published private(set) var sshError: String?

    var sshAlias: String { "bobrvm-\(id.uuidString.lowercased())" }

    var guestIPv4: String? { runtimeVM?.guestIPv4 }

    var sshPort: UInt16 {
        if config.sharedNetworking { return state == .running && guestIPv4 != nil ? 22 : 0 }
        guard ssh.enabled, state == .running,
            runtimeVM?.isStopping == false
        else { return 0 }
        return runtimeVM?.forwardedPorts.first ?? 0
    }

    var sshCommand: String {
        let host = config.sharedNetworking ? (guestIPv4 ?? "<guest-ip>") : "127.0.0.1"
        return "ssh -o HostKeyAlias=\(sshAlias) -p \(sshPort) \(ssh.username)@\(host)"
    }

    /// Save a connection preference without changing the running VM's network configuration.
    func updateSSHUsername(_ username: String) throws {
        var updated = ssh
        updated.username = username
        guard updated.validUsername else { throw VMBackendError.invalidSSHUsername }
        guard updated != ssh else { return }
        let previous = ssh
        ssh = updated
        do {
            try VMStorage.saveVM(self)
        } catch {
            ssh = previous
            throw error
        }
    }

    func openSSH() {
        guard sshPort != 0, ssh.validUsername else { return }
        let directory = DiskManager.appSupportDir.appendingPathComponent("ssh", isDirectory: true)
        let script = directory.appendingPathComponent("\(id.uuidString).command")
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            try "#!/bin/sh\nexec /usr/bin/\(sshCommand)\n"
                .write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: script.path
            )
            NSWorkspace.shared.open(script)
            sshError = nil
        } catch { sshError = error.localizedDescription }
    }

    public init(
        id: UUID = UUID(),
        name: String,
        config: VMConfig,
        ssh: SSHSettings = SSHSettings(),
        app: App,
        vm: VM? = nil,
        isoPath: String? = nil,
        retinaEnabled: Bool = true,
        guestSystem: GuestSystem = .linux,
        backend: VMBackend? = nil,
        creationDate: Date = Date(),
        macOSPlatform: MacOSPlatformMetadata? = nil,
        fpsLimit: Int = 0,
        throttleBackgroundFps: Bool = false,
        displaySizingMode: DisplaySizingMode = .matchWindow,
        virtioDriversISOPath: String? = nil,
        unattendedISOPath: String? = nil,
        cloudInitSeedISOPath: String? = nil,
        prefersConsoleWindow: Bool = false,
        distroPresetID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.config = config
        self.ssh = ssh
        self.app = app
        self.runtime = vm
        self.isoPath = isoPath
        self.retinaEnabled = retinaEnabled
        self.fpsLimit = max(0, fpsLimit)
        self.throttleBackgroundFps = throttleBackgroundFps
        self.displaySizingMode = displaySizingMode
        self.virtioDriversISOPath = virtioDriversISOPath
        self.unattendedISOPath = unattendedISOPath
        self.cloudInitSeedISOPath = cloudInitSeedISOPath
        self.prefersConsoleWindow = prefersConsoleWindow
        self.distroPresetID = distroPresetID
        self.guestSystem = guestSystem
        self.backend = backend ?? VMBackend.defaultValue(for: guestSystem)
        self.creationDate = creationDate
        self.macOSPlatform = macOSPlatform

        precondition(vm == nil || self.backend == .hypervisor)
        observeRuntime()
    }

    convenience init(
        name: String,
        config: VMConfig,
        app: App,
        runtime: any VMRuntime,
        guestSystem: GuestSystem,
        backend: VMBackend
    ) {
        self.init(
            name: name,
            config: config,
            app: app,
            guestSystem: guestSystem,
            backend: backend
        )
        self.runtime = runtime
        observeRuntime()
    }

    public var state: VMState {
        runtime?.state ?? .stopped
    }

    public var vramMB: Int {
        Int(config.gpuMemoryBytes / (1024 * 1024))
    }

    public var isDiskMissing: Bool {
        guard let diskPath = config.diskPath, !diskPath.isEmpty else { return false }
        return !FileManager.default.fileExists(atPath: diskPath)
    }

    public var diskCapacityBytes: Int64? {
        guard let diskPath = config.diskPath, !diskPath.isEmpty, !isDiskMissing else {
            return nil
        }
        return DiskManager.logicalSize(path: diskPath)
    }

    public var diskAllocatedBytes: Int64? {
        guard let diskPath = config.diskPath, !diskPath.isEmpty, !isDiskMissing else {
            return nil
        }
        return DiskManager.allocatedSize(path: diskPath)
    }

    public var formattedDiskSummary: String? {
        if isDiskMissing { return "Disk missing" }
        guard let capacity = diskCapacityBytes else { return nil }
        return ByteFormatting.formatDiskUsage(
            allocatedBytes: diskAllocatedBytes,
            capacityBytes: capacity
        )
    }

    public var supportsSnapshots: Bool {
        backend == .hypervisor && !config.usbEnabled
    }

    public var guestToolsStatus: GuestToolsStatus {
        runtimeVM?.guestToolsStatus ?? .disconnected
    }

    public var isGuestManagementReady: Bool {
        runtimeVM?.isGuestManagementReady ?? false
    }

    var runtimeVM: VM? {
        runtime as? VM
    }

    var runtimeMacVM: MacVirtualMachine? {
        runtime as? MacVirtualMachine
    }

    var runtimeLinuxVZVM: LinuxVirtualMachine? {
        runtime as? LinuxVirtualMachine
    }

    public func start() throws {
        if isDiskMissing, let diskPath = config.diskPath {
            throw VMManagerError.diskMissing(diskPath)
        }
        let resolvedConfig = VMManager.applyingAuxiliaryOpticalMedia(
            to: config,
            guestSystem: guestSystem,
            unattendedISOPath: unattendedISOPath,
            virtioDriversISOPath: virtioDriversISOPath
        )
        if state == .stopped,
            resolvedConfig.disk3OpticalPath != config.disk3OpticalPath
                || resolvedConfig.disk4OpticalPath != config.disk4OpticalPath
        {
            config = resolvedConfig
            unattendedISOPath = resolvedConfig.disk3OpticalPath
            virtioDriversISOPath = resolvedConfig.disk4OpticalPath
            runtime?.destroy()
            runtime = nil
            runtimeStateCancellable = nil
        }
        try backend.validate(guestSystem: guestSystem, config: ssh.applying(to: resolvedConfig))
        let runtime: any VMRuntime
        if let existing = self.runtime {
            runtime = existing
        } else {
            runtime = try makeRuntime()
            self.runtime = runtime
            observeRuntime()
        }
        try runtime.start()
    }

    public func restoreSnapshot(from directory: URL) throws {
        guard backend == .hypervisor, state == .stopped else {
            throw BobrvmError.invalidState
        }
        guard !config.usbEnabled else {
            throw VMManagerError.snapshotsUnsupportedForUSB
        }
        try backend.validate(guestSystem: guestSystem, config: ssh.applying(to: config))
        if runtime == nil {
            runtime = try makeRuntime()
            observeRuntime()
        }
        guard let vm = runtimeVM else { throw BobrvmError.invalidState }
        try vm.restoreSnapshot(from: directory)
    }

    public func stop() {
        runtime?.stop()
    }

    public func stopAndWait() async {
        await runtime?.stopAndWait()
    }

    public func pause() {
        runtime?.pause()
    }

    public func resume() {
        runtime?.resume()
    }

    public func shutdownGracefully() {
        runtimeVM?.shutdownGracefully()
    }

    public func rebootGuest() {
        runtimeVM?.rebootGuest()
    }

    public func trimGuestFilesystems() {
        runtimeVM?.trimGuestFilesystems()
    }

    public func synchronizeGuestTime() {
        runtimeVM?.synchronizeGuestTime()
    }

    public func sendFileToGuest(_ file: URL) throws {
        guard let vm = runtimeVM else { throw BobrvmError.invalidState }
        try vm.sendFileToGuest(file)
    }

    public func snapshot(to directory: URL, quiesced: Bool) async throws {
        guard !config.usbEnabled else {
            throw VMManagerError.snapshotsUnsupportedForUSB
        }
        guard let vm = runtimeVM else { throw BobrvmError.invalidState }
        try await vm.snapshot(to: directory, quiesced: quiesced)
    }

    public func snapshotQuiesced(to directory: URL) async throws {
        guard !config.usbEnabled else {
            throw VMManagerError.snapshotsUnsupportedForUSB
        }
        guard let vm = runtimeVM else { throw BobrvmError.invalidState }
        try await vm.snapshotQuiesced(to: directory)
    }

    public func requireVM() throws -> VM {
        guard let vm = runtimeVM else { throw BobrvmError.invalidState }
        return vm
    }

    func applyLiveSettings(
        name: String,
        displayWidth: UInt32,
        displayHeight: UInt32,
        retinaEnabled: Bool
    ) {
        self.name = name
        config.displayWidth = displayWidth
        config.displayHeight = displayHeight
        self.retinaEnabled = retinaEnabled
    }

    func restoreLiveSettings(name: String, config: VMConfig, retinaEnabled: Bool) {
        self.name = name
        self.config = config
        self.retinaEnabled = retinaEnabled
    }

    func applyDisplayPerformance(
        fpsLimit: Int,
        throttleBackgroundFps: Bool,
        displaySizingMode: DisplaySizingMode,
        retinaEnabled: Bool
    ) {
        self.fpsLimit = max(0, fpsLimit)
        self.throttleBackgroundFps = throttleBackgroundFps
        self.displaySizingMode = displaySizingMode
        self.retinaEnabled = retinaEnabled
    }

    public func destroy() {
        runtimeVM?.stop()
        runtime?.destroy()
        runtime = nil
        runtimeStateCancellable = nil
    }

    func destroyForDeletion() async {
        await runtime?.stopAndWait()
        destroy()
    }

    private func makeRuntime() throws -> any VMRuntime {
        if backend == .hypervisor {
            return try app.createVM(config: ssh.applying(to: config))
        }
        if guestSystem == .macOS {
            guard let macOSPlatform else {
                throw MacVirtualMachineError.missingPlatformMetadata
            }
            return MacVirtualMachine(
                config: config,
                metadata: macOSPlatform,
                retinaEnabled: retinaEnabled
            )
        }
        return LinuxVirtualMachine(id: id, config: config)
    }

    private func observeRuntime() {
        runtimeStateCancellable = runtime?.stateChanges.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        guestIPCancellable = runtimeVM?.$guestIPv4
            .removeDuplicates()
            .sink { [weak self] _ in self?.objectWillChange.send() }
        sshPortCancellable = runtimeVM?.$forwardedPorts
            .map { $0.first ?? 0 }
            .removeDuplicates()
            .sink { [weak self] port in
                guard let self, self.ssh.enabled, self.ssh.automatic,
                    port != 0, self.ssh.port != port
                else { return }
                self.ssh.port = port
                do { try VMStorage.saveVM(self) } catch {
                    self.sshError = error.localizedDescription
                }
            }
    }
}

// MARK: - VM Storage

enum VMStorage {
    private static let configDir: URL = {
        DiskManager.appSupportDir.appendingPathComponent("configs", isDirectory: true)
    }()

    struct StoredVM: Codable {
        let id: UUID
        let name: String
        let memoryBytes: UInt64
        let vcpuCount: UInt8
        let firmwarePath: String?
        let varsPath: String?
        let kernelPath: String?
        let initrdPath: String?
        let cmdline: String?
        let diskPath: String?
        let diskReadOnly: Bool
        let isoPath: String?
        let vramMB: Int
        let gpu3DEnabled: Bool?
        let soundEnabled: Bool?
        let sharedFolderReadOnly: Bool?
        let displayWidth: UInt32?
        let displayHeight: UInt32?
        let retinaEnabled: Bool?
        let networkEnabled: Bool?
        let sharedNetworking: Bool?
        let networkMAC: [UInt8]?
        let touchIDEnabled: Bool?
        let ssh: SSHSettings?
        let portForwards: [TCPForward]?
        let sharedFolderPath: String?
        let guestSystem: GuestSystem?
        let backend: VMBackend?
        var createdAt: Date?
        let macOSPlatform: MacOSPlatformMetadata?
        let fpsLimit: Int?
        let throttleBackgroundFps: Bool?
        let displaySizingMode: DisplaySizingMode?
        let virtioDriversISOPath: String?
        let unattendedISOPath: String?
        let cloudInitSeedISOPath: String?
        let prefersConsoleWindow: Bool?
        let distroPresetID: String?

        var effectiveGuestSystem: GuestSystem {
            guestSystem ?? .linux
        }

        var effectiveBackend: VMBackend {
            backend ?? VMBackend.defaultValue(for: effectiveGuestSystem)
        }

        var effectiveCreationDate: Date {
            createdAt ?? .distantPast
        }

        var effectiveFpsLimit: Int {
            max(0, fpsLimit ?? 0)
        }

        var effectiveThrottleBackgroundFps: Bool {
            throttleBackgroundFps ?? false
        }

        var effectiveDisplaySizingMode: DisplaySizingMode {
            displaySizingMode ?? .matchWindow
        }

        var vmConfig: VMConfig {
            let storedFirmware: String? = firmwarePath.flatMap { path -> String? in
                guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
                    return nil
                }
                return path
            }
            let bundledFirmware = Bundle.main.path(forResource: "QEMU_EFI", ofType: "fd")

            // A configured kernel selects direct Linux boot; firmware and
            // direct boot are mutually exclusive in the core configuration.
            let effectiveFirmwarePath =
                guestSystem == .macOS
                ? nil
                : kernelPath == nil ? storedFirmware ?? bundledFirmware : nil

            let effectiveVarsPath: String? =
                guestSystem == .macOS
                ? nil
                : varsPath
                    ?? {
                        let safeName = DiskManager.safeFilename(name)
                        return DiskManager.appSupportDir
                            .appendingPathComponent("\(safeName)_vars.fd")
                            .path
                    }()

            let config = VMConfig(
                memoryBytes: memoryBytes,
                vcpuCount: vcpuCount,
                displayWidth: displayWidth ?? 1280,
                displayHeight: displayHeight ?? 800,
                gpuMemoryBytes: UInt64(vramMB) * 1024 * 1024,
                gpu3DEnabled: gpu3DEnabled ?? false,
                soundEnabled: soundEnabled ?? false,
                sharedFolderReadOnly: sharedFolderReadOnly ?? false,
                networkEnabled: networkEnabled ?? true,
                sharedNetworking: sharedNetworking ?? false,
                networkMAC: networkMAC,
                touchIDEnabled: touchIDEnabled ?? false,
                portForwards: portForwards ?? [],
                sharedFolderPath: sharedFolderPath,
                firmwarePath: effectiveFirmwarePath,
                varsPath: effectiveVarsPath,
                kernelPath: kernelPath,
                initrdPath: initrdPath,
                cmdline: cmdline,
                diskPath: diskPath,
                diskReadOnly: diskReadOnly,
                isoPath: isoPath,
                isoReadOnly: true
            )
            return VMManager.applyingAuxiliaryOpticalMedia(
                to: GuestHardwareDefaults.resolve(for: effectiveGuestSystem).applying(to: config),
                guestSystem: effectiveGuestSystem,
                unattendedISOPath: unattendedISOPath,
                virtioDriversISOPath: virtioDriversISOPath
            )
        }

        @MainActor
        init(from instance: VMInstance) {
            self.id = instance.id
            self.name = instance.name
            self.memoryBytes = instance.config.memoryBytes
            self.vcpuCount = instance.config.vcpuCount
            self.firmwarePath = instance.config.firmwarePath
            self.varsPath = instance.config.varsPath
            self.kernelPath = instance.config.kernelPath
            self.initrdPath = instance.config.initrdPath
            self.cmdline = instance.config.cmdline
            self.diskPath = instance.config.diskPath
            self.diskReadOnly = instance.config.diskReadOnly
            self.isoPath = instance.config.isoPath ?? instance.isoPath
            self.vramMB = instance.vramMB
            self.gpu3DEnabled = instance.config.gpu3DEnabled
            self.soundEnabled = instance.config.soundEnabled
            self.sharedFolderReadOnly = instance.config.sharedFolderReadOnly
            self.displayWidth = instance.config.displayWidth
            self.displayHeight = instance.config.displayHeight
            self.retinaEnabled = instance.retinaEnabled
            self.networkEnabled = instance.config.networkEnabled
            self.sharedNetworking = instance.config.sharedNetworking
            self.networkMAC = instance.config.networkMAC
            self.touchIDEnabled = instance.config.touchIDEnabled
            self.ssh = instance.ssh
            self.portForwards = instance.config.portForwards
            self.sharedFolderPath = instance.config.sharedFolderPath
            self.guestSystem = instance.guestSystem
            self.backend = instance.backend
            self.createdAt = instance.creationDate
            self.macOSPlatform = instance.macOSPlatform
            self.fpsLimit = instance.fpsLimit
            self.throttleBackgroundFps = instance.throttleBackgroundFps
            self.displaySizingMode = instance.displaySizingMode
            self.virtioDriversISOPath = instance.virtioDriversISOPath
            self.unattendedISOPath = instance.unattendedISOPath
            self.cloudInitSeedISOPath = instance.cloudInitSeedISOPath
            self.prefersConsoleWindow = instance.prefersConsoleWindow
            self.distroPresetID = instance.distroPresetID
        }
    }

    @MainActor
    static func saveVM(_ instance: VMInstance) throws {
        let fm = FileManager.default

        if !fm.fileExists(atPath: configDir.path) {
            try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        }

        let stored = StoredVM(from: instance)
        let data = try JSONEncoder().encode(stored)
        let filePath = configDir.appendingPathComponent("\(instance.id.uuidString).json")
        try data.write(to: filePath, options: .atomic)
    }

    static func loadAllVMs() -> [StoredVM] {
        let fm = FileManager.default

        guard fm.fileExists(atPath: configDir.path) else {
            return []
        }

        var results: [StoredVM] = []

        guard
            let files = try? fm.contentsOfDirectory(
                at: configDir,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey]
            )
        else {
            return []
        }

        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                var stored = try? JSONDecoder().decode(StoredVM.self, from: data)
            else {
                continue
            }

            if stored.createdAt == nil {
                let values = try? file.resourceValues(
                    forKeys: [.creationDateKey, .contentModificationDateKey]
                )
                stored.createdAt = values?.creationDate ?? values?.contentModificationDate
            }

            results.append(stored)
        }

        return results
    }

    static func deleteVM(id: UUID) {
        let filePath = configDir.appendingPathComponent("\(id.uuidString).json")
        try? FileManager.default.removeItem(at: filePath)
    }
}

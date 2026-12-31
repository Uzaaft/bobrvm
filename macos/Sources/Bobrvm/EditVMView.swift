import AppKit
import SwiftUI
import UniformTypeIdentifiers

private enum EditVMTab: String, CaseIterable, Identifiable {
    case general
    case hardwareDisplay
    case storage
    case networkSharing
    case snapshots
    case aiAgents
    case bootAdvanced

    var id: Self { self }

    var title: String {
        switch self {
        case .general: return "General"
        case .hardwareDisplay: return "Hardware & Display"
        case .storage: return "Storage"
        case .networkSharing: return "Network & Sharing"
        case .snapshots: return "Snapshots"
        case .aiAgents: return "AI Agents"
        case .bootAdvanced: return "Boot & Advanced"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape.fill"
        case .hardwareDisplay: return "cpu.fill"
        case .storage: return "internaldrive.fill"
        case .networkSharing: return "network"
        case .snapshots: return "clock.arrow.circlepath"
        case .aiAgents: return "sparkles"
        case .bootAdvanced: return "terminal.fill"
        }
    }

    var iconColor: Color {
        switch self {
        case .general: return .gray
        case .hardwareDisplay: return .indigo
        case .storage: return .blue
        case .networkSharing: return .teal
        case .snapshots: return .orange
        case .aiAgents: return .pink
        case .bootAdvanced: return .purple
        }
    }
}

struct EditVMView: View {
    struct DisplayPerformanceDraft: Equatable {
        var fpsLimit: Int
        var throttleBackgroundFps: Bool
        var displaySizingMode: DisplaySizingMode
        var retinaEnabled: Bool

        private(set) var didEditFPSLimit = false
        private(set) var didEditThrottleBackground = false
        private(set) var didEditDisplaySizing = false
        private(set) var didEditRetinaEnabled = false

        @MainActor
        init(from instance: VMInstance) {
            fpsLimit = instance.fpsLimit
            throttleBackgroundFps = instance.throttleBackgroundFps
            displaySizingMode = instance.displaySizingMode
            retinaEnabled = instance.retinaEnabled
        }

        mutating func setFPSLimit(_ value: Int) -> Bool {
            guard value != fpsLimit else { return false }
            fpsLimit = value
            didEditFPSLimit = true
            return true
        }

        mutating func setThrottleBackground(_ value: Bool) -> Bool {
            guard value != throttleBackgroundFps else { return false }
            throttleBackgroundFps = value
            didEditThrottleBackground = true
            return true
        }

        mutating func setDisplaySizingMode(_ value: DisplaySizingMode) -> Bool {
            guard value != displaySizingMode else { return false }
            displaySizingMode = value
            didEditDisplaySizing = true
            return true
        }

        mutating func setRetinaEnabled(_ value: Bool) -> Bool {
            guard value != retinaEnabled else { return false }
            retinaEnabled = value
            didEditRetinaEnabled = true
            return true
        }

        @MainActor
        mutating func syncUntouched(from instance: VMInstance) {
            if !didEditFPSLimit { fpsLimit = instance.fpsLimit }
            if !didEditThrottleBackground {
                throttleBackgroundFps = instance.throttleBackgroundFps
            }
            if !didEditDisplaySizing { displaySizingMode = instance.displaySizingMode }
            if !didEditRetinaEnabled { retinaEnabled = instance.retinaEnabled }
        }

        var hasDisplayPerformanceEdits: Bool {
            didEditFPSLimit || didEditThrottleBackground || didEditDisplaySizing
                || didEditRetinaEnabled
        }

        var fpsLimitUpdate: Int? { didEditFPSLimit ? fpsLimit : nil }
        var throttleBackgroundUpdate: Bool? {
            didEditThrottleBackground ? throttleBackgroundFps : nil
        }
        var displaySizingUpdate: DisplaySizingMode? {
            didEditDisplaySizing ? displaySizingMode : nil
        }
        var retinaUpdate: Bool? { didEditRetinaEnabled ? retinaEnabled : nil }

        @MainActor
        func effectiveRetina(for instance: VMInstance) -> Bool {
            didEditRetinaEnabled ? retinaEnabled : instance.retinaEnabled
        }
    }

    @EnvironmentObject var vmManager: VMManager
    @Environment(\.dismiss) var dismiss
    @Environment(\.openWindow) private var openWindow

    @ObservedObject var vmInstance: VMInstance

    @State private var selectedTab: EditVMTab = .general
    @State private var boot: BootConfiguration
    @State private var name: String
    @State private var backend: VMBackend
    @State private var isoPath: String
    @State private var virtioDriversISOPath: String
    @State private var unattendedISOPath: String
    @State private var memoryGB: Double
    @State private var vcpuCount: Double
    @State private var vramMB: Double
    @State private var gpu3DEnabled: Bool
    @State private var diskReadOnly: Bool
    @State private var soundEnabled: Bool
    @State private var sharedFolderReadOnly: Bool
    @State private var resolution: DisplayResolution
    @State private var displayDraft: DisplayPerformanceDraft
    @State private var networkEnabled: Bool
    @State private var sharedNetworking: Bool
    @State private var touchIDEnabled: Bool
    @State private var ssh: SSHSettings
    @State private var portForwards: [TCPForward]
    @State private var sharedFolderPath: String
    @State private var diskSizeGB: Double

    @State private var newSnapshotName = ""
    @State private var snapshotQuiesced = false
    @State private var isSnapshotWorking = false
    @State private var showAgentControlMask: Bool

    @State private var showingError = false
    @State private var errorMessage = ""
    @State private var isSaving = false
    @State private var hasChanges = false

    private let systemInfo = SystemInfo()

    private var isRunning: Bool {
        vmInstance.state != .stopped
    }

    private var hostRefreshHz: Int {
        max(60, NSScreen.main?.maximumFramesPerSecond ?? 60)
    }

    init(vmInstance: VMInstance) {
        self._vmInstance = ObservedObject(wrappedValue: vmInstance)
        _boot = State(initialValue: BootConfiguration(config: vmInstance.config))
        _name = State(initialValue: vmInstance.name)
        _backend = State(initialValue: vmInstance.backend)
        _isoPath = State(initialValue: vmInstance.isoPath ?? "")
        _virtioDriversISOPath = State(initialValue: vmInstance.virtioDriversISOPath ?? "")
        _unattendedISOPath = State(initialValue: vmInstance.unattendedISOPath ?? "")
        _memoryGB = State(
            initialValue: Double(vmInstance.config.memoryBytes) / (1024 * 1024 * 1024))
        _vcpuCount = State(initialValue: Double(vmInstance.config.vcpuCount))
        _vramMB = State(initialValue: Double(vmInstance.vramMB))
        _gpu3DEnabled = State(initialValue: vmInstance.config.gpu3DEnabled)
        _diskReadOnly = State(initialValue: vmInstance.config.diskReadOnly)
        _soundEnabled = State(initialValue: vmInstance.config.soundEnabled)
        _sharedFolderReadOnly = State(initialValue: vmInstance.config.sharedFolderReadOnly)
        _resolution = State(
            initialValue: DisplayResolution(
                width: vmInstance.config.displayWidth,
                height: vmInstance.config.displayHeight
            ))
        _displayDraft = State(initialValue: DisplayPerformanceDraft(from: vmInstance))
        _networkEnabled = State(initialValue: vmInstance.config.networkEnabled)
        _sharedNetworking = State(initialValue: vmInstance.config.sharedNetworking)
        _touchIDEnabled = State(initialValue: vmInstance.config.touchIDEnabled)
        _ssh = State(initialValue: vmInstance.ssh)
        _portForwards = State(initialValue: vmInstance.config.portForwards)
        _sharedFolderPath = State(initialValue: vmInstance.config.sharedFolderPath ?? "")
        _diskSizeGB = State(
            initialValue: Double(
                vmInstance.config.diskPath.flatMap(DiskManager.sizeGB(path:)) ?? 8
            ))
        _showAgentControlMask = State(
            initialValue: AgentMaskPreferences.showsControlMask(for: vmInstance.id)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar
                    .frame(width: 212)
                Divider()
                detailPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            footerBar
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 720, idealWidth: 760, minHeight: 500, idealHeight: 540)
        .onChange(of: vmInstance.fpsLimit) { _, _ in
            displayDraft.syncUntouched(from: vmInstance)
        }
        .onChange(of: vmInstance.throttleBackgroundFps) { _, _ in
            displayDraft.syncUntouched(from: vmInstance)
        }
        .onChange(of: vmInstance.displaySizingMode) { _, _ in
            displayDraft.syncUntouched(from: vmInstance)
        }
        .onChange(of: vmInstance.retinaEnabled) { _, _ in
            displayDraft.syncUntouched(from: vmInstance)
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: AgentMaskPreferences.didChangeNotification
            )
        ) { notification in
            if let changedID = notification.userInfo?[
                AgentMaskPreferences.vmIDUserInfoKey
            ] as? UUID,
                changedID == vmInstance.id
            {
                showAgentControlMask = AgentMaskPreferences.showsControlMask(
                    for: vmInstance.id
                )
            }
        }
        .alert("Error", isPresented: $showingError) {
            Button("OK") {}
        } message: {
            Text(errorMessage)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                GuestSystemIcon(
                    system: vmInstance.guestSystem,
                    size: 28,
                    statusDotState: vmInstance.state
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(name.isEmpty ? vmInstance.name : name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(vmInstance.guestSystem.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 14)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(EditVMTab.allCases) { tab in
                    SidebarTabButton(
                        title: tab.title,
                        systemImage: tab.systemImage,
                        iconColor: tab.iconColor,
                        isSelected: selectedTab == tab
                    ) {
                        selectedTab = tab
                    }
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 0)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(selectedTab.title)
                        .font(.title3.weight(.semibold))
                    Text("Virtual Machine Settings · \(vmInstance.name)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isRunning && selectedTab != .snapshots && selectedTab != .aiAgents {
                    LockedBadge(label: selectedTab == .hardwareDisplay ? "Partially Live" : "Running")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 12)

            if isRunning && selectedTab != .snapshots && selectedTab != .aiAgents {
                RunningVMBanner(state: vmInstance.state)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }

            Group {
                switch selectedTab {
                case .general:
                    generalTab
                case .hardwareDisplay:
                    hardwareDisplayTab
                case .storage:
                    storageTab
                case .networkSharing:
                    networkSharingTab
                case .snapshots:
                    snapshotsTab
                case .aiAgents:
                    aiAgentsTab
                case .bootAdvanced:
                    bootAdvancedTab
                }
            }
            .disabled(isSaving)
        }
    }

    private var footerBar: some View {
        HStack {
            Button("Cancel", role: .cancel) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .disabled(isSaving)

            Spacer()

            if isSaving {
                ProgressView()
                    .controlSize(.small)
                    .padding(.trailing, 4)
                    .accessibilityLabel("Saving changes")
            }

            Button(isRunning ? "Apply" : "Save") {
                saveChanges()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!hasChanges || !isValid || isSaving)
        }
        .padding(16)
    }

    // MARK: - Tabs

    private var generalTab: some View {
        Form {
            Section("Identity") {
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: name) { hasChanges = true }

                LabeledContent("Status") {
                    VMStateBadge(state: vmInstance.state)
                }

                LabeledContent("Operating System") {
                    Text(vmInstance.guestSystem.displayName)
                        .foregroundStyle(.secondary)
                }

                LabeledContent("Backend") {
                    Text(backend.displayName)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Details") {
                LabeledContent("Created") {
                    Text(vmInstance.creationDate.formatted(date: .abbreviated, time: .shortened))
                        .foregroundStyle(.secondary)
                }

                LabeledContent("VM Identifier") {
                    Text(vmInstance.id.uuidString)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .contentMargins(.vertical, 8, for: .scrollContent)
    }

    private var hardwareDisplayTab: some View {
        Form {
            Section {
                if isRunning {
                    ReadOnlyConfigRow(
                        label: "Memory",
                        value: "\(Int(memoryGB)) GB",
                        icon: "memorychip"
                    )
                    ReadOnlyConfigRow(
                        label: "CPU cores",
                        value: "\(Int(vcpuCount)) cores",
                        icon: "cpu"
                    )
                } else {
                    EditSliderRow(
                        title: "Memory",
                        valueText: "\(Int(memoryGB)) GB",
                        value: $memoryGB,
                        range: memoryRangeGB,
                        step: 1,
                        footer: "\(systemInfo.totalMemoryGB) GB installed on this Mac."
                    )
                    .onChange(of: memoryGB) { hasChanges = true }

                    EditSliderRow(
                        title: "CPU cores",
                        valueText: "\(Int(vcpuCount)) \(Int(vcpuCount) == 1 ? "core" : "cores")",
                        value: $vcpuCount,
                        range: vcpuRange,
                        step: 1,
                        footer: "\(systemInfo.cpuCount) cores available on this Mac."
                    )
                    .onChange(of: vcpuCount) { hasChanges = true }
                }
            } header: {
                LockableSectionHeader(title: "CPU & Memory", isLocked: isRunning)
            }

            Section {
                if backend == .hypervisor {
                    let gpuCaps = GPUCapabilities.current
                    Toggle(gpuCaps.toggleTitle, isOn: $gpu3DEnabled)
                        .disabled(isRunning)
                        .onChange(of: gpu3DEnabled) { hasChanges = true }
                    Text(gpuCaps.toggleDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                graphicsMemoryRow
            } header: {
                LockableSectionHeader(title: "Graphics", isLocked: isRunning)
            }

            Section {
                if isRunning && backend == .virtualization {
                    ReadOnlyConfigRow(
                        label: "Display mode",
                        value: displayDraft.displaySizingMode.displayName,
                        icon: "display"
                    )
                    ReadOnlyConfigRow(
                        label: "Maximum resolution",
                        value: resolution.label,
                        icon: "display"
                    )
                    ReadOnlyConfigRow(
                        label: "Retina resolution",
                        value: displayDraft.retinaEnabled ? "Full" : "Standard",
                        icon: "display.2"
                    )
                } else {
                    Picker("Display mode", selection: displaySizingBinding) {
                        Text("Match Window").tag(DisplaySizingMode.matchWindow)
                        Divider()
                        ForEach(DisplaySizingMode.presets) { preset in
                            Text(preset.displayName).tag(preset.mode)
                        }
                    }
                    .pickerStyle(.menu)

                    Picker("Maximum guest resolution", selection: $resolution) {
                        ForEach(DisplayResolution.presets) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .pickerStyle(.menu)
                    .onChange(of: resolution) { hasChanges = true }

                    Toggle("Use full resolution on Retina displays", isOn: retinaBinding)
                }

                if backend == .hypervisor {
                    Picker("Frame rate limit", selection: fpsLimitBinding) {
                        Text("Off (Uncapped)").tag(0)
                        ForEach(fpsOptions, id: \.self) { limit in
                            Text("\(limit) fps").tag(limit)
                        }
                    }
                    .pickerStyle(.menu)

                    Toggle("Throttle frame rate in background", isOn: throttleBackgroundBinding)
                }
            } header: {
                LockableSectionHeader(
                    title: "Display & Frame Rate",
                    isLocked: isRunning && backend == .virtualization
                )
            } footer: {
                if isRunning {
                    Text(graphicsFooter)
                }
            }

            if backend == .hypervisor {
                Section {
                    Toggle("Sound playback", isOn: $soundEnabled)
                        .disabled(isRunning)
                        .onChange(of: soundEnabled) { hasChanges = true }
                } header: {
                    LockableSectionHeader(title: "Audio", isLocked: isRunning)
                }

                Section {
                    Toggle(
                        "Swap Command and Control keys",
                        isOn: Binding(
                            get: { VMInputPreferences.swapCommandAndControl(for: vmInstance.id) },
                            set: { VMInputPreferences.setSwapCommandAndControl($0, for: vmInstance.id) }
                        )
                    )
                    Toggle(
                        "Natural scrolling",
                        isOn: Binding(
                            get: { VMInputPreferences.naturalScrolling(for: vmInstance.id) },
                            set: { VMInputPreferences.setNaturalScrolling($0, for: vmInstance.id) }
                        )
                    )
                } header: {
                    Text("Keyboard & Trackpad")
                } footer: {
                    Text(
                        "Applies immediately to keyboard shortcuts and trackpad scrolling inside the virtual machine."
                    )
                }
            }
        }
        .formStyle(.grouped)
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .contentMargins(.vertical, 8, for: .scrollContent)
    }

    private var storageTab: some View {
        Form {
            Section {
                if let diskPath = vmInstance.config.diskPath {
                    diskImageRow(path: diskPath)

                    if vmInstance.isDiskMissing {
                        Label(
                            "Disk file not found at \(diskPath)",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }

                    if vmInstance.guestSystem == .linux {
                        Toggle("Read-only disk", isOn: $diskReadOnly)
                            .disabled(isRunning)
                            .onChange(of: diskReadOnly) { hasChanges = true }
                    }

                    if canGrowDisk && !isRunning && !vmInstance.isDiskMissing {
                        EditSliderRow(
                            title: "Maximum disk size",
                            valueText: ByteFormatting.formatGB(Int(diskSizeGB)),
                            value: $diskSizeGB,
                            range: Double(currentDiskSizeGB)...Double(max(1024, currentDiskSizeGB)),
                            step: 1,
                            footer: "The disk can grow, but cannot be safely shrunk."
                        )
                        .onChange(of: diskSizeGB) { hasChanges = true }
                    }
                } else {
                    LabeledContent("Disk image") {
                        Text("None").foregroundStyle(.secondary)
                    }
                }
            } header: {
                LockableSectionHeader(title: "Primary Disk", isLocked: isRunning)
            } footer: {
                Text(storageFooter)
            }

            if vmInstance.guestSystem != .macOS {
                Section {
                    FilePickerField(label: "CD/DVD image", path: $isoPath, types: [.iso])
                        .disabled(isRunning)
                        .onChange(of: isoPath) { hasChanges = true }

                    if vmInstance.guestSystem == .windows && backend == .hypervisor {
                        FilePickerField(
                            label: "VirtIO drivers ISO",
                            path: $virtioDriversISOPath,
                            types: [.iso]
                        )
                        .disabled(isRunning)
                        .onChange(of: virtioDriversISOPath) { hasChanges = true }

                        if vmInstance.unattendedISOPath != nil || !unattendedISOPath.isEmpty {
                            LabeledContent("Unattended setup ISO") {
                                HStack(spacing: 8) {
                                    Text(
                                        unattendedISOPath.isEmpty
                                            ? "Ejected"
                                            : URL(fileURLWithPath: unattendedISOPath)
                                                .lastPathComponent
                                    )
                                    .foregroundStyle(
                                        unattendedISOPath.isEmpty ? .secondary : .primary
                                    )
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(unattendedISOPath)

                                    if !unattendedISOPath.isEmpty {
                                        Button("Eject") {
                                            unattendedISOPath = ""
                                            hasChanges = true
                                        }
                                        .disabled(isRunning)
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    LockableSectionHeader(title: "Optical Media", isLocked: isRunning)
                }
            }
        }
        .formStyle(.grouped)
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .contentMargins(.vertical, 8, for: .scrollContent)
    }

    private var networkSharingTab: some View {
        Form {
            Section {
                Toggle("Connect network adapter", isOn: $networkEnabled)
                    .disabled(isRunning)
                    .onChange(of: networkEnabled) { hasChanges = true }

                if backend == .hypervisor {
                    Picker("Networking", selection: $sharedNetworking) {
                        Text("Shared with this Mac").tag(true)
                        Text("User networking (port forwards)").tag(false)
                    }
                    .disabled(isRunning)
                    .onChange(of: sharedNetworking) {
                        if sharedNetworking { portForwards.removeAll() }
                        hasChanges = true
                    }
                    if sharedNetworking { NetworkHelperControls() }
                }

                LabeledContent("Connection") {
                    Text(
                        backend == .virtualization
                            ? "Apple NAT"
                            : sharedNetworking ? "Shared network" : "User NAT"
                    )
                    .foregroundStyle(.secondary)
                }

                if backend == .hypervisor && !sharedNetworking {
                    forwardingSettings
                }
            } header: {
                LockableSectionHeader(title: "Network", isLocked: isRunning)
            } footer: {
                Text(networkFooter)
            }

            if vmInstance.guestSystem != .macOS {
                Section {
                    if backend == .hypervisor {
                        FilePickerField(
                            label: "Shared folder",
                            path: $sharedFolderPath,
                            types: [],
                            selectDirectories: true
                        )
                        .disabled(isRunning)
                        .onChange(of: sharedFolderPath) { hasChanges = true }

                        Toggle("Read-only shared folder", isOn: $sharedFolderReadOnly)
                            .disabled(isRunning || sharedFolderPath.isEmpty)
                            .onChange(of: sharedFolderReadOnly) { hasChanges = true }
                    } else {
                        LabeledContent("Shared folder") {
                            Text("Not available with Apple Virtualization")
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    LockableSectionHeader(title: "Shared Folders", isLocked: isRunning)
                }
            }

            if vmInstance.guestSystem == .linux {
                Section {
                    Toggle("Attach fingerprint reader (Touch ID)", isOn: $touchIDEnabled)
                        .disabled(isRunning || backend != .hypervisor)
                        .onChange(of: touchIDEnabled) { hasChanges = true }
                } header: {
                    LockableSectionHeader(title: "Authentication", isLocked: isRunning)
                } footer: {
                    Text(touchIDFooter)
                }
            }
        }
        .formStyle(.grouped)
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .contentMargins(.vertical, 8, for: .scrollContent)
    }

    private var snapshotsTab: some View {
        Form {
            if !vmInstance.supportsSnapshots {
                Section {
                    Label(
                        "Snapshots require the Bobrvm Hypervisor backend.",
                        systemImage: "info.circle"
                    )
                    .foregroundStyle(.secondary)
                }
            } else {
                if vmInstance.state == .running {
                    Section("New Snapshot") {
                        HStack(spacing: 8) {
                            TextField("Snapshot name", text: $newSnapshotName)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { takeSnapshot() }
                            Button("Take Snapshot") {
                                takeSnapshot()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isSnapshotWorking)
                        }
                        if vmInstance.guestSystem != .macOS {
                            Toggle("Quiesce guest filesystems", isOn: $snapshotQuiesced)
                                .disabled(!vmInstance.isGuestManagementReady || isSnapshotWorking)
                        }
                    }
                }

                let records = vmManager.snapshots(for: vmInstance)
                Section {
                    if records.isEmpty {
                        Text("No snapshots saved for this virtual machine.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(records) { snapshot in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(snapshot.name)
                                            .font(.body.weight(.medium))
                                        if snapshot.quiesced {
                                            Text("Quiesced")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.quaternary, in: Capsule())
                                        }
                                    }
                                    Text(
                                        "\(snapshot.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(snapshot.formattedSize)"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                }
                                Spacer()
                                Button("Restore") {
                                    confirmRestore(snapshot)
                                }
                                .buttonStyle(.bordered)
                                .disabled(vmInstance.state != .stopped || isSnapshotWorking)

                                Button(role: .destructive) {
                                    deleteSnapshot(snapshot)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .disabled(isSnapshotWorking)
                                .help("Delete snapshot")
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Saved Snapshots")
                        Spacer()
                        if isSnapshotWorking {
                            ProgressView().controlSize(.small)
                        }
                    }
                } footer: {
                    Text(
                        vmInstance.state == .running
                            ? "Stop the virtual machine to restore a saved snapshot."
                            : "Start the virtual machine to take new snapshots."
                    )
                }
            }
        }
        .formStyle(.grouped)
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .contentMargins(.vertical, 8, for: .scrollContent)
    }

    private var aiAgentsTab: some View {
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? vmInstance.name : name
        return Form {
            MCPAgentsSectionView(
                scope: .vm(id: vmInstance.id, name: displayName),
                sectionTitle: "Scoped Single-VM MCP",
                footerText:
                    "Restricts the AI agent exclusively to \(displayName) "
                    + "(--vm \(vmInstance.id.uuidString)), blocking access to other VMs.",
                showScopedCommandCopy: true
            )

            Section {
                Toggle(
                    "Show Agent Control Mask when controlled remotely",
                    isOn: $showAgentControlMask
                )
                .onChange(of: showAgentControlMask) { _, enabled in
                    if AgentMaskPreferences.showsControlMask(for: vmInstance.id) != enabled {
                        AgentMaskPreferences.setShowsControlMask(enabled, for: vmInstance.id)
                    }
                }
            } header: {
                Text("Agent Control & Safety")
            } footer: {
                Text(
                    "Blocks accidental clicks and keyboard input into the VM display while an "
                        + "AI agent is acting. Click Take Control at any time to dismiss the lock."
                )
            }
        }
        .formStyle(.grouped)
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .contentMargins(.vertical, 8, for: .scrollContent)
        .onAppear {
            showAgentControlMask = AgentMaskPreferences.showsControlMask(for: vmInstance.id)
        }
    }

    private var bootAdvancedTab: some View {
        Form {
            if vmInstance.guestSystem.supportedBackends.count > 1 {
                Section {
                    VMBackendSelectionView(
                        selection: $backend,
                        guestSystem: vmInstance.guestSystem,
                        disabled: isRunning
                    )
                    .onChange(of: backend) { _, selected in
                        if selected == .virtualization {
                            gpu3DEnabled = false
                            soundEnabled = false
                            sharedFolderPath = ""
                            touchIDEnabled = false
                            ssh.enabled = false
                            portForwards = []
                        }
                        hasChanges = true
                    }
                } header: {
                    LockableSectionHeader(title: "Virtualization Backend", isLocked: isRunning)
                } footer: {
                    Text("Changing backend performs a cold boot; backend-specific state is not reused.")
                }
            } else {
                Section("Virtualization Backend") {
                    LabeledContent("Engine") {
                        Text(backend.displayName)
                            .foregroundStyle(.secondary)
                    }
                    Text(backend.selectionDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if vmInstance.guestSystem == .linux && backend == .hypervisor {
                Section {
                    BootConfigurationFields(boot: $boot)
                } header: {
                    LockableSectionHeader(title: "Boot Configuration", isLocked: isRunning)
                }
                .disabled(isRunning)
                .onChange(of: boot.mode) { hasChanges = true }
                .onChange(of: boot.kernel) { hasChanges = true }
                .onChange(of: boot.initrd) { hasChanges = true }
                .onChange(of: boot.arguments) { hasChanges = true }
                .onChange(of: boot.firmware) { hasChanges = true }
                .onChange(of: boot.variables) { hasChanges = true }
            }

            Section("Paths & Diagnostics") {
                if let diskPath = vmInstance.config.diskPath {
                    LabeledContent("Disk path") {
                        Text(diskPath)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
                if vmInstance.config.networkMAC.count == 6 {
                    let mac = vmInstance.config.networkMAC
                    LabeledContent("MAC address") {
                        Text(mac.map { String(format: "%02X", $0) }.joined(separator: ":"))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .contentMargins(.vertical, 8, for: .scrollContent)
    }

    // MARK: - Subviews

    @ViewBuilder
    private var graphicsMemoryRow: some View {
        if vmInstance.guestSystem == .macOS {
            LabeledContent("Graphics") {
                Text("Apple accelerated graphics")
                    .foregroundStyle(.secondary)
            }
        } else if backend == .virtualization {
            LabeledContent("Graphics") {
                Text("Apple compatibility display")
                    .foregroundStyle(.secondary)
            }
        } else if isRunning {
            ReadOnlyConfigRow(
                label: "Shared graphics memory",
                value: "\(Int(vramMB)) MB",
                icon: "display.2"
            )
        } else {
            EditSliderRow(
                title: "Shared graphics memory",
                valueText: "\(Int(vramMB)) MB",
                value: $vramMB,
                range: vramRangeMB,
                step: 64,
                footer: "Memory reserved for the virtual graphics device."
            )
            .onChange(of: vramMB) { hasChanges = true }
        }
    }

    private var forwardingSettings: some View {
        DisclosureGroup("Advanced: Port Forwarding") {
            Toggle("Forward SSH to this Mac", isOn: $ssh.enabled)
            if ssh.enabled {
                Toggle("Choose SSH port automatically", isOn: $ssh.automatic)
                if !ssh.automatic {
                    TextField("SSH host port", value: $ssh.port, format: .number)
                }
            }
            ForEach($portForwards) { $forward in
                VStack(alignment: .leading) {
                    HStack {
                        TextField("Host port", value: $forward.hostPort, format: .number)
                        Image(systemName: "arrow.right")
                        TextField("Guest port", value: $forward.guestPort, format: .number)
                        Button("Remove", systemImage: "minus.circle") {
                            portForwards.removeAll { $0.id == forward.id }
                        }
                        .labelStyle(.iconOnly)
                    }
                    Toggle("Allow LAN access", isOn: $forward.allowLAN)
                }
            }
            Button("Add TCP port forward", systemImage: "plus") {
                portForwards.append(TCPForward())
            }
            .disabled(portForwards.count >= 7)
            Text("Ports are accessible only from this Mac unless LAN access is enabled.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(isRunning || !networkEnabled)
        .onChange(of: ssh) { hasChanges = true }
        .onChange(of: portForwards) { hasChanges = true }
    }

    private func diskImageRow(path: String) -> some View {
        LabeledContent("Disk image") {
            VStack(alignment: .trailing, spacing: 3) {
                Text(URL(fileURLWithPath: path).lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let capacity = DiskManager.logicalSize(path: path) {
                    let allocated = DiskManager.allocatedSize(path: path)
                    Text(
                        ByteFormatting.formatDiskUsage(
                            allocatedBytes: allocated,
                            capacityBytes: capacity
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
            }
        }
    }

    // MARK: - Helpers & Actions

    private var displaySizingBinding: Binding<DisplaySizingMode> {
        Binding(
            get: { displayDraft.displaySizingMode },
            set: { newValue in
                if displayDraft.setDisplaySizingMode(newValue) {
                    hasChanges = true
                }
            }
        )
    }

    private var retinaBinding: Binding<Bool> {
        Binding(
            get: { displayDraft.retinaEnabled },
            set: { newValue in
                if displayDraft.setRetinaEnabled(newValue) {
                    hasChanges = true
                }
            }
        )
    }

    private var fpsLimitBinding: Binding<Int> {
        Binding(
            get: { displayDraft.fpsLimit },
            set: { newValue in
                if displayDraft.setFPSLimit(newValue) {
                    hasChanges = true
                }
            }
        )
    }

    private var throttleBackgroundBinding: Binding<Bool> {
        Binding(
            get: { displayDraft.throttleBackgroundFps },
            set: { newValue in
                if displayDraft.setThrottleBackground(newValue) {
                    hasChanges = true
                }
            }
        )
    }

    private var fpsOptions: [Int] {
        var options = VMSurfaceView.fpsLimitOptions(for: hostRefreshHz)
        if displayDraft.fpsLimit > 0 && !options.contains(displayDraft.fpsLimit) {
            options.append(displayDraft.fpsLimit)
            options.sort(by: >)
        }
        return options
    }

    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var currentDiskSizeGB: Int {
        vmInstance.config.diskPath.flatMap(DiskManager.sizeGB(path:)) ?? 8
    }

    private var canGrowDisk: Bool {
        !diskReadOnly
            && (vmInstance.config.diskPath.map {
                URL(fileURLWithPath: $0).pathExtension.lowercased() == "raw"
            } ?? false)
    }

    private var memoryRangeGB: ClosedRange<Double> {
        let configuredGB = Double(vmInstance.config.memoryBytes) / (1024 * 1024 * 1024)
        return min(1, configuredGB)...max(Double(systemInfo.maxMemoryGB), configuredGB)
    }

    private var vcpuRange: ClosedRange<Double> {
        let configured = Double(vmInstance.config.vcpuCount)
        return min(1, configured)...max(Double(systemInfo.cpuCount), configured)
    }

    private var vramRangeMB: ClosedRange<Double> {
        let configuredMB = Double(vmInstance.vramMB)
        return min(64, configuredMB)...max(2048, configuredMB)
    }

    private var touchIDFooter: String {
        if isRunning {
            return "Stop the VM to add or remove its Touch ID device."
        }
        if backend != .hypervisor {
            return "The fingerprint reader requires the Bobrvm Hypervisor backend."
        }
        return "The reader uses this Mac’s native Touch ID prompt for Linux authentication."
    }

    private var storageFooter: String {
        if vmInstance.guestSystem == .macOS {
            return "Bobrvm doesn’t currently support changing storage for macOS virtual machines."
        }
        if isRunning {
            return "Stop the VM to change attached storage or optical media."
        }
        if canGrowDisk {
            return "Raw disk capacity may only be increased while the VM is stopped."
        }
        return "This disk format cannot be resized by Bobrvm."
    }

    private var graphicsFooter: String {
        if backend == .virtualization {
            return "Stop the VM to change its display configuration."
        }
        return "Display mode, Retina scaling, and frame rate limits apply immediately."
    }

    private var networkFooter: String {
        if isRunning {
            return "Stop the VM to connect or disconnect its network adapter."
        }
        return backend == .virtualization
            ? "Uses Apple’s NAT to share this Mac’s internet connection."
            : "Uses Bobrvm’s built-in NAT to share this Mac’s internet connection."
    }

    private func takeSnapshot() {
        let trimmed = newSnapshotName.trimmingCharacters(in: .whitespacesAndNewlines)
        let label =
            trimmed.isEmpty
            ? "Snapshot \(Date().formatted(date: .abbreviated, time: .shortened))"
            : trimmed
        let useQuiesced = snapshotQuiesced && vmInstance.isGuestManagementReady
        isSnapshotWorking = true
        Task {
            do {
                _ = try await vmManager.createNamedSnapshot(
                    for: vmInstance,
                    name: label,
                    quiesced: useQuiesced
                )
                newSnapshotName = ""
            } catch {
                errorMessage = error.localizedDescription
                showingError = true
            }
            isSnapshotWorking = false
        }
    }

    private func confirmRestore(_ snapshot: VMSnapshotRecord) {
        let alert = NSAlert()
        alert.messageText = "Restore \"\(snapshot.name)\"?"
        alert.informativeText =
            "This replaces \(vmInstance.name)’s writable disk with the snapshot from "
            + "\(snapshot.createdAt.formatted(date: .abbreviated, time: .shortened)) "
            + "and resumes saved memory. Unsaved changes since that snapshot will be lost."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[1].keyEquivalent = "\r"
        alert.buttons[0].keyEquivalent = ""
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        isSnapshotWorking = true
        Task {
            do {
                try await vmManager.restoreNamedSnapshot(snapshot, for: vmInstance)
                openWindow(id: "vm-display", value: vmInstance.id)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                showingError = true
            }
            isSnapshotWorking = false
        }
    }

    private func deleteSnapshot(_ snapshot: VMSnapshotRecord) {
        do {
            try vmManager.deleteNamedSnapshot(snapshot, for: vmInstance)
        } catch {
            errorMessage = error.localizedDescription
            showingError = true
        }
    }

    @MainActor
    static func applyLiveEdits(
        vmManager: VMManager,
        vmInstance: VMInstance,
        name: String,
        displayWidth: UInt32,
        displayHeight: UInt32,
        backend: VMBackend,
        displayDraft: DisplayPerformanceDraft
    ) throws {
        try vmManager.updateLiveSettings(
            vmInstance,
            name: name,
            displayWidth: displayWidth,
            displayHeight: displayHeight,
            retinaEnabled: displayDraft.effectiveRetina(for: vmInstance)
        )
        if backend == .hypervisor && displayDraft.hasDisplayPerformanceEdits {
            try vmManager.updateDisplayPerformance(
                vmInstance,
                fpsLimit: displayDraft.fpsLimitUpdate,
                throttleBackgroundFps: displayDraft.throttleBackgroundUpdate,
                displaySizingMode: displayDraft.displaySizingUpdate,
                retinaEnabled: displayDraft.retinaUpdate
            )
        }
    }

    private func saveChanges() {
        isSaving = true

        do {
            if isRunning {
                try Self.applyLiveEdits(
                    vmManager: vmManager,
                    vmInstance: vmInstance,
                    name: name,
                    displayWidth: resolution.width,
                    displayHeight: resolution.height,
                    backend: backend,
                    displayDraft: displayDraft
                )
            } else {
                try vmManager.updateVM(
                    vmInstance,
                    name: name,
                    memoryGB: Int(memoryGB),
                    vcpuCount: Int(vcpuCount),
                    vramMB: Int(vramMB),
                    isoPath: isoPath.isEmpty ? nil : isoPath,
                    displayWidth: Int(resolution.width),
                    displayHeight: Int(resolution.height),
                    retinaEnabled: displayDraft.effectiveRetina(for: vmInstance),
                    networkEnabled: networkEnabled,
                    sharedNetworking: sharedNetworking,
                    touchIDEnabled: touchIDEnabled,
                    ssh: ssh,
                    portForwards: portForwards,
                    sharedFolderPath: sharedFolderPath.isEmpty ? nil : sharedFolderPath,
                    diskSizeGB: canGrowDisk && !vmInstance.isDiskMissing ? Int(diskSizeGB) : nil,
                    backend: backend,
                    boot: vmInstance.guestSystem == .linux && backend == .hypervisor ? boot : nil,
                    gpu3DEnabled: gpu3DEnabled,
                    diskReadOnly: diskReadOnly,
                    soundEnabled: soundEnabled,
                    sharedFolderReadOnly: sharedFolderReadOnly,
                    fpsLimit: displayDraft.fpsLimitUpdate,
                    throttleBackgroundFps: displayDraft.throttleBackgroundUpdate,
                    displaySizingMode: displayDraft.displaySizingUpdate,
                    virtioDriversISOPath: virtioDriversISOPath,
                    unattendedISOPath: unattendedISOPath
                )
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            showingError = true
            isSaving = false
        }
    }
}

struct SidebarTabButton: View {
    let title: String
    let systemImage: String
    let iconColor: Color
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(
                        iconColor.gradient,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )

                Text(title)
                    .font(.body.weight(isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                backgroundFill,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private var backgroundFill: Color {
        if isSelected {
            return Color.accentColor.opacity(0.18)
        }
        if isHovered {
            return Color.primary.opacity(0.06)
        }
        return .clear
    }
}

private struct EditSliderRow: View {
    let title: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let footer: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(valueText)
                    .fontWeight(.medium)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range, step: step)
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .accessibilityLabel(title)
                .accessibilityValue(valueText)
            Text(footer)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

private struct RunningVMBanner: View {
    let state: VMState

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbolName)
                .font(.title3)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))

                Text("Live-safe display and name settings remain editable; stop the VM to change hardware.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Image(systemName: "lock.fill")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(tint.opacity(0.25), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    private var symbolName: String {
        state == .paused ? "pause.circle.fill" : "play.circle.fill"
    }

    private var title: String {
        state == .paused ? "VM is paused" : "VM is running"
    }

    private var tint: Color {
        state == .paused ? .orange : .green
    }
}

private struct ReadOnlyConfigRow: View {
    let label: String
    let value: String
    let icon: String

    var body: some View {
        LabeledContent {
            Text(value)
                .fontWeight(.medium)
                .monospacedDigit()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                Text(label)
            }
        }
    }
}

private struct LockableSectionHeader: View {
    let title: String
    let isLocked: Bool

    var body: some View {
        HStack {
            Text(title)
            if isLocked {
                Spacer()
                LockedBadge()
            }
        }
    }
}

private struct LockedBadge: View {
    var label: String = "Locked"

    var body: some View {
        Label(label, systemImage: "lock.fill")
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.quaternary, in: Capsule())
    }
}

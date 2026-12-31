import AppKit
import Combine
import SwiftUI

enum LibrarySelection: Hashable {
    case library
    case commandLine
    case virtualMachine(UUID)
}

enum VMSortOrder: String, CaseIterable, Identifiable {
    case date
    case name

    var id: Self { self }

    var displayName: String {
        switch self {
        case .date: return "Date Created"
        case .name: return "Name"
        }
    }

    var menuDescription: String {
        switch self {
        case .date: return "Date Created — Newest First"
        case .name: return "Name — A to Z"
        }
    }

    @MainActor
    func sorted(_ vms: [VMInstance]) -> [VMInstance] {
        vms.sorted { lhs, rhs in
            switch self {
            case .date:
                if lhs.creationDate != rhs.creationDate {
                    return lhs.creationDate > rhs.creationDate
                }
            case .name:
                let comparison = lhs.name.localizedStandardCompare(rhs.name)
                if comparison != .orderedSame {
                    return comparison == .orderedAscending
                }
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }
}

@MainActor
func presentNativeError(_ error: Error, title: String) {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = error.localizedDescription
    alert.addButton(withTitle: "OK")
    if let window = NSApp.keyWindow {
        alert.beginSheetModal(for: window)
        return
    }

    let presentedError = NSError(
        domain: Bundle.main.bundleIdentifier ?? "com.bobrvm.app",
        code: 1,
        userInfo: [
            NSLocalizedDescriptionKey: title,
            NSLocalizedRecoverySuggestionErrorKey: error.localizedDescription,
            NSUnderlyingErrorKey: error,
        ]
    )
    _ = NSApp.presentError(presentedError)
}

struct DebugBuildWarningView: View {
    @State private var isPopoverPresented = false

    var body: some View {
        Button {
            isPopoverPresented = true
        } label: {
            Label("Debug Build", systemImage: "exclamationmark.triangle.fill")
        }
        .buttonStyle(.glass)
        .controlSize(.small)
        .tint(.yellow)
        .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Label("Debug Build", systemImage: "hammer.fill")
                    .font(.headline)
                Text("Safety checks and logging can reduce virtual machine performance.")
                    .foregroundStyle(.secondary)
                Text("zig build -Doptimize=ReleaseFast")
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: .rect(cornerRadius: 10))
            }
            .padding(16)
            .frame(width: 340)
        }
        .accessibilityHint("Shows information about debug-build performance")
    }
}

struct ContentView: View {
    @EnvironmentObject private var vmManager: VMManager
    @State private var selection: LibrarySelection? = .library
    @State private var searchText = ""
    @State private var libraryVMSelection: UUID?
    @State private var vmToDelete: VMInstance?
    @AppStorage("vmSortOrder") private var sortOrder: VMSortOrder = .date

    var body: some View {
        NavigationSplitView {
            VMListView(
                selection: $selection,
                searchText: $searchText,
                sortOrder: sortOrder,
                requestDelete: { vmToDelete = $0 }
            )
            .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
        } detail: {
            detail
        }
        .navigationSplitViewStyle(.balanced)
        .sheet(isPresented: $vmManager.showingCreateVM) {
            CreateVMView()
        }
        .sheet(item: $vmManager.vmPendingEdit) { vm in
            EditVMView(vmInstance: vm)
        }
        .confirmationDialog(
            "Delete Virtual Machine?",
            isPresented: deleteConfirmation,
            titleVisibility: .visible,
            presenting: vmToDelete
        ) { vm in
            Button("Delete \"\(vm.name)\"", role: .destructive) {
                vmToDelete = nil
                Task { await vmManager.deleteVM(vm) }
            }
            Button("Cancel", role: .cancel) {
                vmToDelete = nil
            }
        } message: { vm in
            Text(deleteMessage(for: vm))
        }
        .frame(minWidth: 780, minHeight: 520)
        .focusedSceneObject(selectedVM)
        .onChange(of: visibleVMIDs) { _, ids in
            if let id = libraryVMSelection, !ids.contains(id) {
                libraryVMSelection = nil
            }
            guard case .virtualMachine(let id) = selection, !ids.contains(id) else {
                return
            }
            selection = .library
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .commandLine:
            CLIInventoryView(searchText: searchText)
        case .virtualMachine(let id):
            if let vm = vmManager.vms.first(where: { $0.id == id }) {
                VMOverviewView(vmInstance: vm, delete: { vmToDelete = vm })
            } else {
                library
            }
        case .library, nil:
            library
        }
    }

    private var library: some View {
        VMLibraryHomeView(
            searchText: searchText,
            selectedVMID: $libraryVMSelection,
            sortOrder: $sortOrder,
            showDetails: { selection = .virtualMachine($0.id) },
            delete: { vmToDelete = $0 }
        )
    }

    private var deleteConfirmation: Binding<Bool> {
        Binding(
            get: { vmToDelete != nil },
            set: { if !$0 { vmToDelete = nil } }
        )
    }

    private func deleteMessage(for vm: VMInstance) -> String {
        let stopMessage = vm.state == .stopped ? "" : "The virtual machine will be stopped. "
        return stopMessage
            + "The saved configuration will be removed. Disk images remain on this Mac."
    }

    private var selectedVM: VMInstance? {
        switch selection {
        case .commandLine:
            return nil
        case .virtualMachine(let id):
            return vmManager.vms.first { $0.id == id }
        case .library, nil:
            guard let id = libraryVMSelection else { return nil }
            return vmManager.vms.first { $0.id == id }
        }
    }

    private var visibleVMIDs: [UUID] {
        guard !searchText.isEmpty else { return vmManager.vms.map(\.id) }
        return vmManager.vms.compactMap { vm in
            let matchesSearch =
                vm.name.localizedStandardContains(searchText)
                || vm.guestSystem.displayName.localizedStandardContains(searchText)
            return matchesSearch ? vm.id : nil
        }
    }
}

struct VMListView: View {
    @EnvironmentObject private var vmManager: VMManager
    @Binding var selection: LibrarySelection?
    @Binding var searchText: String
    let sortOrder: VMSortOrder
    let requestDelete: (VMInstance) -> Void

    var body: some View {
        List(selection: $selection) {
            Section {
                Label("Library", systemImage: "square.grid.2x2")
                    .tag(LibrarySelection.library)
                Label("Command Line VMs", systemImage: "terminal")
                    .tag(LibrarySelection.commandLine)
            }

            Section("Virtual Machines") {
                ForEach(filteredVMs) { vm in
                    VMListRow(vmInstance: vm)
                        .tag(LibrarySelection.virtualMachine(vm.id))
                        .contextMenu {
                            VMContextMenu(
                                vmInstance: vm,
                                onEdit: { vmManager.vmPendingEdit = vm },
                                onDelete: { requestDelete(vm) }
                            )
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Bobrvm")
        .searchable(text: $searchText, placement: .sidebar, prompt: "Search")
        .safeAreaInset(edge: .bottom) {
            if bobrvm_is_debug() {
                DebugBuildWarningView()
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var filteredVMs: [VMInstance] {
        let matches = vmManager.vms.filter {
            guard !searchText.isEmpty else { return true }
            return $0.name.localizedStandardContains(searchText)
                || $0.guestSystem.displayName.localizedStandardContains(searchText)
        }
        return sortOrder.sorted(matches)
    }
}

struct VMContextMenu: View {
    @ObservedObject var vmInstance: VMInstance
    @EnvironmentObject var vmManager: VMManager
    @Environment(\.openWindow) private var openWindow
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Group {
            Section {
                switch vmInstance.state {
                case .stopped:
                    Button {
                        start()
                    } label: {
                        Label("Start", systemImage: "play.fill")
                    }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(vmInstance.isDiskMissing)

                case .running:
                    Button {
                        vmInstance.pause()
                    } label: {
                        Label("Pause", systemImage: "pause.fill")
                    }

                    Button {
                        vmInstance.stop()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .keyboardShortcut(".", modifiers: .command)

                    Divider()

                    Button {
                        restart()
                    } label: {
                        Label("Restart", systemImage: "arrow.clockwise")
                    }

                case .paused:
                    Button {
                        vmInstance.resume()
                        openWindow(id: "vm-display", value: vmInstance.id)
                    } label: {
                        Label("Resume", systemImage: "play.fill")
                    }

                    Button {
                        vmInstance.stop()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                }
            }

            Section {
                if vmInstance.backend == .hypervisor && vmInstance.guestSystem != .macOS {
                    Button {
                        openWindow(id: "vm-console", value: vmInstance.id)
                    } label: {
                        Label("Open Console", systemImage: "terminal")
                    }
                }

                Button {
                    onEdit()
                } label: {
                    Label("Settings…", systemImage: "gearshape")
                }

                Button {
                    duplicateVM()
                } label: {
                    Label("Duplicate", systemImage: "plus.square.on.square")
                }
                .disabled(
                    vmInstance.state != .stopped
                        || vmInstance.guestSystem == .macOS
                        || vmInstance.isDiskMissing
                )
            }

            Section {
                if vmInstance.guestSystem != .macOS {
                    ISOMediaActions(vmInstance: vmInstance)
                }

                if let diskPath = vmInstance.config.diskPath, !vmInstance.isDiskMissing {
                    Button {
                        showInFinder(path: diskPath)
                    } label: {
                        Label("Show Disk in Finder", systemImage: "folder")
                    }
                }

                Button {
                    showConfigInFinder()
                } label: {
                    Label("Show Config in Finder", systemImage: "doc.text")
                }
            }

            Section {
                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Label("Delete…", systemImage: "trash")
                }
            }
        }
    }

    private func duplicateVM() {
        guard vmInstance.guestSystem != .macOS else { return }
        do {
            _ = try vmManager.duplicateVM(vmInstance)
        } catch {
            presentNativeError(error, title: "Could Not Duplicate Virtual Machine")
        }
    }

    private func start() {
        do {
            try vmInstance.start()
            openWindow(id: "vm-display", value: vmInstance.id)
        } catch {
            presentNativeError(error, title: "Could Not Start Virtual Machine")
        }
    }

    private func restart() {
        let vm = vmInstance
        Task { @MainActor in
            do {
                if try await vmManager.restartVM(vm) {
                    openWindow(id: "vm-display", value: vm.id)
                }
            } catch {
                presentNativeError(error, title: "Could Not Restart Virtual Machine")
            }
        }
    }

    private func showInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func showConfigInFinder() {
        let configDir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first?
        .appendingPathComponent("Bobrvm")
        .appendingPathComponent("configs")

        if let configDir {
            let configFile = configDir.appendingPathComponent("\(vmInstance.id.uuidString).json")
            if FileManager.default.fileExists(atPath: configFile.path) {
                NSWorkspace.shared.activateFileViewerSelecting([configFile])
            } else {
                NSWorkspace.shared.open(configDir)
            }
        }
    }
}

struct VMListRow: View {
    @ObservedObject var vmInstance: VMInstance

    var body: some View {
        HStack(spacing: 8) {
            vmInstance.guestSystem.presentationImage
                .foregroundStyle(vmInstance.guestSystem.symbolColor)
                .frame(width: 22)
                .accessibilityHidden(true)

            Text(vmInstance.name)
                .lineLimit(1)

            Spacer(minLength: 8)

            if vmInstance.isDiskMissing {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help("Disk image not found")
            } else if vmInstance.state != .stopped {
                Circle()
                    .fill(vmInstance.state.presentationColor)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(vmInstance.name)
        .accessibilityValue(
            "\(vmInstance.guestSystem.displayName), \(vmInstance.state.presentationName)"
        )
    }
}

struct VMDetailView: View {
    @ObservedObject var vmInstance: VMInstance
    @EnvironmentObject private var vmManager: VMManager
    @Environment(\.openWindow) private var openWindow

    @State private var showingSettings = false
    @State private var showingFPSPopover = false
    @State private var showingNetworkPopover = false
    @State private var showingSharedFolderPopover = false
    @State private var showingSnapshotsPopover = false

    @State private var currentFPS: Int = 0
    @State private var frameTimeUs: Int = 0
    @State private var hostRefreshHz: Int = 60
    @State private var activeSurface: Surface?

    @State private var toastMessage: String?
    @State private var toastDismissTask: Task<Void, Never>?
    @State private var isDropTargetActive = false
    @State private var agentMaskMessage: String?
    @State private var agentControlMaskEnabled = true

    @State private var errorTitle = ""
    @State private var errorMessage: String?

    private var effectiveAgentMaskMessage: String? {
        guard agentControlMaskEnabled, vmInstance.state != .stopped else { return nil }
        return agentMaskMessage
    }

    var body: some View {
        ZStack(alignment: .top) {
            display

            if isDropTargetActive {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 3)
                        .background(Color.accentColor.opacity(0.08))
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.down.doc.fill")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                        Text("Drop files to send to \(vmInstance.name)")
                            .font(.headline)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if let maskMessage = effectiveAgentMaskMessage {
                AgentControlMaskOverlay(message: maskMessage) {
                    agentMaskMessage = nil
                    showToast("You now have control")
                }
                .transition(.opacity)
            }

            if let toastMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(toastMessage)
                        .font(.callout.weight(.medium))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
                .padding(.top, 14)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toastMessage)
        .animation(.easeInOut(duration: 0.2), value: effectiveAgentMaskMessage)
        .onAppear {
            syncAgentMaskPreference()
        }
        .onChange(of: vmInstance.id) { _, _ in
            agentMaskMessage = nil
            syncAgentMaskPreference()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: AgentMaskPreferences.didChangeNotification)
        ) { notification in
            if let changedID = notification.userInfo?[AgentMaskPreferences.vmIDUserInfoKey]
                as? UUID,
                changedID == vmInstance.id
            {
                syncAgentMaskPreference()
            }
        }
        .toolbar {
            if vmInstance.state != .stopped {
                ToolbarItemGroup(placement: .automatic) {
                    fpsToolbarPill
                }
                ToolbarSpacer(.fixed)
            }

            ToolbarItemGroup(placement: .automatic) {
                deviceToolbarCluster
            }

            if vmInstance.supportsSnapshots {
                ToolbarSpacer(.fixed)
                ToolbarItemGroup(placement: .automatic) {
                    snapshotsToolbarButton
                }
            }

            ToolbarSpacer(.fixed)
            ToolbarItemGroup(placement: .primaryAction) {
                lifecycleControls
                Button {
                    showingSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Virtual machine settings")
            }
        }
        .sheet(isPresented: $showingSettings) {
            EditVMView(vmInstance: vmInstance)
        }
        .alert(errorTitle, isPresented: errorPresented) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "An unknown error occurred.")
        }
        .onChange(of: vmInstance.state) { _, newState in
            if newState == .stopped {
                currentFPS = 0
                frameTimeUs = 0
                activeSurface = nil
                agentMaskMessage = nil
                isDropTargetActive = false
            }
        }
    }

    @ViewBuilder
    private var display: some View {
        if vmInstance.state == .running || vmInstance.state == .paused {
            if vmInstance.backend == .virtualization,
                vmInstance.guestSystem == .macOS,
                let machine = vmInstance.runtimeMacVM
            {
                ZStack {
                    if effectiveAgentMaskMessage != nil {
                        AgentMaskShortcutInterceptorRepresentable(isBlocking: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    MacVirtualMachineView(machine: machine)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if effectiveAgentMaskMessage != nil {
                        AgentMaskInputShieldRepresentable(isBlocking: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else if vmInstance.backend == .virtualization,
                let machine = vmInstance.runtimeLinuxVZVM
            {
                ZStack {
                    if effectiveAgentMaskMessage != nil {
                        AgentMaskShortcutInterceptorRepresentable(isBlocking: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    LinuxVirtualMachineView(machine: machine)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if effectiveAgentMaskMessage != nil {
                        AgentMaskInputShieldRepresentable(isBlocking: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else {
                VMSurfaceRepresentable(
                    vmInstance: vmInstance,
                    fpsLimit: vmInstance.fpsLimit,
                    throttleInBackground: vmInstance.throttleBackgroundFps,
                    fixedDisplaySize: vmInstance.displaySizingMode.fixedSize,
                    fixedDisplayScale: vmInstance.displaySizingMode.fixedScale,
                    agentMaskMessage: effectiveAgentMaskMessage,
                    onRefreshRateChange: { hz in
                        hostRefreshHz = hz
                    },
                    onSurfaceReady: { surface in
                        activeSurface = surface
                    },
                    onTelemetry: { fps, ftUs, hz in
                        currentFPS = fps
                        frameTimeUs = ftUs
                        hostRefreshHz = hz
                    },
                    onFileDropHighlightChanged: { highlighted in
                        isDropTargetActive = highlighted
                    },
                    onDropFiles: { files in
                        handleDroppedFiles(files)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ContentUnavailableView {
                Label {
                    Text(vmInstance.name)
                } icon: {
                    GuestSystemIcon(system: vmInstance.guestSystem, size: 52)
                }
            } description: {
                if let failureMessage = vmInstance.runtimeVM?.lastErrorMessage, !failureMessage.isEmpty {
                    Text(failureMessage)
                } else {
                    Text(
                        vmInstance.isDiskMissing
                            ? "The configured disk image could not be found."
                            : "Start this virtual machine to open its display."
                    )
                }
            } actions: {
                Button(action: start) {
                    Label("Start", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(vmInstance.isDiskMissing)
            }
        }
    }

    private var fpsToolbarPill: some View {
        Button {
            showingFPSPopover.toggle()
        } label: {
            VStack(spacing: -2) {
                Text("\(currentFPS)")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text("fps")
                    .font(.system(size: 7.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 28, minHeight: 22)
        }
        .help(fpsPillHelp)
        .popover(isPresented: $showingFPSPopover, arrowEdge: .bottom) {
            fpsDisplayPopover
        }
    }

    static func fpsPopoverOptions(hostRefreshHz: Int, currentLimit: Int) -> [Int] {
        var options = VMSurfaceView.fpsLimitOptions(for: hostRefreshHz)
        if currentLimit > 0 && !options.contains(currentLimit) {
            options.append(currentLimit)
            options.sort(by: >)
        }
        return [0] + options
    }

    private var fpsDisplayPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(currentFPS) fps")
                            .font(.title3.weight(.semibold))
                            .monospacedDigit()
                        if frameTimeUs > 0 {
                            Text(String(format: "%.1f ms", Double(frameTimeUs) / 1000.0))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 5) {
                        Image(
                            systemName: vmInstance.backend == .hypervisor
                                ? "bolt.fill" : "apple.logo"
                        )
                        .font(.caption2)
                        .foregroundStyle(vmInstance.backend == .hypervisor ? .green : .secondary)
                        Text(
                            vmInstance.backend == .hypervisor
                                ? GPUCapabilities.current.displayLabel(
                                    gpu3DEnabled: vmInstance.config.gpu3DEnabled
                                )
                                : "Apple Virtualization"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 10)
                Text("\(hostRefreshHz) Hz")
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
            }

            if vmInstance.backend == .hypervisor {
                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Frame Rate Limit")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    let options = Self.fpsPopoverOptions(
                        hostRefreshHz: hostRefreshHz,
                        currentLimit: vmInstance.fpsLimit
                    )
                    VStack(spacing: 2) {
                        ForEach(options, id: \.self) { limit in
                            Button {
                                applyFPSLimit(limit)
                            } label: {
                                HStack {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.semibold))
                                        .opacity(vmInstance.fpsLimit == limit ? 1 : 0)
                                        .frame(width: 14)
                                    Text(limit == 0 ? "Off (Uncapped)" : "\(limit) fps")
                                        .monospacedDigit()
                                    Spacer()
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    vmInstance.fpsLimit == limit
                                        ? Color.accentColor.opacity(0.15) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Toggle(
                        "Throttle in Background",
                        isOn: Binding(
                            get: { vmInstance.throttleBackgroundFps },
                            set: { applyThrottleBackground($0) }
                        )
                    )
                    .padding(.top, 4)
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Display")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Picker(
                        "Display Mode",
                        selection: Binding(
                            get: { vmInstance.displaySizingMode },
                            set: { applyDisplaySizingMode($0) }
                        )
                    ) {
                        Text("Match Window").tag(DisplaySizingMode.matchWindow)
                        Divider()
                        ForEach(DisplaySizingMode.presets) { preset in
                            Text(preset.displayName).tag(preset.mode)
                        }
                    }
                    .pickerStyle(.menu)

                    Toggle(
                        "Retina Resolution",
                        isOn: Binding(
                            get: { vmInstance.retinaEnabled },
                            set: { applyRetina($0) }
                        )
                    )
                }
            }
        }
        .padding(16)
        .frame(width: 280)
    }

    @ViewBuilder
    private var deviceToolbarCluster: some View {
        if vmInstance.backend == .hypervisor && vmInstance.guestSystem != .macOS {
            Button {
                openWindow(id: "vm-console", value: vmInstance.id)
            } label: {
                Label("Console", systemImage: "terminal")
            }
            .help("Open interactive serial console (Shift-Command-C)")
        }

        if vmInstance.backend == .hypervisor && vmInstance.state == .running {
            Button {
                captureScreenshot()
            } label: {
                Label("Screenshot", systemImage: "camera.viewfinder")
            }
            .disabled((activeSurface ?? vmInstance.surface) == nil)
            .help("Capture screenshot to Desktop and clipboard")
        }

        Button {
            showingNetworkPopover.toggle()
        } label: {
            Label(
                "Network",
                systemImage: vmInstance.config.networkEnabled ? "globe" : "network.slash"
            )
        }
        .help("Network status and SSH")
        .popover(isPresented: $showingNetworkPopover, arrowEdge: .bottom) {
            networkPopover
        }

        if vmInstance.guestSystem != .macOS {
            Button {
                showingSharedFolderPopover.toggle()
            } label: {
                Label("Shared Folders", systemImage: "folder")
            }
            .help("Shared folders")
            .popover(isPresented: $showingSharedFolderPopover, arrowEdge: .bottom) {
                sharedFoldersPopover
            }

            Menu {
                if let isoPath = vmInstance.isoPath {
                    Text(URL(fileURLWithPath: isoPath).lastPathComponent)
                    Divider()
                }
                ISOMediaActions(vmInstance: vmInstance)
            } label: {
                Label("CD/DVD", systemImage: "opticaldisc")
            }
            .help(isoHelp)
        }

        if vmInstance.state == .running && vmInstance.backend == .hypervisor {
            guestToolsMenu
        } else if vmInstance.state == .running {
            agentToolsMenu
        }
    }

    private var networkPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Network", systemImage: "globe")
                    .font(.headline)
                Spacer()
                Text(vmInstance.config.networkEnabled ? "Connected" : "Disabled")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(vmInstance.config.networkEnabled ? .green : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Mode")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(networkModeLabel)
                }
                if vmInstance.config.sharedNetworking && vmInstance.backend == .hypervisor {
                    HStack {
                        Text("Guest IP")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(vmInstance.guestIPv4 ?? "Waiting…")
                            .monospacedDigit()
                            .textSelection(.enabled)
                    }
                }
            }
            .font(.callout)

            if let ip = vmInstance.guestIPv4 {
                Divider()
                HStack(spacing: 8) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(ip, forType: .string)
                        showToast("Copied \(ip)")
                    } label: {
                        Label("Copy IP", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)

                    if vmInstance.sshPort != 0 && vmInstance.ssh.validUsername {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(
                                vmInstance.sshCommand,
                                forType: .string
                            )
                            showToast("Copied SSH command")
                        } label: {
                            Label("Copy SSH", systemImage: "terminal")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else if vmInstance.sshPort != 0 && vmInstance.ssh.validUsername {
                Divider()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(vmInstance.sshCommand, forType: .string)
                    showToast("Copied SSH command")
                } label: {
                    Label("Copy SSH Command", systemImage: "terminal")
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(16)
        .frame(width: 280)
    }

    private var sharedFoldersPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Shared Folders", systemImage: "folder")
                .font(.headline)

            if vmInstance.backend != .hypervisor {
                Text("Shared folders require the Bobrvm Hypervisor backend.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if let path = vmInstance.config.sharedFolderPath, !path.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(URL(fileURLWithPath: path).lastPathComponent)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        Text(vmInstance.config.sharedFolderReadOnly ? "Read-only" : "Read & Write")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                    Text(path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    HStack(spacing: 8) {
                        Button("Reveal in Finder", systemImage: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([
                                URL(fileURLWithPath: path)
                            ])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.top, 2)
                }
                .padding(10)
                .background(
                    Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
            } else {
                Text("No shared folder configured for this virtual machine.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Divider()

            Button("Configure in Settings…", systemImage: "gearshape") {
                showingSharedFolderPopover = false
                showingSettings = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(16)
        .frame(width: 290)
    }

    private var snapshotsToolbarButton: some View {
        Button {
            showingSnapshotsPopover.toggle()
        } label: {
            Label("Snapshots", systemImage: "clock.arrow.circlepath")
        }
        .help("Snapshots")
        .popover(isPresented: $showingSnapshotsPopover, arrowEdge: .bottom) {
            VMSnapshotsPopoverContent(vmInstance: vmInstance)
                .environmentObject(vmManager)
        }
    }

    @ViewBuilder
    private var lifecycleControls: some View {
        switch vmInstance.state {
        case .stopped:
            Button(action: start) {
                Label("Start", systemImage: "play.fill")
            }
            .disabled(vmInstance.isDiskMissing)
            .help("Start virtual machine")
        case .running:
            Button {
                vmInstance.pause()
            } label: {
                Label("Pause", systemImage: "pause.fill")
            }
            .help("Pause virtual machine")
            Button(role: .destructive) {
                vmInstance.stop()
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .help("Stop virtual machine")
        case .paused:
            Button {
                vmInstance.resume()
            } label: {
                Label("Resume", systemImage: "play.fill")
            }
            .help("Resume virtual machine")
            Button(role: .destructive) {
                vmInstance.stop()
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .help("Stop virtual machine")
        }
    }

    private var guestToolsMenu: some View {
        Menu {
            Text(guestToolsDescription)
            Divider()
            Button("Shut Down Guest", systemImage: "power") {
                vmInstance.shutdownGracefully()
            }
            .disabled(!vmInstance.isGuestManagementReady)
            Button("Reboot Guest", systemImage: "arrow.clockwise") {
                vmInstance.rebootGuest()
            }
            .disabled(!vmInstance.isGuestManagementReady)
            Divider()
            Button("Synchronize Time", systemImage: "clock.arrow.circlepath") {
                vmInstance.synchronizeGuestTime()
            }
            .disabled(!vmInstance.isGuestManagementReady)
            Button("Trim Filesystems", systemImage: "scissors") {
                vmInstance.trimGuestFilesystems()
            }
            .disabled(!vmInstance.isGuestManagementReady)
            Divider()
            Button("Send File to Guest…", systemImage: "paperplane") {
                sendFileToGuest()
            }
            .disabled(!vmInstance.guestToolsStatus.supportsFileTransfer)
            Divider()
            agentMaskMenuItems
        } label: {
            Label("Guest Tools", systemImage: "wrench.and.screwdriver")
        }
        .help("Guest integration tools and AI agent controls")
    }

    private var agentToolsMenu: some View {
        Menu {
            agentMaskMenuItems
        } label: {
            Label(
                "AI Agent",
                systemImage: effectiveAgentMaskMessage == nil ? "sparkles" : "lock.shield.fill"
            )
        }
        .help("AI agent control mask and MCP command")
    }

    @ViewBuilder
    private var agentMaskMenuItems: some View {
        Button(
            effectiveAgentMaskMessage == nil ? "Agent Lock Mask" : "Disable Agent Lock Mask",
            systemImage: effectiveAgentMaskMessage == nil ? "lock.shield" : "lock.open"
        ) {
            toggleAgentLockMask()
        }
        .disabled(!agentControlMaskEnabled)
        Button("Copy MCP Command", systemImage: "sparkles") {
            copyScopedMCPCommand()
        }
    }

    private func syncAgentMaskPreference() {
        let enabled = AgentMaskPreferences.showsControlMask(for: vmInstance.id)
        agentControlMaskEnabled = enabled
        if !enabled {
            agentMaskMessage = nil
        }
    }

    private func toggleAgentLockMask() {
        guard agentControlMaskEnabled else {
            agentMaskMessage = nil
            return
        }
        if agentMaskMessage == nil {
            agentMaskMessage = "AI Agent Controlling \(vmInstance.name)"
        } else {
            agentMaskMessage = nil
            showToast("You now have control")
        }
    }

    private func copyScopedMCPCommand() {
        let installer = MCPClientInstaller()
        let scope = MCPServerScope.vm(id: vmInstance.id, name: vmInstance.name)
        let command = scope.cliCommand(binaryPath: installer.resolveCLIBinaryPath())
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        showToast("Copied scoped MCP command")
    }

    private func applyFPSLimit(_ limit: Int) {
        do {
            try vmManager.updateDisplayPerformance(vmInstance, fpsLimit: limit)
        } catch {
            showError(title: "Could Not Update Frame Rate Limit", error: error)
        }
    }

    private func applyThrottleBackground(_ enabled: Bool) {
        do {
            try vmManager.updateDisplayPerformance(vmInstance, throttleBackgroundFps: enabled)
        } catch {
            showError(title: "Could Not Update Background Throttle", error: error)
        }
    }

    private func applyDisplaySizingMode(_ mode: DisplaySizingMode) {
        do {
            try vmManager.updateDisplayPerformance(vmInstance, displaySizingMode: mode)
        } catch {
            showError(title: "Could Not Update Display Mode", error: error)
        }
    }

    private func applyRetina(_ enabled: Bool) {
        do {
            try vmManager.updateDisplayPerformance(vmInstance, retinaEnabled: enabled)
        } catch {
            showError(title: "Could Not Update Retina Setting", error: error)
        }
    }

    static func uniqueScreenshotURL(
        vmName: String,
        in directory: URL,
        date: Date = Date()
    ) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss-SSS"
        let safeName = DiskManager.safeFilename(vmName)
        let baseName = "Bobrvm-\(safeName)-\(formatter.string(from: date))"
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent("\(baseName).png")
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)-\(suffix).png")
            suffix += 1
        }
        return candidate
    }

    private func captureScreenshot() {
        guard let surface = activeSurface ?? vmInstance.surface,
            let cgImage = surface.captureScreenshot()
        else {
            showError(
                title: "Screenshot Unavailable",
                error: BobrvmError.invalidState
            )
            return
        }

        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
            return
        }

        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        if let desktop {
            let destination = Self.uniqueScreenshotURL(vmName: vmInstance.name, in: desktop)
            do {
                try pngData.write(to: destination, options: .atomic)
            } catch {
                showError(title: "Could Not Save Screenshot", error: error)
                return
            }
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(pngData, forType: .png)
        if let nsImage = NSImage(data: pngData) {
            pasteboard.writeObjects([nsImage])
        }

        showToast("Screenshot saved to Desktop & copied")
    }

    private func showToast(_ message: String) {
        toastDismissTask?.cancel()
        toastMessage = message
        toastDismissTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            toastMessage = nil
        }
    }

    private func sendFileToGuest() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        handleDroppedFiles(panel.urls)
    }

    private func handleDroppedFiles(_ files: [URL]) {
        guard !files.isEmpty else { return }
        guard vmInstance.guestToolsStatus.supportsFileTransfer else {
            let unavailableError = NSError(
                domain: Bundle.main.bundleIdentifier ?? "com.bobrvm.app",
                code: Int(BOBRVM_ERROR_INVALID_STATE.rawValue),
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Guest tools file transfer is not connected. Install or start the Bobrvm guest agent inside this virtual machine."
                ]
            )
            showError(title: "Could Not Send File", error: unavailableError)
            return
        }

        if files.count == 1 {
            showToast("Sending \(files[0].lastPathComponent)…")
        } else {
            showToast("Sending \(files.count) files…")
        }

        var sentCount = 0
        var firstError: Error?
        for file in files {
            do {
                try vmInstance.sendFileToGuest(file)
                sentCount += 1
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }

        if let firstError {
            showError(title: "Could Not Send File", error: firstError)
        } else if sentCount == 1 {
            showToast("Sent \(files[0].lastPathComponent) to guest")
        } else if sentCount > 1 {
            showToast("Sent \(sentCount) files to guest")
        }
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )
    }

    private func start() {
        do {
            try vmInstance.start()
        } catch {
            showError(title: "Could Not Start Virtual Machine", error: error)
        }
    }

    private func showError(title: String, error: Error) {
        errorTitle = title
        errorMessage = error.localizedDescription
    }

    private var fpsPillHelp: String {
        if vmInstance.fpsLimit > 0 {
            return "\(currentFPS) fps (capped at \(vmInstance.fpsLimit) fps)"
        }
        return "\(currentFPS) fps · Frame rate and display options"
    }

    private var networkModeLabel: String {
        if !vmInstance.config.networkEnabled { return "Disabled" }
        if vmInstance.backend == .virtualization { return "Apple NAT" }
        return vmInstance.config.sharedNetworking ? "Shared Network" : "User NAT"
    }

    private var guestToolsDescription: String {
        switch vmInstance.guestToolsStatus.connection {
        case .disconnected: return "Guest Tools: Disconnected"
        case .connecting: return "Guest Tools: Connecting"
        case .ready: return "Guest Tools: Ready"
        case .protocolError: return "Guest Tools: Protocol Error"
        }
    }

    private var isoHelp: String {
        guard let path = vmInstance.isoPath else { return "Attach an ISO image" }
        return URL(fileURLWithPath: path).lastPathComponent
    }
}

struct ISOMediaActions: View {
    @ObservedObject var vmInstance: VMInstance
    @EnvironmentObject private var vmManager: VMManager
    @State private var errorTitle = "Could Not Update ISO"
    @State private var errorMessage: String?

    var body: some View {
        Group {
            Button {
                attachISO()
            } label: {
                Label("Attach ISO…", systemImage: "opticaldisc")
            }
            .disabled(vmInstance.state != .stopped)

            if vmInstance.isoPath != nil {
                Button {
                    updateISO(path: nil, action: "detach")
                } label: {
                    Label("Detach ISO", systemImage: "eject.fill")
                }
                .disabled(vmInstance.state != .stopped)
            }
        }
        .alert(errorTitle, isPresented: errorPresented) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "An unknown error occurred.")
        }
    }

    private func attachISO() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.iso]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        updateISO(path: url.path, action: "attach")
    }

    private func updateISO(path: String?, action: String) {
        do {
            try vmManager.updateISO(vmInstance, path: path)
        } catch {
            errorTitle = "Could Not \(action.capitalized) ISO"
            errorMessage = error.localizedDescription
        }
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )
    }
}

struct VMWindowView: View {
    @EnvironmentObject private var vmManager: VMManager
    let vmID: UUID

    var body: some View {
        Group {
            if let vm = vmInstance {
                VMDetailView(vmInstance: vm)
                    .navigationTitle(vm.name)
            } else {
                ContentUnavailableView {
                    Label(
                        "Virtual Machine Not Found",
                        systemImage: "desktopcomputer.trianglebadge.exclamationmark"
                    )
                } description: {
                    Text("This virtual machine may have been removed from the library.")
                }
            }
        }
        .focusedSceneValue(\.vmID, vmID)
        .focusedSceneObject(vmInstance)
    }

    private var vmInstance: VMInstance? {
        vmManager.vms.first { $0.id == vmID }
    }
}

struct VMConsoleWindowView: View {
    @EnvironmentObject private var vmManager: VMManager
    let vmID: UUID

    var body: some View {
        Group {
            if let vmInstance {
                if let vm = vmInstance.runtimeVM {
                    ConsoleView(vm: vm)
                        .navigationTitle("\(vmInstance.name) Console")
                } else {
                    ContentUnavailableView {
                        Label("Console Unavailable", systemImage: "terminal")
                    } description: {
                        Text(consoleUnavailableDescription(for: vmInstance))
                    }
                }
            } else {
                ContentUnavailableView(
                    "Virtual Machine Not Found",
                    systemImage: "terminal.fill",
                    description: Text("This virtual machine is no longer in the library.")
                )
            }
        }
        .focusedSceneValue(\.vmID, vmID)
        .focusedSceneObject(vmInstance)
    }

    private var vmInstance: VMInstance? {
        vmManager.vms.first { $0.id == vmID }
    }

    private func consoleUnavailableDescription(for vm: VMInstance) -> String {
        if vm.backend == .virtualization {
            return "Console access is not available with Apple Virtualization."
        }
        return "Start the virtual machine to open its console."
    }
}

struct ConsoleView: View {
    @ObservedObject var vm: VM
    @State private var copiedOutput = false
    @State private var optionAsMeta = TerminalPreferences.optionAsMeta

    var body: some View {
        TerminalConsoleView(
            initialOutput: vm.consoleOutputData,
            events: vm.consoleEventPublisher,
            optionAsMeta: optionAsMeta,
            onInput: { data in
                try? vm.writeConsole(data)
            },
            onResize: { columns, rows in
                try? vm.resizeConsole(columns: columns, rows: rows)
            }
        )
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Toggle(isOn: $optionAsMeta) {
                    Label("Option as Meta", systemImage: "option")
                }
                .toggleStyle(.button)
                .help("Send ESC prefix when pressing Option with keys (Meta)")
                .onChange(of: optionAsMeta) { _, enabled in
                    TerminalPreferences.optionAsMeta = enabled
                }

                Button {
                    copyConsoleOutput()
                } label: {
                    Label(
                        copiedOutput ? "Copied" : "Copy Output",
                        systemImage: copiedOutput ? "checkmark" : "doc.on.doc"
                    )
                }
                .help("Copy decoded console output to clipboard")

                Button(role: .destructive) {
                    vm.clearConsoleOutput()
                } label: {
                    Label("Clear Console", systemImage: "trash")
                }
                .help("Clear console (Command-K)")
            }
        }
    }

    private func copyConsoleOutput() {
        let text = TerminalView.decodePlainText(from: vm.consoleOutputData)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedOutput = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copiedOutput = false
        }
    }
}

private struct VMIDFocusedValueKey: FocusedValueKey {
    typealias Value = UUID
}

extension FocusedValues {
    var vmID: UUID? {
        get { self[VMIDFocusedValueKey.self] }
        set { self[VMIDFocusedValueKey.self] = newValue }
    }
}

extension VMState {
    var presentationName: String {
        switch self {
        case .running: return "Running"
        case .paused: return "Paused"
        case .stopped: return "Stopped"
        }
    }

    var presentationIcon: String {
        switch self {
        case .running: return "play.circle.fill"
        case .paused: return "pause.circle.fill"
        case .stopped: return "stop.circle"
        }
    }

    var presentationColor: Color {
        switch self {
        case .running: return .green
        case .paused: return .orange
        case .stopped: return .secondary
        }
    }
}

#Preview {
    ContentView()
        .environmentObject(VMManager())
}

import AppKit
import SwiftUI

struct VMLibraryHomeView: View {
    @EnvironmentObject private var vmManager: VMManager
    @Environment(\.openWindow) private var openWindow
    let searchText: String
    @Binding var selectedVMID: UUID?
    @Binding var sortOrder: VMSortOrder
    let showDetails: (VMInstance) -> Void
    let delete: (VMInstance) -> Void

    @AppStorage(AppPreferences.Keys.libraryLayoutMode)
    private var layoutMode: LibraryLayoutMode = .list
    @State private var startError: String?

    private let gridColumns = [
        GridItem(.adaptive(minimum: 300, maximum: 390), spacing: 16)
    ]

    var body: some View {
        Group {
            if vmManager.vms.isEmpty {
                emptyLibrary
            } else if filteredVMs.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else {
                switch layoutMode {
                case .list:
                    compactList
                case .grid:
                    cardGrid
                }
            }
        }
        .navigationTitle("Library")
        .navigationSubtitle(librarySubtitle)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Picker("View Mode", selection: $layoutMode) {
                    ForEach(LibraryLayoutMode.allCases) { mode in
                        Label(mode.displayName, systemImage: mode.symbolName)
                            .labelStyle(.iconOnly)
                            .tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .help("Switch between compact list and card grid")

                Menu {
                    Picker("Sort by", selection: $sortOrder) {
                        ForEach(VMSortOrder.allCases) { option in
                            Text(option.menuDescription).tag(option)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("Sort by \(sortOrder.displayName)", systemImage: "arrow.up.arrow.down")
                }
                .help("Sort virtual machines by \(sortOrder.displayName.lowercased())")

                Button {
                    vmManager.showingCreateVM = true
                } label: {
                    Label("New Virtual Machine", systemImage: "plus")
                }
                .help("Create a virtual machine (Command-N)")
            }
        }
        .alert(
            "Unable to Start Virtual Machine",
            isPresented: startErrorPresented
        ) {
            Button("OK") { startError = nil }
        } message: {
            Text(startError ?? "An unknown error occurred.")
        }
    }

    private var compactList: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(filteredVMs) { vm in
                    VMLibraryCompactRow(
                        vmInstance: vm,
                        isSelected: selectedVMID == vm.id,
                        select: { selectedVMID = vm.id },
                        showDetails: { showDetails(vm) },
                        open: { open(vm) },
                        openConsole: { openWindow(id: "vm-console", value: vm.id) },
                        pause: { vm.pause() },
                        stop: { vm.stop() },
                        restart: { restart(vm) },
                        duplicate: { duplicate(vm) },
                        edit: { vmManager.vmPendingEdit = vm },
                        delete: { confirmDelete(vm) }
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
        }
        .contentShape(Rectangle())
        .onTapGesture { selectedVMID = nil }
    }

    private var cardGrid: some View {
        ScrollView {
            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 16) {
                ForEach(filteredVMs) { vm in
                    VMLibraryCard(
                        vmInstance: vm,
                        isSelected: selectedVMID == vm.id,
                        select: { selectedVMID = vm.id },
                        showDetails: { showDetails(vm) },
                        open: { open(vm) },
                        openConsole: { openWindow(id: "vm-console", value: vm.id) },
                        pause: { vm.pause() },
                        stop: { vm.stop() },
                        restart: { restart(vm) },
                        duplicate: { duplicate(vm) },
                        edit: { vmManager.vmPendingEdit = vm },
                        delete: { confirmDelete(vm) }
                    )
                }
            }
            .padding(16)
        }
        .contentShape(Rectangle())
        .onTapGesture { selectedVMID = nil }
    }

    private var emptyLibrary: some View {
        ContentUnavailableView {
            Label("No Virtual Machines", systemImage: "shippingbox")
        } description: {
            Text("Create a virtual machine from a preset, ISO image, or existing disk.")
        } actions: {
            Button {
                vmManager.showingCreateVM = true
            } label: {
                Label("New Virtual Machine", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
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

    private var librarySubtitle: String {
        let count = vmManager.vms.count
        return count == 1 ? "1 virtual machine" : "\(count) virtual machines"
    }

    private var startErrorPresented: Binding<Bool> {
        Binding(
            get: { startError != nil },
            set: { if !$0 { startError = nil } }
        )
    }

    private func open(_ vm: VMInstance) {
        do {
            if vm.state == .stopped {
                try vm.start()
            } else if vm.state == .paused {
                vm.resume()
            }
            let windowID = CreateVMView.preferredWindowID(
                isTerminalOnly: vm.prefersConsoleWindow
            )
            openWindow(id: windowID, value: vm.id)
        } catch {
            startError = error.localizedDescription
        }
    }

    private func restart(_ vm: VMInstance) {
        Task { @MainActor in
            do {
                if try await vmManager.restartVM(vm) {
                    let windowID = CreateVMView.preferredWindowID(
                        isTerminalOnly: vm.prefersConsoleWindow
                    )
                    openWindow(id: windowID, value: vm.id)
                }
            } catch {
                startError = error.localizedDescription
            }
        }
    }

    private func duplicate(_ vm: VMInstance) {
        do {
            _ = try vmManager.duplicateVM(vm)
        } catch {
            presentNativeError(error, title: "Could Not Duplicate Virtual Machine")
        }
    }

    private func confirmDelete(_ vm: VMInstance) {
        VMDeleteConfirmation.present(for: vm, vmManager: vmManager)
    }
}

private struct VMLibraryCompactRow: View {
    @ObservedObject var vmInstance: VMInstance
    let isSelected: Bool
    let select: () -> Void
    let showDetails: () -> Void
    let open: () -> Void
    let openConsole: () -> Void
    let pause: () -> Void
    let stop: () -> Void
    let restart: () -> Void
    let duplicate: () -> Void
    let edit: () -> Void
    let delete: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 12) {
            GuestSystemIcon(
                system: vmInstance.guestSystem,
                size: 30,
                statusDotState: vmInstance.state
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(vmInstance.name)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if vmInstance.isDiskMissing {
                        MissingDiskBadge()
                    } else if vmInstance.state == .paused {
                        Text("Paused")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                }

                Text(compactSpecsSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                if vmInstance.state == .running {
                    Button(action: pause) {
                        Label("Pause", systemImage: "pause.fill")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .help("Pause virtual machine")
                }

                Button(action: open) {
                    Label(primaryTitle, systemImage: primaryIcon)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(vmInstance.state == .stopped && vmInstance.isDiskMissing)

                Menu {
                    rowMenuItems
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 28, height: 26)
                        .background(
                            Color.primary.opacity(isHovered || isSelected ? 0.08 : 0.04),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More actions")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
        .background(rowBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.5), lineWidth: 1.5)
            } else if isHovered {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { isHovered = $0 }
        .onTapGesture {
            let event = NSApp.currentEvent
            if let event,
                event.type == .leftMouseUp || event.type == .leftMouseDown,
                event.clickCount >= 2
            {
                if vmInstance.state == .stopped && vmInstance.isDiskMissing {
                    showDetails()
                } else {
                    open()
                }
            } else {
                select()
            }
        }
        .contextMenu { rowMenuItems }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(vmInstance.name)
        .accessibilityValue("\(vmInstance.state.presentationName), \(compactSpecsSummary)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: "Show Details", showDetails)
    }

    private var rowBackground: Color {
        if isSelected {
            return Color.accentColor.opacity(0.14)
        }
        if isHovered {
            return Color.primary.opacity(0.05)
        }
        return Color(nsColor: .controlBackgroundColor).opacity(0.55)
    }

    @ViewBuilder
    private var rowMenuItems: some View {
        Button(primaryTitle, systemImage: primaryIcon, action: open)
            .disabled(vmInstance.state == .stopped && vmInstance.isDiskMissing)
        if vmInstance.state == .running {
            Button("Pause", systemImage: "pause.fill", action: pause)
            Button("Restart", systemImage: "arrow.clockwise", action: restart)
        }
        if vmInstance.state != .stopped {
            Button("Stop", systemImage: "stop.fill", role: .destructive, action: stop)
        }
        if vmInstance.backend == .hypervisor && vmInstance.guestSystem != .macOS {
            Button("Open Console", systemImage: "terminal", action: openConsole)
        }
        Divider()
        Button("Show Details", systemImage: "info.circle", action: showDetails)
        Button("Settings…", systemImage: "gearshape", action: edit)
        Button("Duplicate", systemImage: "plus.square.on.square", action: duplicate)
            .disabled(
                vmInstance.state != .stopped
                    || vmInstance.guestSystem == .macOS
                    || vmInstance.isDiskMissing
            )
        if vmInstance.guestSystem != .macOS {
            Divider()
            ISOMediaActions(vmInstance: vmInstance)
        }
        if let diskPath = vmInstance.config.diskPath, !vmInstance.isDiskMissing {
            Divider()
            Button("Show Disk in Finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: diskPath)])
            }
        }
        Divider()
        Button("Delete…", systemImage: "trash", role: .destructive, action: delete)
    }

    private var primaryTitle: String {
        switch vmInstance.state {
        case .stopped: return "Start"
        case .paused: return "Resume"
        case .running: return "Open"
        }
    }

    private var primaryIcon: String {
        vmInstance.state == .running ? "macwindow" : "play.fill"
    }

    private var compactSpecsSummary: String {
        var parts: [String] = [
            "\(vmInstance.config.vcpuCount) CPU",
            "\(ByteFormatting.formatBytes(vmInstance.config.memoryBytes)) RAM",
        ]
        if vmInstance.isDiskMissing {
            parts.append("Disk missing")
        } else if let diskSummary = vmInstance.formattedDiskSummary {
            parts.append(diskSummary)
        }
        parts.append(vmInstance.guestSystem.displayName)
        return parts.joined(separator: " · ")
    }
}

struct VMOverviewView: View {
    @ObservedObject var vmInstance: VMInstance
    @EnvironmentObject private var vmManager: VMManager
    @Environment(\.openWindow) private var openWindow
    @State private var startError: String?
    @State private var mediaNotice: String?
    @State private var showingSnapshotsPopover = false
    @State private var revealSavedPassword = false
    let delete: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                overviewHeader
                if vmInstance.isDiskMissing {
                    missingDiskBanner
                }
                detailsGrid
            }
            .padding(20)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .navigationTitle(vmInstance.name)
        .navigationSubtitle(vmInstance.guestSystem.displayName)
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                if vmInstance.supportsSnapshots {
                    Button {
                        showingSnapshotsPopover.toggle()
                    } label: {
                        Label("Snapshots", systemImage: "clock.arrow.circlepath")
                    }
                    .help("Manage snapshots")
                    .popover(isPresented: $showingSnapshotsPopover, arrowEdge: .bottom) {
                        VMSnapshotsPopoverContent(vmInstance: vmInstance)
                            .environmentObject(vmManager)
                    }
                }

                Button(role: .destructive) {
                    VMDeleteConfirmation.present(for: vmInstance, vmManager: vmManager)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .help("Delete virtual machine")
            }
        }
        .alert(
            "Unable to Start Virtual Machine",
            isPresented: startErrorPresented
        ) {
            Button("OK") { startError = nil }
        } message: {
            Text(startError ?? "An unknown error occurred.")
        }
        .focusedSceneValue(\.vmID, vmInstance.id)
    }

    private var overviewHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 16) {
                overviewIdentity
                Spacer(minLength: 16)
                overviewActionButtons
            }

            VStack(alignment: .leading, spacing: 14) {
                overviewIdentity
                overviewActionButtons
            }
        }
    }

    private var overviewIdentity: some View {
        HStack(alignment: .center, spacing: 16) {
            GuestSystemIcon(
                system: vmInstance.guestSystem,
                size: 64,
                statusDotState: vmInstance.state
            )

            VStack(alignment: .leading, spacing: 6) {
                Text(vmInstance.name)
                    .font(.largeTitle.weight(.semibold))
                    .lineLimit(2)
                HStack(spacing: 10) {
                    VMStateBadge(state: vmInstance.state)
                    Text("\(vmInstance.guestSystem.displayName) · \(vmInstance.backend.displayName)")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private var overviewActionButtons: some View {
        HStack(spacing: 8) {
            Button(action: primaryAction) {
                Label(primaryTitle, systemImage: primaryIcon)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(vmInstance.state == .stopped && vmInstance.isDiskMissing)

            if vmInstance.state == .running {
                Button {
                    vmInstance.pause()
                } label: {
                    Label("Pause", systemImage: "pause.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }

            if vmInstance.state != .stopped {
                Button(role: .destructive) {
                    vmInstance.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }

            if vmInstance.backend == .hypervisor && vmInstance.guestSystem != .macOS {
                Button {
                    openWindow(id: "vm-console", value: vmInstance.id)
                } label: {
                    Label("Console", systemImage: "terminal")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("Open guest serial console")
            }

            Button {
                vmManager.vmPendingEdit = vmInstance
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .help("Virtual machine settings")
        }
    }

    private var missingDiskBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Disk Image Not Found")
                    .font(.headline)
                Text(vmInstance.config.diskPath ?? "The configured disk file could not be located.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            Spacer()
            Button("Settings…") {
                vmManager.vmPendingEdit = vmInstance
            }
            .buttonStyle(.bordered)
        }
        .padding(14)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.3), lineWidth: 1)
        }
    }

    private var detailsGrid: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 16) {
            GridRow {
                DetailPanel(title: "Hardware", systemImage: "cpu") {
                    DetailRow(label: "Processors", value: "\(vmInstance.config.vcpuCount) cores")
                    DetailRow(label: "Memory", value: memoryText)
                    DetailRow(label: "Graphics", value: graphicsText)
                    if vmInstance.backend == .hypervisor {
                        DetailRow(
                            label: "3D Graphics",
                            value: vmInstance.config.gpu3DEnabled ? "OpenGL / Vulkan" : "Off"
                        )
                    }
                    if vmInstance.guestSystem == .linux {
                        DetailRow(
                            label: "Touch ID",
                            value: vmInstance.config.touchIDEnabled ? "Attached" : "Off"
                        )
                    }
                }

                DetailPanel(title: "Display", systemImage: "display") {
                    DetailRow(label: "Mode", value: vmInstance.displaySizingMode.displayName)
                    DetailRow(label: "Max Resolution", value: displayText)
                    DetailRow(
                        label: "Retina",
                        value: vmInstance.retinaEnabled ? "Full" : "Standard"
                    )
                    DetailRow(
                        label: "FPS Limit",
                        value: vmInstance.fpsLimit == 0 ? "Uncapped" : "\(vmInstance.fpsLimit) fps"
                    )
                    DetailRow(
                        label: "Background",
                        value: vmInstance.throttleBackgroundFps ? "Throttled" : "Full"
                    )
                }
            }

            GridRow {
                DetailPanel(title: "Storage", systemImage: "internaldrive") {
                    DetailRow(label: "Disk", value: diskNameText, middleTruncate: true)
                    DetailRow(label: "Usage", value: diskUsageText)
                    DetailRow(label: "Media", value: opticalDriveText, middleTruncate: true)
                    if vmInstance.backend == .hypervisor && vmInstance.guestSystem != .macOS {
                        DetailRow(
                            label: "Shared Folder",
                            value: sharedFolderText,
                            middleTruncate: true
                        )
                    }
                    if vmInstance.guestSystem != .macOS && vmInstance.state == .stopped {
                        Divider()
                        HStack(spacing: 8) {
                            if let seedPath = vmInstance.cloudInitSeedISOPath,
                                vmInstance.isoPath == seedPath
                            {
                                Button("Eject Cloud-Init Seed", systemImage: "eject") {
                                    ejectCloudInitSeed()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            } else if vmInstance.isoPath != nil {
                                Button("Eject Media", systemImage: "eject") {
                                    ejectOpticalMedia()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            if vmInstance.guestSystem == .linux {
                                Button("Mount Guest Tools", systemImage: "wrench.and.screwdriver") {
                                    mountGuestTools()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("Mount BOBRVM_TOOLS ISO with install-guest-tools.sh")
                            }
                        }
                        if let mediaNotice {
                            Text(mediaNotice)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                DetailPanel(title: "Identity", systemImage: "info.circle") {
                    DetailRow(label: "Guest OS", value: vmInstance.guestSystem.displayName)
                    DetailRow(label: "Backend", value: vmInstance.backend.displayName)
                    DetailRow(label: "Created", value: creationDateText)
                    DetailRow(label: "Identifier", value: shortIdentifier)
                    if let creds = GuestCredentialStore.load(for: vmInstance.id) {
                        Divider()
                        DetailRow(label: "Guest User", value: creds.username)
                        HStack(spacing: 6) {
                            Text("Password")
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 6)
                            Text(revealSavedPassword ? creds.password : "••••••••••••")
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                            Button {
                                revealSavedPassword.toggle()
                            } label: {
                                Image(systemName: revealSavedPassword ? "eye.slash" : "eye")
                            }
                            .buttonStyle(.borderless)
                            .help(revealSavedPassword ? "Hide password" : "Reveal password")
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(creds.password, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .help("Copy password")
                        }
                    }
                }
            }

            GridRow {
                DetailPanel(title: "Network & SSH", systemImage: "network") {
                    HStack(alignment: .top, spacing: 18) {
                        VStack(alignment: .leading, spacing: 10) {
                            DetailRow(
                                label: "Adapter",
                                value: vmInstance.config.networkEnabled ? "Connected" : "Disconnected"
                            )
                            DetailRow(label: "Mode", value: networkModeText)
                            if vmInstance.config.sharedNetworking && vmInstance.backend == .hypervisor {
                                DetailRow(label: "Guest IP", value: guestIPText)
                            }
                            if vmInstance.config.sharedNetworking
                                && vmInstance.backend == .hypervisor
                                && vmInstance.state == .stopped
                            {
                                Divider()
                                NetworkHelperControls()
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)

                        if vmInstance.ssh.enabled
                            || (vmInstance.config.sharedNetworking
                                && vmInstance.backend == .hypervisor)
                        {
                            Divider()
                            VStack(alignment: .leading, spacing: 8) {
                                Text("SSH Connection")
                                    .font(.subheadline.weight(.medium))
                                SSHConnectionView(vmInstance: vmInstance)
                                    .id(vmInstance.id)
                                if let error = vmInstance.sshError {
                                    Text(error)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                    }
                }
                .gridCellColumns(2)
            }
        }
    }

    private var primaryTitle: String {
        switch vmInstance.state {
        case .stopped: return "Start"
        case .paused: return "Resume"
        case .running: return vmInstance.prefersConsoleWindow ? "Open Console" : "Open Display"
        }
    }

    private var primaryIcon: String {
        if vmInstance.state == .running {
            return vmInstance.prefersConsoleWindow ? "terminal" : "macwindow"
        }
        return "play.fill"
    }

    private var memoryText: String {
        ByteFormatting.formatBytes(vmInstance.config.memoryBytes)
    }

    private var graphicsText: String {
        if vmInstance.guestSystem == .macOS {
            return "Apple GPU"
        }
        if vmInstance.backend == .virtualization {
            return "Apple display"
        }
        return "\(vmInstance.vramMB) MB VRAM"
    }

    private var guestIPText: String {
        if let ip = vmInstance.guestIPv4 { return ip }
        return vmInstance.state == .stopped ? "Not assigned" : "Waiting…"
    }

    private var displayText: String {
        "\(vmInstance.config.displayWidth) × \(vmInstance.config.displayHeight)"
    }

    private var diskNameText: String {
        guard let path = vmInstance.config.diskPath else { return "None" }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private var diskUsageText: String {
        if vmInstance.isDiskMissing { return "Missing" }
        return vmInstance.formattedDiskSummary ?? "None"
    }

    private var sharedFolderText: String {
        guard let path = vmInstance.config.sharedFolderPath, !path.isEmpty else {
            return "None"
        }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return vmInstance.config.sharedFolderReadOnly ? "\(name) (RO)" : name
    }

    private var networkModeText: String {
        if !vmInstance.config.networkEnabled { return "Disabled" }
        if vmInstance.backend == .virtualization { return "Apple NAT" }
        return vmInstance.config.sharedNetworking ? "Shared Network" : "User NAT"
    }

    private var opticalDriveText: String {
        if vmInstance.guestSystem == .macOS { return "Apple restore image" }
        guard let path = vmInstance.isoPath else { return "Empty" }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private var shortIdentifier: String {
        String(vmInstance.id.uuidString.prefix(8)).uppercased()
    }

    private var creationDateText: String {
        vmInstance.creationDate.formatted(date: .abbreviated, time: .omitted)
    }

    private var startErrorPresented: Binding<Bool> {
        Binding(
            get: { startError != nil },
            set: { if !$0 { startError = nil } }
        )
    }

    private func primaryAction() {
        do {
            if vmInstance.state == .stopped {
                try vmInstance.start()
            } else if vmInstance.state == .paused {
                vmInstance.resume()
            }
            let windowID = CreateVMView.preferredWindowID(
                isTerminalOnly: vmInstance.prefersConsoleWindow
            )
            openWindow(id: windowID, value: vmInstance.id)
        } catch {
            startError = error.localizedDescription
        }
    }

    private func ejectOpticalMedia() {
        do {
            try vmManager.updateISO(vmInstance, path: nil)
            mediaNotice = "Ejected optical media."
        } catch {
            startError = error.localizedDescription
        }
    }

    private func ejectCloudInitSeed() {
        do {
            try vmManager.ejectCloudInitSeed(for: vmInstance)
            mediaNotice = "Ejected and removed cloud-init seed ISO."
        } catch {
            startError = error.localizedDescription
        }
    }

    private func mountGuestTools() {
        do {
            _ = try vmManager.mountGuestToolsISO(for: vmInstance)
            mediaNotice =
                "Mounted BOBRVM_TOOLS ISO. In guest: sudo mount -o ro /dev/vdb /mnt && sudo sh /mnt/install-guest-tools.sh"
        } catch {
            startError = error.localizedDescription
        }
    }
}

@MainActor
private enum VMDeleteConfirmation {
    static func present(for vm: VMInstance, vmManager: VMManager) {
        let managedArtifacts = vmManager.managedDiskArtifacts(for: vm)
        let totalAllocatedBytes: Int64 = managedArtifacts.reduce(0) { acc, url in
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
            return acc + Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete \"\(vm.name)\"?"

        let stopPrefix = vm.state == .stopped ? "" : "The virtual machine will be stopped. "
        if managedArtifacts.isEmpty {
            alert.informativeText =
                stopPrefix
                + "The saved configuration and snapshots will be removed. External disk images remain untouched."
        } else {
            alert.informativeText =
                stopPrefix
                + "The saved configuration, snapshots, and any generated seed ISOs will be removed."
        }

        var deleteDisksCheckbox: NSButton?
        if !managedArtifacts.isEmpty {
            let sizeText = ByteFormatting.formatBytes(totalAllocatedBytes)
            let checkbox = NSButton(
                checkboxWithTitle: "Also delete virtual disk and firmware files (\(sizeText))",
                target: nil,
                action: nil
            )
            checkbox.state = .on
            alert.accessoryView = checkbox
            deleteDisksCheckbox = checkbox
        }

        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        alert.buttons[1].keyEquivalent = "\r"
        alert.buttons[0].keyEquivalent = ""

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let shouldDeleteDisks = deleteDisksCheckbox?.state == .on
        Task { await vmManager.deleteVM(vm, deleteDiskFiles: shouldDeleteDisks) }
    }
}

private struct VMLibraryCard: View {
    @ObservedObject var vmInstance: VMInstance
    let isSelected: Bool
    let select: () -> Void
    let showDetails: () -> Void
    let open: () -> Void
    let openConsole: () -> Void
    let pause: () -> Void
    let stop: () -> Void
    let restart: () -> Void
    let duplicate: () -> Void
    let edit: () -> Void
    let delete: () -> Void

    var body: some View {
        Button(action: handleActivation) {
            VStack(alignment: .leading, spacing: 14) {
                cardHeader
                Divider()
                metrics
                Spacer(minLength: 0)
                controls
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 214, alignment: .topLeading)
            .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color(nsColor: .separatorColor),
                        lineWidth: isSelected ? 2 : 1
                    )
            }
            .contentShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .contextMenu { contextMenuItems }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: "Show Details", showDetails)
    }

    // SwiftUI's TapGesture(count: 2) never fires when layered on a Button,
    // so double-clicks are detected from AppKit's own click counting.
    private func handleActivation() {
        let event = NSApp.currentEvent
        if let event,
            event.type == .leftMouseUp || event.type == .leftMouseDown,
            event.clickCount >= 2
        {
            if vmInstance.state == .stopped && vmInstance.isDiskMissing {
                showDetails()
            } else {
                open()
            }
        } else {
            select()
        }
    }

    private var cardHeader: some View {
        HStack(alignment: .top, spacing: 12) {
            GuestSystemIcon(
                system: vmInstance.guestSystem,
                size: 40,
                statusDotState: vmInstance.state
            )
            VStack(alignment: .leading, spacing: 4) {
                Text(vmInstance.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(vmInstance.guestSystem.displayName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if vmInstance.isDiskMissing {
                MissingDiskBadge()
            } else {
                VMStateBadge(state: vmInstance.state)
            }
        }
    }

    private var metrics: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
            GridRow {
                MetricLabel(icon: "cpu", value: "\(vmInstance.config.vcpuCount) cores")
                MetricLabel(icon: "memorychip", value: memoryText)
            }
            GridRow {
                MetricLabel(icon: "internaldrive", value: diskText)
                MetricLabel(icon: "display", value: displayText)
            }
            GridRow {
                MetricLabel(icon: "opticaldisc", value: opticalDriveText)
                    .gridCellColumns(2)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Button(action: showDetails) {
                Label("Details", systemImage: "info.circle")
            }
            .buttonStyle(.bordered)
            .help("Inspect virtual machine details")

            Button(action: edit) {
                Label("Settings", systemImage: "gearshape")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.bordered)
            .help("Virtual machine settings")

            Spacer()

            if vmInstance.state == .running {
                Button(action: pause) {
                    Label("Pause", systemImage: "pause.fill")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .help("Pause")
            }

            if vmInstance.state != .stopped {
                Button(action: stop) {
                    Label("Stop", systemImage: "stop.fill")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .help("Stop")
            }

            Button(action: open) {
                Label(primaryTitle, systemImage: primaryIcon)
            }
            .buttonStyle(.borderedProminent)
            .disabled(vmInstance.state == .stopped && vmInstance.isDiskMissing)
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        Button(primaryTitle, systemImage: primaryIcon, action: open)
            .disabled(vmInstance.state == .stopped && vmInstance.isDiskMissing)
        if vmInstance.state == .running {
            Button("Pause", systemImage: "pause.fill", action: pause)
            Button("Restart", systemImage: "arrow.clockwise", action: restart)
        }
        if vmInstance.state != .stopped {
            Button("Stop", systemImage: "stop.fill", role: .destructive, action: stop)
        }
        if vmInstance.backend == .hypervisor && vmInstance.guestSystem != .macOS {
            Button("Open Console", systemImage: "terminal", action: openConsole)
        }
        Divider()
        if vmInstance.guestSystem != .macOS {
            ISOMediaActions(vmInstance: vmInstance)
            Divider()
        }
        Button("Show Details", systemImage: "info.circle", action: showDetails)
        Button("Settings…", systemImage: "gearshape", action: edit)
        Button("Duplicate", systemImage: "plus.square.on.square", action: duplicate)
            .disabled(
                vmInstance.state != .stopped
                    || vmInstance.guestSystem == .macOS
                    || vmInstance.isDiskMissing
            )
        Divider()
        Button("Delete…", systemImage: "trash", role: .destructive, action: delete)
    }

    private var primaryTitle: String {
        switch vmInstance.state {
        case .stopped: return "Start"
        case .paused: return "Resume"
        case .running: return "Open"
        }
    }

    private var primaryIcon: String {
        vmInstance.state == .running ? "macwindow" : "play.fill"
    }

    private var memoryText: String {
        ByteFormatting.formatBytes(vmInstance.config.memoryBytes)
    }

    private var diskText: String {
        if vmInstance.isDiskMissing { return "Missing disk" }
        return vmInstance.formattedDiskSummary ?? "No disk"
    }

    private var displayText: String {
        "\(vmInstance.config.displayWidth) × \(vmInstance.config.displayHeight)"
    }

    private var opticalDriveText: String {
        if vmInstance.guestSystem == .macOS { return "Apple Virtualization" }
        guard let path = vmInstance.isoPath else { return "CD/DVD: Empty" }
        return URL(fileURLWithPath: path).lastPathComponent
    }
}

struct MissingDiskBadge: View {
    var body: some View {
        Label("Missing Disk", systemImage: "exclamationmark.triangle.fill")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.orange)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.orange.opacity(0.14), in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
            }
    }
}

private struct DetailPanel<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: systemImage)
                .font(.headline)
            Divider()
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor))
        }
    }
}

private struct DetailRow: View {
    let label: String
    let value: String
    var middleTruncate = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 6)
            Text(value)
                .foregroundStyle(.primary)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(middleTruncate ? .middle : .tail)
                .multilineTextAlignment(.trailing)
                .layoutPriority(1)
        }
    }
}

private struct MetricLabel: View {
    let icon: String
    let value: String

    var body: some View {
        Label(value, systemImage: icon)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

struct VMStateBadge: View {
    let state: VMState

    var body: some View {
        Label {
            Text(state.presentationName)
                .foregroundStyle(.primary)
        } icon: {
            Image(systemName: state.presentationIcon)
                .foregroundStyle(state.presentationColor)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(.secondary.opacity(0.1), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(state.presentationColor.opacity(0.28))
        }
        .accessibilityLabel("Status: \(state.presentationName)")
    }
}

struct GuestSystemIcon: View {
    let system: GuestSystem
    let size: CGFloat
    var statusDotState: VMState? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let cornerRadius = max(6, size * 0.24)
        ZStack(alignment: .bottomTrailing) {
            system.presentationImage
                .font(.system(size: size * glyphScale, weight: .semibold))
                .foregroundStyle(glyphColor)
                .frame(width: size, height: size)
                .background(
                    tileBackground,
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(tileBorderColor, lineWidth: 1)
                }

            if let statusDotState, statusDotState != .stopped {
                Circle()
                    .fill(statusDotState.presentationColor)
                    .frame(width: 8, height: 8)
                    .overlay {
                        Circle()
                            .strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5)
                    }
                    .offset(x: 2, y: 2)
            }
        }
        .accessibilityHidden(true)
    }

    private var glyphScale: CGFloat {
        system == .linux ? 0.54 : 0.48
    }

    private var glyphColor: Color {
        if colorScheme == .dark {
            switch system {
            case .windows:
                return Color(red: 0.24, green: 0.67, blue: 1.0)
            case .linux:
                return Color(red: 1.0, green: 0.62, blue: 0.14)
            case .macOS:
                return .white
            }
        }
        return system.symbolColor
    }

    private var tileBackground: Color {
        if colorScheme == .dark {
            return Color(nsColor: NSColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1))
        }
        if system == .macOS {
            return Color.black.opacity(0.07)
        }
        return system.presentationColor.opacity(0.13)
    }

    private var tileBorderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.07)
    }
}

extension GuestSystem {
    @ViewBuilder
    var presentationImage: some View {
        switch self {
        case .linux: Image("Tux")
        case .macOS: Image(systemName: "apple.logo")
        case .windows: Image(systemName: "rectangle.split.2x2.fill")
        }
    }

    var presentationColor: Color {
        switch self {
        case .linux: return .orange
        case .macOS: return .primary
        case .windows: return .blue
        }
    }

    var symbolColor: Color {
        self == .macOS ? .primary : presentationColor
    }
}

struct VMSnapshotsPopoverContent: View {
    @ObservedObject var vmInstance: VMInstance
    @EnvironmentObject private var vmManager: VMManager
    @Environment(\.openWindow) private var openWindow

    @State private var newSnapshotName = ""
    @State private var quiesced = false
    @State private var isWorking = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Snapshots", systemImage: "clock.arrow.circlepath")
                    .font(.headline)
                Spacer()
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if vmInstance.state == .running {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("Snapshot name", text: $newSnapshotName)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { takeSnapshot() }
                        Button("Take") {
                            takeSnapshot()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isWorking)
                    }
                    if vmInstance.guestSystem != .macOS {
                        Toggle("Quiesce guest filesystems", isOn: $quiesced)
                            .font(.caption)
                            .disabled(!vmInstance.isGuestManagementReady || isWorking)
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            let records = vmManager.snapshots(for: vmInstance)
            if records.isEmpty {
                Text("No snapshots saved yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 14)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(records) { snapshot in
                            snapshotRow(snapshot)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }

            if vmInstance.state != .stopped && !records.isEmpty {
                Text("Stop the virtual machine to restore a snapshot.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(16)
        .frame(width: 340)
    }

    private func snapshotRow(_ snapshot: VMSnapshotRecord) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(snapshot.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    if snapshot.quiesced {
                        Text("Quiesced")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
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

            Spacer(minLength: 8)

            Button("Restore") {
                confirmRestore(snapshot)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vmInstance.state != .stopped || isWorking)

            Button(role: .destructive) {
                deleteSnapshot(snapshot)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .disabled(isWorking)
            .help("Delete snapshot")
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        }
    }

    private func takeSnapshot() {
        let trimmed = newSnapshotName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name =
            trimmed.isEmpty
            ? "Snapshot \(Date().formatted(date: .abbreviated, time: .shortened))"
            : trimmed
        isWorking = true
        errorMessage = nil
        let useQuiesced = quiesced && vmInstance.isGuestManagementReady
        Task {
            do {
                _ = try await vmManager.createNamedSnapshot(
                    for: vmInstance,
                    name: name,
                    quiesced: useQuiesced
                )
                newSnapshotName = ""
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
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

        isWorking = true
        errorMessage = nil
        Task {
            do {
                try await vmManager.restoreNamedSnapshot(snapshot, for: vmInstance)
                openWindow(id: "vm-display", value: vmInstance.id)
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func deleteSnapshot(_ snapshot: VMSnapshotRecord) {
        do {
            try vmManager.deleteNamedSnapshot(snapshot, for: vmInstance)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct SSHConnectionView: View {
    @ObservedObject var vmInstance: VMInstance
    @State private var username: String
    @State private var errorMessage: String?

    init(vmInstance: VMInstance) {
        self.vmInstance = vmInstance
        _username = State(initialValue: vmInstance.ssh.username)
    }

    private var canConnect: Bool {
        var settings = vmInstance.ssh
        settings.username = username
        return vmInstance.sshPort != 0 && settings.validUsername
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Guest username", text: $username)
                .textFieldStyle(.roundedBorder)
                .onSubmit { saveUsername() }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    openSSHButton
                    copySSHButton
                }
                VStack(alignment: .leading, spacing: 6) {
                    openSSHButton
                    copySSHButton
                }
            }
            .disabled(!canConnect)
            Text("Enable SSH inside the guest before connecting.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        }
        .onChange(of: vmInstance.ssh.username) { _, value in username = value }
    }

    private var openSSHButton: some View {
        Button("Open SSH", systemImage: "terminal") {
            guard saveUsername() else { return }
            vmInstance.openSSH()
        }
        .buttonStyle(.bordered)
        .fixedSize()
    }

    private var copySSHButton: some View {
        Button("Copy SSH", systemImage: "doc.on.doc") {
            guard saveUsername() else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(vmInstance.sshCommand, forType: .string)
        }
        .buttonStyle(.bordered)
        .fixedSize()
    }

    @discardableResult
    private func saveUsername() -> Bool {
        do {
            try vmInstance.updateSSHUsername(username)
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}

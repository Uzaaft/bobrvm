import AppKit
import SwiftUI

/// Projection of a CLI-managed virtual machine record from the shared inventory store.
struct CLIInventoryEntry: Identifiable, Hashable, Sendable {
    let recordID: String
    let name: String
    let backend: String
    let file: URL
    let memoryMB: UInt64
    let cpuCount: UInt8
    let disk: String?
    let diskExists: Bool
    let isRunning: Bool

    var id: String { recordID }

    var inferredGuestSystem: GuestSystem {
        let lowered = backend.lowercased()
        if lowered.contains("macos") { return .macOS }
        if lowered.contains("windows") { return .windows }
        return .linux
    }

    var backendDisplayName: String {
        let lowered = backend.lowercased()
        if lowered.contains("vz") || lowered.contains("virtualization") {
            return "Virtualization"
        }
        return "Hypervisor"
    }

    var startCommand: String {
        "bobrvm start \(Self.shellQuote(recordID))"
    }

    var mcpCommand: String {
        "bobrvm mcp --vm \(Self.shellQuote(recordID))"
    }

    var fallbackJSONInfo: String {
        var payload: [String: Any] = [
            "id": recordID,
            "name": name,
            "source": "cli",
            "backend": backend,
            "cpus": Int(cpuCount),
            "memory_mb": memoryMB,
            "config_path": file.path,
            "disk_exists": diskExists,
            "state": isRunning ? "running" : "stopped",
        ]
        if let disk {
            payload["disk_path"] = disk
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ),
            let text = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return text
    }

    static func shellQuote(_ value: String) -> String {
        MCPClientInstaller.shellQuoteIfNeeded(value)
    }

    private final class Collector {
        var entries: [RawEntry] = []
    }

    private struct RawEntry {
        let recordID: String
        let name: String
        let backend: String
        let file: URL
        let memoryMB: UInt64
        let cpuCount: UInt8
        let disk: String?
        let diskExists: Bool
    }

    static func read(directory: URL? = nil, cliBinaryPath: String? = nil) throws
        -> [CLIInventoryEntry]
    {
        let collector = Collector()
        let receive: bobrvm_inventory_callback_f = { context, pointer in
            guard let context, let pointer else { return }
            let collector = Unmanaged<Collector>.fromOpaque(context).takeUnretainedValue()
            let entry = pointer.pointee
            guard entry.source == 0 else { return }
            collector.entries.append(
                RawEntry(
                    recordID: String(cString: entry.id),
                    name: String(cString: entry.name),
                    backend: String(cString: entry.backend),
                    file: URL(fileURLWithPath: String(cString: entry.config_path)),
                    memoryMB: entry.memory_bytes / (1024 * 1024),
                    cpuCount: entry.cpus,
                    disk: entry.disk_path.map { String(cString: $0) },
                    diskExists: entry.disk_status == 0 || entry.disk_status == 1
                )
            )
        }
        let context = Unmanaged.passUnretained(collector).toOpaque()
        let code: bobrvm_error_e
        if let directory {
            code = directory.path.withCString {
                bobrvm_inventory_read($0, nil, receive, context)
            }
        } else {
            code = bobrvm_inventory_read(nil, nil, receive, context)
        }
        guard code.rawValue == BOBRVM_OK.rawValue else {
            throw BobrvmError(code: Int32(code.rawValue))
        }

        let runningIDs = detectRunningVMs(cliBinaryPath: cliBinaryPath)
        return collector.entries.map { raw in
            let running = runningIDs.contains(raw.recordID)
            return CLIInventoryEntry(
                recordID: raw.recordID,
                name: raw.name,
                backend: raw.backend,
                file: raw.file,
                memoryMB: raw.memoryMB,
                cpuCount: raw.cpuCount,
                disk: raw.disk,
                diskExists: raw.diskExists,
                isRunning: running
            )
        }
    }

    static func parseRunningCLIIDs(from data: Data) -> Set<String> {
        guard let parsed = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }
        let items: [[String: Any]]
        if let array = parsed as? [[String: Any]] {
            items = array
        } else if let dict = parsed as? [String: Any],
            let vms = dict["vms"] as? [[String: Any]]
        {
            items = vms
        } else {
            return []
        }

        var runningIDs: Set<String> = []
        for item in items {
            guard (item["source"] as? String)?.lowercased() == "cli" else { continue }
            let state = (item["state"] as? String)?.lowercased()
            let runningFlag = (item["running"] as? Bool) ?? false
            guard state == "running" || runningFlag else { continue }
            if let id = item["id"] as? String, !id.isEmpty {
                runningIDs.insert(id)
            } else if let name = item["name"] as? String, !name.isEmpty {
                runningIDs.insert("cli:\(name)")
            }
        }
        return runningIDs
    }

    private static func detectRunningVMs(cliBinaryPath: String?) -> Set<String> {
        guard let binary = cliBinaryPath, !binary.isEmpty else {
            return []
        }
        if binary.contains("/"), !FileManager.default.isExecutableFile(atPath: binary) {
            return []
        }
        guard let output = try? CLIProcessRunner.run(executable: binary, arguments: ["list", "--json"]),
            output.exitCode == 0,
            let data = output.stdout.data(using: .utf8)
        else {
            return []
        }
        return parseRunningCLIIDs(from: data)
    }
}

private final class LockedPipeDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) {
        lock.lock()
        data = value
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

enum CLIProcessRunner {
    struct Result: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    static func run(executable: String, arguments: [String]) throws -> Result {
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        if executable.contains("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable] + arguments
        }

        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        let stdoutBox = LockedPipeDataBox()
        let stderrBox = LockedPipeDataBox()
        let drainGroup = DispatchGroup()

        drainGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutBox.set(stdoutHandle.readDataToEndOfFile())
            drainGroup.leave()
        }

        drainGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrBox.set(stderrHandle.readDataToEndOfFile())
            drainGroup.leave()
        }

        drainGroup.wait()
        process.waitUntilExit()

        return Result(
            exitCode: process.terminationStatus,
            stdout: String(decoding: stdoutBox.get(), as: UTF8.self),
            stderr: String(decoding: stderrBox.get(), as: UTF8.self)
        )
    }

    static func launchInTerminal(command: String) throws {
        let escaped =
            command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        let result = try run(executable: "/usr/bin/osascript", arguments: ["-e", script])
        if result.exitCode != 0 {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(
                domain: "com.bobrvm.cli",
                code: Int(result.exitCode),
                userInfo: [
                    NSLocalizedDescriptionKey: detail.isEmpty
                        ? "Could not launch Terminal for CLI command." : detail
                ]
            )
        }
    }
}

struct CLIInventoryView: View {
    let searchText: String
    @State private var entries: [CLIInventoryEntry] = []
    @State private var selectedEntryID: String?
    @State private var busyEntryIDs: Set<String> = []
    @State private var entryPendingDelete: CLIInventoryEntry?
    @State private var errorMessage: String?
    @State private var actionErrorTitle = ""
    @State private var actionErrorMessage: String?
    @State private var toastMessage: String?
    @State private var toastDismissTask: Task<Void, Never>?
    @State private var refreshID = UUID()

    private let installer = MCPClientInstaller()

    private var filteredEntries: [CLIInventoryEntry] {
        entries.filter {
            searchText.isEmpty || $0.name.localizedStandardContains(searchText)
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            content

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
                .padding(.top, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toastMessage)
        .navigationTitle("Command Line VMs")
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    refreshID = UUID()
                }
                .help("Refresh command-line VM inventory")
            }
        }
        .confirmationDialog(
            "Delete CLI Virtual Machine?",
            isPresented: deleteConfirmationPresented,
            titleVisibility: .visible,
            presenting: entryPendingDelete
        ) { entry in
            Button("Delete \"\(entry.name)\"", role: .destructive) {
                entryPendingDelete = nil
                deleteEntry(entry)
            }
            Button("Cancel", role: .cancel) {
                entryPendingDelete = nil
            }
        } message: { entry in
            Text(
                "Runs `bobrvm delete \(entry.recordID)` to remove this CLI virtual machine configuration."
            )
        }
        .alert(actionErrorTitle, isPresented: actionErrorPresented) {
            Button("OK") { actionErrorMessage = nil }
        } message: {
            Text(actionErrorMessage ?? "An unknown error occurred.")
        }
        .task(id: refreshID) {
            let cliPath = installer.resolveCLIBinaryPath()
            do {
                let found = try await Task.detached {
                    try CLIInventoryEntry.read(cliBinaryPath: cliPath)
                }.value
                guard !Task.isCancelled else { return }
                entries = found
                errorMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        ) { _ in
            refreshID = UUID()
        }
    }

    @ViewBuilder
    private var content: some View {
        if let errorMessage, entries.isEmpty {
            ContentUnavailableView(
                "Unable to Read CLI VMs",
                systemImage: "exclamationmark.triangle",
                description: Text(errorMessage)
            )
        } else if entries.isEmpty {
            ContentUnavailableView(
                "No Command Line VMs",
                systemImage: "terminal",
                description: Text("Virtual machines created with the bobrvm CLI appear here.")
            )
        } else if filteredEntries.isEmpty {
            ContentUnavailableView.search(text: searchText)
        } else {
            ScrollView {
                LazyVStack(spacing: 4) {
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                            .padding(.bottom, 4)
                    }

                    ForEach(filteredEntries) { entry in
                        CLIInventoryCompactRow(
                            entry: entry,
                            isSelected: selectedEntryID == entry.id,
                            isBusy: busyEntryIDs.contains(entry.id),
                            select: { selectedEntryID = entry.id },
                            start: { startEntry(entry) },
                            stop: { stopEntry(entry) },
                            copyMCPCommand: { copyMCPCommand(for: entry) },
                            copyJSONInfo: { copyJSONInfo(for: entry) },
                            copyStartCommand: { copyStartCommand(for: entry) },
                            revealConfig: {
                                NSWorkspace.shared.activateFileViewerSelecting([entry.file])
                            },
                            requestDelete: { entryPendingDelete = entry }
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }
            .contentShape(Rectangle())
            .onTapGesture { selectedEntryID = nil }
        }
    }

    private var subtitle: String {
        let count = entries.count
        return count == 1 ? "1 CLI virtual machine" : "\(count) CLI virtual machines"
    }

    private var deleteConfirmationPresented: Binding<Bool> {
        Binding(
            get: { entryPendingDelete != nil },
            set: { if !$0 { entryPendingDelete = nil } }
        )
    }

    private var actionErrorPresented: Binding<Bool> {
        Binding(
            get: { actionErrorMessage != nil },
            set: { if !$0 { actionErrorMessage = nil } }
        )
    }

    private func startEntry(_ entry: CLIInventoryEntry) {
        let cliBinary = installer.resolveCLIBinaryPath()
        let command = "\(MCPClientInstaller.shellQuoteIfNeeded(cliBinary)) start \(CLIInventoryEntry.shellQuote(entry.recordID))"
        busyEntryIDs.insert(entry.id)
        Task {
            let failure: String? = await Task.detached {
                do {
                    try CLIProcessRunner.launchInTerminal(command: command)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            busyEntryIDs.remove(entry.id)
            if let failure {
                showActionError(title: "Could Not Start \"\(entry.name)\"", message: failure)
            } else {
                showToast("Starting \"\(entry.name)\" in Terminal")
                refreshID = UUID()
            }
        }
    }

    private func stopEntry(_ entry: CLIInventoryEntry) {
        let cliBinary = installer.resolveCLIBinaryPath()
        busyEntryIDs.insert(entry.id)
        Task {
            let outcome: Result<Void, Error> = await Task.detached {
                do {
                    let result = try CLIProcessRunner.run(
                        executable: cliBinary,
                        arguments: ["stop", entry.recordID]
                    )
                    if result.exitCode == 0 {
                        return .success(())
                    }
                    let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    let message =
                        !stderr.isEmpty
                        ? stderr
                        : (!stdout.isEmpty ? stdout : "bobrvm stop exited with status \(result.exitCode).")
                    return .failure(
                        NSError(
                            domain: "com.bobrvm.cli",
                            code: Int(result.exitCode),
                            userInfo: [NSLocalizedDescriptionKey: message]
                        )
                    )
                } catch {
                    return .failure(error)
                }
            }.value
            busyEntryIDs.remove(entry.id)
            switch outcome {
            case .success:
                showToast("Stopped \"\(entry.name)\"")
                refreshID = UUID()
            case .failure(let error):
                showActionError(
                    title: "Could Not Stop \"\(entry.name)\"",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func deleteEntry(_ entry: CLIInventoryEntry) {
        let cliBinary = installer.resolveCLIBinaryPath()
        busyEntryIDs.insert(entry.id)
        Task {
            let outcome: Result<Void, Error> = await Task.detached {
                do {
                    let result = try CLIProcessRunner.run(
                        executable: cliBinary,
                        arguments: ["delete", entry.recordID]
                    )
                    if result.exitCode == 0 {
                        return .success(())
                    }
                    let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let message =
                        stderr.isEmpty
                        ? "bobrvm delete exited with status \(result.exitCode)." : stderr
                    return .failure(
                        NSError(
                            domain: "com.bobrvm.cli",
                            code: Int(result.exitCode),
                            userInfo: [NSLocalizedDescriptionKey: message]
                        )
                    )
                } catch {
                    return .failure(error)
                }
            }.value
            busyEntryIDs.remove(entry.id)
            switch outcome {
            case .success:
                if selectedEntryID == entry.id {
                    selectedEntryID = nil
                }
                showToast("Deleted \"\(entry.name)\"")
                refreshID = UUID()
            case .failure(let error):
                showActionError(
                    title: "Could Not Delete \"\(entry.name)\"",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func copyMCPCommand(for entry: CLIInventoryEntry) {
        let cliBinary = installer.resolveCLIBinaryPath()
        let command = "\(MCPClientInstaller.shellQuoteIfNeeded(cliBinary)) mcp --vm \(CLIInventoryEntry.shellQuote(entry.recordID))"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        showToast("Copied MCP command for \"\(entry.name)\"")
    }

    private func copyStartCommand(for entry: CLIInventoryEntry) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.startCommand, forType: .string)
        showToast("Copied start command")
    }

    private func copyJSONInfo(for entry: CLIInventoryEntry) {
        let cliBinary = installer.resolveCLIBinaryPath()
        busyEntryIDs.insert(entry.id)
        Task {
            let jsonText: String = await Task.detached {
                if let result = try? CLIProcessRunner.run(
                    executable: cliBinary,
                    arguments: ["info", entry.recordID, "--json"]
                ),
                    result.exitCode == 0
                {
                    let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return trimmed
                    }
                }
                return entry.fallbackJSONInfo
            }.value
            busyEntryIDs.remove(entry.id)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(jsonText, forType: .string)
            showToast("Copied JSON info for \"\(entry.name)\"")
        }
    }

    private func showActionError(title: String, message: String) {
        actionErrorTitle = title
        actionErrorMessage = message
    }

    private func showToast(_ message: String) {
        toastDismissTask?.cancel()
        toastMessage = message
        toastDismissTask = Task {
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            toastMessage = nil
        }
    }
}

private struct CLIInventoryCompactRow: View {
    let entry: CLIInventoryEntry
    let isSelected: Bool
    let isBusy: Bool
    let select: () -> Void
    let start: () -> Void
    let stop: () -> Void
    let copyMCPCommand: () -> Void
    let copyJSONInfo: () -> Void
    let copyStartCommand: () -> Void
    let revealConfig: () -> Void
    let requestDelete: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 12) {
            GuestSystemIcon(
                system: entry.inferredGuestSystem,
                size: 30,
                statusDotState: entry.isRunning ? .running : .stopped
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(entry.name)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if !entry.diskExists {
                        MissingDiskBadge()
                    } else if entry.isRunning {
                        Text("Running")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.14), in: Capsule())
                            .fixedSize()
                    }
                }

                Text(compactSpecsSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 12)

            HStack(spacing: 6) {
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.trailing, 2)
                }

                if entry.isRunning {
                    Button(role: .destructive, action: stop) {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .fixedSize()
                    .disabled(isBusy)
                } else {
                    Button(action: start) {
                        Label("Start", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .fixedSize()
                    .disabled(isBusy || !entry.diskExists)

                    Button(action: stop) {
                        Label("Stop", systemImage: "stop.fill")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(isBusy)
                    .help("Stop CLI virtual machine (bobrvm stop)")
                }

                Button(action: copyMCPCommand) {
                    Label("Copy MCP", systemImage: "sparkles")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("Copy MCP command (bobrvm mcp --vm \(entry.recordID))")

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
            select()
        }
        .contextMenu { rowMenuItems }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(entry.name)
        .accessibilityValue("\(entry.isRunning ? "Running" : "Stopped"), \(compactSpecsSummary)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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

    private var compactSpecsSummary: String {
        let mem = ByteFormatting.formatBytes(entry.memoryMB * 1024 * 1024)
        let cpuLabel = entry.cpuCount == 1 ? "1 CPU" : "\(entry.cpuCount) CPUs"
        return "\(cpuLabel) · \(mem) · \(entry.backendDisplayName)"
    }

    @ViewBuilder
    private var rowMenuItems: some View {
        Button("Start in Terminal", systemImage: "play.fill", action: start)
            .disabled(isBusy || !entry.diskExists)
        Button("Stop", systemImage: "stop.fill", action: stop)
            .disabled(isBusy)
        Divider()
        Button("Copy MCP Command", systemImage: "sparkles", action: copyMCPCommand)
        Button("Copy JSON Info", systemImage: "curlybraces", action: copyJSONInfo)
            .disabled(isBusy)
        Button("Copy Start Command", systemImage: "terminal", action: copyStartCommand)
        Button("Reveal Config in Finder", systemImage: "folder", action: revealConfig)
        Divider()
        Button("Delete…", systemImage: "trash", role: .destructive, action: requestDelete)
            .disabled(isBusy)
    }
}

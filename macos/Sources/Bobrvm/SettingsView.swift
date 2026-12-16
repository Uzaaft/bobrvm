import AppKit
import SwiftUI

private enum AppSettingsTab: String, CaseIterable, Identifiable {
    case general
    case displayPerformance
    case storageImages
    case cliAgents

    var id: Self { self }

    var title: String {
        switch self {
        case .general: return "General"
        case .displayPerformance: return "Display & Performance"
        case .storageImages: return "Storage & Base Images"
        case .cliAgents: return "CLI & AI Agents"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape.fill"
        case .displayPerformance: return "gauge.with.dots.needle.67percent"
        case .storageImages: return "internaldrive.fill"
        case .cliAgents: return "terminal.fill"
        }
    }

    var iconColor: Color {
        switch self {
        case .general: return .gray
        case .displayPerformance: return .blue
        case .storageImages: return .indigo
        case .cliAgents: return .purple
        }
    }
}

struct SettingsView: View {
    @State private var selectedTab: AppSettingsTab = .general

    @AppStorage(AppPreferences.Keys.defaultMemoryGB) private var defaultMemoryGB = 4
    @AppStorage(AppPreferences.Keys.defaultCPUCores) private var defaultVCPUs = 2
    @AppStorage(AppPreferences.Keys.libraryLayoutMode)
    private var libraryLayoutMode: LibraryLayoutMode = .list
    @AppStorage(AppPreferences.Keys.defaultFpsLimit) private var defaultFpsLimit = 0
    @AppStorage(AppPreferences.Keys.defaultThrottleBackgroundFps)
    private var defaultThrottleBackgroundFps = false
    @AppStorage(AppPreferences.Keys.defaultRetinaDisplay)
    private var defaultRetinaDisplay = true

    private let systemInfo = SystemInfo()

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 220)
            Divider()
            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 680, idealWidth: 720, minHeight: 480, idealHeight: 540)
        .onAppear(perform: normalizeDefaults)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(AppSettingsTab.allCases) { tab in
                SidebarTabButton(
                    title: tab.title,
                    systemImage: tab.systemImage,
                    iconColor: tab.iconColor,
                    isSelected: selectedTab == tab
                ) {
                    selectedTab = tab
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 14)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(selectedTab.title)
                .font(.title3.weight(.semibold))
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 10)

            switch selectedTab {
            case .general:
                GeneralSettingsTab(
                    defaultMemoryGB: $defaultMemoryGB,
                    defaultVCPUs: $defaultVCPUs,
                    libraryLayoutMode: $libraryLayoutMode,
                    systemInfo: systemInfo
                )
            case .displayPerformance:
                DisplayPerformanceSettingsTab(
                    defaultFpsLimit: $defaultFpsLimit,
                    defaultThrottleBackgroundFps: $defaultThrottleBackgroundFps,
                    defaultRetinaDisplay: $defaultRetinaDisplay
                )
            case .storageImages:
                StorageBaseImagesSettingsTab()
            case .cliAgents:
                CLIAgentsSettingsTab()
            }
        }
    }

    private func normalizeDefaults() {
        defaultMemoryGB = systemInfo.clampDefaultMemoryGB(defaultMemoryGB)
        defaultVCPUs = systemInfo.clampDefaultVCPUCount(defaultVCPUs)
    }
}

private struct GeneralSettingsTab: View {
    @Binding var defaultMemoryGB: Int
    @Binding var defaultVCPUs: Int
    @Binding var libraryLayoutMode: LibraryLayoutMode
    let systemInfo: SystemInfo

    var body: some View {
        Form {
            Section {
                Picker("Default memory", selection: $defaultMemoryGB) {
                    ForEach(systemInfo.defaultMemoryOptionsGB, id: \.self) { gb in
                        Text("\(gb) GB").tag(gb)
                    }
                }
                .pickerStyle(.menu)

                Picker("Default CPU cores", selection: $defaultVCPUs) {
                    ForEach(1...systemInfo.cpuCount, id: \.self) { count in
                        Text("\(count) \(count == 1 ? "core" : "cores")").tag(count)
                    }
                }
                .pickerStyle(.menu)
            } header: {
                Text("New Virtual Machines")
            } footer: {
                Text("These values are preselected when you create a new virtual machine.")
            }

            Section("Library") {
                Picker("Default library view", selection: $libraryLayoutMode) {
                    ForEach(LibraryLayoutMode.allCases) { mode in
                        Label(mode.displayName, systemImage: mode.symbolName)
                            .tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("This Mac") {
                LabeledContent("Installed memory") {
                    Text("\(systemInfo.totalMemoryGB) GB")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                LabeledContent("CPU cores") {
                    Text("\(systemInfo.cpuCount)")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                LabeledContent("Display refresh rate") {
                    Text("\(max(60, NSScreen.main?.maximumFramesPerSecond ?? 60)) Hz")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .formStyle(.grouped)
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .contentMargins(.vertical, 8, for: .scrollContent)
    }
}

private struct DisplayPerformanceSettingsTab: View {
    @Binding var defaultFpsLimit: Int
    @Binding var defaultThrottleBackgroundFps: Bool
    @Binding var defaultRetinaDisplay: Bool

    private var hostRefreshHz: Int {
        max(60, NSScreen.main?.maximumFramesPerSecond ?? 60)
    }

    private var fpsOptions: [Int] {
        var options = VMSurfaceView.fpsLimitOptions(for: hostRefreshHz)
        if defaultFpsLimit > 0 && !options.contains(defaultFpsLimit) {
            options.append(defaultFpsLimit)
            options.sort(by: >)
        }
        return options
    }

    var body: some View {
        Form {
            Section {
                Picker("Default frame rate limit", selection: $defaultFpsLimit) {
                    Text("Off (Uncapped)").tag(0)
                    ForEach(fpsOptions, id: \.self) { limit in
                        Text("\(limit) fps").tag(limit)
                    }
                }
                .pickerStyle(.menu)

                Toggle(
                    "Throttle frame rate in background by default",
                    isOn: $defaultThrottleBackgroundFps
                )
            } header: {
                Text("Frame Pacing")
            } footer: {
                Text(
                    "Capping frames at a divisor of your display refresh rate (\(hostRefreshHz) Hz) "
                        + "reduces GPU load and heat without judder."
                )
            }

            Section {
                Toggle(
                    "Use full Retina resolution by default",
                    isOn: $defaultRetinaDisplay
                )
            } header: {
                Text("Display Scaling")
            } footer: {
                Text("Applies to newly created virtual machines. You can override this per VM.")
            }
        }
        .formStyle(.grouped)
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .contentMargins(.vertical, 8, for: .scrollContent)
    }
}

private struct StorageBaseImagesSettingsTab: View {
    @State private var cachedImages: [CachedBaseImage] = []
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section("Virtual Machine Storage") {
                LabeledContent("Location") {
                    Text(DiskManager.appSupportDir.path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }

                HStack {
                    Button("Reveal in Finder", systemImage: "folder") {
                        revealStorageDirectory()
                    }
                    Spacer()
                }
            }

            Section {
                if cachedImages.isEmpty {
                    Text("No cached OS base images or macOS restore images found.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(cachedImages) { image in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(image.name)
                                    .font(.body.weight(.medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                HStack(spacing: 6) {
                                    Text(kindLabel(image.kind))
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(.quaternary, in: Capsule())
                                    Text(image.formattedSize)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                            }
                            Spacer()
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([image.url])
                            } label: {
                                Image(systemName: "folder")
                            }
                            .buttonStyle(.borderless)
                            .help("Reveal in Finder")

                            Button(role: .destructive) {
                                deleteImage(image)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("Delete cached image")
                        }
                    }
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                HStack {
                    Text("Cached Base OS & Restore Images")
                    Spacer()
                    Button {
                        reloadCachedImages()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh cached images")
                }
            } footer: {
                Text("Cached base images speed up creating new VMs and can be safely removed to reclaim disk space.")
            }
        }
        .formStyle(.grouped)
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .contentMargins(.vertical, 8, for: .scrollContent)
        .onAppear(perform: reloadCachedImages)
    }

    private func kindLabel(_ kind: CachedBaseImage.Kind) -> String {
        switch kind {
        case .linuxBaseImage: return "Linux Base Image"
        case .macOSRestoreImage: return "macOS IPSW"
        }
    }

    private func revealStorageDirectory() {
        let dir = DiskManager.appSupportDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    private func reloadCachedImages() {
        cachedImages = BaseOSStore.listCachedBaseImages()
    }

    private func deleteImage(_ image: CachedBaseImage) {
        do {
            try BaseOSStore.deleteCachedBaseImage(at: image.url)
            errorMessage = nil
            reloadCachedImages()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct CLIAgentsSettingsTab: View {
    @State private var cliInstalled = false
    @State private var cliTargetPath: String?
    @State private var isInstallingCLI = false
    @State private var installFeedback: String?
    @State private var installError: String?

    private let installDestination = "/usr/local/bin/bobrvm"

    private var bundledCLIPath: String {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/bin/bobrvm")
            .path
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(
                        systemName: cliInstalled
                            ? "checkmark.circle.fill" : "terminal.fill"
                    )
                    .foregroundStyle(cliInstalled ? .green : .secondary)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(cliInstalled ? "CLI Installed" : "CLI Not Installed")
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                            if cliInstalled {
                                Text("Ready")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.14), in: Capsule())
                                    .fixedSize()
                            }
                        }
                        Text(cliTargetPath ?? installDestination)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer()

                    if isInstallingCLI {
                        ProgressView().controlSize(.small)
                    }

                    Button(cliInstalled ? "Reinstall CLI…" : "Install CLI…") {
                        installCLI()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(isInstallingCLI)
                }

                if let installFeedback {
                    Text(installFeedback)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                if let installError {
                    Text(installError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Command-Line Tool")
            } footer: {
                Text("Installs a symlink at /usr/local/bin/bobrvm for terminal control and AI agent sandboxes.")
            }
        }
        .formStyle(.grouped)
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .contentMargins(.vertical, 8, for: .scrollContent)
        .onAppear(perform: refreshCLIStatus)
    }

    private func refreshCLIStatus() {
        let fm = FileManager.default
        cliInstalled = fm.fileExists(atPath: installDestination)
        if cliInstalled {
            cliTargetPath =
                (try? fm.destinationOfSymbolicLink(atPath: installDestination))
                ?? installDestination
        } else {
            cliTargetPath = nil
        }
    }

    private func installCLI() {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: bundledCLIPath) else {
            installError = "Bundled CLI binary not found at \(bundledCLIPath)."
            installFeedback = nil
            return
        }

        let appPath = Bundle.main.bundlePath
        isInstallingCLI = true
        installFeedback = nil
        installError = nil

        let quotedBinary = Self.shellQuote(bundledCLIPath)
        let quotedApp = Self.shellQuote(appPath)
        let shellCommand = "\(quotedBinary) install-cli --app \(quotedApp) --prefix /usr/local/bin"
        let appleScript =
            "do shell script \""
            + shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            + "\" with administrator privileges"

        Task {
            let errorText: String? = await Task.detached {
                let process = Process()
                let errors = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", appleScript]
                process.standardError = errors
                do {
                    try process.run()
                    let data = errors.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    if process.terminationStatus == 0 {
                        return nil
                    }
                    let message = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return message?.isEmpty == false ? message : "CLI installation failed."
                } catch {
                    return error.localizedDescription
                }
            }.value

            isInstallingCLI = false
            refreshCLIStatus()
            if let errorText {
                installError = errorText
            } else {
                installFeedback = "Installed bobrvm CLI to /usr/local/bin/bobrvm."
            }
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

#Preview {
    SettingsView()
}

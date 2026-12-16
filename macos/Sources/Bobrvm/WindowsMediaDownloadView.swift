import Foundation
import SwiftUI
import WebKit

struct WindowsMediaDownloadView: View {
    @Environment(\.dismiss) private var dismiss

    let onDownloaded: (URL) -> Void

    @State private var downloadProgress: Double?
    @State private var downloadedByteCount: Int64 = 0
    @State private var expectedByteCount: Int64 = 0
    @State private var isLoadingPage = true
    @State private var errorMessage: String?
    @State private var currentHost: String?

    var body: some View {
        NavigationStack {
            WindowsMediaWebView(
                onLoadingChanged: { isLoadingPage = $0 },
                onDownloadStarted: {
                    errorMessage = nil
                    downloadProgress = 0
                    downloadedByteCount = 0
                    expectedByteCount = 0
                },
                onDownloadProgress: { fraction, completed, expected in
                    downloadProgress = fraction
                    downloadedByteCount = completed
                    expectedByteCount = expected
                },
                onHostChanged: { currentHost = $0 },
                onDownloaded: { url in
                    onDownloaded(url)
                    dismiss()
                },
                onFailed: { error in
                    downloadProgress = nil
                    downloadedByteCount = 0
                    expectedByteCount = 0
                    errorMessage = error.localizedDescription
                }
            )
            .navigationTitle("Download Windows 11 (ARM64)")
            .navigationSubtitle(currentHost ?? "Loading Microsoft download page…")
            .safeAreaInset(edge: .bottom) {
                downloadStatus
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isDownloading ? "Cancel Download" : "Close", role: .cancel) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .help(isDownloading ? "Stop the download and close" : "Close")
                }
            }
        }
        .frame(
            minWidth: 680,
            idealWidth: 760,
            maxWidth: 960,
            minHeight: 520,
            idealHeight: 620,
            maxHeight: 760
        )
        .presentationSizing(.fitted)
        .alert(
            "Couldn’t Download Windows",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "An unknown error occurred.")
        }
        .interactiveDismissDisabled(isDownloading)
    }

    private var downloadStatus: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                if let downloadProgress {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.down.circle.fill")
                                .foregroundStyle(.tint)
                            Text(downloadStatusText(progress: downloadProgress))
                                .font(.callout.weight(.medium))
                                .monospacedDigit()
                        }
                        if downloadProgress > 0 {
                            ProgressView(value: downloadProgress)
                                .progressViewStyle(.linear)
                                .frame(width: 240)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .frame(width: 240)
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        if isLoadingPage {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "checkmark.shield")
                                .foregroundStyle(.secondary)
                        }
                        Text("Choose an edition, language, and the Arm64 ISO download.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 16)
                Label(currentHost ?? "Loading…", systemImage: "globe")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .rect(cornerRadius: 12))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    private func downloadStatusText(progress: Double) -> String {
        let percent = Int((progress * 100).rounded())
        if expectedByteCount > 0 {
            let received = ByteCountFormatter.string(
                fromByteCount: downloadedByteCount,
                countStyle: .binary
            )
            let total = ByteCountFormatter.string(
                fromByteCount: expectedByteCount,
                countStyle: .binary
            )
            return "Downloading… \(received) of \(total) (\(percent)%)"
        }
        return progress > 0 ? "Downloading… \(percent)%" : "Starting download…"
    }

    private var isDownloading: Bool {
        downloadProgress != nil
    }
}

struct WindowsMediaWebView: NSViewRepresentable {
    let onLoadingChanged: (Bool) -> Void
    let onDownloadStarted: () -> Void
    let onDownloadProgress: (Double, Int64, Int64) -> Void
    let onHostChanged: (String?) -> Void
    let onDownloaded: (URL) -> Void
    let onFailed: (Error) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onLoadingChanged: onLoadingChanged,
            onDownloadStarted: onDownloadStarted,
            onDownloadProgress: onDownloadProgress,
            onHostChanged: onHostChanged,
            onDownloaded: onDownloaded,
            onFailed: onFailed
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.load(URLRequest(url: Self.microsoftDownloadURL))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}

    private static let microsoftDownloadURL = URL(
        string: "https://www.microsoft.com/software-download/windows11arm64"
    )!

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        private struct DownloadState {
            let download: WKDownload
            let destination: URL
            let observation: NSKeyValueObservation
        }

        private let onLoadingChanged: (Bool) -> Void
        private let onDownloadStarted: () -> Void
        private let onDownloadProgress: (Double, Int64, Int64) -> Void
        private let onHostChanged: (String?) -> Void
        private let onDownloaded: (URL) -> Void
        private let onFailed: (Error) -> Void
        private let downloadDirectory: URL
        private var downloads: [ObjectIdentifier: DownloadState] = [:]
        private var completedDestinations: Set<URL> = []
        private var rejectedDownloads: Set<ObjectIdentifier> = []

        init(
            onLoadingChanged: @escaping (Bool) -> Void,
            onDownloadStarted: @escaping () -> Void,
            onDownloadProgress: @escaping (Double, Int64, Int64) -> Void,
            onHostChanged: @escaping (String?) -> Void,
            onDownloaded: @escaping (URL) -> Void,
            onFailed: @escaping (Error) -> Void,
            downloadDirectory: URL = DiskManager.appSupportDir
                .appendingPathComponent("InstallationMedia", isDirectory: true)
        ) {
            self.onLoadingChanged = onLoadingChanged
            self.onDownloadStarted = onDownloadStarted
            self.onDownloadProgress = onDownloadProgress
            self.onHostChanged = onHostChanged
            self.onDownloaded = onDownloaded
            self.onFailed = onFailed
            self.downloadDirectory = downloadDirectory
        }

        deinit {
            let completed = completedDestinations
            for state in downloads.values {
                state.observation.invalidate()
                let destination = state.destination.standardizedFileURL
                let canRemove = !completed.contains(destination)
                state.download.cancel { _ in
                    if canRemove {
                        try? FileManager.default.removeItem(at: destination)
                    }
                }
                if canRemove {
                    try? FileManager.default.removeItem(at: destination)
                }
            }
        }

        func webView(
            _ webView: WKWebView,
            didStartProvisionalNavigation navigation: WKNavigation!
        ) {
            onLoadingChanged(true)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
            onHostChanged(webView.url?.host())
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onLoadingChanged(false)
            onHostChanged(webView.url?.host())
        }

        func webView(
            _ webView: WKWebView,
            didFail navigation: WKNavigation!,
            withError error: Error
        ) {
            onLoadingChanged(false)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            onLoadingChanged(false)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            preferences: WKWebpagePreferences,
            decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
        ) {
            let policy: WKNavigationActionPolicy = navigationAction.shouldPerformDownload
                ? .download
                : .allow
            decisionHandler(policy, preferences)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            let filename = navigationResponse.response.suggestedFilename ?? ""
            decisionHandler(filename.lowercased().hasSuffix(".iso") ? .download : .allow)
        }

        func webView(
            _ webView: WKWebView,
            navigationAction: WKNavigationAction,
            didBecome download: WKDownload
        ) {
            download.delegate = self
        }

        func webView(
            _ webView: WKWebView,
            navigationResponse: WKNavigationResponse,
            didBecome download: WKDownload
        ) {
            download.delegate = self
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let request = navigationAction.request.url {
                webView.load(URLRequest(url: request))
            }
            return nil
        }

        func download(
            _ download: WKDownload,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void
        ) {
            let id = ObjectIdentifier(download)
            if downloads[id] == nil && !downloads.isEmpty {
                rejectedDownloads.insert(id)
                decisionHandler(.cancel)
                return
            }
            guard request.url?.scheme?.lowercased() == "https",
                Self.isMicrosoftHost(request.url?.host)
            else {
                rejectedDownloads.insert(id)
                decisionHandler(.cancel)
                onFailed(WindowsMediaDownloadError.untrustedDownload)
                return
            }
            decisionHandler(.allow)
        }

        func download(
            _ download: WKDownload,
            decideDestinationUsing response: URLResponse,
            suggestedFilename: String,
            completionHandler: @escaping (URL?) -> Void
        ) {
            let id = ObjectIdentifier(download)
            guard downloads.isEmpty else {
                rejectedDownloads.insert(id)
                completionHandler(nil)
                return
            }
            do {
                let destination = try downloadDestination(
                    response: response,
                    suggestedFilename: suggestedFilename
                )
                let observation = download.progress.observe(
                    \.fractionCompleted,
                    options: [.initial, .new]
                ) { [weak self] progress, _ in
                    let fraction = progress.fractionCompleted
                    let completed = progress.completedUnitCount
                    let total = progress.totalUnitCount
                    DispatchQueue.main.async {
                        guard let self, self.downloads[id] != nil else { return }
                        self.onDownloadProgress(fraction, completed, total)
                    }
                }
                downloads[id] = DownloadState(
                    download: download,
                    destination: destination,
                    observation: observation
                )
                onDownloadStarted()
                completionHandler(destination)
            } catch {
                rejectedDownloads.insert(id)
                onFailed(error)
                completionHandler(nil)
            }
        }

        func downloadDidFinish(_ download: WKDownload) {
            let id = ObjectIdentifier(download)
            rejectedDownloads.remove(id)
            guard let state = downloads.removeValue(forKey: id) else { return }
            state.observation.invalidate()
            completedDestinations.insert(state.destination.standardizedFileURL)
            let total = download.progress.totalUnitCount
            onDownloadProgress(1, total, total)
            onDownloaded(state.destination)
        }

        func download(
            _ download: WKDownload,
            didFailWithError error: Error,
            resumeData: Data?
        ) {
            let id = ObjectIdentifier(download)
            let wasTracked: Bool
            if let state = downloads.removeValue(forKey: id) {
                wasTracked = true
                state.observation.invalidate()
                let destination = state.destination.standardizedFileURL
                let stillOwned = downloads.values.contains {
                    $0.destination.standardizedFileURL == destination
                }
                if !completedDestinations.contains(destination) && !stillOwned {
                    try? FileManager.default.removeItem(at: destination)
                }
            } else {
                wasTracked = false
            }
            if rejectedDownloads.remove(id) == nil && (wasTracked || downloads.isEmpty) {
                onFailed(error)
            }
        }

        private func isDestinationReserved(_ candidate: URL) -> Bool {
            let normalized = candidate.standardizedFileURL
            return FileManager.default.fileExists(atPath: normalized.path)
                || downloads.values.contains {
                    $0.destination.standardizedFileURL == normalized
                }
                || completedDestinations.contains(normalized)
        }

        private func downloadDestination(
            response: URLResponse,
            suggestedFilename: String
        ) throws -> URL {
            guard response.url?.scheme?.lowercased() == "https",
                Self.isMicrosoftHost(response.url?.host)
            else {
                throw WindowsMediaDownloadError.untrustedDownload
            }

            let filename = URL(fileURLWithPath: suggestedFilename).lastPathComponent
            guard URL(fileURLWithPath: filename).pathExtension.lowercased() == "iso" else {
                throw WindowsMediaDownloadError.unsupportedFile
            }

            let directory = downloadDirectory
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )

            let preferred = directory.appendingPathComponent(filename).standardizedFileURL
            if !isDestinationReserved(preferred) {
                return preferred
            }

            let base = preferred.deletingPathExtension().lastPathComponent
            var suffix = 2
            while true {
                let candidate = directory
                    .appendingPathComponent("\(base)-\(suffix).iso")
                    .standardizedFileURL
                if !isDestinationReserved(candidate) {
                    return candidate
                }
                suffix += 1
            }
        }

        static func isMicrosoftHost(_ host: String?) -> Bool {
            guard let normalized = host?.lowercased(), !normalized.isEmpty else {
                return false
            }
            return normalized == "microsoft.com" || normalized.hasSuffix(".microsoft.com")
        }
    }
}

enum WindowsMediaDownloadError: LocalizedError {
    case untrustedDownload
    case unsupportedFile

    var errorDescription: String? {
        switch self {
        case .untrustedDownload:
            return "The download did not come from an official Microsoft server."
        case .unsupportedFile:
            return "Microsoft did not provide a Windows ISO image."
        }
    }
}

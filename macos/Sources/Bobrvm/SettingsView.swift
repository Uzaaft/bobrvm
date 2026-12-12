import AppKit
import Darwin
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

enum MCPAgentClient: String, CaseIterable, Identifiable, Sendable {
    case claudeCode
    case antigravity
    case codex
    case cursor

    enum ConfigFormat: Sendable {
        case json
        case toml
    }

    var id: Self { self }

    var title: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .antigravity: return "Antigravity"
        case .codex: return "Codex"
        case .cursor: return "Cursor"
        }
    }

    var relativeConfigPath: String {
        switch self {
        case .claudeCode: return ".claude.json"
        case .antigravity: return ".gemini/antigravity/mcp_config.json"
        case .codex: return ".codex/config.toml"
        case .cursor: return ".cursor/mcp.json"
        }
    }

    var displayConfigPath: String {
        "~/" + relativeConfigPath
    }

    var configFormat: ConfigFormat {
        switch self {
        case .claudeCode, .antigravity, .cursor: return .json
        case .codex: return .toml
        }
    }

    var systemImage: String {
        switch self {
        case .claudeCode: return "terminal.fill"
        case .antigravity: return "sparkles"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .cursor: return "cursorarrow.rays"
        }
    }

    var accentColor: Color {
        switch self {
        case .claudeCode: return .orange
        case .antigravity: return .blue
        case .codex: return .green
        case .cursor: return .indigo
        }
    }
}

enum MCPServerScope: Equatable, Hashable, Sendable {
    case library
    case vm(id: UUID, name: String)

    var serverKey: String {
        switch self {
        case .library:
            return "bobrvm"
        case .vm(let id, let name):
            let slug = Self.slug(from: name, fallbackID: id)
            return "bobrvm-\(slug)-\(id.uuidString.lowercased().prefix(8))"
        }
    }

    var arguments: [String] {
        switch self {
        case .library:
            return ["mcp"]
        case .vm(let id, _):
            return ["mcp", "--vm", id.uuidString]
        }
    }

    var vmID: UUID? {
        switch self {
        case .library: return nil
        case .vm(let id, _): return id
        }
    }

    func cliCommand(binaryPath: String) -> String {
        let bin = MCPClientInstaller.shellQuoteIfNeeded(binaryPath)
        switch self {
        case .library:
            return "\(bin) mcp"
        case .vm(let id, _):
            return "\(bin) mcp --vm \(id.uuidString)"
        }
    }

    static func slug(from name: String, fallbackID: UUID) -> String {
        var result = ""
        var previousDash = false
        for scalar in name.lowercased().unicodeScalars {
            if (scalar.value >= 97 && scalar.value <= 122)
                || (scalar.value >= 48 && scalar.value <= 57)
            {
                result.unicodeScalars.append(scalar)
                previousDash = false
            } else if !result.isEmpty && !previousDash {
                result.append("-")
                previousDash = true
            }
            if result.count >= 32 {
                break
            }
        }
        while result.hasSuffix("-") {
            result.removeLast()
        }
        if result.isEmpty {
            return String(fallbackID.uuidString.lowercased().prefix(8))
        }
        return result
    }
}

enum MCPInstallError: LocalizedError, Sendable {
    case invalidJSON(String)
    case invalidConfigStructure(String)
    case brokenSymlink(String, String)
    case pathIsDirectory(String)
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .invalidJSON(let path):
            return "Existing configuration at \(path) is not valid JSON and was left untouched."
        case .invalidConfigStructure(let path):
            return "Configuration at \(path) has an unexpected mcpServers format and was left untouched."
        case .brokenSymlink(let path, let target):
            return "Configuration at \(path) is a broken symbolic link pointing to \(target) and was left untouched."
        case .pathIsDirectory(let path):
            return "Configuration path \(path) is a directory and cannot be overwritten."
        case .encodingFailed:
            return "Failed to encode MCP configuration."
        }
    }
}

/// Safe, atomic MCP client registration engine for Claude Code, Antigravity, Codex, and Cursor.
/// Always preserves unrelated keys, comments, and other MCP server entries.
struct MCPClientInstaller: Sendable {
    let homeDirectory: URL
    let bundleURL: URL
    let systemCLIBinaryPath: String

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        bundleURL: URL = Bundle.main.bundleURL,
        systemCLIBinaryPath: String = "/usr/local/bin/bobrvm"
    ) {
        self.homeDirectory = homeDirectory
        self.bundleURL = bundleURL
        self.systemCLIBinaryPath = systemCLIBinaryPath
    }

    func resolveCLIBinaryPath() -> String {
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: systemCLIBinaryPath) {
            return systemCLIBinaryPath
        }
        let localBin = homeDirectory.appendingPathComponent(".local/bin/bobrvm").path
        if fm.isExecutableFile(atPath: localBin) {
            return localBin
        }
        let bundled = bundleURL.appendingPathComponent("Contents/MacOS/bin/bobrvm").path
        if fm.isExecutableFile(atPath: bundled) {
            return bundled
        }
        return "bobrvm"
    }

    func configURL(for client: MCPAgentClient) -> URL {
        homeDirectory.appendingPathComponent(client.relativeConfigPath)
    }

    func isInstalled(client: MCPAgentClient, scope: MCPServerScope) -> Bool {
        let url = configURL(for: client)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return false
        }
        switch client.configFormat {
        case .json:
            return isInstalledInJSON(at: url, scope: scope)
        case .toml:
            return isInstalledInTOML(at: url, scope: scope)
        }
    }

    func install(
        client: MCPAgentClient,
        scope: MCPServerScope,
        binaryPath: String? = nil
    ) throws {
        let url = configURL(for: client)
        let command = binaryPath ?? resolveCLIBinaryPath()
        switch client.configFormat {
        case .json:
            try installInJSON(at: url, scope: scope, command: command)
        case .toml:
            try installInTOML(at: url, scope: scope, command: command)
        }
    }

    func remove(client: MCPAgentClient, scope: MCPServerScope) throws {
        let url = configURL(for: client)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        switch client.configFormat {
        case .json:
            try removeFromJSON(at: url, scope: scope)
        case .toml:
            try removeFromTOML(at: url, scope: scope)
        }
    }

    func manualSnippet(
        for client: MCPAgentClient,
        scope: MCPServerScope,
        binaryPath: String? = nil
    ) -> String {
        let command = binaryPath ?? resolveCLIBinaryPath()
        switch client.configFormat {
        case .json:
            let escapedKey = Self.escapeJSONString(scope.serverKey)
            let escapedCmd = Self.escapeJSONString(command)
            let argsList = scope.arguments
                .map { "\"\(Self.escapeJSONString($0))\"" }
                .joined(separator: ", ")
            return """
            {
              "mcpServers": {
                "\(escapedKey)": {
                  "command": "\(escapedCmd)",
                  "args": [\(argsList)]
                }
              }
            }
            """
        case .toml:
            return Self.renderTOMLSection(scope: scope, command: command)
        }
    }

    // MARK: - JSON Operations

    private func isInstalledInJSON(at url: URL, scope: MCPServerScope) -> Bool {
        guard let data = try? Data(contentsOf: url), !data.isEmpty,
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let servers = root["mcpServers"] as? [String: Any]
        else {
            return false
        }
        switch scope {
        case .library:
            return servers[scope.serverKey] != nil
        case .vm(let vmID, _):
            return servers.values.contains { Self.jsonEntryMatchesVM($0, vmID: vmID) }
        }
    }

    private func installInJSON(at url: URL, scope: MCPServerScope, command: String) throws {
        try Self.ensureNotDirectory(at: url)
        var root = try loadJSONRoot(at: url)
        var servers = try loadJSONServers(from: root, path: url.path)

        if let vmID = scope.vmID {
            for (key, value) in servers where key != scope.serverKey {
                if Self.jsonEntryMatchesVM(value, vmID: vmID) {
                    servers.removeValue(forKey: key)
                }
            }
        }

        servers[scope.serverKey] = [
            "command": command,
            "args": scope.arguments,
        ]
        root["mcpServers"] = servers

        let encoded = try encodeJSONRoot(root)
        try Self.writeAtomically(encoded, to: url)
    }

    private func removeFromJSON(at url: URL, scope: MCPServerScope) throws {
        try Self.ensureNotDirectory(at: url)
        var root = try loadJSONRoot(at: url)
        guard root["mcpServers"] != nil else { return }
        var servers = try loadJSONServers(from: root, path: url.path)

        var removed = false
        switch scope {
        case .library:
            removed = servers.removeValue(forKey: scope.serverKey) != nil
        case .vm(let vmID, _):
            let matchingKeys = servers.compactMap { key, value in
                Self.jsonEntryMatchesVM(value, vmID: vmID) ? key : nil
            }
            for key in matchingKeys {
                servers.removeValue(forKey: key)
                removed = true
            }
        }
        guard removed else { return }

        root["mcpServers"] = servers
        let encoded = try encodeJSONRoot(root)
        try Self.writeAtomically(encoded, to: url)
    }

    private func loadJSONRoot(at url: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return [:]
        }
        let data = try Data(contentsOf: url)
        if let text = String(data: data, encoding: .utf8),
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return [:]
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw MCPInstallError.invalidJSON(url.path)
        }
        guard let dictionary = parsed as? [String: Any] else {
            throw MCPInstallError.invalidJSON(url.path)
        }
        return dictionary
    }

    private func loadJSONServers(from root: [String: Any], path: String) throws -> [String: Any] {
        guard let existing = root["mcpServers"] else {
            return [:]
        }
        guard let dictionary = existing as? [String: Any] else {
            throw MCPInstallError.invalidConfigStructure(path)
        }
        return dictionary
    }

    private func encodeJSONRoot(_ root: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(root) else {
            throw MCPInstallError.encodingFailed
        }
        var data = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        data.append(0x0A)
        return data
    }

    private static func isBobrvmCommand(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return URL(fileURLWithPath: trimmed).lastPathComponent == "bobrvm"
    }

    private static func argsMatchBobrvmVM(_ args: [String], vmID: UUID) -> Bool {
        guard args.first == "mcp" else { return false }
        let target = vmID.uuidString
        for idx in args.indices {
            let arg = args[idx]
            if arg == "--vm", idx + 1 < args.count {
                if args[idx + 1].caseInsensitiveCompare(target) == .orderedSame {
                    return true
                }
            } else if arg.hasPrefix("--vm=") {
                let value = String(arg.dropFirst("--vm=".count))
                if value.caseInsensitiveCompare(target) == .orderedSame {
                    return true
                }
            }
        }
        return false
    }

    private static func jsonEntryMatchesVM(_ value: Any, vmID: UUID) -> Bool {
        guard let dict = value as? [String: Any],
            let command = dict["command"] as? String,
            let args = dict["args"] as? [String]
        else {
            return false
        }
        return isBobrvmCommand(command) && argsMatchBobrvmVM(args, vmID: vmID)
    }

    // MARK: - TOML Operations

    private enum TOMLMultilineState {
        case none
        case basic
        case literal
    }

    private struct TOMLSection {
        let headerSegments: [String]
        let isArrayTable: Bool
        let startLine: Int
        let endLine: Int
    }

    private struct TOMLAssignment {
        let keySegments: [String]
        let rawValue: String
        let lineRange: Range<Int>
    }

    private struct TOMLMatches {
        let matchedSectionKeys: Set<String>
        let inlineRemovalRanges: [Range<Int>]

        var isEmpty: Bool {
            matchedSectionKeys.isEmpty && inlineRemovalRanges.isEmpty
        }
    }

    private func isInstalledInTOML(at url: URL, scope: MCPServerScope) -> Bool {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }
        let lines = Self.splitLines(content)
        let sections = Self.parseTOMLSections(lines)
        return !Self.findTOMLMatches(sections: sections, lines: lines, scope: scope).isEmpty
    }

    private func installInTOML(at url: URL, scope: MCPServerScope, command: String) throws {
        try Self.ensureNotDirectory(at: url)
        let existing =
            FileManager.default.fileExists(atPath: url.path)
            ? try String(contentsOf: url, encoding: .utf8)
            : ""
        let updated = try Self.upsertTOMLContent(
            existing,
            scope: scope,
            command: command,
            path: url.path
        )
        guard let data = updated.data(using: .utf8) else {
            throw MCPInstallError.encodingFailed
        }
        try Self.writeAtomically(data, to: url)
    }

    private func removeFromTOML(at url: URL, scope: MCPServerScope) throws {
        try Self.ensureNotDirectory(at: url)
        let existing = try String(contentsOf: url, encoding: .utf8)
        guard let updated = Self.removeTOMLContent(existing, scope: scope) else {
            return
        }
        guard let data = updated.data(using: .utf8) else {
            throw MCPInstallError.encodingFailed
        }
        try Self.writeAtomically(data, to: url)
    }

    private static func renderTOMLSection(scope: MCPServerScope, command: String) -> String {
        let header: String
        switch scope {
        case .library:
            header = "[mcp_servers.\(scope.serverKey)]"
        case .vm:
            header = "[mcp_servers.\"\(escapeTOMLString(scope.serverKey))\"]"
        }
        let argsLiteral = scope.arguments
            .map { "\"\(escapeTOMLString($0))\"" }
            .joined(separator: ", ")
        return """
        \(header)
        command = "\(escapeTOMLString(command))"
        args = [\(argsLiteral)]
        """
    }

    private static func upsertTOMLContent(
        _ content: String,
        scope: MCPServerScope,
        command: String,
        path: String = ""
    ) throws -> String {
        let renderedLines = renderTOMLSection(scope: scope, command: command)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        let lines = splitLines(content)
        let sections = parseTOMLSections(lines)
        if hasInvalidTOMLMcpServersStructure(sections: sections, lines: lines) {
            throw MCPInstallError.invalidConfigStructure(path)
        }
        let matches = findTOMLMatches(
            sections: sections,
            lines: lines,
            scope: scope,
            includeSameKey: true
        )

        if matches.isEmpty {
            var output = lines
            while output.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                output.removeLast()
            }
            if !output.isEmpty {
                output.append("")
            }
            output.append(contentsOf: renderedLines)
            return output.joined(separator: "\n") + "\n"
        }

        let sectionRanges = sectionRemovalRanges(
            sections: sections,
            lines: lines,
            matchedKeys: matches.matchedSectionKeys
        )
        let allRemovalRanges = mergeRanges(sectionRanges + matches.inlineRemovalRanges)
        let primaryStart = sections.first(where: {
            $0.headerSegments.count == 2
                && !$0.isArrayTable
                && $0.headerSegments[0] == "mcp_servers"
                && matches.matchedSectionKeys.contains($0.headerSegments[1])
        })?.startLine

        var output: [String] = []
        var lineIndex = 0
        var inserted = false
        while lineIndex < lines.count {
            if let range = allRemovalRanges.first(where: { $0.contains(lineIndex) }) {
                if let primaryStart, range.contains(primaryStart), !inserted {
                    output.append(contentsOf: renderedLines)
                    inserted = true
                }
                lineIndex = range.upperBound
            } else {
                output.append(lines[lineIndex])
                lineIndex += 1
            }
        }

        if !inserted {
            while output.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                output.removeLast()
            }
            if !output.isEmpty {
                output.append("")
            }
            output.append(contentsOf: renderedLines)
        }
        return normalizeTrailingNewline(output)
    }

    private static func removeTOMLContent(_ content: String, scope: MCPServerScope) -> String? {
        let lines = splitLines(content)
        let sections = parseTOMLSections(lines)
        let matches = findTOMLMatches(sections: sections, lines: lines, scope: scope)
        guard !matches.isEmpty else { return nil }

        let sectionRanges = sectionRemovalRanges(
            sections: sections,
            lines: lines,
            matchedKeys: matches.matchedSectionKeys
        )
        let allRemovalRanges = mergeRanges(sectionRanges + matches.inlineRemovalRanges)

        var output: [String] = []
        var lineIndex = 0
        while lineIndex < lines.count {
            if let range = allRemovalRanges.first(where: { $0.contains(lineIndex) }) {
                lineIndex = range.upperBound
                // Collapse a duplicate blank separator left by the removed entry/section.
                if lineIndex < lines.count
                    && lines[lineIndex].trimmingCharacters(in: .whitespaces).isEmpty
                    && (output.isEmpty
                        || output.last?.trimmingCharacters(in: .whitespaces).isEmpty == true)
                {
                    lineIndex += 1
                }
            } else {
                output.append(lines[lineIndex])
                lineIndex += 1
            }
        }

        while output.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            output.removeFirst()
        }
        while output.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            output.removeLast()
        }
        if output.isEmpty {
            return ""
        }
        return output.joined(separator: "\n") + "\n"
    }

    private static func mergeRanges(_ ranges: [Range<Int>]) -> [Range<Int>] {
        let sorted = ranges.filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int>] = []
        for range in sorted {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    private static func sectionRemovalRanges(
        sections: [TOMLSection],
        lines: [String],
        matchedKeys: Set<String>
    ) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        for section in sections {
            guard section.headerSegments.count >= 2,
                section.headerSegments[0] == "mcp_servers",
                matchedKeys.contains(section.headerSegments[1])
            else {
                continue
            }
            // Keep trailing blank lines and comments that belong to the following section.
            var trimmedEnd = section.endLine
            while trimmedEnd > section.startLine + 1 {
                let candidate = lines[trimmedEnd - 1].trimmingCharacters(in: .whitespaces)
                if candidate.isEmpty || candidate.hasPrefix("#") {
                    trimmedEnd -= 1
                } else {
                    break
                }
            }
            ranges.append(section.startLine..<trimmedEnd)
        }
        return ranges
    }

    private static func hasInvalidTOMLMcpServersStructure(
        sections: [TOMLSection],
        lines: [String]
    ) -> Bool {
        let preambleEnd = sections.first?.startLine ?? lines.count
        if preambleEnd > 0 {
            let rootAssignments = parseTOMLAssignments(lines: lines, range: 0..<preambleEnd)
            if rootAssignments.contains(where: { $0.keySegments == ["mcp_servers"] }) {
                return true
            }
        }
        if sections.contains(where: { $0.headerSegments == ["mcp_servers"] && $0.isArrayTable }) {
            return true
        }
        return false
    }

    private static func findTOMLMatches(
        sections: [TOMLSection],
        lines: [String],
        scope: MCPServerScope,
        includeSameKey: Bool = false
    ) -> TOMLMatches {
        var matchedSectionKeys: Set<String> = []
        var inlineRemovalRanges: [Range<Int>] = []

        // 1. Check root preamble for `mcp_servers.<key> = { ... }` or dotted entries.
        let preambleEnd = sections.first?.startLine ?? lines.count
        if preambleEnd > 0 {
            let rootAssignments = parseTOMLAssignments(lines: lines, range: 0..<preambleEnd)
            collectInlineMatches(
                assignments: rootAssignments,
                keyPrefix: ["mcp_servers"],
                scope: scope,
                includeSameKey: includeSameKey,
                matchedSectionKeys: &matchedSectionKeys,
                inlineRemovalRanges: &inlineRemovalRanges
            )
        }

        // 2. Check `[mcp_servers]` inline entries and `[mcp_servers.<key>]` sections.
        for section in sections {
            if section.headerSegments == ["mcp_servers"] && !section.isArrayTable {
                let bodyRange = (section.startLine + 1)..<section.endLine
                let assignments = parseTOMLAssignments(lines: lines, range: bodyRange)
                collectInlineMatches(
                    assignments: assignments,
                    keyPrefix: [],
                    scope: scope,
                    includeSameKey: includeSameKey,
                    matchedSectionKeys: &matchedSectionKeys,
                    inlineRemovalRanges: &inlineRemovalRanges
                )
                continue
            }

            guard section.headerSegments.count >= 2,
                section.headerSegments[0] == "mcp_servers"
            else {
                continue
            }
            let key = section.headerSegments[1]
            if includeSameKey && key == scope.serverKey {
                matchedSectionKeys.insert(key)
                continue
            }
            guard section.headerSegments.count == 2 else {
                continue
            }
            switch scope {
            case .library:
                if key == scope.serverKey {
                    matchedSectionKeys.insert(key)
                }
            case .vm(let vmID, _):
                let bodyRange = (section.startLine + 1)..<section.endLine
                let assignments = parseTOMLAssignments(lines: lines, range: bodyRange)
                let commandRaw = assignments.last(where: { $0.keySegments == ["command"] })?.rawValue
                let argsRaw = assignments.last(where: { $0.keySegments == ["args"] })?.rawValue
                if tomlEntryMatchesVM(commandRaw: commandRaw, argsRaw: argsRaw, vmID: vmID) {
                    matchedSectionKeys.insert(key)
                }
            }
        }

        return TOMLMatches(
            matchedSectionKeys: matchedSectionKeys,
            inlineRemovalRanges: inlineRemovalRanges
        )
    }

    private static func collectInlineMatches(
        assignments: [TOMLAssignment],
        keyPrefix: [String],
        scope: MCPServerScope,
        includeSameKey: Bool,
        matchedSectionKeys: inout Set<String>,
        inlineRemovalRanges: inout [Range<Int>]
    ) {
        // Group dotted sub-assignments like `bobrvm.command = ...` / `bobrvm.env.FOO = ...`
        var dottedGroups: [String: (command: String?, args: String?, ranges: [Range<Int>])] = [:]

        for assignment in assignments {
            guard assignment.keySegments.count > keyPrefix.count,
                Array(assignment.keySegments.prefix(keyPrefix.count)) == keyPrefix
            else {
                continue
            }
            let rest = Array(assignment.keySegments.dropFirst(keyPrefix.count))
            if rest.count == 1 {
                let serverKey = rest[0]
                if includeSameKey && serverKey == scope.serverKey {
                    inlineRemovalRanges.append(assignment.lineRange)
                    matchedSectionKeys.insert(serverKey)
                } else {
                    switch scope {
                    case .library:
                        if serverKey == scope.serverKey {
                            inlineRemovalRanges.append(assignment.lineRange)
                            matchedSectionKeys.insert(serverKey)
                        }
                    case .vm(let vmID, _):
                        if let fields = parseTOMLInlineTable(assignment.rawValue),
                            tomlEntryMatchesVM(
                                commandRaw: fields["command"],
                                argsRaw: fields["args"],
                                vmID: vmID
                            )
                        {
                            inlineRemovalRanges.append(assignment.lineRange)
                            matchedSectionKeys.insert(serverKey)
                        }
                    }
                }
            } else if rest.count >= 2 {
                let serverKey = rest[0]
                var group = dottedGroups[serverKey] ?? (nil, nil, [])
                if rest.count == 2 {
                    let field = rest[1]
                    if field == "command" {
                        group.command = assignment.rawValue
                    } else if field == "args" {
                        group.args = assignment.rawValue
                    }
                }
                group.ranges.append(assignment.lineRange)
                dottedGroups[serverKey] = group
            }
        }

        for (serverKey, group) in dottedGroups {
            if includeSameKey && serverKey == scope.serverKey {
                inlineRemovalRanges.append(contentsOf: group.ranges)
                matchedSectionKeys.insert(serverKey)
            } else {
                switch scope {
                case .library:
                    if serverKey == scope.serverKey {
                        inlineRemovalRanges.append(contentsOf: group.ranges)
                        matchedSectionKeys.insert(serverKey)
                    }
                case .vm(let vmID, _):
                    if tomlEntryMatchesVM(commandRaw: group.command, argsRaw: group.args, vmID: vmID) {
                        inlineRemovalRanges.append(contentsOf: group.ranges)
                        matchedSectionKeys.insert(serverKey)
                    }
                }
            }
        }
    }

    private static func tomlEntryMatchesVM(
        commandRaw: String?,
        argsRaw: String?,
        vmID: UUID
    ) -> Bool {
        guard let commandRaw, let argsRaw,
            let command = parseTOMLStringValue(commandRaw),
            let args = parseTOMLStringArray(argsRaw)
        else {
            return false
        }
        return isBobrvmCommand(command) && argsMatchBobrvmVM(args, vmID: vmID)
    }

    private static func parseTOMLSections(_ lines: [String]) -> [TOMLSection] {
        var headers: [(segments: [String], isArrayTable: Bool, line: Int)] = []
        var multilineState: TOMLMultilineState = .none
        var brackets = 0
        var braces = 0

        for (index, line) in lines.enumerated() {
            if multilineState == .none && brackets == 0 && braces == 0,
                let header = parseTOMLTableHeader(line)
            {
                headers.append((header.segments, header.isArrayTable, index))
                continue
            }
            let next = scanValueDepth(
                line,
                multiline: multilineState,
                brackets: brackets,
                braces: braces
            )
            multilineState = next.multiline
            brackets = next.brackets
            braces = next.braces
        }

        var sections: [TOMLSection] = []
        for (idx, header) in headers.enumerated() {
            let end = idx + 1 < headers.count ? headers[idx + 1].line : lines.count
            sections.append(
                TOMLSection(
                    headerSegments: header.segments,
                    isArrayTable: header.isArrayTable,
                    startLine: header.line,
                    endLine: end
                )
            )
        }
        return sections
    }

    private static func hasPrefixAt(_ text: String, _ index: String.Index, _ token: String) -> Bool {
        text[index...].hasPrefix(token)
    }

    private static func advancePastClosingTripleQuote(
        _ text: String,
        from index: String.Index,
        quote: Character
    ) -> String.Index {
        var count = 0
        var cursor = index
        while cursor < text.endIndex && text[cursor] == quote && count < 5 {
            cursor = text.index(after: cursor)
            count += 1
        }
        return cursor
    }

    private static func skipSingleLineBasicString(
        _ text: String,
        from openingQuote: String.Index
    ) -> String.Index {
        var idx = text.index(after: openingQuote)
        var escaped = false
        while idx < text.endIndex {
            let ch = text[idx]
            idx = text.index(after: idx)
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                break
            }
        }
        return idx
    }

    private static func skipSingleLineLiteralString(
        _ text: String,
        from openingQuote: String.Index
    ) -> String.Index {
        var idx = text.index(after: openingQuote)
        while idx < text.endIndex {
            let ch = text[idx]
            idx = text.index(after: idx)
            if ch == "'" {
                break
            }
        }
        return idx
    }

    private static func parseTOMLAssignments(
        lines: [String],
        range: Range<Int>
    ) -> [TOMLAssignment] {
        var results: [TOMLAssignment] = []
        var lineIndex = range.lowerBound

        while lineIndex < range.upperBound {
            let rawLine = lines[lineIndex]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                lineIndex += 1
                continue
            }

            let startLine = lineIndex
            guard let eqIndex = findUnquotedChar(rawLine, target: "=") else {
                lineIndex += 1
                continue
            }
            let keyPart = String(rawLine[..<eqIndex])
            guard let keySegments = parseTOMLDottedKey(keyPart) else {
                lineIndex += 1
                continue
            }

            var valueLines: [String] = [String(rawLine[rawLine.index(after: eqIndex)...])]
            var state = scanValueDepth(valueLines[0], multiline: .none, brackets: 0, braces: 0)
            lineIndex += 1

            while lineIndex < range.upperBound
                && (state.multiline != .none || state.brackets > 0 || state.braces > 0)
            {
                let continuation = lines[lineIndex]
                valueLines.append(continuation)
                state = scanValueDepth(
                    continuation,
                    multiline: state.multiline,
                    brackets: state.brackets,
                    braces: state.braces
                )
                lineIndex += 1
            }

            let combinedValue = stripTOMLCommentsOutsideStrings(valueLines.joined(separator: "\n"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            results.append(
                TOMLAssignment(
                    keySegments: keySegments,
                    rawValue: combinedValue,
                    lineRange: startLine..<lineIndex
                )
            )
        }
        return results
    }

    private static func scanValueDepth(
        _ line: String,
        multiline initialMultiline: TOMLMultilineState,
        brackets initialBrackets: Int,
        braces initialBraces: Int
    ) -> (multiline: TOMLMultilineState, brackets: Int, braces: Int) {
        var multiline = initialMultiline
        var brackets = initialBrackets
        var braces = initialBraces
        var idx = line.startIndex

        while idx < line.endIndex {
            switch multiline {
            case .basic:
                let ch = line[idx]
                if ch == "\\" {
                    let next = line.index(after: idx)
                    idx = next < line.endIndex ? line.index(after: next) : line.endIndex
                } else if hasPrefixAt(line, idx, "\"\"\"") {
                    idx = advancePastClosingTripleQuote(line, from: idx, quote: "\"")
                    multiline = .none
                } else {
                    idx = line.index(after: idx)
                }
            case .literal:
                if hasPrefixAt(line, idx, "'''") {
                    idx = advancePastClosingTripleQuote(line, from: idx, quote: "'")
                    multiline = .none
                } else {
                    idx = line.index(after: idx)
                }
            case .none:
                let ch = line[idx]
                if ch == "#" {
                    return (multiline, brackets, braces)
                } else if hasPrefixAt(line, idx, "\"\"\"") {
                    idx = line.index(idx, offsetBy: 3)
                    multiline = .basic
                } else if hasPrefixAt(line, idx, "'''") {
                    idx = line.index(idx, offsetBy: 3)
                    multiline = .literal
                } else if ch == "\"" {
                    idx = skipSingleLineBasicString(line, from: idx)
                } else if ch == "'" {
                    idx = skipSingleLineLiteralString(line, from: idx)
                } else {
                    if ch == "[" {
                        brackets += 1
                    } else if ch == "]" {
                        brackets = max(0, brackets - 1)
                    } else if ch == "{" {
                        braces += 1
                    } else if ch == "}" {
                        braces = max(0, braces - 1)
                    }
                    idx = line.index(after: idx)
                }
            }
        }
        return (multiline, brackets, braces)
    }

    private static func stripTOMLCommentsOutsideStrings(_ text: String) -> String {
        var output = ""
        var multiline: TOMLMultilineState = .none
        var inBasic = false
        var inLiteral = false
        var escaped = false
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            switch multiline {
            case .basic:
                output.append(ch)
                if escaped {
                    escaped = false
                    idx = text.index(after: idx)
                } else if ch == "\\" {
                    escaped = true
                    idx = text.index(after: idx)
                } else if hasPrefixAt(text, idx, "\"\"\"") {
                    let end = advancePastClosingTripleQuote(text, from: idx, quote: "\"")
                    output.append(contentsOf: text[text.index(after: idx)..<end])
                    idx = end
                    multiline = .none
                } else {
                    idx = text.index(after: idx)
                }
            case .literal:
                if hasPrefixAt(text, idx, "'''") {
                    let end = advancePastClosingTripleQuote(text, from: idx, quote: "'")
                    output.append(contentsOf: text[idx..<end])
                    idx = end
                    multiline = .none
                } else {
                    output.append(ch)
                    idx = text.index(after: idx)
                }
            case .none:
                if inBasic {
                    output.append(ch)
                    if escaped {
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        inBasic = false
                    }
                    idx = text.index(after: idx)
                } else if inLiteral {
                    output.append(ch)
                    if ch == "'" {
                        inLiteral = false
                    }
                    idx = text.index(after: idx)
                } else if ch == "#" {
                    while idx < text.endIndex && text[idx] != "\n" {
                        idx = text.index(after: idx)
                    }
                } else if hasPrefixAt(text, idx, "\"\"\"") {
                    output.append("\"\"\"")
                    idx = text.index(idx, offsetBy: 3)
                    multiline = .basic
                } else if hasPrefixAt(text, idx, "'''") {
                    output.append("'''")
                    idx = text.index(idx, offsetBy: 3)
                    multiline = .literal
                } else if ch == "\"" {
                    output.append(ch)
                    inBasic = true
                    idx = text.index(after: idx)
                } else if ch == "'" {
                    output.append(ch)
                    inLiteral = true
                    idx = text.index(after: idx)
                } else {
                    output.append(ch)
                    idx = text.index(after: idx)
                }
            }
        }
        return output
    }

    private static func findUnquotedChar(_ text: String, target: Character) -> String.Index? {
        var inBasic = false
        var inLiteral = false
        var escaped = false
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if inBasic {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inBasic = false
                }
            } else if inLiteral {
                if ch == "'" {
                    inLiteral = false
                }
            } else if ch == "#" {
                return nil
            } else if ch == "\"" {
                inBasic = true
            } else if ch == "'" {
                inLiteral = true
            } else if ch == target {
                return idx
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func parseTOMLStringValue(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var idx = trimmed.startIndex
        guard let parsed = consumeTOMLString(trimmed, from: &idx) else { return nil }
        let trailing = trimmed[idx...].trimmingCharacters(in: .whitespacesAndNewlines)
        return trailing.isEmpty ? parsed : nil
    }

    private static func consumeTOMLString(_ text: String, from idx: inout String.Index) -> String? {
        guard idx < text.endIndex else { return nil }

        if hasPrefixAt(text, idx, "\"\"\"") {
            idx = text.index(idx, offsetBy: 3)
            if idx < text.endIndex && text[idx] == "\n" {
                idx = text.index(after: idx)
            }
            var result = ""
            while idx < text.endIndex {
                if hasPrefixAt(text, idx, "\"\"\"") {
                    let end = advancePastClosingTripleQuote(text, from: idx, quote: "\"")
                    let totalQuotes = text.distance(from: idx, to: end)
                    if totalQuotes > 3 {
                        result.append(String(repeating: "\"", count: totalQuotes - 3))
                    }
                    idx = end
                    return result
                }
                let ch = text[idx]
                idx = text.index(after: idx)
                if ch == "\\" {
                    guard let unescaped = consumeTOMLBasicEscape(text, from: &idx, multiline: true)
                    else {
                        return nil
                    }
                    result.append(unescaped)
                } else {
                    result.append(ch)
                }
            }
            return nil
        }

        if hasPrefixAt(text, idx, "'''") {
            idx = text.index(idx, offsetBy: 3)
            if idx < text.endIndex && text[idx] == "\n" {
                idx = text.index(after: idx)
            }
            var result = ""
            while idx < text.endIndex {
                if hasPrefixAt(text, idx, "'''") {
                    let end = advancePastClosingTripleQuote(text, from: idx, quote: "'")
                    let totalQuotes = text.distance(from: idx, to: end)
                    if totalQuotes > 3 {
                        result.append(String(repeating: "'", count: totalQuotes - 3))
                    }
                    idx = end
                    return result
                }
                result.append(text[idx])
                idx = text.index(after: idx)
            }
            return nil
        }

        if text[idx] == "\"" {
            idx = text.index(after: idx)
            var result = ""
            while idx < text.endIndex {
                let ch = text[idx]
                idx = text.index(after: idx)
                if ch == "\"" {
                    return result
                }
                if ch == "\\" {
                    guard let unescaped = consumeTOMLBasicEscape(text, from: &idx, multiline: false)
                    else {
                        return nil
                    }
                    result.append(unescaped)
                } else {
                    result.append(ch)
                }
            }
            return nil
        }

        if text[idx] == "'" {
            idx = text.index(after: idx)
            var result = ""
            while idx < text.endIndex {
                let ch = text[idx]
                idx = text.index(after: idx)
                if ch == "'" {
                    return result
                }
                result.append(ch)
            }
            return nil
        }

        return nil
    }

    private static func consumeTOMLBasicEscape(
        _ text: String,
        from idx: inout String.Index,
        multiline: Bool
    ) -> String? {
        guard idx < text.endIndex else { return nil }
        let ch = text[idx]
        idx = text.index(after: idx)
        switch ch {
        case "\"": return "\""
        case "\\": return "\\"
        case "n": return "\n"
        case "r": return "\r"
        case "t": return "\t"
        case "b": return "\u{08}"
        case "f": return "\u{0C}"
        case "u":
            return consumeTOMLUnicodeEscape(text, from: &idx, hexDigits: 4)
        case "U":
            return consumeTOMLUnicodeEscape(text, from: &idx, hexDigits: 8)
        case " ", "\t", "\n", "\r":
            guard multiline else { return String(ch) }
            while idx < text.endIndex
                && (text[idx] == " " || text[idx] == "\t" || text[idx] == "\n" || text[idx] == "\r")
            {
                idx = text.index(after: idx)
            }
            return ""
        default:
            return String(ch)
        }
    }

    private static func consumeTOMLUnicodeEscape(
        _ text: String,
        from idx: inout String.Index,
        hexDigits: Int
    ) -> String? {
        guard let end = text.index(idx, offsetBy: hexDigits, limitedBy: text.endIndex) else {
            return nil
        }
        let hex = String(text[idx..<end])
        guard hex.allSatisfy(\.isHexDigit),
            let codePoint = UInt32(hex, radix: 16),
            let scalar = UnicodeScalar(codePoint)
        else {
            return nil
        }
        idx = end
        return String(scalar)
    }

    private static func parseTOMLStringArray(_ raw: String) -> [String]? {
        let stripped = stripTOMLCommentsOutsideStrings(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard stripped.hasPrefix("["), stripped.hasSuffix("]") else { return nil }
        var idx = stripped.index(after: stripped.startIndex)
        let end = stripped.index(before: stripped.endIndex)
        var items: [String] = []

        while idx < end {
            skipWhitespaceAndCommas(stripped, from: &idx, limit: end)
            guard idx < end else { break }
            guard let item = consumeTOMLString(stripped, from: &idx) else { return nil }
            items.append(item)
            skipWhitespace(stripped, from: &idx, limit: end)
            if idx < end {
                guard stripped[idx] == "," else { return nil }
                idx = stripped.index(after: idx)
            }
        }
        return items
    }

    private static func parseTOMLInlineTable(_ raw: String) -> [String: String]? {
        let stripped = stripTOMLCommentsOutsideStrings(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard stripped.hasPrefix("{"), stripped.hasSuffix("}") else { return nil }
        let inner = String(
            stripped[stripped.index(after: stripped.startIndex)..<stripped.index(before: stripped.endIndex)]
        )
        var fields: [String: String] = [:]
        for entry in splitTopLevelCommas(inner) {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                let eqIdx = findUnquotedChar(trimmed, target: "="),
                let keySegments = parseTOMLDottedKey(String(trimmed[..<eqIdx])),
                keySegments.count == 1
            else {
                continue
            }
            let value = String(trimmed[trimmed.index(after: eqIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            fields[keySegments[0]] = value
        }
        return fields
    }

    private static func splitTopLevelCommas(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var multiline: TOMLMultilineState = .none
        var inBasic = false
        var inLiteral = false
        var escaped = false
        var brackets = 0
        var braces = 0
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            switch multiline {
            case .basic:
                current.append(ch)
                if escaped {
                    escaped = false
                    idx = text.index(after: idx)
                } else if ch == "\\" {
                    escaped = true
                    idx = text.index(after: idx)
                } else if hasPrefixAt(text, idx, "\"\"\"") {
                    let end = advancePastClosingTripleQuote(text, from: idx, quote: "\"")
                    current.append(contentsOf: text[text.index(after: idx)..<end])
                    idx = end
                    multiline = .none
                } else {
                    idx = text.index(after: idx)
                }
            case .literal:
                if hasPrefixAt(text, idx, "'''") {
                    let end = advancePastClosingTripleQuote(text, from: idx, quote: "'")
                    current.append(contentsOf: text[idx..<end])
                    idx = end
                    multiline = .none
                } else {
                    current.append(ch)
                    idx = text.index(after: idx)
                }
            case .none:
                if inBasic {
                    current.append(ch)
                    if escaped {
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        inBasic = false
                    }
                    idx = text.index(after: idx)
                } else if inLiteral {
                    current.append(ch)
                    if ch == "'" {
                        inLiteral = false
                    }
                    idx = text.index(after: idx)
                } else if hasPrefixAt(text, idx, "\"\"\"") {
                    current.append("\"\"\"")
                    idx = text.index(idx, offsetBy: 3)
                    multiline = .basic
                } else if hasPrefixAt(text, idx, "'''") {
                    current.append("'''")
                    idx = text.index(idx, offsetBy: 3)
                    multiline = .literal
                } else if ch == "\"" {
                    inBasic = true
                    current.append(ch)
                    idx = text.index(after: idx)
                } else if ch == "'" {
                    inLiteral = true
                    current.append(ch)
                    idx = text.index(after: idx)
                } else if ch == "[" {
                    brackets += 1
                    current.append(ch)
                    idx = text.index(after: idx)
                } else if ch == "]" {
                    brackets = max(0, brackets - 1)
                    current.append(ch)
                    idx = text.index(after: idx)
                } else if ch == "{" {
                    braces += 1
                    current.append(ch)
                    idx = text.index(after: idx)
                } else if ch == "}" {
                    braces = max(0, braces - 1)
                    current.append(ch)
                    idx = text.index(after: idx)
                } else if ch == "," && brackets == 0 && braces == 0 {
                    parts.append(current)
                    current = ""
                    idx = text.index(after: idx)
                } else {
                    current.append(ch)
                    idx = text.index(after: idx)
                }
            }
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(current)
        }
        return parts
    }

    private static func skipWhitespace(
        _ text: String,
        from idx: inout String.Index,
        limit: String.Index
    ) {
        while idx < limit && (text[idx] == " " || text[idx] == "\t" || text[idx] == "\n" || text[idx] == "\r") {
            idx = text.index(after: idx)
        }
    }

    private static func skipWhitespaceAndCommas(
        _ text: String,
        from idx: inout String.Index,
        limit: String.Index
    ) {
        while idx < limit
            && (text[idx] == " " || text[idx] == "\t" || text[idx] == "\n" || text[idx] == "\r" || text[idx] == ",")
        {
            idx = text.index(after: idx)
        }
    }

    private static func parseTOMLTableHeader(_ rawLine: String) -> (segments: [String], isArrayTable: Bool)? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("[") else { return nil }
        let isArrayTable = trimmed.hasPrefix("[[")
        let openingCount = isArrayTable ? 2 : 1
        var index = trimmed.index(trimmed.startIndex, offsetBy: openingCount)

        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false
        var closingIndex: String.Index?

        while index < trimmed.endIndex {
            let ch = trimmed[index]
            if inDoubleQuote {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDoubleQuote = false
                }
            } else if inSingleQuote {
                if ch == "'" {
                    inSingleQuote = false
                }
            } else if ch == "\"" {
                inDoubleQuote = true
            } else if ch == "'" {
                inSingleQuote = true
            } else if ch == "]" {
                if isArrayTable {
                    let next = trimmed.index(after: index)
                    guard next < trimmed.endIndex, trimmed[next] == "]" else { return nil }
                    closingIndex = index
                    let afterClose = trimmed.index(after: next)
                    let remainder = trimmed[afterClose...].trimmingCharacters(in: .whitespaces)
                    guard remainder.isEmpty || remainder.hasPrefix("#") else { return nil }
                    break
                } else {
                    closingIndex = index
                    let afterClose = trimmed.index(after: index)
                    let remainder = trimmed[afterClose...].trimmingCharacters(in: .whitespaces)
                    guard remainder.isEmpty || remainder.hasPrefix("#") else { return nil }
                    break
                }
            }
            index = trimmed.index(after: index)
        }

        guard let closingIndex else { return nil }
        let innerStart = trimmed.index(trimmed.startIndex, offsetBy: openingCount)
        let inner = String(trimmed[innerStart..<closingIndex])
        guard let segments = parseTOMLDottedKey(inner) else { return nil }
        return (segments, isArrayTable)
    }

    private static func parseTOMLDottedKey(_ raw: String) -> [String]? {
        var segments: [String] = []
        var idx = raw.startIndex
        while idx < raw.endIndex {
            while idx < raw.endIndex && (raw[idx] == " " || raw[idx] == "\t") {
                idx = raw.index(after: idx)
            }
            guard idx < raw.endIndex else { break }

            if raw[idx] == "\"" {
                idx = raw.index(after: idx)
                var token = ""
                var closed = false
                while idx < raw.endIndex {
                    let ch = raw[idx]
                    idx = raw.index(after: idx)
                    if ch == "\\" {
                        guard let unescaped = consumeTOMLBasicEscape(raw, from: &idx, multiline: false)
                        else {
                            return nil
                        }
                        token.append(unescaped)
                    } else if ch == "\"" {
                        closed = true
                        break
                    } else {
                        token.append(ch)
                    }
                }
                guard closed else { return nil }
                segments.append(token)
            } else if raw[idx] == "'" {
                idx = raw.index(after: idx)
                var token = ""
                var closed = false
                while idx < raw.endIndex {
                    let ch = raw[idx]
                    idx = raw.index(after: idx)
                    if ch == "'" {
                        closed = true
                        break
                    }
                    token.append(ch)
                }
                guard closed else { return nil }
                segments.append(token)
            } else {
                var token = ""
                while idx < raw.endIndex && raw[idx] != "." && raw[idx] != " " && raw[idx] != "\t" {
                    token.append(raw[idx])
                    idx = raw.index(after: idx)
                }
                guard !token.isEmpty else { return nil }
                segments.append(token)
            }

            while idx < raw.endIndex && (raw[idx] == " " || raw[idx] == "\t") {
                idx = raw.index(after: idx)
            }
            if idx < raw.endIndex {
                guard raw[idx] == "." else { return nil }
                idx = raw.index(after: idx)
            }
        }
        return segments.isEmpty ? nil : segments
    }

    private static func splitLines(_ content: String) -> [String] {
        guard !content.isEmpty else { return [] }
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(
            String.init
        )
        if lines.last == "" {
            lines.removeLast()
        }
        return lines
    }

    private static func normalizeTrailingNewline(_ lines: [String]) -> String {
        var trimmed = lines
        while trimmed.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            trimmed.removeLast()
        }
        if trimmed.isEmpty {
            return ""
        }
        return trimmed.joined(separator: "\n") + "\n"
    }

    // MARK: - Atomic File Write & Escaping

    private static func ensureNotDirectory(at url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        {
            throw MCPInstallError.pathIsDirectory(url.path)
        }
    }

    static func writeAtomically(_ data: Data, to destination: URL) throws {
        let fm = FileManager.default
        let targetURL: URL
        if let attrs = try? fm.attributesOfItem(atPath: destination.path),
            (attrs[.type] as? FileAttributeType) == .typeSymbolicLink
        {
            let linkTarget =
                (try? fm.destinationOfSymbolicLink(atPath: destination.path)) ?? destination.path
            guard fm.fileExists(atPath: destination.path) else {
                throw MCPInstallError.brokenSymlink(destination.path, linkTarget)
            }
            targetURL = destination.resolvingSymlinksInPath()
        } else {
            targetURL = destination.resolvingSymlinksInPath()
        }

        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: targetURL.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw MCPInstallError.pathIsDirectory(destination.path)
        }

        let parent = targetURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let targetExists = fm.fileExists(atPath: targetURL.path)
        let existingPosixMode: mode_t? =
            targetExists
            ? ((try? fm.attributesOfItem(atPath: targetURL.path))?[.posixPermissions] as? NSNumber)
                .map { mode_t($0.uint16Value & 0o7777) }
            : nil
        let mode: mode_t = existingPosixMode ?? 0o600

        let tempURL = parent.appendingPathComponent(
            ".\(targetURL.lastPathComponent).bobrvm-tmp-\(UUID().uuidString)"
        )
        let fd = Darwin.open(
            tempURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            mode
        )
        guard fd >= 0 else {
            throw posixWriteError(errno)
        }
        defer { try? fm.removeItem(at: tempURL) }

        var fdOpen = true
        defer {
            if fdOpen {
                _ = Darwin.close(fd)
            }
        }

        if existingPosixMode != nil {
            if Darwin.fchmod(fd, mode) != 0 {
                throw posixWriteError(errno)
            }
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(
                    fd,
                    baseAddress.advanced(by: totalWritten),
                    rawBuffer.count - totalWritten
                )
                if written < 0 {
                    if errno == EINTR { continue }
                    throw posixWriteError(errno)
                }
                if written == 0 {
                    throw CocoaError(.fileWriteUnknown)
                }
                totalWritten += written
            }
        }

        fdOpen = false
        if Darwin.close(fd) != 0 {
            throw posixWriteError(errno)
        }

        if targetExists {
            _ = try fm.replaceItemAt(
                targetURL,
                withItemAt: tempURL,
                backupItemName: nil,
                options: []
            )
        } else {
            try fm.moveItem(at: tempURL, to: targetURL)
        }
    }

    private static func posixWriteError(_ codeValue: Int32) -> Error {
        if let code = POSIXErrorCode(rawValue: codeValue) {
            return POSIXError(code)
        }
        return CocoaError(.fileWriteUnknown)
    }

    static func escapeJSONString(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.utf8.count)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x5C: result.append("\\\\")
            case 0x22: result.append("\\\"")
            case 0x08: result.append("\\b")
            case 0x0C: result.append("\\f")
            case 0x0A: result.append("\\n")
            case 0x0D: result.append("\\r")
            case 0x09: result.append("\\t")
            case 0x00..<0x20, 0x7F:
                result.append(String(format: "\\u%04X", scalar.value))
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func escapeTOMLString(_ value: String) -> String {
        escapeJSONString(value)
    }

    static func shellQuoteIfNeeded(_ value: String) -> String {
        let safeCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-:@"))
        if !value.isEmpty && value.unicodeScalars.allSatisfy(safeCharacters.contains) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Reusable 1-click MCP client registration section for both App Settings (full library)
/// and per-VM Settings (scoped `--vm <uuid>`).
struct MCPAgentsSectionView: View {
    let scope: MCPServerScope
    let sectionTitle: String
    let footerText: String
    let showScopedCommandCopy: Bool

    @State private var installedClients: Set<MCPAgentClient> = []
    @State private var selectedPreviewClient: MCPAgentClient = .claudeCode
    @State private var showManualPreview = false
    @State private var statusBanner: (message: String, isError: Bool)?
    @State private var copiedClient: MCPAgentClient?
    @State private var copiedManualSnippet = false
    @State private var copiedScopedCommand = false

    private let installer = MCPClientInstaller()

    private var activeBinaryPath: String {
        installer.resolveCLIBinaryPath()
    }

    var body: some View {
        Section {
            ForEach(MCPAgentClient.allCases) { client in
                clientRow(for: client)
            }

            if showScopedCommandCopy {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Scoped MCP Command")
                            .font(.callout.weight(.medium))
                        Text(scope.cliCommand(binaryPath: activeBinaryPath))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }

                    Spacer(minLength: 8)

                    Button {
                        copyScopedCommand()
                    } label: {
                        Label(
                            copiedScopedCommand ? "Copied" : "Copy Command",
                            systemImage: copiedScopedCommand ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            if let statusBanner {
                HStack(spacing: 6) {
                    Image(
                        systemName: statusBanner.isError
                            ? "exclamationmark.triangle.fill"
                            : "checkmark.circle.fill"
                    )
                    .foregroundStyle(statusBanner.isError ? .red : .green)
                    Text(statusBanner.message)
                        .font(.caption)
                        .foregroundStyle(statusBanner.isError ? .red : .secondary)
                }
            }

            DisclosureGroup("Manual Configuration Preview", isExpanded: $showManualPreview) {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Client", selection: $selectedPreviewClient) {
                        ForEach(MCPAgentClient.allCases) { client in
                            Text(client.title).tag(client)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    Text(selectedPreviewClient.displayConfigPath)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)

                    let snippet = installer.manualSnippet(
                        for: selectedPreviewClient,
                        scope: scope,
                        binaryPath: activeBinaryPath
                    )
                    Text(snippet)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(
                                    Color(nsColor: .separatorColor).opacity(0.6),
                                    lineWidth: 1
                                )
                        }

                    HStack {
                        Button {
                            copyManualSnippet(snippet)
                        } label: {
                            Label(
                                copiedManualSnippet ? "Copied!" : "Copy Config",
                                systemImage: copiedManualSnippet ? "checkmark" : "doc.on.doc"
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                        Spacer()
                    }
                }
                .padding(.top, 6)
            }
        } header: {
            HStack {
                Text(sectionTitle)
                Spacer()
                Button {
                    refreshInstalledStates()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh AI client configuration status")
            }
        } footer: {
            Text(footerText)
        }
        .onAppear(perform: refreshInstalledStates)
        .onChange(of: scope) { _, _ in
            refreshInstalledStates()
        }
    }

    private func clientRow(for client: MCPAgentClient) -> some View {
        let isInstalled = installedClients.contains(client)
        return HStack(spacing: 10) {
            Image(systemName: client.systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(
                    client.accentColor.gradient,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(client.title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .layoutPriority(1)

                    if isInstalled {
                        Label("Configured", systemImage: "checkmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.14), in: Capsule())
                            .fixedSize()
                    }
                }

                Text(client.displayConfigPath)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if isInstalled {
                    Button("Remove") {
                        removeClient(client)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                } else {
                    Button("Add to \(client.title)") {
                        installClient(client)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()
                }

                Button {
                    copyClientConfig(client)
                } label: {
                    Image(systemName: copiedClient == client ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Copy \(client.title) config snippet")
            }
        }
        .padding(.vertical, 2)
    }

    private func refreshInstalledStates() {
        var found: Set<MCPAgentClient> = []
        for client in MCPAgentClient.allCases {
            if installer.isInstalled(client: client, scope: scope) {
                found.insert(client)
            }
        }
        installedClients = found
    }

    private func installClient(_ client: MCPAgentClient) {
        do {
            try installer.install(client: client, scope: scope, binaryPath: activeBinaryPath)
            refreshInstalledStates()
            statusBanner = ("Added \(scope.serverKey) to \(client.title).", false)
        } catch {
            statusBanner = (error.localizedDescription, true)
        }
    }

    private func removeClient(_ client: MCPAgentClient) {
        do {
            try installer.remove(client: client, scope: scope)
            refreshInstalledStates()
            statusBanner = ("Removed \(scope.serverKey) from \(client.title).", false)
        } catch {
            statusBanner = (error.localizedDescription, true)
        }
    }

    private func copyClientConfig(_ client: MCPAgentClient) {
        let snippet = installer.manualSnippet(
            for: client,
            scope: scope,
            binaryPath: activeBinaryPath
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(snippet, forType: .string)
        copiedClient = client
        statusBanner = ("Copied \(client.title) MCP config to clipboard.", false)
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedClient == client {
                copiedClient = nil
            }
        }
    }

    private func copyManualSnippet(_ snippet: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(snippet, forType: .string)
        copiedManualSnippet = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copiedManualSnippet = false
        }
    }

    private func copyScopedCommand() {
        let command = scope.cliCommand(binaryPath: activeBinaryPath)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        copiedScopedCommand = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copiedScopedCommand = false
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

            MCPAgentsSectionView(
                scope: .library,
                sectionTitle: "AI Agents (Full Library MCP — bobrvm mcp)",
                footerText:
                    "Exposes vm_list, vm_exec, vm_screenshot, vm_input, vm_file_read/write, "
                    + "vm_snapshot_*, and isolated sandbox_* tools over MCP stdio JSON-RPC.",
                showScopedCommandCopy: false
            )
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

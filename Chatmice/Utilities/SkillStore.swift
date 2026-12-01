//
//  SkillStore.swift
//  Chatmice
//
//  Discovers SKILL.md bundles and provides skill.read tool.
//

import Foundation
import ZIPFoundation

public struct SkillInfo: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public var name: String
    public var description: String
    public var directory: URL
    public var allowedTools: [String]
    public var model: String?

    public init(name: String, description: String, directory: URL, allowedTools: [String] = [], model: String? = nil) {
        self.name = name
        self.description = description
        self.directory = directory
        self.allowedTools = allowedTools
        self.model = model
    }
}

public enum SkillEnablementStore {
    private static let key = "chatmiceDisabledSkillIDs"
    private static let lock = NSLock()

    public static func isEnabled(_ identifier: String) -> Bool {
        lock.withLock {
            !Set(UserDefaults.standard.stringArray(forKey: key) ?? []).contains(identifier)
        }
    }

    public static func setEnabled(_ enabled: Bool, identifier: String) {
        lock.withLock {
            var disabled = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
            if enabled {
                disabled.remove(identifier)
            } else {
                disabled.insert(identifier)
            }
            UserDefaults.standard.set(disabled.sorted(), forKey: key)
        }
    }
}

public protocol SkillCatalog: Sendable {
    func skills() async -> [SkillInfo]
    func read(name: String, path: String?) async throws -> String
    func systemPromptSection() async -> String
}

public actor SkillStore: SkillCatalog {
    public let directories: [URL]
    private let allowedIdentifiers: Set<String>?

    public init(directories: [URL]? = nil, allowedIdentifiers: Set<String>? = nil) {
        self.allowedIdentifiers = allowedIdentifiers
        if let directories {
            self.directories = directories
        } else {
            let fm = FileManager.default
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let chatmiceDir = appSupport.appendingPathComponent("Chatmice/skills", isDirectory: true)
            let legacyDir = appSupport.appendingPathComponent("macai/skills", isDirectory: true)
            try? fm.createDirectory(at: chatmiceDir, withIntermediateDirectories: true)
            if let entries = try? fm.contentsOfDirectory(
                at: legacyDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                for entry in entries {
                    let destination = chatmiceDir.appendingPathComponent(entry.lastPathComponent)
                    guard !fm.fileExists(atPath: destination.path) else { continue }
                    try? fm.copyItem(at: entry, to: destination)
                }
            }
            self.directories = [chatmiceDir]
        }
    }

    public func skills() async -> [SkillInfo] {
        await allSkills().filter { skill in
            let identifier = skill.directory.lastPathComponent
            return SkillEnablementStore.isEnabled(identifier)
                && (allowedIdentifiers?.contains(identifier) ?? true)
        }
    }

    public func allSkills() async -> [SkillInfo] {
        let fm = FileManager.default
        var result: [SkillInfo] = []

        for dir in directories {
            guard let entries = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for entry in entries {
                let rv = try? entry.resourceValues(forKeys: [.isDirectoryKey])
                guard rv?.isDirectory == true else { continue }
                let skillFile = entry.appendingPathComponent("SKILL.md")
                guard let raw = try? String(contentsOf: skillFile, encoding: .utf8) else { continue }
                let (meta, _) = Self.parseFrontmatter(raw)
                let name = meta["name"] ?? entry.lastPathComponent
                let desc = meta["description"] ?? ""
                let allowed = (meta["allowed-tools"] ?? meta["allowedTools"])?
                    .split(whereSeparator: { $0 == "," || $0 == " " })
                    .map(String.init) ?? []
                result.append(SkillInfo(
                    name: name,
                    description: desc,
                    directory: entry,
                    allowedTools: allowed,
                    model: meta["model"]
                ))
            }
        }
        return result.sorted { $0.name < $1.name }
    }

    public func read(name: String, path: String?) async throws -> String {
        let all = await skills()
        guard let s = all.first(where: { $0.name == name || $0.directory.lastPathComponent == name }) else {
            throw ToolError.unknownTool("skill: \(name)")
        }
        let dir = s.directory
        if let path, !path.isEmpty {
            let target = dir.appendingPathComponent(path)
            guard target.standardized.path.hasPrefix(dir.standardized.path) else {
                throw ToolError.invalidArguments("path must be inside skill directory")
            }
            guard let content = try? String(contentsOf: target, encoding: .utf8) else {
                throw ToolError.unknownTool("file: \(path)")
            }
            return content
        }
        let skillFile = dir.appendingPathComponent("SKILL.md")
        guard let raw = try? String(contentsOf: skillFile, encoding: .utf8) else {
            throw ToolError.unknownTool("skill: \(name)")
        }
        return Self.parseFrontmatter(raw).body
    }

    public func systemPromptSection() async -> String {
        let list = await skills()
        guard !list.isEmpty else { return "" }
        var lines = [
            "Available skills. Call skill.read (parameter 'name', optional 'path') to inspect full documentation:",
            ""
        ]
        for s in list {
            lines.append("- \(s.name): \(s.description) (directory: \(s.directory.lastPathComponent))")
        }
        return lines.joined(separator: "\n")
    }

    static func parseFrontmatter(_ raw: String) -> (meta: [String: String], body: String) {
        guard raw.hasPrefix("---") else { return ([:], raw) }
        let lines = raw.components(separatedBy: "\n")
        guard lines.count > 1 else { return ([:], raw) }
        var meta: [String: String] = [:]
        var endIdx: Int?
        var index = 1

        while index < lines.count {
            let line = lines[index]
            if line.trimmingCharacters(in: .whitespaces) == "---" {
                endIdx = index
                break
            }
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else {
                index += 1
                continue
            }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let rawValue = parts[1].trimmingCharacters(in: .whitespaces)
            if rawValue == ">" || rawValue == "|" {
                var continuationLines: [String] = []
                index += 1
                while index < lines.count {
                    let continuation = lines[index]
                    if continuation.trimmingCharacters(in: .whitespaces) == "---" ||
                        (!continuation.isEmpty && !continuation.first!.isWhitespace) {
                        break
                    }
                    continuationLines.append(continuation.trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                meta[key] = rawValue == ">"
                    ? continuationLines.filter { !$0.isEmpty }.joined(separator: " ")
                    : continuationLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }
            meta[key] = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            index += 1
        }
        guard let end = endIdx else { return ([:], raw) }
        let bodyLines = lines[(end + 1)...]
        return (meta, bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

// MARK: - Local skill import

actor SkillImporter {
    static var skillsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Chatmice/skills", isDirectory: true)
    }

    enum ImportError: LocalizedError {
        case invalidText, missingName, missingManifest, invalidArchive, tooLarge
        case unsafePath(String), conflict(String)

        var errorDescription: String? {
            switch self {
            case .invalidText: return "Provide nonempty UTF-8 skill instructions (Markdown or plain text)."
            case .missingName: return "Enter a skill name or include a name in the SKILL.md frontmatter."
            case .missingManifest: return "The ZIP must contain at least one SKILL.md file."
            case .invalidArchive: return "The ZIP is damaged or contains conflicting entries."
            case .tooLarge: return "Import limits: 1 MB per instruction file, 50 MB per ZIP, 100 MB extracted, and 2,000 entries."
            case .unsafePath(let path): return "The ZIP contains an unsafe path or symbolic link: \(path)"
            case .conflict(let name): return "A skill named ‘\(name)’ already exists. Rename it or uninstall the existing skill first."
            }
        }
    }

    private let directory: URL
    private let fm = FileManager.default
    private static let textLimit = 1_048_576
    private static let archiveLimit = 50 * 1_048_576
    private static let extractedLimit = 100 * 1_048_576

    init(directory: URL = SkillImporter.skillsDirectory) {
        self.directory = directory
    }

    func importFile(_ url: URL) throws -> [String] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if url.pathExtension.lowercased() == "zip" {
            return try importZIP(url)
        }
        guard ["md", "markdown", "txt", "text"].contains(url.pathExtension.lowercased()) else {
            throw ImportError.invalidText
        }
        let raw = try readText(url)
        return try importText(raw, suggestedName: url.deletingPathExtension().lastPathComponent)
    }

    func importText(_ raw: String, suggestedName: String) throws -> [String] {
        let text = try validatedText(raw)
        let name = try skillName(text: text, fallback: suggestedName)
        let staging = try makeStagingDirectory()
        defer { try? fm.removeItem(at: staging) }
        let bundle = staging.appendingPathComponent("bundle", isDirectory: true)
        try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
        try text.write(to: bundle.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        return try install([(bundle, name)])
    }

    private func importZIP(_ url: URL) throws -> [String] {
        let staging = try makeStagingDirectory()
        defer { try? fm.removeItem(at: staging) }
        // Work on a bounded private copy, not a file another process can change during extraction.
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let data = try input.read(upToCount: Self.archiveLimit + 1) ?? Data()
        guard data.count <= Self.archiveLimit else { throw ImportError.tooLarge }
        let archiveURL = staging.appendingPathComponent("input.zip")
        try data.write(to: archiveURL)
        let archive = try Archive(url: archiveURL, accessMode: .read)
        let extracted = staging.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
        var totalBytes = 0
        var entryCount = 0
        var paths = Set<String>()
        var manifests: [URL] = []

        for entry in archive {
            entryCount += 1
            guard entryCount <= 2_000,
                  entry.uncompressedSize <= UInt64(Self.extractedLimit - totalBytes) else {
                throw ImportError.tooLarge
            }
            let components = try Self.safePathComponents(entry.path)
            guard entry.type != .symlink else { throw ImportError.unsafePath(entry.path) }
            if components.contains("__MACOSX") || components.last == ".DS_Store" { continue }
            let normalized = components.joined(separator: "/").precomposedStringWithCanonicalMapping.lowercased()
            guard paths.insert(normalized).inserted else { throw ImportError.invalidArchive }
            let target = components.reduce(extracted) { $0.appendingPathComponent($1) }
            if entry.type == .directory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            guard !fm.fileExists(atPath: target.path) else { throw ImportError.invalidArchive }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fm.createFile(atPath: target.path, contents: nil) else { throw ImportError.invalidArchive }
            let output = try FileHandle(forWritingTo: target)
            do {
                var fileBytes = 0
                let checksum = try archive.extract(entry) { chunk in
                    totalBytes += chunk.count
                    fileBytes += chunk.count
                    guard totalBytes <= Self.extractedLimit,
                          UInt64(fileBytes) <= entry.uncompressedSize else { throw ImportError.tooLarge }
                    try output.write(contentsOf: chunk)
                }
                try output.close()
                guard checksum == entry.checksum, UInt64(fileBytes) == entry.uncompressedSize else {
                    throw ImportError.invalidArchive
                }
            } catch {
                try? output.close()
                throw error
            }
            if components.last == "SKILL.md" { manifests.append(target) }
        }
        guard !manifests.isEmpty else { throw ImportError.missingManifest }
        // A manifest nested inside another skill is a resource, not a second install.
        let roots = manifests.map { $0.deletingLastPathComponent() }
        let bundles = roots.filter { candidate in
            !roots.contains { parent in parent != candidate && candidate.path.hasPrefix(parent.path + "/") }
        }.sorted { $0.path < $1.path }
        let imports = try bundles.map { bundle -> (URL, String) in
            let text = try readText(bundle.appendingPathComponent("SKILL.md"))
            let fallback = bundle == extracted ? url.deletingPathExtension().lastPathComponent : bundle.lastPathComponent
            return (bundle, try skillName(text: text, fallback: fallback))
        }
        return try install(imports)
    }

    static func safePathComponents(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let components = path.hasSuffix("/") ? Array(parts.dropLast()) : parts
        guard !components.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains(":"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ImportError.unsafePath(path)
        }
        return components
    }

    private func validatedText(_ raw: String) throws -> String {
        guard raw.utf8.count <= Self.textLimit else { throw ImportError.tooLarge }
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        guard !text.contains("\0"),
              !SkillStore.parseFrontmatter(text).body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ImportError.invalidText
        }
        return text
    }

    private func readText(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.textLimit + 1) ?? Data()
        guard data.count <= Self.textLimit else { throw ImportError.tooLarge }
        guard let text = String(data: data, encoding: .utf8) else { throw ImportError.invalidText }
        return try validatedText(text)
    }

    private func skillName(text: String, fallback: String) throws -> String {
        let name = (SkillStore.parseFrontmatter(text).meta["name"] ?? fallback)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ImportError.missingName }
        return name
    }

    private func identifier(for name: String) throws -> String {
        let words = name.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let identifier = String(words.joined(separator: "-").prefix(80))
        guard !identifier.isEmpty else { throw ImportError.missingName }
        return identifier
    }

    private func makeStagingDirectory() throws -> URL {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        return staging
    }

    private func install(_ bundles: [(URL, String)]) throws -> [String] {
        var names = Set<String>()
        for existing in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            if let raw = try? String(contentsOf: existing.appendingPathComponent("SKILL.md"), encoding: .utf8) {
                names.insert((SkillStore.parseFrontmatter(raw).meta["name"] ?? existing.lastPathComponent).lowercased())
            }
        }
        var identifiers = Set<String>()
        let planned = try bundles.map { bundle, name -> (URL, URL, String) in
            let id = try identifier(for: name)
            let destination = directory.appendingPathComponent(id, isDirectory: true)
            guard names.insert(name.lowercased()).inserted, identifiers.insert(id).inserted,
                  !fm.fileExists(atPath: destination.path) else { throw ImportError.conflict(name) }
            // Normalize BOM/line endings for discovery and skill.read, preserving all metadata.
            let manifest = bundle.appendingPathComponent("SKILL.md")
            let text = try readText(manifest)
            try text.write(to: manifest, atomically: true, encoding: .utf8)
            return (bundle, destination, id)
        }
        var installed: [URL] = []
        do {
            for (source, destination, _) in planned {
                try fm.moveItem(at: source, to: destination)
                installed.append(destination)
            }
        } catch {
            for destination in installed { try? fm.removeItem(at: destination) }
            throw error
        }
        return planned.map { $0.2 }
    }
}

public struct SkillTool: AgentTool {
    private let catalog: SkillCatalog

    public init(catalog: SkillCatalog) {
        self.catalog = catalog
    }

    public let definition = ToolDefinition(
        name: "skill.read",
        description: """
        Read the complete documentation of a skill. Parameters: name (required, skill name or folder name);
        path (optional, relative path to file in skill folder, e.g. references/api.md).
        Omit path to read SKILL.md body.
        """,
        parameters: .object(properties: [
            "name": .string,
            "path": .string
        ], required: ["name"], additionalProperties: nil)
    )

    public func call(arguments: String, context: ToolContext) async throws -> String {
        guard let data = arguments.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = obj["name"] as? String, !name.isEmpty else {
            throw ToolError.invalidArguments("skill.read requires name: string")
        }
        let path = obj["path"] as? String
        return try await catalog.read(name: name, path: path)
    }
}

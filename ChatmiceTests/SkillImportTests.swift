import Foundation
import XCTest
@testable import Chatmice

final class SkillImportTests: XCTestCase {
    private var root: URL!
    private var destination: URL { root.appendingPathComponent("skills") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testPlainTextAndFrontmatterImportsAreDiscoverable() async throws {
        let importer = SkillImporter(directory: destination)
        let plain = try await importer.importText("Write concise summaries.", suggestedName: "Summary")
        XCTAssertEqual(plain, ["summary"])
        let markdown = "\u{FEFF}---\r\nname: Reviewer\r\ndescription: Review code\r\n---\r\nCheck correctness."
        let imported = try await importer.importText(markdown, suggestedName: "ignored")
        XCTAssertEqual(imported, ["reviewer"])
        let catalog = SkillStore(directories: [destination])
        let skills = await catalog.allSkills()
        XCTAssertEqual(Set(skills.map(\.name)), ["summary", "Reviewer"])
        let body = try await catalog.read(name: "Reviewer", path: nil)
        XCTAssertTrue(body.contains("Check correctness."))
        XCTAssertFalse(body.contains("\r"))
    }

    func testTextFileImportAndDuplicateDoNotOverwrite() async throws {
        let source = root.appendingPathComponent("notes.txt")
        try "Original instructions".write(to: source, atomically: true, encoding: .utf8)
        let importer = SkillImporter(directory: destination)
        _ = try await importer.importFile(source)
        do {
            _ = try await importer.importText("Replacement", suggestedName: "notes")
            XCTFail("Expected a conflict")
        } catch SkillImporter.ImportError.conflict { }
        let saved = try String(contentsOf: destination.appendingPathComponent("notes/SKILL.md"), encoding: .utf8)
        XCTAssertEqual(saved, "Original instructions")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["notes"])
    }

    func testRejectsEmptyAndOversizedText() async throws {
        let importer = SkillImporter(directory: destination)
        for text in [" \n", String(repeating: "a", count: 1_048_577)] {
            do {
                _ = try await importer.importText(text, suggestedName: "invalid")
                XCTFail("Expected text validation to fail")
            } catch is SkillImporter.ImportError { }
        }
    }

    func testZIPImportsMultipleBundlesAndResources() async throws {
        let zip = try makeZIP([
            ("collection/first/SKILL.md", "---\nname: First\n---\nRead references/info.txt"),
            ("collection/first/references/info.txt", "Reference data"),
            ("collection/second/SKILL.md", "Second skill instructions")
        ])
        let imported = try await SkillImporter(directory: destination).importFile(zip)
        XCTAssertEqual(Set(imported), ["first", "second"])
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("first/references/info.txt"),
                                  encoding: .utf8), "Reference data")
    }

    func testZIPWithRootManifest() async throws {
        let zip = try makeZIP([("SKILL.md", "Root skill instructions")])
        let imported = try await SkillImporter(directory: destination).importFile(zip)
        XCTAssertEqual(imported, ["bundle"])
    }

    func testZIPRejectsTraversalAndMissingManifestWithoutInstalling() async throws {
        for entries in [[("../escape.txt", "unsafe"), ("SKILL.md", "Instructions")],
                        [("README.md", "Not a skill bundle")]] {
            let zip = try makeZIP(entries)
            do {
                _ = try await SkillImporter(directory: destination).importFile(zip)
                XCTFail("Expected invalid ZIP to be rejected")
            } catch is SkillImporter.ImportError { }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape.txt").path))
    }

    func testUnsafePathsAreRejected() throws {
        for path in ["../file", "/absolute", "a/../../file", "a\\file", "a//file", "C:/file", "a/./file"] {
            XCTAssertThrowsError(try SkillImporter.safePathComponents(path), path)
        }
        XCTAssertEqual(try SkillImporter.safePathComponents("references/api.md"), ["references", "api.md"])
    }

    // Minimal stored ZIP fixture writer, independent of the production ZIP reader.
    private func makeZIP(_ entries: [(String, String)]) throws -> URL {
        var output = Data()
        var central = Data()
        func number(_ value: UInt32, bytes: Int = 4, into data: inout Data) {
            for index in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (index * 8))) }
        }
        for (path, text) in entries {
            let name = Data(path.utf8)
            let content = Data(text.utf8)
            var crc: UInt32 = 0xFFFFFFFF
            for byte in content {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xEDB88320 : 0) }
            }
            crc ^= 0xFFFFFFFF
            let offset = UInt32(output.count)
            number(0x04034B50, into: &output)
            for value in [UInt32(20), 0, 0, 0, 0] { number(value, bytes: 2, into: &output) }
            for value in [crc, UInt32(content.count), UInt32(content.count)] { number(value, into: &output) }
            number(UInt32(name.count), bytes: 2, into: &output)
            number(0, bytes: 2, into: &output)
            output.append(name)
            output.append(content)

            number(0x02014B50, into: &central)
            for value in [UInt32(20), 20, 0, 0, 0, 0] { number(value, bytes: 2, into: &central) }
            for value in [crc, UInt32(content.count), UInt32(content.count)] { number(value, into: &central) }
            for value in [UInt32(name.count), 0, 0, 0, 0] { number(value, bytes: 2, into: &central) }
            number(0, into: &central)
            number(offset, into: &central)
            central.append(name)
        }
        let offset = UInt32(output.count)
        output.append(central)
        number(0x06054B50, into: &output)
        for value in [UInt32(0), 0, UInt32(entries.count), UInt32(entries.count)] {
            number(value, bytes: 2, into: &output)
        }
        number(UInt32(central.count), into: &output)
        number(offset, into: &output)
        number(0, bytes: 2, into: &output)
        let url = root.appendingPathComponent("bundle.zip")
        try output.write(to: url)
        return url
    }
}

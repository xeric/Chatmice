//
//  DatabaseMigrationTests.swift
//  ChatmiceTests
//
//  Created by Renat Notfullin on 09.01.2026.
//

import CoreData
import XCTest
@testable import Chatmice

final class DatabaseMigrationTests: XCTestCase {
    private let userDefaults = UserDefaults.standard
    private let migrationKeys = [
        "CoreDataMigrationToV3Completed",
        "CoreDataBackupBeforeV3Completed",
        "CoreDataBackupBeforeV3NoticeShown",
        "CoreDataMigrationRetrySkipBackup",
    ]

    override func setUpWithError() throws {
        try super.setUpWithError()
        clearMigrationDefaults()
    }

    override func tearDownWithError() throws {
        clearMigrationDefaults()
        try super.tearDownWithError()
    }

    func testNeedsMigrationBackupSkipsWhenDBVersionIsLatest() throws {
        guard let model = loadCurrentModel() else {
            throw XCTSkip("Core Data model not found in bundle")
        }

        let containerName = "MigrationTest-\(UUID().uuidString)"
        let store = try createStore(
            containerName: containerName,
            model: model,
            metadata: ["DB_VERSION": 3]
        )
        defer { removeStoreFiles(at: store.baseURL) }

        XCTAssertFalse(CoreDataBackupManager.needsMigrationBackup(containerName: containerName))
    }

    func testNeedsMigrationBackupSkipsWhenStoreCompatible() throws {
        guard let model = loadCurrentModel() else {
            throw XCTSkip("Core Data model not found in bundle")
        }

        let containerName = "MigrationTest-\(UUID().uuidString)"
        let store = try createStore(
            containerName: containerName,
            model: model
        )
        defer { removeStoreFiles(at: store.baseURL) }

        XCTAssertFalse(CoreDataBackupManager.needsMigrationBackup(containerName: containerName))
    }

    func testShouldAttemptProgrammaticRecoverySkipsWhenDBVersionIsLatest() throws {
        guard let model = loadCurrentModel() else {
            throw XCTSkip("Core Data model not found in bundle")
        }

        let containerName = "RecoveryTest-\(UUID().uuidString)"
        let store = try createStore(
            containerName: containerName,
            model: model,
            metadata: ["DB_VERSION": 3]
        )
        defer { removeStoreFiles(at: store.baseURL) }

        XCTAssertFalse(CoreDataBackupManager.shouldAttemptProgrammaticRecovery(containerName: containerName))
    }

    func testShouldNotAttemptProgrammaticRecoveryWhenMetadataMissing() throws {
        let containerName = "RecoveryTest-\(UUID().uuidString)"
        let store = try createInvalidStore(containerName: containerName)
        defer { removeStoreFiles(at: store.baseURL) }

        XCTAssertFalse(CoreDataBackupManager.shouldAttemptProgrammaticRecovery(containerName: containerName))
    }

    func testShouldAttemptProgrammaticRecoveryWhenDBVersionIsLegacy() throws {
        guard let model = loadCurrentModel() else {
            throw XCTSkip("Core Data model not found in bundle")
        }

        let containerName = "RecoveryTest-\(UUID().uuidString)"
        let store = try createStore(
            containerName: containerName,
            model: model,
            metadata: ["DB_VERSION": 2]
        )
        defer { removeStoreFiles(at: store.baseURL) }

        XCTAssertTrue(CoreDataBackupManager.shouldAttemptProgrammaticRecovery(containerName: containerName))
    }

    func testMigrationExportsAndImportsDocuments() throws {
        guard let model = loadCurrentModel() else {
            throw XCTSkip("Core Data model not found in bundle")
        }

        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("macai-migration-\(UUID().uuidString)")
        let docData = "test-pdf".data(using: .utf8) ?? Data()
        let document = DocumentSeed(
            id: UUID(),
            filename: "doc.pdf",
            mimeType: "application/pdf",
            fileData: docData
        )

        let store = try createStore(
            baseURL: tempBase,
            model: model,
            documents: [document]
        )
        defer { removeStoreFiles(at: store.baseURL) }

        guard let export = MigrationDataExport.exportFromStore(at: store.sqliteURL, progressWindow: nil) else {
            XCTFail("Expected export to succeed")
            return
        }

        XCTAssertEqual(export.documents.count, 1)

        let container = NSPersistentContainer(name: "macaiDataModel", managedObjectModel: model)
        let description = NSPersistentStoreDescription()
        description.type = NSInMemoryStoreType
        container.persistentStoreDescriptions = [description]

        let loadExpectation = expectation(description: "Load in-memory store")
        container.loadPersistentStores { _, error in
            XCTAssertNil(error)
            loadExpectation.fulfill()
        }
        wait(for: [loadExpectation], timeout: 5)

        let importSuccess = export.importIntoContext(container.viewContext, progressWindow: nil)
        XCTAssertTrue(importSuccess)

        let fetchRequest = NSFetchRequest<NSManagedObject>(entityName: "DocumentEntity")
        let results = try container.viewContext.fetch(fetchRequest)
        XCTAssertEqual(results.count, 1)

        let entity = results.first
        XCTAssertEqual(entity?.value(forKey: "filename") as? String, document.filename)
        XCTAssertEqual(entity?.value(forKey: "mimeType") as? String, document.mimeType)
        XCTAssertEqual(entity?.value(forKey: "fileData") as? Data, document.fileData)
    }

    func testLegacyStoreWithoutDocumentsExportsCleanly() throws {
        guard let legacyModel = loadModelVersion(named: "macaiDataModel 2", remapClassNames: true) else {
            throw XCTSkip("Legacy model not available in bundle")
        }

        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("macai-legacy-\(UUID().uuidString)")
        let store = try createStore(baseURL: tempBase, model: legacyModel)
        defer { removeStoreFiles(at: store.baseURL) }

        guard let export = MigrationDataExport.exportFromStore(at: store.sqliteURL, progressWindow: nil) else {
            XCTFail("Expected export to succeed for legacy store")
            return
        }

        XCTAssertEqual(export.documents.count, 0)
    }

    // MARK: - Backup directory migration

    func testDeletedLegacyBackupsAreNotImportedAgain() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let legacy = root.appendingPathComponent("Legacy", isDirectory: true)
        let canonical = root.appendingPathComponent("Backups", isDirectory: true)

        // Cover both zero-byte legacy databases and ordinary backups. Seed the
        // destination too, as previous app versions already copied these files.
        for (name, data) in [("Empty", Data()), ("Nonempty", Data("backup".utf8))] {
            for directory in [legacy, canonical] {
                let folder = directory.appendingPathComponent(name, isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: folder.appendingPathComponent("macaiDataModel.sqlite"))
            }
        }

        try DatabaseBackupManager.migrateLegacyBackups(from: legacy, to: canonical)
        for name in ["Empty", "Nonempty"] {
            let url = canonical.appendingPathComponent(name, isDirectory: true)
            let data = try Data(contentsOf: url.appendingPathComponent("macaiDataModel.sqlite"))
            let backup = DatabaseBackupInfo(name: name, url: url, date: nil, sizeBytes: Int64(data.count))
            try DatabaseBackupManager.deleteBackup(backup)
            XCTAssertFalse(fm.fileExists(atPath: url.path))
        }

        // Refresh/relaunch must respect the on-disk completion marker.
        for _ in 0..<2 {
            try DatabaseBackupManager.migrateLegacyBackups(from: legacy, to: canonical)
            for name in ["Empty", "Nonempty"] {
                XCTAssertFalse(fm.fileExists(atPath: canonical.appendingPathComponent(name).path))
                XCTAssertTrue(fm.fileExists(atPath: legacy.appendingPathComponent(name).path))
            }
        }
    }

    func testLegacyBackupMigrationCopiesMissingBackupsWithoutOverwritingExistingOnes() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let legacy = root.appendingPathComponent("Legacy", isDirectory: true)
        let canonical = root.appendingPathComponent("Backups", isDirectory: true)
        let original = Data("legacy backup".utf8)
        let existing = Data("current backup".utf8)

        for name in ["Missing", "Existing"] {
            let folder = legacy.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try original.write(to: folder.appendingPathComponent("macaiDataModel.sqlite"))
        }
        let existingFolder = canonical.appendingPathComponent("Existing", isDirectory: true)
        try fm.createDirectory(at: existingFolder, withIntermediateDirectories: true)
        try existing.write(to: existingFolder.appendingPathComponent("macaiDataModel.sqlite"))

        try DatabaseBackupManager.migrateLegacyBackups(from: legacy, to: canonical)

        XCTAssertEqual(
            try Data(contentsOf: canonical.appendingPathComponent("Missing/macaiDataModel.sqlite")), original
        )
        XCTAssertEqual(try Data(contentsOf: existingFolder.appendingPathComponent("macaiDataModel.sqlite")), existing)
        XCTAssertTrue(fm.fileExists(atPath: legacy.appendingPathComponent("Missing/macaiDataModel.sqlite").path))
    }

    func testFailedLegacyBackupMigrationCanBeRetried() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let legacy = root.appendingPathComponent("Legacy", isDirectory: true)
        let canonical = root.appendingPathComponent("Backups", isDirectory: true)
        let folder = legacy.appendingPathComponent("Empty", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("macaiDataModel.sqlite"))
        // A file at the destination prevents creation of the backup directory.
        try Data().write(to: canonical)

        XCTAssertThrowsError(try DatabaseBackupManager.migrateLegacyBackups(from: legacy, to: canonical))
        try fm.removeItem(at: canonical)
        try DatabaseBackupManager.migrateLegacyBackups(from: legacy, to: canonical)

        XCTAssertTrue(fm.fileExists(atPath: canonical.appendingPathComponent("Empty/macaiDataModel.sqlite").path))
    }

    // MARK: - Helpers

    private struct StoreURLs {
        let baseURL: URL
        let sqliteURL: URL
    }

    private struct DocumentSeed {
        let id: UUID
        let filename: String
        let mimeType: String
        let fileData: Data
    }

    private func clearMigrationDefaults() {
        for key in migrationKeys {
            userDefaults.removeObject(forKey: key)
        }
    }

    private func removeStoreFiles(at baseURL: URL) {
        let fm = FileManager.default
        for ext in ["sqlite", "sqlite-wal", "sqlite-shm"] {
            let url = baseURL.appendingPathExtension(ext)
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func createStore(
        containerName: String,
        model: NSManagedObjectModel,
        metadata: [String: Any]? = nil,
        documents: [DocumentSeed] = []
    ) throws -> StoreURLs {
        let baseURL = NSPersistentContainer.defaultDirectoryURL().appendingPathComponent(containerName)
        return try createStore(baseURL: baseURL, model: model, metadata: metadata, documents: documents)
    }

    private func createStore(
        baseURL: URL,
        model: NSManagedObjectModel,
        metadata: [String: Any]? = nil,
        documents: [DocumentSeed] = []
    ) throws -> StoreURLs {
        removeStoreFiles(at: baseURL)

        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let sqliteURL = baseURL.appendingPathExtension("sqlite")
        let options: [AnyHashable: Any] = [
            NSSQLitePragmasOption: ["journal_mode": "DELETE"],
        ]

        let store = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: sqliteURL,
            options: options
        )

        if !documents.isEmpty {
            let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            context.persistentStoreCoordinator = coordinator
            var saveError: Error?
            context.performAndWait {
                do {
                    for document in documents {
                        let entity = NSEntityDescription.insertNewObject(
                            forEntityName: "DocumentEntity",
                            into: context
                        )
                        entity.setValue(document.id, forKey: "id")
                        entity.setValue(document.filename, forKey: "filename")
                        entity.setValue(document.mimeType, forKey: "mimeType")
                        entity.setValue(document.fileData, forKey: "fileData")
                    }
                    try context.save()
                } catch {
                    saveError = error
                }
            }
            if let saveError = saveError {
                throw saveError
            }
        }

        if let metadata = metadata {
            var storeMetadata = coordinator.metadata(for: store)
            for (key, value) in metadata {
                storeMetadata[key] = value
            }
            coordinator.setMetadata(storeMetadata, for: store)
            try? NSPersistentStoreCoordinator.setMetadata(
                storeMetadata,
                forPersistentStoreOfType: NSSQLiteStoreType,
                at: sqliteURL,
                options: nil
            )
        }

        return StoreURLs(baseURL: baseURL, sqliteURL: sqliteURL)
    }

    private func createInvalidStore(containerName: String) throws -> StoreURLs {
        let baseURL = NSPersistentContainer.defaultDirectoryURL().appendingPathComponent(containerName)
        removeStoreFiles(at: baseURL)
        let sqliteURL = baseURL.appendingPathExtension("sqlite")
        try Data("invalid".utf8).write(to: sqliteURL, options: .atomic)
        return StoreURLs(baseURL: baseURL, sqliteURL: sqliteURL)
    }

    private func loadCurrentModel(remapClassNames: Bool = true) -> NSManagedObjectModel? {
        guard let momdURL = Bundle.main.url(forResource: "macaiDataModel", withExtension: "momd") else {
            return nil
        }
        let versionInfoURL = momdURL.appendingPathComponent("VersionInfo.plist")
        if let versionInfo = NSDictionary(contentsOf: versionInfoURL),
           let currentName = versionInfo["NSManagedObjectModel_CurrentVersionName"] as? String {
            let momURL = momdURL.appendingPathComponent(currentName).appendingPathExtension("mom")
            if FileManager.default.fileExists(atPath: momURL.path) {
                return loadModel(at: momURL, remapClassNames: remapClassNames)
            }
        }
        return loadModel(at: momdURL, remapClassNames: remapClassNames)
    }

    private func loadModelVersion(named name: String, remapClassNames: Bool) -> NSManagedObjectModel? {
        guard let momdURL = Bundle.main.url(forResource: "macaiDataModel", withExtension: "momd") else {
            return nil
        }
        let modelURL = momdURL.appendingPathComponent("\(name).mom")
        guard FileManager.default.fileExists(atPath: modelURL.path) else { return nil }
        return loadModel(at: modelURL, remapClassNames: remapClassNames)
    }

    private func loadModel(at url: URL, remapClassNames: Bool) -> NSManagedObjectModel? {
        guard let model = NSManagedObjectModel(contentsOf: url) else { return nil }
        guard remapClassNames else { return model }
        for entity in model.entities {
            entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        }
        return model
    }
}

import XCTest
@testable import iMessageMax

final class AppleScriptStagingTests: XCTestCase {
    private var createdPaths: [URL] = []

    override func tearDown() {
        for url in createdPaths {
            try? FileManager.default.removeItem(at: url)
        }
        createdPaths.removeAll()
        super.tearDown()
    }

    func testRemoveStagedDirectoryRefusesPathsOutsideRoot() throws {
        let outsideDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xctest-imessage-max-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDirectory, withIntermediateDirectories: true)
        createdPaths.append(outsideDirectory)

        let outsideFile = outsideDirectory.appendingPathComponent("precious.txt")
        try "do not delete".write(to: outsideFile, atomically: true, encoding: .utf8)

        let forged = OutgoingFileStager.StagedFile(fileURL: outsideFile, trackingName: "precious.txt")

        try makeStager().remove(forged)

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: outsideDirectory.path),
            "The staging-root guard must refuse to delete a directory outside the staging root"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: outsideFile.path),
            "The file outside the staging root must survive as well"
        )
    }

    func testSweepRemovesDirectoriesOlderThanCutoff() throws {
        let stager = try makeStager()
        let testDir = stager.root.appendingPathComponent(
            "xctest-\(UUID().uuidString)",
            isDirectory: true
        )
        createdPaths.append(testDir)

        try FileManager.default.createDirectory(at: testDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-2 * 60 * 60)],
            ofItemAtPath: testDir.path
        )

        stager.sweepExpired()

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: testDir.path),
            "A staging subdirectory older than the 1-hour cutoff must be removed"
        )
    }

    func testFailedStatusQueryRemovesTheStagedCopy() async throws {
        struct StatusQueryFailure: Error {}
        let errors: [any Error] = [SendError.failed("status probe failed"), StatusQueryFailure()]
        for error in errors {
            // /private form: the stager refuses a root behind the /var symlink.
            let tmp = try XCTUnwrap(SecurePath.absoluteLexicalPath(FileManager.default.temporaryDirectory.path))
            let scratch = URL(fileURLWithPath: tmp, isDirectory: true)
                .appendingPathComponent("xctest-transfer-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            createdPaths.append(scratch)
            let source = scratch.appendingPathComponent("source.txt")
            try Data("payload".utf8).write(to: source)
            let stager = OutgoingFileStager(root: scratch.appendingPathComponent("staging", isDirectory: true))
            let opened = try stager.openSource(source.path)
            let staged = try stager.stage(opened)
            opened.close()
            XCTAssertTrue(FileManager.default.fileExists(atPath: staged.fileURL.path))

            let result = TransferMonitor.waitForCompletion(
                of: staged, transferIds: ["transfer-1"], until: Date().addingTimeInterval(5), stager: stager,
                statusQuery: { _ in throw error },
                removalDelay: .zero
            )

            guard case .failure(let failure) = result else { return XCTFail("expected failure for \(error)") }
            XCTAssertEqual(failure.disposition, .mayHaveCompleted)
            let removed = await waitForRemoval(of: staged.fileURL.deletingLastPathComponent())
            XCTAssertTrue(removed, "staged copy should be removed after \(error)")
        }
    }

    private func waitForRemoval(of directory: URL) async -> Bool {
        for _ in 0..<100 {
            if !FileManager.default.fileExists(atPath: directory.path) { return true }
            await AsyncTimeout.sleep(.milliseconds(20))
        }
        return false
    }
}

extension XCTestCase {
    /// A stager with a root of its own in the temporary folder, removed
    /// after the test.
    func makeStager() throws -> OutgoingFileStager {
        // The stager refuses a root behind a symlink, and /var is one.
        let tmp = try XCTUnwrap(SecurePath.absoluteLexicalPath(FileManager.default.temporaryDirectory.path))
        let root = URL(fileURLWithPath: tmp, isDirectory: true)
            .appendingPathComponent("xctest-imessage-max-staging-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return OutgoingFileStager(root: root)
    }
}

import Foundation
import MCP
import XCTest
@testable import iMessageMax

/// Only a synthetic tool is reachable by the external runner. The listener,
/// session manager, dispatcher and both protocol implementations are real.
final class ConformanceTests: XCTestCase {
    func testDatedRevisions() async throws {
        guard let runner = ProcessInfo.processInfo.environment["IMAX_CONFORMANCE"] else { throw XCTSkip("Opt-in integration run") }
        let root = try findRepoRoot()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false,
                                              attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = temp.appendingPathComponent("fixture")
        try Data(testAccessToken.encoded.utf8).write(to: fixture)
        let port = try freeLoopbackPort()
        let catalog = ToolCatalog([ToolDefinition(name: "test_simple_text", description: "Test text",
            inputSchema: InputSchema.object(properties: [:])) { _ in [.plainText("This is a simple text response.")] }])
        let transport = makeTestTransport(catalog: catalog, port: port)
        try await transport.connect(gracefulShutdownSignals: [])
        do {
            for revision in ["2025-11-25", "2026-07-28"] {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: runner)
                process.currentDirectoryURL = temp
                process.environment = [
                    "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                    "HOME": temp.path,
                    "IMESSAGE_MAX_TOKEN_FILE": fixture.path,
                    "NODE_OPTIONS": "--import=" + root.appendingPathComponent("scripts/conformance-auth.mjs").absoluteString
                ]
                process.arguments = ["server", "--url", "http://127.0.0.1:\(port)", "--spec-version", revision,
                                     "--timeout", "10000"]
                let baseline = root.appendingPathComponent("docs/conformance-\(revision).yml")
                process.arguments! += ["--expected-failures", baseline.path]
                print("Checking MCP \(revision)")
                try process.run()
                process.waitUntilExit()
                XCTAssertEqual(process.terminationStatus, 0, revision)
            }
        } catch {
            await transport.shutdown()
            throw error
        }
        await transport.shutdown()
    }
}

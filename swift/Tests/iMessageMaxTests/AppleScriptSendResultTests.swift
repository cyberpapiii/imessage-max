import IMessageMaxContract
import XCTest
@testable import iMessageMax

final class AppleScriptSendResultTests: XCTestCase {
    private let missing = SendError.chatNotFound("iMessage;-;x")

    private func interpret(_ stdout: String, stderr: String = "", status: Int32 = 0) -> Result<Void, SendFailure> {
        SendScript.interpretResult(
            stdout: stdout, stderr: stderr, terminationStatus: status, sentFileName: "", missingTargetError: missing
        )
    }

    func testOkCompletedIsSuccess() {
        guard case .success = interpret("IMESSAGE_MAX_RESULT\tok\tcompleted\t0\t\n") else {
            return XCTFail("expected success")
        }
    }

    func testPreDispatchFailureIsNotStartedAndKeepsTypedError() {
        let result = interpret("IMESSAGE_MAX_RESULT\tfailure\tnot_started\t-1728\tCan’t get chat id \"iMessage;-;x\".\n")
        guard case .failure(let failure) = result else { return XCTFail("expected failure") }
        XCTAssertEqual(failure.disposition, .notStarted)
        XCTAssertTrue(failure.disposition.retrySafe)
        XCTAssertEqual(failure.error.localizedDescription, missing.localizedDescription)
    }

    func testPostDispatchFailureIsMayHaveCompleted() {
        let result = interpret("IMESSAGE_MAX_RESULT\tfailure\tmay_have_completed\t-1712\tMessages got an error: AppleEvent timed out.\n")
        guard case .failure(let failure) = result else { return XCTFail("expected failure") }
        XCTAssertEqual(failure.disposition, .mayHaveCompleted)
        XCTAssertFalse(failure.disposition.retrySafe)
        XCTAssertTrue(failure.error.localizedDescription.contains("AppleEvent timed out"))
    }

    func testErrorMessageContainingTabsIsPreserved() {
        let result = interpret("IMESSAGE_MAX_RESULT\tfailure\tnot_started\t-2700\tline one\twith tab\n")
        guard case .failure(let failure) = result else { return XCTFail("expected failure") }
        XCTAssertTrue(failure.error.localizedDescription.contains("with tab"), "message after the 4th tab must survive the split")
    }

    func testMarkerIsFoundOnLastLineAfterNoise() {
        let result = interpret("some warning\nIMESSAGE_MAX_RESULT\tok\tcompleted\t0\t\n")
        guard case .success = result else { return XCTFail("expected success") }
    }

    func testNonzeroExitWithoutMarkerIsMayHaveCompletedAndClassifiesStderr() {
        let result = interpret("", stderr: "execution error: Messages got an error: Connection is invalid. (-609)", status: 1)
        guard case .failure(let failure) = result else { return XCTFail("expected failure") }
        XCTAssertEqual(failure.disposition, .mayHaveCompleted)
        XCTAssertEqual(failure.error.localizedDescription, SendError.messagesAppUnavailable.localizedDescription)
    }

    func testZeroExitWithoutMarkerIsMayHaveCompleted() {
        let result = interpret("", stderr: "", status: 0)
        guard case .failure(let failure) = result else { return XCTFail("expected failure") }
        XCTAssertEqual(failure.disposition, .mayHaveCompleted)
        XCTAssertEqual(failure.error.localizedDescription, "Send failed: Messages returned no structured send result")
    }

    /// Runs each send script with its Messages parts replaced, so nothing
    /// reaches Messages: finding the target and sending either work or fail
    /// as told. The send's error message carries what would have been sent.
    func testScriptReportsWhetherTheSendHadBegun() throws {
        for (target, lookup) in [
            (SendScript.TargetKind.participant, "set targetBuddy to participant recipientId of targetService"),
            (.chat, "set targetChat to chat id chatGuid"),
        ] {
            for payload in [SendScript.PayloadKind.text, .file] {
                let label = "\(target) \(payload)"
                let source = SendScript.source(target, payload)

                let found = try runWithoutMessages(source, lookup: lookup, lookupFails: false, sendFails: false)
                XCTAssertEqual(found.prefix(3), [SendScript.resultMarker, "ok", "completed"], label)

                let noTarget = try runWithoutMessages(source, lookup: lookup, lookupFails: true, sendFails: false)
                XCTAssertEqual(noTarget, [SendScript.resultMarker, "failure", "not_started", "-1728", "no target"], label)

                let interrupted = try runWithoutMessages(source, lookup: lookup, lookupFails: false, sendFails: true)
                XCTAssertEqual(
                    interrupted.prefix(4), [SendScript.resultMarker, "failure", "may_have_completed", "-1712"], label)
                let message = try XCTUnwrap(interrupted.last)
                XCTAssertTrue(message.contains("payload.txt") && message.hasSuffix(" to the-target"), "\(label): \(message)")
            }
        }
    }

    private func runWithoutMessages(
        _ source: String, lookup: String, lookupFails: Bool, sendFails: Bool
    ) throws -> [String] {
        var lines = source.components(separatedBy: "\n")
        func index(_ matches: (String) -> Bool) throws -> Int {
            try XCTUnwrap(lines.firstIndex { matches($0.trimmingCharacters(in: .whitespaces)) }, source)
        }
        let sendIndex = try index { $0.hasPrefix("send ") }
        let words = lines[sendIndex].split(separator: " ").map(String.init)
        XCTAssertEqual(words.count, 4, lines[sendIndex])
        lines[sendIndex] = sendFails ? "error ((\(words[1]) as text) & \" to \" & \(words[3])) number -1712" : ""

        let tellIndex = try index { $0 == "tell application \"Messages\"" }
        let lookupIndex = try index { $0 == lookup }
        let targetVariable = lookup.split(separator: " ")[1]
        // The lines between choose the account, which IMessageAccountTests covers.
        lines.replaceSubrange(tellIndex...lookupIndex, with: [
            "tell me", lookupFails ? "error \"no target\" number -1728" : "set \(targetVariable) to item 1 of argv",
        ])

        let script = lines.joined(separator: "\n")
        guard !script.contains("tell application") else {
            XCTFail("the script would still reach an application:\n\(script)")
            return []
        }
        let output = try Osascript.run(script, arguments: ["the-target", "/tmp/payload.txt"]).get()
        XCTAssertEqual(output.terminationStatus, 0, output.stderr)
        return output.stdout.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
    }

    // MARK: Classified by error number, not by English text

    private func failure(_ errno: String, _ message: String, file: String = "") -> SendFailure? {
        let result = SendScript.interpretResult(
            stdout: "IMESSAGE_MAX_RESULT\tfailure\tnot_started\t\(errno)\t\(message)\n",
            stderr: "", terminationStatus: 0, sentFileName: file, missingTargetError: missing)
        guard case .failure(let failure) = result else { return nil }
        return failure
    }

    func testLocalizedPermissionRefusalsClassifyByNumber() throws {
        for (errno, message, expected) in [
            ("-1743", "Nicht berechtigt, Apple-Events an „Nachrichten“ zu senden.", PermissionStatus.denied),
            ("-1743", "Non autorisé à envoyer des événements Apple à Messages.", .denied),
            ("-1744", "「メッセージ」にApple Eventを送信するにはユーザの同意が必要です。", .notDetermined),
        ] {
            let error = try XCTUnwrap(failure(errno, message)).error
            guard case .automationPermissionRequired(let status) = error else { return XCTFail("\(errno) \(message): \(error)") }
            XCTAssertEqual(status, expected, message)
        }
    }

    func testLocalizedMissingTargetsClassifyByNumber() throws {
        for (errno, message) in [
            ("-1728", "„Nachrichten“ hat einen Fehler erhalten: „chat id \"iMessage;-;x\"“ kann nicht gelesen werden."),
            ("-1728", "Messages a renvoyé une erreur : Impossible d’obtenir chat id \"iMessage;-;x\"."),
            ("-1700", "Impossible de convertir \"x\" en type participant."),
        ] {
            let error = try XCTUnwrap(failure(errno, message)).error
            XCTAssertEqual(error.localizedDescription, missing.localizedDescription, message)
        }
    }

    func testLocalizedUnavailableAndFileErrorsClassifyByNumber() throws {
        let unavailable = try XCTUnwrap(failure("-600", "アプリケーションは起動していません。")).error
        XCTAssertEqual(unavailable.localizedDescription, SendError.messagesAppUnavailable.localizedDescription)
        let invalid = try XCTUnwrap(failure("-609", "Verbindung ungültig.")).error
        XCTAssertEqual(invalid.localizedDescription, SendError.messagesAppUnavailable.localizedDescription)
        let file = try XCTUnwrap(failure("-43", "Datei photo.png wurde nicht gefunden.", file: "photo.png")).error
        XCTAssertEqual(file.localizedDescription, SendError.fileNotFound("photo.png").localizedDescription)
    }

    /// A POSIX EPERM reads "Operation not permitted". It is not an
    /// Automation refusal and must not be remembered as one.
    func testOperationNotPermittedIsNotAnAutomationRefusal() throws {
        let error = try XCTUnwrap(failure("1", "Operation not permitted")).error
        if case .automationPermissionRequired = error { XCTFail("EPERM classified as Automation denied") }
        XCTAssertTrue(error.localizedDescription.contains("Operation not permitted"), error.localizedDescription)
    }

    func testMissingObjectNamingTheFileIsNotAMissingTarget() throws {
        let error = try XCTUnwrap(failure("-1728", "Impossible d’obtenir file \"photo.png\".", file: "photo.png")).error
        XCTAssertNotEqual(error.localizedDescription, missing.localizedDescription)
    }

    func testStderrWithoutMarkerClassifiesByTrailingNumber() {
        let error = SendScript.classifyStderr(
            "12:40: execution error: Nicht berechtigt, Apple-Events an „Nachrichten“ zu senden. (-1743)",
            sentFileName: "", missingTargetError: missing)
        guard case .automationPermissionRequired = error else { return XCTFail("got \(error)") }
        XCTAssertEqual(SendScript.trailingErrorNumber("execution error: x (-609)\nmore"), -609)
        XCTAssertNil(SendScript.trailingErrorNumber("no number here"))
        XCTAssertNil(SendScript.trailingErrorNumber("a note (see above)"))
    }

    func testUnknownPhaseIsMayHaveCompleted() {
        let result = interpret("IMESSAGE_MAX_RESULT\tfailure\tsomething_else\t0\tx\n")
        guard case .failure(let failure) = result else { return XCTFail("expected failure") }
        XCTAssertEqual(failure.disposition, .mayHaveCompleted)
    }
}

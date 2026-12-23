import Foundation

/// The one way to run an AppleScript that tells Messages something. Each run
/// goes through the osascript gate, its failure is classified, and what it
/// shows about Automation access is remembered, whichever script it was.
struct MessagesScripts: Sendable {
    let memory: AutomationMemory
    let launch: MessagesAccess.Launch
    let execute: ScriptExecutor

    /// Starts Messages hidden. A script would start it with its window.
    @discardableResult
    func startMessages(for reason: String) -> Bool {
        launch(reason)
    }

    /// Runs a script that only reads, and returns what it printed. The caller
    /// starts Messages first.
    func query(_ script: String, _ arguments: [String] = []) -> Result<String, SendError> {
        let result = execute(script, arguments).flatMap { output -> Result<String, SendError> in
            let printed = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard output.terminationStatus != 0 else { return .success(printed) }
            return .failure(SendScript.classifyQueryFailure(printed.isEmpty ? output.stderr : printed))
        }
        remember(result)
        return result
    }

    /// Runs a script that sends.
    func dispatch(
        _ script: String, _ arguments: [String],
        sentFileName: String, missingTargetError: SendError
    ) -> Result<Void, SendFailure> {
        let result: Result<Void, SendFailure>
        switch execute(script, arguments) {
        case .failure(.timeout):
            result = .failure(SendFailure(.timeout, disposition: .mayHaveCompleted))
        case .failure(let error):
            result = .failure(SendFailure(error, disposition: .notStarted))
        case .success(let output):
            result = SendScript.interpretResult(
                stdout: output.stdout,
                stderr: output.stderr,
                terminationStatus: output.terminationStatus,
                sentFileName: sentFileName,
                missingTargetError: missingTargetError
            )
        }
        remember(result.mapError(\.error))
        return result
    }

    /// A script Messages ran proves access, and a refused one says why.
    private func remember<T>(_ result: Result<T, SendError>) {
        switch result {
        case .success: memory.remember(.authorized)
        case .failure(.automationPermissionRequired(let status)): memory.remember(status)
        case .failure: break
        }
    }
}

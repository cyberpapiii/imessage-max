import Foundation

/// Bound expensive work independently so a media backlog cannot delay inbox or send calls.
actor WorkGate {
    static let searches = WorkGate(4)
    static let attachments = WorkGate(2)
    static let history = WorkGate(12)

    static func forTool(_ name: String) -> WorkGate? {
        switch name {
        case "search": searches
        case "get_attachment": attachments
        case "get_messages", "get_context", "get_changes": history
        default: nil
        }
    }

    private var free: Int
    private var waiting: [(UUID, CheckedContinuation<Void, any Error>)] = []
    var queued: Int { waiting.count }

    init(_ slots: Int) { free = slots }

    func run<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if free > 0 {
            free -= 1
        } else {
            guard waiting.count < 64 else {
                throw ToolFailure("busy", "Read queue full. Try again later.")
            }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    waiting.append((id, continuation))
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }
        defer {
            if waiting.isEmpty { free += 1 }
            else { waiting.removeFirst().1.resume() }
        }
        try Task.checkCancellation()
        return try await body()
    }

    private func cancel(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.0 == id }) {
            waiting.remove(at: index).1.resume(throwing: CancellationError())
        }
    }
}

import Darwin
import Foundation

/// Share work only while the same validated file and rendering request are in flight.
actor MediaFlights {
    struct Key: Hashable {
        private let path: String
        private let id: Int
        private let device: dev_t
        private let inode: ino_t
        private let size: off_t
        private let modified: Int
        private let nanos: Int
        private let variant: ImageVariant
        private let offset: Int
        private let length: Int
        private let type: AttachmentType
        private let uti: String?

        init?(_ file: AttachmentFile, _ variant: ImageVariant, _ text: TextRequest) {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            path = file.path
            id = file.rowId
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            self.variant = variant
            offset = text.offset
            length = text.maxChars
            type = file.type
            uti = file.uti
        }
    }

    private struct Flight {
        let task: Task<TypedAttachmentContent, Error>
        var waiters: Set<UUID>
    }
    private var flights: [Key: Flight] = [:]
    var waiters: Int { flights.values.reduce(0) { $0 + $1.waiters.count } }

    func render(_ key: Key, operation: @escaping @Sendable () async throws -> TypedAttachmentContent) async throws -> TypedAttachmentContent {
        try Task.checkCancellation()
        let id = UUID()
        let task: Task<TypedAttachmentContent, Error>
        if let existing = flights[key] {
            task = existing.task
            flights[key]?.waiters.insert(id)
        } else {
            // A shared decoder must not inherit the first caller's SQLite cancellation scope.
            task = Task.detached(priority: Task.currentPriority, operation: operation)
            flights[key] = Flight(task: task, waiters: [id])
        }
        defer { leave(key, id) }
        return try await withTaskCancellationHandler {
            let result = await task.result
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            Task { await self.leave(key, id) }
        }
    }

    private func leave(_ key: Key, _ id: UUID) {
        guard flights[key]?.waiters.remove(id) != nil else { return }
        if flights[key]?.waiters.isEmpty == true {
            flights.removeValue(forKey: key)?.task.cancel()
        }
    }
}

import Darwin
import Foundation

/// All clients of a helper share one namespace. A marker contains no payload,
/// recipient or result. Never remove it on failure: delivery can be uncertain.
actor SendReservations {
    private let directory: URL
    private let capacity: Int
    private var nextSweep = ContinuousClock.now
    private var count = 0

    init(folder: URL, capacity: Int = 4096) {
        directory = folder.appendingPathComponent("send-reservations", isDirectory: true)
        self.capacity = capacity
    }

    enum Claim: Equatable { case reserved, duplicate, unavailable }

    func claim(_ key: UUID) -> Claim {
        let path = directory.path
        guard mkdir(path, 0o700) == 0 || errno == EEXIST else { return .unavailable }
        let fd = open(path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return .unavailable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            return .unavailable
        }

        // Sweep and reserve under one directory lock, including when two
        // helpers briefly share a folder during a restart.
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return .unavailable }
        if ContinuousClock.now >= nextSweep {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return .unavailable }
            let cutoff = time(nil) - 86_400
            count = 0
            for name in names where UUID(uuidString: name) != nil {
                var entry = stat()
                if fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                   entry.st_mode & S_IFMT == S_IFREG, entry.st_size == 0,
                   entry.st_mtimespec.tv_sec < cutoff, unlinkat(fd, name, 0) == 0 { continue }
                count += 1
            }
            nextSweep = .now + .seconds(300)
        }
        guard count < capacity else { return .unavailable }
        let marker = openat(fd, key.uuidString, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard marker >= 0 else { return errno == EEXIST ? .duplicate : .unavailable }
        count += 1
        defer { close(marker) }
        guard fsync(marker) == 0, fsync(fd) == 0 else { return .unavailable }
        return .reserved
    }
}

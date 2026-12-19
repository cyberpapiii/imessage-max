import Darwin

struct DatabaseFileIdentity: Equatable {
    let device: UInt64
    let inode: UInt64

    init?(path: String) {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        self.device = UInt64(bitPattern: Int64(st.st_dev))
        self.inode = UInt64(st.st_ino)
    }
}

import Foundation

/// Changing a few bytes of a photo (#126). Under the photo's name there is always a whole photo: the one it was or the new one.
extension FileOperations {
    /// Tests: asked before each step of `rewrite`, on its thread; the step fails with the error it gives, if any (a full disk).
    nonisolated(unsafe) static var beforeRewriting: ((_ step: String) -> Int32?)?

    private struct SystemError: Error {
        let code: Int32
    }

    static var changed: JPEGOrientation.Refusal { JPEGOrientation.Refusal(reason: "it changed meanwhile: try again") }

    /// Put `edits` into the file at `url` (a link's own file), and date it now, or as `date` is. `edits` makes them from the open
    /// file, or throws when it is not the one meant. `takesBack`: an undo, to those who read why it failed.
    ///
    /// In place when none of them moves a byte: the file keeps its inode, and so its Finder tags, its other names (hard links)
    /// and what apps know it by; its permissions; and the date it was made. A failure on the way puts the old bytes back, and so
    /// does an app that put another file under the photo's name meanwhile. (An orientation is one byte that changes, and one more
    /// in XMP: a crash leaves each as it was or as it is to be.)
    ///
    /// Else a new file with all of that but the inode takes its place in one step, once it is on the disk, and if what it
    /// replaces is still the file that was read. Any failure before, a full disk say, leaves the original as it is and nothing
    /// else; so does a crash, but for a hidden file beside it.
    static func rewrite(_ url: URL, date: Stamp? = nil, takesBack: Bool = false,
                        _ edits: (_ file: Int32, _ now: Stamp) throws -> [ByteEdit]) throws -> (was: Stamp, now: Stamp) {
        let item = try requireItem(url)
        do {
            let file = open(item.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
            try check(file >= 0)
            defer { close(file) }
            let was = try status(file)
            guard was.st_mode & S_IFMT == S_IFREG else { throw SystemError(code: EFTYPE) }
            let edits = try edits(file, Stamp(was))
            guard edits.allSatisfy({ read(file, count: $0.old.count, at: $0.offset) == $0.old }) else { throw changed }
            let isInPlace = edits.allSatisfy { $0.old.count == $0.new.count }
            let now = try isInPlace ? overwrite(file, at: item.path, was, edits, date) : replace(file, was, edits, date)
            return (Stamp(was), Stamp(now))
        } catch let error as SystemError {
            let isLocked = error.code == EPERM && isLocked(url.resolvingSymlinksInPath().path)
            throw cannotTurn(url, isLocked ? "it is locked" : String(cString: strerror(error.code)), takesBack)
        } catch let refusal as JPEGOrientation.Refusal {
            throw cannotTurn(url, refusal.reason, takesBack)
        }
    }

    private static func overwrite(_ file: Int32, at path: String, _ was: stat, _ edits: [ByteEdit], _ date: Stamp?) throws -> stat {
        do {
            for edit in edits { try step("write") { write(edit.new, to: file, at: edit.offset) } }
            setDates(of: file, was, date)
            try step("sync") { sync(file) }
            // Most apps save by putting a new file under the name: the photo is that one then, and this file has no name.
            var there = stat()
            guard stat(path, &there) == 0, there.st_dev == was.st_dev, there.st_ino == was.st_ino else { throw changed }
            return try status(file)
        } catch {
            for edit in edits { _ = write(edit.old, to: file, at: edit.offset) }
            setDates(of: file, was, Stamp(was))
            _ = sync(file)
            throw error
        }
    }

    private static func replace(_ file: Int32, _ was: stat, _ edits: [ByteEdit], _ date: Stamp?) throws -> stat {
        guard was.st_nlink == 1 else {
            throw JPEGOrientation.Refusal(reason: "the file has another name too (a hard link), which would keep the old one")
        }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        try check(fcntl(file, F_GETPATH, &buffer) == 0)
        let path = String(cString: buffer)
        let hidden = (path as NSString).deletingLastPathComponent + "/.peekaboo-\(UUID().uuidString).tmp"
        let new = open(hidden, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        try check(new >= 0)
        var isPlaced = false
        defer {
            if !isPlaced, unlink(hidden) != 0 {
                setRules(of: new, as: nil)  // one may forbid to delete it
                unlink(hidden)
            }
            close(new)
        }
        setRules(of: new, as: nil)  // its folder's may let others read it
        guard let start = read(file, count: edits.end, at: 0).flatMap(edits.applied) else { throw SystemError(code: EIO) }
        try step("write") { write(start, to: new, at: 0) }
        var done = edits.end, size = Int(was.st_size)
        while done < size {
            guard let bytes = read(file, count: min(size - done, 1 << 20), at: done), !bytes.isEmpty else {
                throw SystemError(code: EIO)
            }
            try step("write") { write(bytes, to: new, at: done + edits.growth) }
            done += bytes.count
        }
        // `fcopyfile` leaves out the rules a file has from its folder, or had from one before, and notes on a download when it was
        // copied. The rules last: one may forbid the rest.
        try step("metadata") { fcopyfile(file, new, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_XATTR)) == 0 }
        let download = "com.apple.quarantine"
        if let note = attribute(download, of: file) { fsetxattr(new, download, note, note.count, 0, 0) }
        setDates(of: new, was, date)
        setRules(of: new, as: file)
        try step("sync") { sync(new) }
        let made = try status(new)
        size = Int(made.st_size)
        guard size == done + edits.growth, made.st_uid == was.st_uid, made.st_gid == was.st_gid, made.st_mode == was.st_mode,
              rules(of: new) == rules(of: file) else {
            throw JPEGOrientation.Refusal(reason: "its owner and permissions cannot be kept")
        }
        // Another app may have saved, moved or tagged it meanwhile.
        try step("check") { true }
        guard Snapshot(path) == Snapshot(was) else { throw changed }
        try step("rename") { Darwin.rename(hidden, path) == 0 }
        isPlaced = true
        return try status(new)
    }

    private static func cannotTurn(_ url: URL, _ reason: String, _ takesBack: Bool) -> Failure {
        Failure("Cannot \(takesBack ? "take back" : "save") the rotation of \(url.lastPathComponent): \(reason)")
    }

    // MARK: Steps

    private static func check(_ isDone: Bool) throws {
        guard isDone else { throw SystemError(code: errno) }
    }

    private static func step(_ name: String, _ body: () -> Bool) throws {
        if let code = beforeRewriting?(name) { throw SystemError(code: code) }
        try check(body())
    }

    private static func status(_ file: Int32) throws -> stat {
        var st = stat()
        try check(fstat(file, &st) == 0)
        return st
    }

    /// The bytes of `file` from `offset` on, `count` or as many as there are; nil when it cannot be read.
    static func read(_ file: Int32, count: Int, at offset: Int) -> [UInt8]? {
        var isRead = true
        let bytes = [UInt8](unsafeUninitializedCapacity: count) { buffer, done in
            while done < count {
                let more = pread(file, buffer.baseAddress! + done, count - done, off_t(offset + done))
                if more < 0, errno == EINTR { continue }
                isRead = more >= 0
                guard more > 0 else { return }
                done += more
            }
        }
        return isRead ? bytes : nil
    }

    /// Every one of `bytes` to `file`, from `offset` on; false, with the reason in `errno`, when not all of them fit.
    static func write(_ bytes: some ContiguousBytes, to file: Int32, at offset: Int) -> Bool {
        bytes.withUnsafeBytes { buffer in
            var done = 0
            while done < buffer.count {
                let more = pwrite(file, buffer.baseAddress! + done, buffer.count - done, off_t(offset + done))
                if more < 0, errno == EINTR { continue }
                guard more > 0 else { return false }
                done += more
            }
            return true
        }
    }

    /// To the disk itself, not only to its cache, where it can say so (a share cannot).
    private static func sync(_ file: Int32) -> Bool { fcntl(file, F_FULLFSYNC) != -1 || fsync(file) == 0 }

    /// The access rules of `file` are those of `other`, and none without one.
    private static func setRules(of file: Int32, as other: Int32?) {
        guard let rules = other.flatMap({ acl_get_fd_np($0, ACL_TYPE_EXTENDED) }) ?? acl_init(0) else { return }
        acl_set_fd_np(file, rules, ACL_TYPE_EXTENDED)
        acl_free(UnsafeMutableRawPointer(rules))
    }

    /// The access rules of `file`, as bytes to compare; none where it has none, or its volume knows none.
    private static func rules(of file: Int32) -> [UInt8] {
        guard let rules = acl_get_fd_np(file, ACL_TYPE_EXTENDED) else { return [] }
        defer { acl_free(UnsafeMutableRawPointer(rules)) }
        var bytes = [UInt8](repeating: 0, count: max(acl_size(rules), 0))
        return Array(bytes.prefix(max(acl_copy_ext(&bytes, rules, bytes.count), 0)))
    }

    private static func attribute(_ name: String, of file: Int32) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: 1024)
        let count = fgetxattr(file, name, &bytes, bytes.count, 0, 0)
        return count < 0 ? nil : Array(bytes.prefix(count))
    }

    /// The date it was made is the one it had. It was changed at `date`, else now, and later than the version before: a card keeps
    /// its dates to a second or two, and one of a photo turned again in that time would look like another to all who go by them.
    /// Where a volume takes no date, the file has the one of the write.
    private static func setDates(of file: Int32, _ was: stat, _ date: Stamp?) {
        func set(_ modified: timespec) {
            var request = attrlist()
            request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
            request.commonattr = attrgroup_t(ATTR_CMN_CRTIME) | attrgroup_t(ATTR_CMN_MODTIME)
            var dates = (was.st_birthtimespec, modified)
            _ = fsetattrlist(file, &request, &dates, MemoryLayout.size(ofValue: dates), 0)
        }
        if let date { return set(timespec(tv_sec: date.seconds, tv_nsec: date.nanoseconds)) }
        var now = timespec()
        clock_gettime(CLOCK_REALTIME, &now)
        set(now)
        let before = was.st_mtimespec
        // (Not after a camera's date that is far ahead.)
        if let after = try? status(file).st_mtimespec, (after.tv_sec, after.tv_nsec) <= (before.tv_sec, before.tv_nsec),
           before.tv_sec - now.tv_sec < 60 {
            set(timespec(tv_sec: before.tv_sec + 2, tv_nsec: before.tv_nsec))
        }
    }
}

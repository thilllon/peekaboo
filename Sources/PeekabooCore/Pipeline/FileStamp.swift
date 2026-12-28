import Darwin
import Foundation

/// Size, content modification time and file ID of a file as `stat` reports them: what the folder listing records, what
/// every write changes, and which file it is: a rename (#125) can give a name to another one of the same size and date.
/// Decodes are checked against the file on disk with it rather than against the listing, which goes stale while a file is
/// written in place (that raises no event on the directory), and so is what the viewer shows against the file listed now.
/// Numbers, compared as such: the viewer does so several times a navigation, where a string made at each call cost more (#147).
public struct FileStamp: Equatable, Sendable {
    let size: Int64
    /// Seconds since 1970, like `ImageFile.modified`.
    let modified: Double
    /// Its inode; 0 where a listing does not tell, which equals any.
    let fileID: UInt64

    init(size: Int64, modified: Double, fileID: UInt64) {
        self.size = size
        self.modified = modified
        self.fileID = fileID
    }

    public static func == (a: FileStamp, b: FileStamp) -> Bool {
        a.size == b.size && a.modified == b.modified && (a.fileID == b.fileID || a.fileID == 0 || b.fileID == 0)
    }

    /// The stamp the listing recorded; nil when it did not stat the file (opened before its folder was listed).
    public init?(_ file: ImageFile) {
        guard file.byteSize != 0 || file.modified != 0 else { return nil }
        self.init(size: file.byteSize, modified: file.modified, fileID: file.fileID)
    }

    /// The version of the file that `stamp` is of.
    init(_ stamp: FileOperations.Stamp) {
        self.init(size: stamp.size, modified: FolderScanner.seconds(timespec(tv_sec: stamp.seconds, tv_nsec: stamp.nanoseconds)),
                  fileID: stamp.inode)
    }

    /// `stat` the file (~2 µs; follows symbolic links, like the listing). Nil when it cannot be stat'ed.
    static func read(_ url: URL) -> FileStamp? {
        var st = stat()
        let found = url.withUnsafeFileSystemRepresentation { path in path.map { stat($0, &st) == 0 } ?? false }
        guard found else { return nil }
        return FileStamp(size: Int64(st.st_size), modified: FolderScanner.seconds(st.st_mtimespec),
                         fileID: UInt64(st.st_ino))
    }

    /// Written within the last `seconds` by the wall clock `now`. A modification time more than 2 s ahead of the
    /// clock was not written here just now (a camera's clock, a copy that kept its times): it counts as old.
    func written(within seconds: Double, now: Double) -> Bool {
        let age = now - modified
        return age > -2 && age < seconds
    }
}

extension ImageFile {
    /// The same file as seen on disk: its size, its modification time and which file it is (one opened before its folder is
    /// listed does not know, and an app may save a new file in its place).
    public func restamped(_ stamp: FileStamp) -> ImageFile {
        ImageFile(url: url, name: name, byteSize: stamp.size, modified: stamp.modified, fileID: stamp.fileID,
                  companions: companions)
    }
}

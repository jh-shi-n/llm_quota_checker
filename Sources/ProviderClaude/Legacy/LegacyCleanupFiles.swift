import Darwin
import Foundation

/// Keep every lookup relative to the directories selected at confirmation.
final class LegacyCleanupFiles {
    struct File: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let modified: Int64
        let data: Data
    }

    let home: Int32
    let folder: Int32
    static let directory = ".codex-quota-checker"
    static let settings = "settings.json"
    static let settingsLimit = 1_048_576
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let readFlags = O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC

    init?(_ url: URL) {
        let root = open(url.path, Self.directoryFlags)
        guard root >= 0 else { return nil }
        let folder = openat(root, Self.directory, Self.directoryFlags)
        guard folder >= 0 else { close(root); return nil }
        self.home = root
        self.folder = folder
    }

    deinit {
        close(folder)
        close(home)
    }

    func source(_ name: String) -> Int32 { name == Self.settings ? home : folder }

    func isMissing(_ name: String) -> Bool {
        var info = stat()
        return fstatat(source(name), name, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
    }

    func read(_ name: String, in directory: Int32? = nil) -> File? {
        let fd = openat(directory ?? source(name), name, Self.readFlags)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        let limit = name == Self.settings ? Self.settingsLimit : 65_536
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_size <= limit,
              let bytes = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: limit + 1),
              bytes.count == info.st_size else { return nil }
        return File(device: info.st_dev, inode: info.st_ino, mode: info.st_mode,
                    modified: Int64(info.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(info.st_mtimespec.tv_nsec), data: bytes)
    }

    /// The old capture process also takes an exclusive advisory lock. Never create or unlink its lock.
    func withLock<T>(_ body: () throws -> T) throws -> T {
        guard flock(folder, LOCK_EX | LOCK_NB) == 0 else { throw ClaudeQuotaError.settingsChanged }
        defer { flock(folder, LOCK_UN) }
        let fd = openat(folder, "capture.lock", Self.readFlags)
        if fd < 0 {
            guard errno == ENOENT else { throw ClaudeQuotaError.settingsChanged }
            return try body()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ClaudeQuotaError.settingsChanged }
        return try body()
    }

    /// A single swap commits both settings changes. Every moved original remains in a private backup.
    func commit(backup: String, originals: [String: File], replacement: Data?,
                write: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) },
                beforeRollback: () throws -> Void, beforeMove: (String) throws -> Void) throws {
        guard mkdirat(folder, backup, 0o700) == 0 else { throw ClaudeQuotaError.settingsChanged }
        let destination = openat(folder, backup, Self.directoryFlags)
        guard destination >= 0 else {
            _ = unlinkat(folder, backup, AT_REMOVEDIR)
            throw ClaudeQuotaError.settingsChanged
        }
        defer { close(destination) }
        let settings = Self.settings
        var staged: File?
        var committed = false
        defer {
            if !committed {
                if let staged, read(settings, in: destination) == staged {
                    _ = unlinkat(destination, settings, 0)
                }
                // Fails safely if any original still needs manual recovery.
                _ = unlinkat(folder, backup, AT_REMOVEDIR)
            }
        }
        if let replacement {
            let fd = openat(destination, settings, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw ClaudeQuotaError.settingsChanged }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var created = stat()
            defer {
                // The stage is still private and no original has moved, even after a partial write or close failure.
                if staged == nil {
                    var current = stat()
                    if fstatat(destination, settings, &current, AT_SYMLINK_NOFOLLOW) == 0,
                       current.st_dev == created.st_dev, current.st_ino == created.st_ino {
                        _ = unlinkat(destination, settings, 0)
                    }
                }
            }
            guard fstat(fd, &created) == 0 else { throw ClaudeQuotaError.settingsChanged }
            try write(handle, replacement)
            guard let mode = originals[settings]?.mode, fchmod(fd, mode & 0o777) == 0
            else { throw ClaudeQuotaError.settingsChanged }
            try handle.synchronize()
            try handle.close()
            guard let checked = read(settings, in: destination), checked.device == created.st_dev,
                  checked.inode == created.st_ino, checked.data == replacement else { throw ClaudeQuotaError.settingsChanged }
            staged = checked
        }

        var moved: [String] = []
        func flags(_ name: String) -> UInt32 {
            UInt32(name == settings && staged != nil ? RENAME_SWAP : RENAME_EXCL)
        }
        do {
            // Detach the old command before moving its script.
            for name in [settings] + originals.keys.filter({ $0 != settings }).sorted() {
                try beforeMove(name)
                guard read(name) == originals[name],
                      renameatx_np(source(name), name, destination, name, flags(name)) == 0
                else { throw ClaudeQuotaError.settingsChanged }
                moved.append(name)
                guard read(name, in: destination) == originals[name] else { throw ClaudeQuotaError.settingsChanged }
            }
            committed = true
        } catch {
            // Never replace a new file supplied by another tool during rollback.
            for name in moved.reversed() {
                if name == settings, let staged {
                    guard read(name) == staged else { continue }
                    try beforeRollback()
                    if renameatx_np(destination, name, home, name, flags(name)) == 0,
                       read(name, in: destination) != staged, read(name) == originals[name] {
                        // A concurrent edit landed after our last check. Give it back.
                        _ = renameatx_np(destination, name, home, name, flags(name))
                    }
                } else {
                    _ = renameatx_np(destination, name, source(name), name, flags(name))
                }
            }
            throw error
        }
    }
}

import Darwin
import Foundation

/// Pichi: Command Mode attaches a command's image only from its own capture folder (`CommandScreenshots.root`,
/// under this build's namespace in the temporary folder that all apps share, see `AppBrand.temporaryDirectory`)
/// and keeps each capture only until it has been read for sending. The parent's `imagePath` read any file the
/// app could read, and its screenshots stayed in the temporary folder after a quit or crash. The folder is an
/// argument everywhere, so tests use one of their own.
nonisolated enum CommandImageCaptures {
    /// Far above a full-resolution screenshot; bounds what a path can make the app read into memory.
    static let maximumBytes = 64 << 20
    /// The parent writes `<folder>/<chat>/screen.png`; the launch cleanup looks no deeper than this.
    private static let maximumDepth = 3

    /// Why a command's image was not attached. The text goes to the model in the command result and is shown in
    /// the chat, so it names the path and, for a path outside the folder, the folder to use instead.
    enum Refusal: LocalizedError, Equatable {
        case outsideFolder(path: String, folder: String)
        case linkOutsideFolder(path: String, folder: String)
        case notRegularFile(path: String)
        case tooLarge(path: String)
        case unreadable(path: String)
        /// The profile has not allowed Command Mode to send screenshots and images.
        case sharingOff

        var errorDescription: String? {
            switch self {
            case let .outsideFolder(path, folder):
                AppLocalization.format(
                    "Not attached: %@ is outside the Command Mode capture folder. Save or copy the image into %@ first.", path, folder
                )
            case let .linkOutsideFolder(path, folder):
                AppLocalization.format("Not attached: %@ is a link that leads outside the Command Mode capture folder %@.", path, folder)
            case let .notRegularFile(path):
                AppLocalization.format("Not attached: %@ is not a regular file.", path)
            case let .tooLarge(path):
                AppLocalization.format("Not attached: %@ is too large to send.", path)
            case let .unreadable(path):
                AppLocalization.format("Not attached: couldn't read an image at %@.", path)
            case .sharingOff:
                AppLocalization.text("Not attached: sending screenshots and images from Command Mode is turned off.")
            }
        }
    }

    /// Whether `path` names something inside `folder` by its text. Only the folder's own path is resolved, since
    /// the temporary folder is reached through a link; the read resolves the rest.
    static func isInFolder(_ path: String, folder: URL) -> Bool {
        guard let candidate = self.absolute(path) else { return false }
        let written = folder.standardizedFileURL.path
        return candidate.hasPrefix(written + "/") || self.resolved(written).map { candidate.hasPrefix($0 + "/") } == true
    }

    /// The bytes of a capture for the model, read without following a link and limited in size. A path outside
    /// the folder, a link that leads out of it and anything but a regular file are refused before reading. The
    /// capture is removed as soon as it has been read, so a screenshot lives only between its command and this read.
    @concurrent
    static func take(path: String, folder: URL, limit: Int = maximumBytes) async throws -> Data {
        let location = try self.locate(path, folder: folder).get()
        guard let directory = self.openParent(of: location) else { throw Refusal.unreadable(path: path) }
        defer { close(directory) }
        var entry = stat()
        guard fstatat(directory, location.name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { throw Refusal.unreadable(path: path) }
        switch entry.st_mode & S_IFMT {
        case S_IFREG: break
        case S_IFLNK: throw Refusal.linkOutsideFolder(path: path, folder: folder.standardizedFileURL.path)
        default: throw Refusal.notRegularFile(path: path)
        }
        guard entry.st_size <= limit else { throw Refusal.tooLarge(path: path) }
        let file = openat(directory, location.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Refusal.unreadable(path: path) }
        defer { close(file) }
        // The entry checked above may have been replaced since: read only that same regular file.
        var opened = stat()
        guard fstat(file, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
              opened.st_dev == entry.st_dev, opened.st_ino == entry.st_ino
        else { throw Refusal.notRegularFile(path: path) }
        let data = try self.readAll(file, limit: limit, path: path)
        unlinkat(directory, location.name, 0)
        return data
    }

    /// Removes the capture at `path` when it is a regular file inside `folder`. A link, a folder and anything
    /// outside the folder stay. Command Mode calls this after every command with an image path, so a capture that
    /// was refused, failed or not needed is gone too. Returns whether a file was removed.
    @discardableResult
    static func remove(path: String, folder: URL) -> Bool {
        guard case let .success(location) = self.locate(path, folder: folder),
              let directory = self.openParent(of: location) else { return false }
        defer { close(directory) }
        var entry = stat()
        guard fstatat(directory, location.name, &entry, AT_SYMLINK_NOFOLLOW) == 0, entry.st_mode & S_IFMT == S_IFREG else { return false }
        return unlinkat(directory, location.name, 0) == 0
    }

    /// Removes the capture files that a quit or crash left in `folder`: regular files last changed before
    /// `cutoff`, then the folders this empties. Links, other files and anything outside the folder stay, and so
    /// does a file or folder changed at or after `cutoff`. Returns the number of files removed.
    @discardableResult
    static func removeLeftovers(in folder: URL, before cutoff: Date) -> Int {
        let root = open(folder.standardizedFileURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return 0 }
        defer { close(root) }
        return self.sweep(root, before: cutoff.timeIntervalSince1970, depth: 0)
    }

    /// The cleanup at launch, in a background task that launch does not wait for. This process took no capture
    /// before `launchedAt`, so nothing Command Mode takes from now on is removed.
    @MainActor
    @discardableResult
    static func removeLeftoversAfterLaunch(folder: URL? = nil, launchedAt: Date = Date()) -> Task<Int, Never> {
        let folder = folder ?? CommandScreenshots.root
        return Task.detached(priority: .utility) { self.removeLeftovers(in: folder, before: launchedAt) }
    }

    // MARK: - Paths

    /// A capture's folder, resolved, and the names below it that lead to the capture.
    private struct Location {
        let folder: String
        let directories: [String]
        let name: String
    }

    private static func locate(_ path: String, folder: URL) -> Result<Location, Refusal> {
        let written = folder.standardizedFileURL.path
        guard self.isInFolder(path, folder: folder), let candidate = self.absolute(path) else {
            return .failure(.outsideFolder(path: path, folder: written))
        }
        guard let realFolder = self.resolved(written), let real = self.resolved(candidate) else { return .failure(.unreadable(path: path)) }
        guard real.hasPrefix(realFolder + "/") else { return .failure(.linkOutsideFolder(path: path, folder: written)) }
        var components = real.dropFirst(realFolder.count + 1).split(separator: "/").map(String.init)
        guard let name = components.popLast() else { return .failure(.notRegularFile(path: path)) }
        return .success(Location(folder: realFolder, directories: components, name: name))
    }

    /// Absolute, with `~` expanded and `.` and `..` removed by text. A relative path names no capture.
    private static func absolute(_ path: String) -> String? {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    /// The temporary folder is reached through /var, a link to /private/var, so both spellings name the folder.
    private static func resolved(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    /// Opens the folder that holds the capture one name at a time without following a link, so a link swapped
    /// in after `locate` cannot lead the read or the removal out of the capture folder.
    private static func openParent(of location: Location) -> Int32? {
        var directory = open(location.folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        for name in location.directories {
            let next = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(directory)
            guard next >= 0 else { return nil }
            directory = next
        }
        return directory
    }

    private static func readAll(_ file: Int32, limit: Int, path: String) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(file, $0.baseAddress, $0.count) }
            if count == 0 { return data }
            guard count > 0 else {
                if errno == EINTR { continue }
                throw Refusal.unreadable(path: path)
            }
            data.append(contentsOf: buffer[0..<count])
            guard data.count <= limit else { throw Refusal.tooLarge(path: path) }
        }
    }

    // MARK: - Launch cleanup

    private static func sweep(_ directory: Int32, before cutoff: TimeInterval, depth: Int) -> Int {
        var removed = 0
        for name in self.names(in: directory) {
            var entry = stat()
            guard fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let changed = TimeInterval(entry.st_mtimespec.tv_sec) + TimeInterval(entry.st_mtimespec.tv_nsec) / 1_000_000_000
            switch entry.st_mode & S_IFMT {
            case S_IFREG where changed < cutoff:
                if unlinkat(directory, name, 0) == 0 { removed += 1 }
            case S_IFDIR where depth < self.maximumDepth:
                let child = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { continue }
                removed += self.sweep(child, before: cutoff, depth: depth + 1)
                close(child)
                // Succeeds only for a folder that is empty now; one made after launch stays for its capture.
                if changed < cutoff { _ = unlinkat(directory, name, AT_REMOVEDIR) }
            default:
                continue
            }
        }
        return removed
    }

    private static func names(in directory: Int32) -> [String] {
        let copy = dup(directory)
        guard copy >= 0 else { return [] }
        guard let stream = fdopendir(copy) else {
            close(copy)
            return []
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }
}

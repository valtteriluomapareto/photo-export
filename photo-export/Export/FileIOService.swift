import Darwin
import Foundation
import os

struct FileIOService: FileSystemService, AtomicFileReplacing {
  private static let logger = Logger.app(.fileIO)

  /// Renames `source` to `destination` with `renamex_np` flags. Returns 0 on success,
  /// otherwise the `errno` the call left.
  typealias Renamer = @Sendable (_ source: URL, _ destination: URL, _ flags: UInt32) -> Int32
  /// Whether the volume holding an existing directory advertises an exclusive rename.
  typealias ExclusiveRenameCapability = @Sendable (_ directory: URL) -> Bool

  /// Test hooks around the final commit.
  struct Hooks: Sendable {
    /// Runs immediately before each commit attempt, after any existence check: twice when
    /// an exclusive rename is rejected with `ENOTSUP`/`ENOSYS` and check-then-move follows.
    var beforeCommit: (@Sendable (_ source: URL, _ destination: URL) throws -> Void)?

    init(beforeCommit: (@Sendable (_ source: URL, _ destination: URL) throws -> Void)? = nil) {
      self.beforeCommit = beforeCommit
    }
  }

  private let renamer: Renamer
  private let supportsExclusiveRename: ExclusiveRenameCapability
  private let hooks: Hooks

  init(
    renamer: @escaping Renamer = FileIOService.systemRename,
    capability: @escaping ExclusiveRenameCapability = FileIOService.volumeSupportsExclusiveRename,
    hooks: Hooks = Hooks()
  ) {
    self.renamer = renamer
    self.supportsExclusiveRename = capability
    self.hooks = hooks
  }

  static let systemRename: Renamer = { source, destination, flags in
    source.withUnsafeFileSystemRepresentation { sourcePath in
      destination.withUnsafeFileSystemRepresentation { destinationPath in
        guard let sourcePath, let destinationPath else { return EINVAL }
        return renamex_np(sourcePath, destinationPath, flags) == 0 ? 0 : errno
      }
    }
  }

  /// Reads `VOL_CAP_INT_RENAME_EXCL` from the volume's interface capabilities. A volume
  /// that cannot be queried, or does not mark the bit valid, is treated as not capable.
  /// getattrlist(2) documents `EINVAL` for volume attributes on a path that is not the
  /// volume root, but XNU answers for any path on the volume;
  /// `scratchVolumeAdvertisesExclusiveRenameAndAMissingFolderDoesNot` covers that.
  static let volumeSupportsExclusiveRename: ExclusiveRenameCapability = { directory in
    struct VolumeCapabilities {
      var length: UInt32 = 0
      var capabilities = vol_capabilities_attr_t()
    }
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
    var reply = VolumeCapabilities()
    let status = directory.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else { return -1 }
      return withUnsafeMutableBytes(of: &reply) {
        getattrlist(path, &request, $0.baseAddress, $0.count, 0)
      }
    }
    guard status == 0 else {
      let code = errno
      logger.debug(
        "getattrlist failed for \(directory.path, privacy: .private): errno \(code)"
      )
      return false
    }
    return advertisesExclusiveRename(reply.capabilities)
  }

  /// True when the interfaces word marks `VOL_CAP_INT_RENAME_EXCL` both valid and supported.
  static func advertisesExclusiveRename(_ caps: vol_capabilities_attr_t) -> Bool {
    let offset = Int(VOL_CAPABILITIES_INTERFACES) * MemoryLayout<UInt32>.size
    let bit = UInt32(VOL_CAP_INT_RENAME_EXCL)
    let valid = withUnsafeBytes(of: caps.valid) {
      $0.load(fromByteOffset: offset, as: UInt32.self)
    }
    let supported = withUnsafeBytes(of: caps.capabilities) {
      $0.load(fromByteOffset: offset, as: UInt32.self)
    }
    return valid & bit != 0 && supported & bit != 0
  }

  private static let unsupportedVolumesLogged = OSAllocatedUnfairLock(initialState: Set<dev_t>())

  /// Logs the first rejected exclusive rename per volume in this process.
  private static func noteUnsupportedExclusiveRename(in folder: URL, code: Int32) {
    var info = stat()
    let device = stat(folder.path, &info) == 0 ? info.st_dev : -1
    let isFirst = unsupportedVolumesLogged.withLock { $0.insert(device).inserted }
    guard isFirst else { return }
    logger.notice(
      "Exclusive rename rejected in \(folder.path, privacy: .private) (errno \(code)); checking, then moving on this volume"
    )
  }

  /// Whether `error` is the collision refusal from `destinationExistsError()`.
  static func isDestinationExists(_ error: Error) -> Bool {
    let error = error as NSError
    return error.domain == "Export"
      && error.code == ExportErrorCode.destinationAlreadyExists.rawValue
  }

  /// The collision refusal, `Export` code 2. Also reported when an existing file stops
  /// being the one an export planned to adopt.
  static func destinationExistsError() -> NSError {
    NSError(
      domain: "Export", code: ExportErrorCode.destinationAlreadyExists.rawValue,
      userInfo: [NSLocalizedDescriptionKey: "Destination already exists"])
  }

  // MARK: - Timestamps

  static func applyTimestamps(creationDate: Date, to url: URL) {
    do {
      var values = URLResourceValues()
      values.creationDate = creationDate
      values.contentModificationDate = creationDate
      // Over SMB the dot-named stage's hidden flag can survive the rename. Clear it in the
      // same call as the dates: a separate call left some files hidden (#688).
      values.isHidden = false
      var mutableURL = url
      try mutableURL.setResourceValues(values)
    } catch {
      Self.logger.error(
        "Failed setting URLResourceValues timestamps: \(error.localizedDescription, privacy: .private)"
      )
    }
    do {
      try FileManager.default.setAttributes(
        [
          .creationDate: creationDate,
          .modificationDate: creationDate,
        ], ofItemAtPath: url.path)
    } catch {
      Self.logger.error(
        "Failed setting FileManager attributes timestamps: \(error.localizedDescription, privacy: .private)"
      )
    }
  }

  // MARK: - FileSystemService protocol (instance methods)

  func openDirectory(at url: URL) throws -> any FileDirectoryHandle {
    try OpenDirectoryHandle(url: url)
  }

  func directoryIdentity(at url: URL) throws -> FileItemIdentity? {
    var info = stat()
    guard stat(url.path, &info) == 0 else {
      if errno == ENOENT { return nil }
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    guard (info.st_mode & S_IFMT) == S_IFDIR else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR))
    }
    // Directory contents change its size and timestamps; only the entry identity matters.
    return FileItemIdentity(
      isRegularFile: false, linkCount: 0, device: Int64(info.st_dev),
      inode: UInt64(info.st_ino), size: 0, modificationSeconds: 0, modificationNanoseconds: 0)
  }

  /// Commits a staged file at its final name and never replaces an existing file there.
  /// A volume that advertises an exclusive rename commits with `renamex_np(RENAME_EXCL)`,
  /// so the refusal and the move are one step. Elsewhere an existence check precedes
  /// `FileManager.moveItem`, which refuses an existing file itself; a file that appears
  /// inside `moveItem`, between its own check and its rename, can still be replaced there.
  func moveItemAtomically(from src: URL, to dst: URL) throws {
    let fm = FileManager.default
    let folder = dst.deletingLastPathComponent()
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    if supportsExclusiveRename(folder) {
      try hooks.beforeCommit?(src, dst)
      let code = renamer(src, dst, UInt32(RENAME_EXCL))
      switch code {
      case 0:
        return
      case EEXIST:
        throw Self.destinationExistsError()
      case ENOTSUP, ENOSYS:
        // The volume advertised the flag but rejected it. A failed rename leaves the stage
        // in place, so the check-then-move path below can still commit it.
        Self.noteUnsupportedExclusiveRename(in: folder, code: code)
      default:
        Self.logger.error(
          "Exclusive rename failed in \(folder.path, privacy: .private): errno \(code)"
        )
        throw NSError(
          domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: dst.path])
      }
    } else {
      Self.logger.debug(
        "No exclusive rename on the volume of \(folder.path, privacy: .private); checking, then moving"
      )
    }
    if fm.fileExists(atPath: dst.path) {
      throw Self.destinationExistsError()
    }
    try hooks.beforeCommit?(src, dst)
    do {
      try fm.moveItem(at: src, to: dst)
    } catch let error as CocoaError where error.code == .fileWriteFileExists {
      throw Self.destinationExistsError()
    }
  }

  func applyTimestamps(creationDate: Date, to url: URL) {
    Self.applyTimestamps(creationDate: creationDate, to: url)
  }

  func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: withIntermediateDirectories)
  }

  func fileExists(atPath path: String) -> Bool {
    FileManager.default.fileExists(atPath: path)
  }

  func regularFileSize(at url: URL) throws -> Int64? {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
    return (attributes[.size] as? NSNumber)?.int64Value
  }

  func itemIdentity(at url: URL) throws -> FileItemIdentity? {
    var info = stat()
    let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else {
        errno = EINVAL
        return -1
      }
      return lstat(path, &info)
    }
    guard status == 0 else {
      let code = errno
      if code == ENOENT || code == ENOTDIR { return nil }
      throw Self.posixError(code, url)
    }
    return FileItemIdentity(
      isRegularFile: info.st_mode & S_IFMT == S_IFREG, linkCount: Int(info.st_nlink),
      device: Int64(info.st_dev),
      inode: UInt64(info.st_ino), size: Int64(info.st_size),
      modificationSeconds: Int(info.st_mtimespec.tv_sec),
      modificationNanoseconds: Int(info.st_mtimespec.tv_nsec))
  }

  /// Reads `ATTR_CMN_NAME`, which reports the name the folder stores rather than the
  /// spelling used to look the entry up. A symbolic link is not followed.
  func storedName(at url: URL) throws -> String {
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.commonattr = attrgroup_t(ATTR_CMN_NAME)
    let referenceOffset = MemoryLayout<UInt32>.size
    var reply = [UInt8](
      repeating: 0, count: referenceOffset + MemoryLayout<attrreference_t>.size + Int(MAXPATHLEN))
    let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else {
        errno = EINVAL
        return -1
      }
      return reply.withUnsafeMutableBytes {
        getattrlist(path, &request, $0.baseAddress, $0.count, UInt32(FSOPT_NOFOLLOW))
      }
    }
    guard status == 0 else { throw Self.posixError(errno, url) }
    return try reply.withUnsafeBytes { raw in
      let reference = raw.loadUnaligned(fromByteOffset: referenceOffset, as: attrreference_t.self)
      let start = referenceOffset + Int(reference.attr_dataoffset)
      // The length counts the terminating NUL.
      let length = Int(reference.attr_length) - 1
      guard start >= referenceOffset, length > 0, start + length <= raw.count,
        let name = String(bytes: raw[start..<(start + length)], encoding: .utf8)
      else {
        throw Self.posixError(EIO, url)
      }
      return name
    }
  }

  func openForReading(at url: URL, bypassingCache: Bool) throws -> any FileReadHandle {
    try openForReading(at: url, bypassingCache: bypassingCache, destinationIO: DestinationIO())
  }

  func openForReading(
    at url: URL, bypassingCache: Bool, destinationIO: any DestinationIOExecuting
  ) throws -> any FileReadHandle {
    let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else {
        errno = EINVAL
        return -1
      }
      return open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    }
    guard descriptor >= 0 else { throw Self.posixError(errno, url) }
    // Advisory: a volume that ignores it still reads correctly.
    if bypassingCache { _ = fcntl(descriptor, F_NOCACHE, 1) }
    return DescriptorReadHandle(descriptor: descriptor, url: url, destinationIO: destinationIO)
  }

  /// Reads with `pread` on a utility worker. The descriptor closes once.
  private final class DescriptorReadHandle: FileReadHandle, @unchecked Sendable {
    private let descriptor: Int32
    private let url: URL
    private let destinationIO: any DestinationIOExecuting
    private let isClosed = OSAllocatedUnfairLock(initialState: false)

    init(descriptor: Int32, url: URL, destinationIO: any DestinationIOExecuting) {
      self.descriptor = descriptor
      self.url = url
      self.destinationIO = destinationIO
    }

    deinit { close() }

    func read(offset: Int64, length: Int) async throws -> Data {
      try await destinationIO.run { [self] in try readNow(offset: offset, length: length) }
    }

    func close() {
      let wasOpen = isClosed.withLock { closed in
        defer { closed = true }
        return !closed
      }
      if wasOpen { Darwin.close(descriptor) }
    }

    private func readNow(offset: Int64, length: Int) throws -> Data {
      // A closed descriptor number may already belong to another open file.
      guard !isClosed.withLock({ $0 }) else { throw FileIOService.posixError(EBADF, url) }
      var data = Data(count: length)
      var filled = 0
      try data.withUnsafeMutableBytes { buffer in
        // A network volume may return fewer bytes than asked for before the end of the file.
        while filled < length {
          let count = pread(
            descriptor, buffer.baseAddress! + filled, length - filled,
            off_t(offset) + off_t(filled))
          if count < 0 {
            if errno == EINTR { continue }
            throw FileIOService.posixError(errno, url)
          }
          if count == 0 { break }
          filled += count
        }
      }
      data.count = filled
      return data
    }
  }

  private static func posixError(_ code: Int32, _ url: URL) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
  }

  func removeItem(at url: URL) throws {
    let code = url.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else { return EINVAL }
      return Darwin.unlink(path) == 0 ? 0 : errno
    }
    guard code == 0 else { throw Self.posixError(code, url) }
  }

  func copyItem(from src: URL, to dst: URL) throws {
    try FileManager.default.copyItem(at: src, to: dst)
  }

  /// Only for replaceable persistence files. Exported media must continue to use
  /// `moveItemAtomically`, which refuses to overwrite an existing destination.
  func replaceItemAtomically(from source: URL, to destination: URL) throws {
    guard rename(source.path, destination.path) == 0 else {
      let code = errno
      throw NSError(
        domain: NSPOSIXErrorDomain, code: Int(code),
        userInfo: [NSFilePathErrorKey: destination.path])
    }
  }
}

/// An immutable descriptor keeps the same directory alive through renames. Each path
/// check asks the kernel where it is now, including moves of any ancestor directory.
private final class OpenDirectoryHandle: FileDirectoryHandle, @unchecked Sendable {
  private let descriptor: Int32
  let identity: FileItemIdentity

  init(url: URL) throws {
    let descriptor = open(url.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else {
      let code = errno
      close(descriptor)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
    self.descriptor = descriptor
    identity = FileItemIdentity(
      isRegularFile: false, linkCount: 0, device: Int64(info.st_dev),
      inode: UInt64(info.st_ino), size: 0, modificationSeconds: 0, modificationNanoseconds: 0)
  }

  deinit { close(descriptor) }

  func physicalPath() throws -> URL {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    let result = buffer.withUnsafeMutableBufferPointer {
      fcntl(descriptor, F_GETPATH, $0.baseAddress!)
    }
    guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
    guard let path = String(bytes: bytes, encoding: .utf8) else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(EILSEQ))
    }
    return URL(fileURLWithPath: path, isDirectory: true)
  }
}

/// Delayed producers use private temporary storage during verified recovery.
/// Deliver the completed file through a retained directory, even if its path moves.
struct RecoveryStage: Sendable {
  let url: URL
  let validate: @Sendable () throws -> Void
  let remove: @Sendable () -> Void
}

extension FileSystemService {
  var recoveryTemporaryDirectory: URL { FileManager.default.temporaryDirectory }

  func stageForRecovery(
    source: URL, directory: URL, root: URL, folder: RecoveryFolder
  ) throws -> RecoveryStage {
    try folder.verifyPhysicalIdentity(at: root)
    let parent = try OpenDirectoryHandle(url: directory)
    let physicalRoot = try openDirectory(at: root)
    let base = try physicalRoot.physicalPath().path
    let dest = try parent.physicalPath().path
    guard physicalRoot.identity.inode == folder.file,
      dest.hasPrefix(base == "/" ? "/" : base + "/"),
      try directoryIdentity(at: directory) == parent.identity
    else { throw RecoveryScope.ChangedFolder() }
    try folder.verifyPhysicalIdentity(at: root)
    let stage = try parent.copyStage(source, into: directory, expectedPath: dest)
    do {
      try stage.validate()
      return stage
    } catch {
      stage.remove()
      throw error
    }
  }
}

extension OpenDirectoryHandle {
  fileprivate func copyStage(_ source: URL, into directory: URL, expectedPath: String) throws
    -> RecoveryStage
  {
    let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard input >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { close(input) }
    let name = ".photo-export-\(UUID().uuidString).tmp"
    var sourceInfo = stat()
    guard fstat(input, &sourceInfo) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    let output = openat(
      descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
      mode_t(sourceInfo.st_mode & 0o666))
    guard output >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    var info = stat()
    guard fstat(output, &info) == 0 else {
      let code = errno
      close(output)
      unlinkat(descriptor, name, 0)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
    let inode = info.st_ino
    let device = info.st_dev
    let url = directory.appendingPathComponent(name)
    let stage = RecoveryStage(url: url) { [self] in
      var pathInfo = stat()
      var fileInfo = stat()
      guard try physicalPath().path == expectedPath,
        stat(directory.path, &pathInfo) == 0,
        Int64(pathInfo.st_dev) == identity.device, UInt64(pathInfo.st_ino) == identity.inode,
        lstat(url.path, &fileInfo) == 0, fileInfo.st_dev == device, fileInfo.st_ino == inode
      else { throw RecoveryScope.ChangedFolder() }
    } remove: { [self] in
      var current = stat()
      if fstatat(descriptor, name, &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_ino == inode {
        unlinkat(descriptor, name, 0)
      }
    }
    let result = fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA))
    let copyError = errno
    let closed = close(output)
    guard result == 0, closed == 0 else {
      let code = result == 0 ? errno : copyError
      stage.remove()
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
    return stage
  }
}

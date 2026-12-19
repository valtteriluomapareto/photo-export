import Foundation

/// What `lstat` reports for one directory entry. An existing file is adopted only while all
/// of it is unchanged since its bytes were compared.
struct FileItemIdentity: Equatable, Sendable {
  let isRegularFile: Bool
  /// Hard links to the entry, itself included.
  let linkCount: Int
  let device: Int64
  let inode: UInt64
  let size: Int64
  let modificationSeconds: Int
  let modificationNanoseconds: Int
}

/// A file opened for reading byte ranges. Closed by `close()`, or when released.
protocol FileReadHandle: Sendable {
  /// Up to `length` bytes from `offset`, read off the caller's actor. Fewer only at the end
  /// of the file.
  func read(offset: Int64, length: Int) async throws -> Data
  /// Closes the file; a later `read` throws `EBADF`. Do not call while a `read` is in flight.
  func close()
}

/// A retained directory entry. Its identity stays stable when its path is renamed.
protocol FileDirectoryHandle: Sendable {
  var identity: FileItemIdentity { get }
  func physicalPath() throws -> URL
}

/// Abstracts file system operations for testability.
/// FileIOService conforms in production; tests inject a fake.
protocol FileSystemService: Sendable {
  /// Inspects a directory following links; nil means missing, and non-directories throw.
  func directoryIdentity(at url: URL) throws -> FileItemIdentity?
  /// Opens and retains a directory; the descriptor closes when the handle is released.
  func openDirectory(at url: URL) throws -> any FileDirectoryHandle
  /// One descriptor-path query; it does not walk or canonicalize the URL's components.
  func directoryPhysicalPath(_ handle: any FileDirectoryHandle) throws -> URL
  func resolvingSymlinks(at url: URL) -> URL
  func moveItemAtomically(from src: URL, to dst: URL) throws
  func applyTimestamps(creationDate: Date, to url: URL)
  func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws
  func fileExists(atPath: String) -> Bool
  /// Does not follow a symbolic link. Nil for non-regular files; throws on lookup errors.
  func regularFileSize(at url: URL) throws -> Int64?
  /// Does not follow a symbolic link. Nil when nothing is at `url`; throws on other lookup errors.
  func itemIdentity(at url: URL) throws -> FileItemIdentity?
  /// The entry's name as its folder stores it, which can differ from `url` in case or
  /// Unicode normalization on volumes that ignore either.
  func storedName(at url: URL) throws -> String
  /// Opens the file at `url` for reading without following a symbolic link. One handle
  /// serves a whole comparison, so a network volume is not asked to open the file per read.
  /// `bypassingCache` keeps the bytes read out of the buffer cache where the volume allows.
  func openForReading(at url: URL, bypassingCache: Bool) throws -> any FileReadHandle
  /// Export comparisons retain this context for every descriptor read.
  func openForReading(
    at url: URL, bypassingCache: Bool, destinationIO: any DestinationIOExecuting
  ) throws -> any FileReadHandle
  /// Unlink a file or the link itself. Never remove a directory or traverse its contents.
  func removeItem(at url: URL) throws
  /// Copies a file from `src` to `dst`. On APFS volumes (typical for the user's chosen
  /// destination), `FileManager.copyItem(at:to:)` performs copy-on-write at the
  /// filesystem layer, so duplicates use no extra bytes until either copy is modified.
  /// On non-APFS destinations this is a real copy. The reuse-source path in
  /// `VariantExporter` invokes this synchronous primitive on an explicit utility
  /// worker and awaits physical completion before releasing destination access.
  func copyItem(from src: URL, to dst: URL) throws
}

extension FileSystemService {
  /// Compatibility for filesystem adapters that have not adopted contextual descriptor reads.
  func openForReading(
    at url: URL, bypassingCache: Bool, destinationIO: any DestinationIOExecuting
  ) throws -> any FileReadHandle {
    try openForReading(at: url, bypassingCache: bypassingCache)
  }

  func openDirectory(at url: URL) throws -> any FileDirectoryHandle {
    try FileIOService().openDirectory(at: url)
  }

  func directoryPhysicalPath(_ handle: any FileDirectoryHandle) throws -> URL {
    try handle.physicalPath()
  }

  func directoryIdentity(at url: URL) throws -> FileItemIdentity? {
    try FileIOService().directoryIdentity(at: url)
  }

  func resolvingSymlinks(at url: URL) -> URL {
    url.standardizedFileURL.resolvingSymlinksInPath()
  }
}

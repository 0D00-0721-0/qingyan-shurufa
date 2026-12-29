import Darwin
import Foundation

/// Only the deployment status view observes the file. This cache is for
/// display, never for deciding whether a write may replace existing settings.
actor DeploymentSettingsFile {
  private struct Version: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified, modifiedNS, changed, changedNS: Int

    init?(_ url: URL) {
      var info = stat()
      guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      modified = info.st_mtimespec.tv_sec
      modifiedNS = info.st_mtimespec.tv_nsec
      changed = info.st_ctimespec.tv_sec
      changedNS = info.st_ctimespec.tv_nsec
    }
  }

  private let url: URL
  private var cached: (version: Version, hash: String)?
  private(set) var hashCount = 0

  init(directory: URL = QingTypePaths.userDirectory) {
    url = directory.appendingPathComponent("settings.json")
  }

  private func currentHash() -> String? {
    guard let version = Version(url) else { cached = nil; return nil }
    if let cached, cached.version == version { return cached.hash }
    hashCount += 1
    guard let hash = try? QingTypeContent.digest(of: url, checkingCancellation: true),
          Version(url) == version else { cached = nil; return nil }
    cached = (version, hash)
    return hash
  }

  func observe(_ receive: @MainActor @Sendable (String?) -> Void) async {
    while !Task.isCancelled {
      // Subscribe before reading. The parent catches replacement or recreation,
      // while the file catches in-place writes. Reopen both after an event.
      let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
      var sources: [DispatchSourceFileSystemObject] = []
      for item in [url.deletingLastPathComponent(), url] {
        let fd = open(item.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { continue }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
          eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke], queue: .global(qos: .utility))
        source.setEventHandler { signal.yield(()) }
        source.setCancelHandler { close(fd) }
        sources.append(source)
        source.activate()
      }
      defer {
        for source in sources { source.cancel() }
        signal.finish()
      }
      let hash = currentHash()
      guard !Task.isCancelled else { return }
      await receive(hash)
      guard !sources.isEmpty else { return }
      for await _ in events { break }
    }
  }
}

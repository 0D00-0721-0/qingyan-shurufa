import Foundation

/// One offline snapshot per development upgrade. The caller holds the install
/// lock until activation, marking and retention have all finished.
final class DevInstallBackup {
  private let manager = FileManager.default
  private let user: URL
  private var verified: [String: String] = [:]
  let directory: URL

  init(build: URL, user: URL) throws {
    self.user = user
    let root = build.appendingPathComponent("install-backups", isDirectory: true)
    directory = root.appendingPathComponent(QingTypeBackupRetention.fullPrefix + UUID().uuidString, isDirectory: true)
    let dataPath = user.resolvingSymlinksInPath().pathComponents
    guard build.resolvingSymlinksInPath().path == build.path,
          !root.pathComponents.starts(with: dataPath), !dataPath.starts(with: root.pathComponents) else {
      throw SettingsError.invalid("开发备份与用户目录必须分开，构建路径不能含有链接。")
    }
    let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
    if !manager.fileExists(atPath: root.path) {
      try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: permissions)
    }
    guard root.resolvingSymlinksInPath().path == root.path else {
      throw SettingsError.invalid("开发备份目录包含符号链接。")
    }
    try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: permissions)
  }

  func saveApplication(_ app: URL) throws {
    guard manager.fileExists(atPath: app.path) else { return }
    _ = try QingTypeProgramMaintenance.version(at: app, kind: .application)
    let archive = directory.appendingPathComponent("Settings.zip")
    try QingTypeProgramMaintenance.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, archive.path])
    try verifyArchive(app, archive)
  }

  // Also used by the service transaction before swapping the old bundle.
  func verifyArchive(_ app: URL, _ archive: URL) throws {
    let temp = directory.appendingPathComponent(".verify-\(UUID())")
    try manager.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: temp) }
    try QingTypeProgramMaintenance.run("/usr/bin/ditto", ["-x", "-k", archive.path, temp.path])
    let restored = temp.appendingPathComponent(app.lastPathComponent)
    guard try QingTypeInstallationCheck.bundleEntries(restored) == QingTypeInstallationCheck.bundleEntries(app) else {
      throw SettingsError.invalid("旧程序归档解压校验失败，已停止替换。")
    }
    verified[archive.lastPathComponent] = "sha256:" + (try QingTypeContent.digest(of: archive))
  }

  func saveProfile() throws {
    try QingTypePaths.checkDirectory(user)
    guard manager.fileExists(atPath: user.path) else { return }
    let lock = try QingTypeDataLock(directory: user, exclusive: true)
    defer { withExtendedLifetime(lock) {} }
    let copy = directory.appendingPathComponent("profile", isDirectory: true)
    try manager.createDirectory(at: copy, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    // Exclude history before copying, even on a volume without APFS cloning.
    // Keep identically named subdirectories inside dictionaries or other data.
    let excluded: Set<String> = ["backups", QingTypeLearning.localBackups(in: user).lastPathComponent, ".qingtype-data.lock"]
    for item in try manager.contentsOfDirectory(at: user, includingPropertiesForKeys: nil)
      where !excluded.contains(item.lastPathComponent) {
      try manager.copyItem(at: item, to: copy.appendingPathComponent(item.lastPathComponent))
    }
    let snapshot = try QingTypeBackupRetention.contents(of: copy, linkPrefix: "")
    guard try snapshot == QingTypeBackupRetention.contents(of: user, excluding: excluded, linkPrefix: "") else {
      throw SettingsError.invalid("用户数据副本校验失败，已停止替换。")
    }
    verified["profile"] = "directory"
    for (path, value) in snapshot { verified["profile/" + path] = value }
  }

  // A fresh install or an interrupted transaction cannot evict a restore point.
  func finish(recycle: @escaping (URL) throws -> Void = {
    try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
  }) throws -> [URL] {
    guard verified["profile"] != nil, verified["QingType.zip"] != nil else { return [] }
    try QingTypeBackupRetention.markOwned(directory, verifiedFull: verified)
    return try QingTypeBackupRetention.prune(in: directory.deletingLastPathComponent(),
      prefixes: [QingTypeBackupRetention.fullPrefix], keeping: 3, preserving: directory, recycle: recycle)
  }
}

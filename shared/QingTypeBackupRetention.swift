import Foundation

/// Only unmodified, name-bound QingType backup directories are eligible.
enum QingTypeBackupRetention {
  private static let markerName = ".qingtype-owned-backup.json"
  static let fullPrefix = "full-"

  // Same-version activation can move input-source caches without archiving
  // a bundle. Only a committed installation may own and rotate this backup.
  static func finishInstallation(at backup: URL) throws {
    let exists = FileManager.default.fileExists(atPath: backup.path)
    if exists { try markOwned(backup) }
    _ = try prune(in: backup.deletingLastPathComponent(), prefixes: ["install-", "apply-"],
                  keeping: 3, preserving: exists ? backup : nil)
  }
  private struct Manifest: Codable, Equatable {
    let name: String
    let entries: [String: String]
    let completedAt: Date?

    var hasFullPayload: Bool {
      entries["profile"] == "directory" && entries["QingType.zip"]?.hasPrefix("sha256:") == true &&
        entries["profile/backups"] == nil && entries["profile/learning-backups"] == nil
    }
  }

  private static func ownedName(_ name: String, prefixes: [String]) -> Bool {
    prefixes.contains { prefix in
      name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
    }
  }

  // A profile can contain Rime log links. Record their literal targets without
  // traversing them. Transaction backups still reject all symbolic links.
  static func contents(of directory: URL, excluding: Set<String> = [], linkPrefix: String? = nil) throws -> [String: String] {
    let root = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard root.isDirectory == true, root.isSymbolicLink != true else { throw SettingsError.invalid("备份目录无效。") }
    var enumerationError: Error?
    guard let iterator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey], errorHandler: { _, error in
      enumerationError = error
      return false
    }) else {
      throw SettingsError.invalid("无法读取备份目录。")
    }
    let base = directory.standardizedFileURL.pathComponents
    var entries: [String: String] = [:]
    for case let item as URL in iterator {
      // Standardizing a dangling link itself can leave /private/var and
      // /var spelled differently. Its parent exists and the leaf is literal.
      let components = item.deletingLastPathComponent().standardizedFileURL.pathComponents + [item.lastPathComponent]
      guard components.starts(with: base) else { throw SettingsError.invalid("备份路径越界。") }
      let relative = components.dropFirst(base.count).joined(separator: "/")
      let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
      if excluding.contains(relative) {
        if values.isDirectory == true && values.isSymbolicLink != true { iterator.skipDescendants() }
        continue
      }
      if values.isSymbolicLink == true {
        guard let linkPrefix, relative.hasPrefix(linkPrefix) else { throw SettingsError.invalid("备份含有链接。") }
        entries[relative] = "link:" + (try FileManager.default.destinationOfSymbolicLink(atPath: item.path))
      } else if values.isDirectory == true { entries[relative] = "directory" }
      else if values.isRegularFile == true { entries[relative] = "sha256:" + (try QingTypeContent.digest(of: item)) }
      else { throw SettingsError.invalid("备份含有不支持的文件。") }
    }
    if let enumerationError { throw enumerationError }
    return entries
  }

  // Mark only a completed, newly created transaction backup. A copied, renamed
  // or subsequently edited backup no longer matches its manifest.
  static func markOwned(_ directory: URL, verifiedFull: [String: String]? = nil) throws {
    let full = verifiedFull != nil
    guard ownedName(directory.lastPathComponent, prefixes: full ? [fullPrefix] : ["install-", "apply-", "rime-ice-"]) else {
      throw SettingsError.invalid("不是清言创建的事务备份。")
    }
    let entries = try contents(of: directory, linkPrefix: full ? "profile/" : nil)
    let manifest = Manifest(name: directory.lastPathComponent, entries: entries, completedAt: full ? Date() : nil)
    if let verifiedFull {
      let payload = entries.filter { $0.key != "input-source-cache" && !$0.key.hasPrefix("input-source-cache/") }
      guard payload == verifiedFull, manifest.hasFullPayload else {
        throw SettingsError.invalid("完整备份与安装前的校验结果不符。")
      }
    }
    try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent(markerName), options: .withoutOverwriting)
  }

  private static func verifiedManifest(_ directory: URL) -> Manifest? {
    let marker = directory.appendingPathComponent(markerName)
    let full = directory.lastPathComponent.hasPrefix(fullPrefix)
    guard let values = try? marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
          values.isRegularFile == true, values.isSymbolicLink != true,
          let data = try? Data(contentsOf: marker),
          let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
          manifest.name == directory.lastPathComponent,
          (manifest.completedAt != nil) == full,
          !full || manifest.hasFullPayload,
          let current = try? contents(of: directory, excluding: [markerName], linkPrefix: full ? "profile/" : nil),
          current == manifest.entries else { return nil }
    return manifest
  }

  static func unmarkedBackups(in root: URL, prefix: String) throws -> [URL] {
    let manager = FileManager.default
    guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
      throw SettingsError.invalid("备份目录包含符号链接。")
    }
    guard manager.fileExists(atPath: root.path) else { return [] }
    return try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]).filter { url in
      guard ownedName(url.lastPathComponent, prefixes: [prefix]),
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
            values.isDirectory == true, values.isSymbolicLink != true else { return false }
      return !manager.fileExists(atPath: url.appendingPathComponent(markerName).path)
    }
  }

  static func prune(in root: URL, prefixes: [String], keeping: Int, preserving: URL? = nil,
                    recycle: ((URL) throws -> Void)? = nil) throws -> [URL] {
    guard keeping >= 1 else { throw SettingsError.invalid("备份保留数量必须至少为 1。") }
    let manager = FileManager.default
    guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
      throw SettingsError.invalid("备份目录包含符号链接，已停止清理。")
    }
    guard let entries = try? manager.contentsOfDirectory(
      at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]) else {
      if prefixes.contains(fullPrefix) { throw SettingsError.invalid("无法读取完整备份目录，已停止轮换。") }
      return []
    }
    var candidates: [(URL, Date)] = []
    for url in entries {
      let name = url.lastPathComponent
      guard ownedName(name, prefixes: prefixes) else { continue }
      let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
      guard values?.isDirectory == true, values?.isSymbolicLink != true,
            let manifest = verifiedManifest(url) else { continue }
      candidates.append((url, manifest.completedAt ?? values?.contentModificationDate ?? .distantPast))
    }
    candidates.sort { $0.1 > $1.1 }
    if let preserving {
      guard let index = candidates.firstIndex(where: { $0.0.standardizedFileURL.path == preserving.standardizedFileURL.path }) else {
        if prefixes.contains(fullPrefix) { throw SettingsError.invalid("无法复核最新完整备份，已停止轮换。") }
        return []
      }
      let retained = candidates.remove(at: index)
      candidates.insert(retained, at: 0)
    }
    var removed: [URL] = []
    for (url, _) in candidates.dropFirst(keeping) {
      if url.lastPathComponent.hasPrefix(fullPrefix) {
        guard let recycle, verifiedManifest(url) != nil else { continue }
        try recycle(url)
        removed.append(url)
        continue
      }
      do { try manager.removeItem(at: url); removed.append(url) }
      catch { continue }
    }
    return removed
  }
}

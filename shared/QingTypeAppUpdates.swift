import Foundation

/// Keep Apple's numeric bundle version separate from the GitHub release tag.
/// Older and local builds have no tag, so their preview order is unknown.
struct QingTypeAppVersion: Equatable {
  let number: String
  let tag: String?
  var display: String { tag.map { String($0.dropFirst()) } ?? number }
  static let current = Bundle.main.infoDictionary.flatMap(Self.init(info:))

  init?(tag: String) {
    guard tag.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+(-preview\.[0-9]+)?\z"#, options: .regularExpression) != nil else { return nil }
    number = String(tag.dropFirst().prefix { $0 != "-" })
    self.tag = tag
  }

  init?(info: [String: Any]) {
    guard let number = info["CFBundleShortVersionString"] as? String else { return nil }
    if let value = info["QingTypeReleaseTag"] {
      guard let tag = value as? String, let release = Self(tag: tag), release.number == number else { return nil }
      self = release
    } else {
      self.number = number
      tag = nil
    }
  }

  func compare(_ other: Self) -> ComparisonResult {
    let order = number.compare(other.number, options: .numeric)
    guard order == .orderedSame, let tag, let otherTag = other.tag else { return order }
    let final = tag == "v" + number
    let otherFinal = otherTag == "v" + other.number
    if final != otherFinal { return final ? .orderedDescending : .orderedAscending }
    return tag.compare(otherTag, options: .numeric)
  }
}

struct QingTypeAppRelease: Decodable {
  var tag_name: String
  var draft: Bool
  var prerelease: Bool
  var html_url: URL
  var assets: [QingTypeRelease.Asset]
}

struct QingTypeAppUpdate {
  let build: QingTypeAppVersion
  var version: String { build.number }
  var tag: String { "v" + build.display }
  let page: URL
  let asset: QingTypeRelease.Asset

  func isNewer(than current: QingTypeAppVersion?) -> Bool {
    guard let current else { return false }
    return build.compare(current) == .orderedDescending
  }

  func summary(current: QingTypeAppVersion?) -> String {
    guard let current else { return "无法确认当前版本，已暂停更新。" }
    switch build.compare(current) {
    case .orderedDescending: return "可更新到 \(build.display)。"
    case .orderedAscending: return "当前版本高于公开发布的 \(build.display)。"
    case .orderedSame:
      return current.tag == nil ? "当前构建没有发行标签，无法与同版本的 \(build.display) 比较先后。" : "已是当前公开版本。"
    }
  }
}

struct QingTypeMaintenancePreferences: Codable {
  var checkUpdatesOnLaunch = false
  var lastChecked: Date?
  static var directory: URL { QingTypePaths.userDirectory.appendingPathComponent("maintenance") }
  static var file: URL { directory.appendingPathComponent("preferences.json") }
  static func load() throws -> Self {
    try QingTypePaths.checkDirectory(QingTypePaths.userDirectory)
    guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
    return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
  }
  func save() throws {
    try QingTypePaths.checkDirectory(QingTypePaths.userDirectory)
    try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
  }
}

enum QingTypeAppUpdates {
  static let repository = "0D00-0721-0/qingyan-shurufa"
  static let issuesURL = URL(string: "https://github.com/\(repository)/issues")!
  static let downloadLimit: Int64 = 256 * 1024 * 1024
  static var architecture: String {
    #if arch(arm64)
    return "arm64"
    #else
    return "x86_64"
    #endif
  }
  static func choose(_ releases: [QingTypeAppRelease], architecture: String = architecture) -> QingTypeAppUpdate? {
    releases.compactMap { release -> QingTypeAppUpdate? in
      guard !release.draft, let build = QingTypeAppVersion(tag: release.tag_name),
            release.html_url.absoluteString == "https://github.com/\(repository)/releases/tag/\(release.tag_name)",
            let asset = release.assets.first(where: { $0.name == "QingType-\(build.number)-\(architecture).dmg" }),
            asset.browser_download_url.absoluteString == "https://github.com/\(repository)/releases/download/\(release.tag_name)/\(asset.name)",
            (try? asset.validate(repository: repository, limit: downloadLimit)) != nil else { return nil }
      return .init(build: build, page: release.html_url, asset: asset)
    }.max { $0.build.compare($1.build) == .orderedAscending }
  }
  static func check(session: URLSession? = nil) async throws -> QingTypeAppUpdate? {
    let releases: [QingTypeAppRelease] = try await QingTypeGitHubReleases.fetch(
      path: "\(repository)/releases?per_page=30", session: session
    ) { try await $0.appReleases() }
    return choose(releases)
  }
  static func download(_ update: QingTypeAppUpdate, progress: @escaping @Sendable (QingTypeTransferProgress) -> Void) async throws -> QingTypeDownloadedAsset {
    try await QingTypeDownloads.download(asset: update.asset, repository: repository, release: update.tag, limit: downloadLimit, progress: progress)
  }
}

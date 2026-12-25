import Foundation

struct QingTypeTransferProgress: Equatable, Sendable {
  var received: Int64
  var total: Int64
  var bytesPerSecond: Double? = nil
  var estimatedRemainingSeconds: TimeInterval? = nil
  var resumedBytes: Int64 = 0
  var activeConnections: Int = 0

  var fraction: Double {
    guard total > 0 else { return 0 }
    return min(1, max(0, Double(received) / Double(total)))
  }

  var sizeSummary: String {
    let receivedText = Self.formatBytes(received)
    let totalText = Self.formatBytes(total)
    if resumedBytes > 0 && received < total {
      return "\(receivedText) / \(totalText)（已续传）"
    }
    return "\(receivedText) / \(totalText)"
  }

  var transferSummary: String {
    var parts: [String] = []
    if let speed = Self.formattedSpeed(bytesPerSecond) {
      parts.append(speed)
    }
    if let remaining = Self.formattedRemaining(estimatedRemainingSeconds) {
      parts.append(remaining)
    }
    if parts.isEmpty {
      return received >= total && total > 0 ? "正在校验文件…" : "正在连接…"
    }
    return parts.joined(separator: " · ")
  }

  static func formatBytes(_ count: Int64) -> String {
    let clamped = max(0, count)
    if clamped == 0 { return "0 B" }
    return ByteCountFormatter.string(fromByteCount: clamped, countStyle: .file)
  }

  static func formattedSpeed(_ bytesPerSecond: Double?) -> String? {
    guard let bytesPerSecond, bytesPerSecond.isFinite, bytesPerSecond >= 0 else { return nil }
    let rounded = Int64(bytesPerSecond.rounded())
    return formatBytes(rounded) + "/s"
  }

  static func formattedRemaining(_ seconds: TimeInterval?) -> String? {
    guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
    let rounded = Int(ceil(seconds))
    if rounded <= 1 { return "即将完成" }
    if rounded < 60 { return "剩余约 \(rounded) 秒" }
    if rounded < 3600 {
      let mins = rounded / 60
      let secs = rounded % 60
      return secs == 0 ? "剩余约 \(mins) 分钟" : "剩余约 \(mins) 分 \(secs) 秒"
    }
    let totalMinutes = (rounded + 59) / 60
    let hours = totalMinutes / 60
    let mins = totalMinutes % 60
    if hours >= 48 { return "剩余时间较长" }
    return mins == 0 ? "剩余约 \(hours) 小时" : "剩余约 \(hours) 小时 \(mins) 分"
  }
}

struct QingTypeRelease: Decodable {
  var tag_name: String
  var assets: [Asset]
  struct Asset: Decodable {
    var name: String
    var browser_download_url: URL
    var size: Int64
    var digest: String?
    var updated_at: String? = nil
    func validate(repository: String, limit: Int64) throws -> String {
      guard size > 0, size <= limit, browser_download_url.scheme == "https",
            browser_download_url.host == "github.com",
            browser_download_url.path.hasPrefix("/\(repository)/releases/download/"),
            let digest, digest.range(of: "^sha256:[a-f0-9]{64}$", options: .regularExpression) != nil else {
        throw SettingsError.invalid("官方资源缺少有效的大小或 SHA-256 校验信息，请稍后重试或更新清言。")
      }
      return String(digest.dropFirst(7))
    }
  }
}

struct QingTypeDownloadedAsset {
  var directory: URL
  var file: URL
  var sha256: String
  var release: String
  var repository: String
}

enum QingTypeDownloads {
  static func metadataConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 10
    configuration.timeoutIntervalForResource = 15
    configuration.waitsForConnectivity = false
    return configuration
  }

  static func downloadConfiguration(options: QingTypeDownloadOptions = .default) -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = options.requestTimeout
    // Slow connections downloading large assets (such as the ~400 MB Wanxiang
    // model) must not be aborted at 30 minutes while bytes are still arriving.
    configuration.timeoutIntervalForResource = 7 * 24 * 3600
    configuration.waitsForConnectivity = false
    configuration.httpMaximumConnectionsPerHost = max(6, options.maxConcurrency ?? 6)
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    return configuration
  }

  static func release(repository: String, tag: String, filename: String, session: URLSession? = nil) async throws -> QingTypeRelease {
    let ice = repository == QingTypeRimeIceUpdates.repository && tag == "latest" && filename == QingTypeRimeIceUpdates.filename
    let model = repository == QingTypeWanxiang.repository && tag == "LTS" &&
      ["wanxiang-lts-zh-hans.gram", "wanxiang-lts-zh-hant.gram"].contains(filename)
    guard ice || model else { throw SettingsError.invalid("未知的组件来源。") }
    let suffix = ice ? "latest" : "tags/LTS"
    return try await QingTypeGitHubReleases.fetch(path: "\(repository)/releases/\(suffix)", session: session) { source in
      let version = ice ? try await source.latestIceTag() : tag
      return try await source.asset(repository: repository, tag: version, name: filename,
                                    limit: ice ? QingTypeRimeIceUpdates.downloadLimit : QingTypeWanxiang.downloadLimit)
    }
  }

  static func download(repository: String, tag: String, filename: String, limit: Int64,
                       progress: @escaping @Sendable (QingTypeTransferProgress) -> Void = { _ in }) async throws -> QingTypeDownloadedAsset {
    let release = try await release(repository: repository, tag: tag, filename: filename)
    guard let asset = release.assets.first(where: { $0.name == filename }),
          filename == URL(fileURLWithPath: filename).lastPathComponent else { throw SettingsError.invalid("官方发行中没有找到所需组件。") }
    return try await download(asset: asset, repository: repository, release: release.tag_name, limit: limit, progress: progress)
  }

  static func validateDownload(_ asset: QingTypeRelease.Asset, repository: String, limit: Int64) throws -> String {
    guard ["iDvel/rime-ice", "amzxyz/rime-wanxiang-data", QingTypeAppUpdates.repository].contains(repository),
          asset.name == URL(fileURLWithPath: asset.name).lastPathComponent else { throw SettingsError.invalid("未知的下载来源。") }
    return try asset.validate(repository: repository, limit: limit)
  }

  static func download(asset: QingTypeRelease.Asset, repository: String, release: String, limit: Int64,
                       cacheDirectory: URL? = nil,
                       configuration: URLSessionConfiguration? = nil,
                       options: QingTypeDownloadOptions = .default,
                       progress: @escaping @Sendable (QingTypeTransferProgress) -> Void = { _ in }) async throws -> QingTypeDownloadedAsset {
    try await QingTypeResumableDownloader.download(
      asset: asset, repository: repository, release: release, limit: limit,
      cacheDirectory: cacheDirectory, configuration: configuration, options: options, progress: progress)
  }

  static func clearDownloadCache(sha256: String, cacheDirectory: URL? = nil) throws {
    try QingTypeResumableDownloader.clearCache(sha256: sha256, cacheDirectory: cacheDirectory)
  }
}

enum QingTypeWanxiang {
  static let repository = "amzxyz/rime-wanxiang-data"
  static let downloadLimit: Int64 = 1024 * 1024 * 1024
  struct Update {
    var release: String
    var asset: QingTypeRelease.Asset
    var installed: GrammarAsset?
  }
  static func filename(schema: String) -> String { "wanxiang-lts-zh-" + (schema == "luna_pinyin" ? "hant" : "hans") + ".gram" }
  static func checkUpdate(schema: String, models: [GrammarAsset], directory: URL) async throws -> Update {
    let release = try await QingTypeDownloads.release(repository: repository, tag: "LTS", filename: filename(schema: schema))
    try Task.checkCancellation()
    let worker = Task.detached {
      try inspect(release: release, schema: schema, models: models, directory: directory)
    }
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await worker.value
    } onCancel: { worker.cancel() }
  }

  // Inspect the same metadata that will be used for the download. LTS is a
  // mutable upstream tag; fetching it again could select a different asset.
  static func inspect(release: QingTypeRelease, schema: String, models: [GrammarAsset], directory: URL) throws -> Update {
    try QingTypePaths.checkDirectory(directory)
    guard release.tag_name == "LTS",
          let asset = release.assets.first(where: { $0.name == filename(schema: schema) }) else {
      throw SettingsError.invalid("官方发行中没有找到当前输入方案所需的万象模型。")
    }
    let hash = try asset.validate(repository: repository, limit: downloadLimit)
    var result = Update(release: release.tag_name, asset: asset, installed: nil)
    guard let model = models.first(where: { $0.id == hash && $0.sha256 == hash && $0.language == "qingtype_model_" + hash }) else { return result }
    let file = directory.appendingPathComponent("qingtype_model_\(hash).gram")
    guard FileManager.default.fileExists(atPath: file.path) else { return result }
    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard values.isRegularFile == true, values.isSymbolicLink != true else {
      throw SettingsError.invalid("本地万象模型未通过文件校验，已停止更新检查，现有文件未改动。")
    }
    guard Int64(values.fileSize ?? 0) == asset.size,
          try QingTypeContent.digest(of: file, checkingCancellation: true) == hash else { return result }
    result.installed = model
    return result
  }

  static func download(_ update: Update, progress: @escaping @Sendable (QingTypeTransferProgress) -> Void = { _ in }) async throws -> QingTypeDownloadedAsset {
    try await QingTypeDownloads.download(asset: update.asset, repository: repository, release: update.release, limit: downloadLimit, progress: progress)
  }

  static func download(schema: String, progress: @escaping @Sendable (QingTypeTransferProgress) -> Void = { _ in }) async throws -> QingTypeDownloadedAsset {
    try await QingTypeDownloads.download(repository: repository, tag: "LTS", filename: filename(schema: schema), limit: downloadLimit, progress: progress)
  }
}

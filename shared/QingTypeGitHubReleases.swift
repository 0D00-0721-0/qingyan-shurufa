import Foundation

/// Public release metadata only. Never pass credentials or a signed redirect URL
/// to the application, and never use a page as a substitute for a missing API digest.
struct QingTypeGitHubReleases {
  private let session: URLSession
  private static let invalid = SettingsError.invalid("无法读取 GitHub 官方发布信息，文件名、大小或校验信息不完整。")
  private enum Fallback: Error {
    case limited, tls, unreachable
  }

  static func fetch<T: Decodable & Sendable>(
    path: String, session provided: URLSession?,
    apiTimeout: TimeInterval = 5,
    fallback: @escaping @Sendable (Self) async throws -> T
  ) async throws -> T {
    let session = provided ?? URLSession(configuration: QingTypeDownloads.metadataConfiguration())
    defer { if provided == nil { session.invalidateAndCancel() } }
    let source = Self(session: session)
    // One deadline covers the API, release pages, redirects and HEAD combined.
    do {
      return try await withThrowingTaskGroup(of: T.self) { group in
        defer { group.cancelAll() }
        group.addTask {
          do { return try await source.apiWithTimeout(path, seconds: apiTimeout) }
          catch let reason as Fallback {
            try Task.checkCancellation()
            do { return try await fallback(source) }
            catch {
              try Task.checkCancellation()
              if (error as? URLError)?.code == .cancelled { throw CancellationError() }
              if let urlError = error as? URLError, urlError.code == .timedOut { throw urlError }
              let cause: String
              switch reason {
              case .limited: cause = "GitHub API 暂时限制请求"
              case .tls: cause = "与 GitHub API 的安全连接中断"
              case .unreachable: cause = "连接 GitHub API 超时或中断"
              }
              let detail = (error as? SettingsError)?.localizedDescription ?? "无法连接官方发布页，请检查网络或代理。"
              throw SettingsError.invalid("\(cause)。\(detail) 请稍后重试。")
            }
          }
        }
        group.addTask {
          try await Task.sleep(nanoseconds: 15_000_000_000)
          throw URLError(.timedOut)
        }
        guard let result = try await group.next() else { throw CancellationError() }
        return result
      }
    } catch let error as URLError where error.code == .timedOut {
      throw SettingsError.invalid("检查官方更新超时，请稍后重试（最长等待 15 秒）。")
    } catch let error as URLError where error.code != .cancelled {
      throw SettingsError.invalid("无法连接 GitHub，请检查网络或代理后重试。")
    } catch is DecodingError {
      throw Self.invalid
    }
  }

  private func apiWithTimeout<T: Decodable & Sendable>(_ path: String, seconds: TimeInterval) async throws -> T {
    let budget = max(0.05, seconds)
    return try await withThrowingTaskGroup(of: T.self) { group in
      defer { group.cancelAll() }
      group.addTask { try await self.api(path) }
      group.addTask {
        try await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
        throw Fallback.unreachable
      }
      guard let result = try await group.next() else { throw CancellationError() }
      return result
    }
  }

  private func api<T: Decodable>(_ path: String) async throws -> T {
    guard let url = URL(string: "https://api.github.com/repos/" + path) else { throw Self.invalid }
    let (data, response): (Data, HTTPURLResponse)
    do { (data, response) = try await request(url, accept: "application/vnd.github+json") }
    catch let error as URLError where error.code == .secureConnectionFailed { throw Fallback.tls }
    catch let error as URLError where [.timedOut, .cannotConnectToHost, .networkConnectionLost].contains(error.code) {
      throw Fallback.unreachable
    }
    guard response.url == url else { throw Self.invalid }
    if response.statusCode == 429 || (response.statusCode == 403 &&
        (response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" ||
         response.value(forHTTPHeaderField: "Retry-After") != nil)) {
      throw Fallback.limited
    }
    guard response.statusCode == 200 else { throw Self.invalid }
    return try JSONDecoder().decode(T.self, from: data)
  }

  private func request(_ url: URL, accept: String = "text/html", head: Bool = false) async throws -> (Data, HTTPURLResponse) {
    try Task.checkCancellation()
    var request = URLRequest(url: url, timeoutInterval: 10)
    request.httpMethod = head ? "HEAD" : "GET"
    request.setValue("QingType", forHTTPHeaderField: "User-Agent")
    request.setValue(accept, forHTTPHeaderField: "Accept")
    let (data, response) = try await session.data(for: request, delegate: Redirects())
    try Task.checkCancellation()
    guard let http = response as? HTTPURLResponse, data.count <= 2 * 1024 * 1024 else { throw Self.invalid }
    return (data, http)
  }

  private final class Redirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
      guard task.originalRequest?.httpMethod == "HEAD", let url = request.url,
            url.scheme == "https", url.port == nil, url.user == nil, url.password == nil,
            ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(url.host) else {
        completionHandler(nil)
        return
      }
      var next = request
      next.httpMethod = "HEAD"
      completionHandler(next)
    }
  }

  private func page(_ url: URL) async throws -> String {
    let (data, response) = try await request(url)
    guard response.statusCode == 200, response.url == url,
          let html = String(data: data, encoding: .utf8) else { throw Self.invalid }
    return html
  }

  /// Only the final canonical tag of /latest is authoritative for Rime Ice.
  func latestIceTag() async throws -> String {
    let prefix = "https://github.com/\(QingTypeRimeIceUpdates.repository)/releases/"
    let (_, response) = try await request(URL(string: prefix + "latest")!, head: true)
    let canonical = prefix + "tag/"
    guard response.statusCode == 200, let url = response.url?.absoluteString,
          url.hasPrefix(canonical) else { throw Self.invalid }
    let tag = String(url.dropFirst(canonical.count))
    guard tag.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}\z"#, options: .regularExpression) != nil else { throw Self.invalid }
    return tag
  }

  func appReleases() async throws -> [QingTypeAppRelease] {
    let repo = QingTypeAppUpdates.repository
    let releases = "https://github.com/\(repo)/releases"
    let html = try await page(URL(string: releases)!)
    // /latest excludes prereleases. Only use GitHub's own lazy asset fragments,
    // never links from release notes, then apply the same numeric version order.
    let tags = try Self.captures(#"<include-fragment(?=\s)[^>]*?\ssrc="([^"]+)""#, in: html)
    let base = releases + "/expanded_assets/"
    let versions = tags.compactMap { $0.hasPrefix(base) ? QingTypeAppVersion(tag: String($0.dropFirst(base.count))) : nil }
    guard let build = versions.max(by: { $0.compare($1) == .orderedAscending }),
          let tag = build.tag else { throw Self.invalid }
    let name = "QingType-\(build.number)-\(QingTypeAppUpdates.architecture).dmg"
    let release = try await asset(repository: repo, tag: tag, name: name, limit: QingTypeAppUpdates.downloadLimit)
    return [.init(tag_name: tag, draft: false, prerelease: tag.contains("-preview."),
                  html_url: URL(string: releases + "/tag/" + tag)!, assets: release.assets)]
  }

  private static func captures(_ pattern: String, in text: String) throws -> [String] {
    let regex = try NSRegularExpression(pattern: pattern)
    let source = text as NSString
    return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).map {
      source.substring(with: $0.range(at: 1))
    }
  }

  /// The label displays rounded MB. Obtain the exact byte count separately,
  /// retaining the canonical link and the digest from this specific asset row.
  func asset(repository: String, tag: String, name: String, limit: Int64) async throws -> QingTypeRelease {
    let base = "/\(repository)/releases/"
    let html = try await page(URL(string: "https://github.com\(base)expanded_assets/\(tag)")!)
    let path = base + "download/\(tag)/\(name)"
    guard let url = URL(string: "https://github.com" + path) else { throw Self.invalid }
    let rows = html.components(separatedBy: "</li>").dropLast().filter { $0.contains("href=\"\(path)\"") }
    guard rows.count == 1, let fragment = rows.first, let start = fragment.range(of: "<li") else { throw Self.invalid }
    let row = String(fragment[start.lowerBound...])
    guard try Self.captures(#"<li(\s|>)"#, in: row).count == 1,
          try Self.captures(#"<a(?=\s)[^>]*?\shref="([^"]+)""#, in: row) == [path] else { throw Self.invalid }
    let digests = try Self.captures(#"<clipboard-copy(?=\s)[^>]*?\svalue="(sha256:[a-f0-9]{64})""#, in: row)
    guard digests.count == 1, let digest = digests.first,
          Set(try Self.captures(#"(sha256:[a-f0-9]{64})"#, in: row)) == [digest] else { throw Self.invalid }
    let time = try Self.captures(#"<relative-time(?=\s)[^>]*?\sdatetime="([^"]+)""#, in: row).first
    let (_, response) = try await request(url, accept: "*/*", head: true)
    guard response.statusCode == 200, let final = response.url,
          final == url || (final.scheme == "https" && ["release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(final.host)),
          let length = response.value(forHTTPHeaderField: "Content-Length"),
          let size = Int64(length) else { throw Self.invalid }
    let file = QingTypeRelease.Asset(name: name, browser_download_url: url, size: size, digest: digest, updated_at: time)
    _ = try file.validate(repository: repository, limit: limit)
    return .init(tag_name: tag, assets: [file])
  }
}

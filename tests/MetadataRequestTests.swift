import Foundation

private actor HashGate {
  private var released = false
  private var continuation: CheckedContinuation<Void, Never>?
  func wait() async {
    if released { return }
    await withCheckedContinuation { continuation = $0 }
  }
  func release() {
    released = true; continuation?.resume(); continuation = nil
  }
}

private final class MetadataProtocol: URLProtocol {
  static let lock = NSLock()
  static var action: ((MetadataProtocol) -> Void)?
  static var started = false
  static var stopped = false
  static func configure(_ callback: @escaping (MetadataProtocol) -> Void) {
    lock.lock(); defer { lock.unlock() }
    action = callback; started = false; stopped = false
  }
  static func status() -> (Bool, Bool) {
    lock.lock(); defer { lock.unlock() }; return (started, stopped)
  }
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    Self.lock.lock(); Self.started = true; let action = Self.action; Self.lock.unlock()
    action?(self)
  }
  override func stopLoading() { Self.lock.lock(); Self.stopped = true; Self.lock.unlock() }
  func respond(_ status: Int, headers: [String: String] = [:], data: Data = Data("{\"tag_name\":\"LTS\",\"assets\":[]}".utf8), finalURL: URL? = nil) {
    client?.urlProtocol(self, didReceive: HTTPURLResponse(url: finalURL ?? request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
  }
}

@main
struct MetadataRequestTests {
  static func main() async throws {
    var checks = 0
    func expect(_ condition: Bool, _ name: String) throws {
      guard condition else { throw SettingsError.invalid("FAIL: \(name)") }; checks += 1
    }
    let configuration = QingTypeDownloads.metadataConfiguration()
    try expect(configuration.timeoutIntervalForRequest == 10 && configuration.timeoutIntervalForResource == 15 && !configuration.waitsForConnectivity,
               "metadata has an overall 15-second limit, not only an idle timeout")
    configuration.protocolClasses = [MetadataProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    func release() async throws -> QingTypeRelease {
      try await QingTypeDownloads.release(repository: QingTypeWanxiang.repository, tag: "LTS", filename: "wanxiang-lts-zh-hans.gram", session: session)
    }
    MetadataProtocol.configure { $0.respond(200) }
    try expect(try await release().tag_name == "LTS", "valid metadata still loads through the bounded request")
    for (code, headers, expected) in [(403, ["X-RateLimit-Remaining": "0"], "限制"), (429, [:], "限制"), (500, [:], "无法读取")] {
      MetadataProtocol.configure { $0.respond(code, headers: headers) }
      var message = ""
      do { _ = try await release() } catch { message = error.localizedDescription }
      try expect(message.contains(expected), "HTTP \(code) reports a specific failure and never claims the model is current")
    }
    MetadataProtocol.configure { $0.client?.urlProtocol($0, didFailWithError: URLError(.timedOut)) }
    var timeoutMessage = ""
    do { _ = try await release() } catch { timeoutMessage = error.localizedDescription }
    try expect(timeoutMessage.contains("超时") && timeoutMessage.contains("15"), "timeout ends with a bounded, readable error")
    MetadataProtocol.configure { item in
      precondition(item.request.url?.host == "api.github.com", "invalid metadata must not trigger fallback")
      item.respond(200, data: Data("invalid JSON".utf8))
    }
    var rejected = false
    do { _ = try await release() } catch { rejected = true }
    try expect(rejected, "malformed metadata does not continue into a download")
    MetadataProtocol.configure { _ in } // Deliberately never finish the response.
    let pending = Task { try await release() }
    for _ in 0..<100 {
      if MetadataProtocol.status().0 { break }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    try expect(MetadataProtocol.status().0, "cancellation fixture reached an active request")
    let started = Date(); pending.cancel()
    var cancelled = false
    do { _ = try await pending.value }
    catch { cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled }
    try expect(cancelled && Date().timeIntervalSince(started) < 1, "cancel immediately ends an in-flight metadata request")
    MetadataProtocol.configure { $0.respond(200) }
    try expect(try await release().tag_name == "LTS", "a cancelled check does not poison the next attempt")

    let checkDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("qingtype-ice-metadata-\(UUID())")
    try FileManager.default.createDirectory(at: checkDirectory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: checkDirectory) }
    let checksum = String(repeating: "a", count: 64)
    let iceMetadata = Data("""
      {"tag_name":"nightly","assets":[{"name":"full.zip","size":1024,"digest":"sha256:\(checksum)",
      "updated_at":"2026-10-31T12:01:58Z","browser_download_url":"https://github.com/iDvel/rime-ice/releases/download/nightly/full.zip"}]}
      """.utf8)
    MetadataProtocol.configure { request in
      if request.request.url?.path == "/repos/iDvel/rime-ice/releases/latest" { request.respond(200, data: iceMetadata) }
      else { request.respond(500) }
    }
    let ice = try await QingTypeRimeIceUpdates.check(installed: nil, directory: checkDirectory, session: session)
    try expect(!ice.upToDate && ice.asset.size == 1024 && ice.sha256 == checksum && ice.updatedAt != nil,
               "Rime Ice check returns the exact downloadable asset, size, checksum and publication time")
    try expect(try FileManager.default.contentsOfDirectory(atPath: checkDirectory.path).isEmpty,
               "Rime Ice metadata check creates no resources or backup")

    let modelName = "wanxiang-lts-zh-hans.gram"
    let modelPath = "/amzxyz/rime-wanxiang-data/releases/download/LTS/" + modelName
    let row = """
      <li><a href="\(modelPath)">model</a><clipboard-copy value="sha256:\(checksum)"></clipboard-copy>
      <span>366 MB</span><relative-time datetime="2026-12-22T09:02:27Z"></relative-time></li>
      """
    let alternate = row.replacingOccurrences(of: modelName, with: "wanxiang-lts-zh-hant.gram")
      .replacingOccurrences(of: checksum, with: String(repeating: "b", count: 64))
    func serveModel(_ html: String, status: Int = 429, length: String? = "383997996") {
      MetadataProtocol.configure { item in
        let url = item.request.url!
        if url.host == "api.github.com" {
          if status == -1200 { item.client?.urlProtocol(item, didFailWithError: URLError(.secureConnectionFailed)) }
          else { item.respond(status, headers: ["X-RateLimit-Remaining": "0"]) }
        } else if url.absoluteString == "https://github.com/amzxyz/rime-wanxiang-data/releases/expanded_assets/LTS" {
          item.respond(200, data: Data(html.utf8))
        } else if url.absoluteString == "https://github.com" + modelPath && item.request.httpMethod == "HEAD" {
          item.respond(200, headers: length.map { ["Content-Length": $0] } ?? [:], data: Data())
        } else { item.respond(404) }
      }
    }
    for code in [403, 429, -1200] {
      serveModel(alternate + row, status: code)
      let info = try await release()
      let asset = info.assets.first
      try expect(info.tag_name == "LTS" && info.assets.count == 1 && asset?.name == modelName &&
                 asset?.digest == "sha256:" + checksum && asset?.size == 383997996 && asset?.updated_at != nil,
                 "API failure \(code) selects only the matching row and uses HEAD, not rounded HTML size")
    }
    func rejectedFallback() async throws -> Bool {
      do { _ = try await release(); return false }
      catch { return error.localizedDescription.contains("限制") && error.localizedDescription.contains("稍后重试") }
    }
    for bad in [row + row, alternate, row.replacingOccurrences(of: checksum, with: "abc"),
                row.replacingOccurrences(of: modelPath, with: "https://example.invalid" + modelPath),
                row.replacingOccurrences(of: "/LTS/", with: "/other/"),
                row.replacingOccurrences(of: "</li>", with: "sha256:" + String(repeating: "f", count: 64) + "</li>"),
                row.replacingOccurrences(of: "<clipboard-copy", with: "</li><li><clipboard-copy")] {
      serveModel(bad)
      try expect(try await rejectedFallback(), "ambiguous, missing, detached or foreign metadata fails closed")
    }
    for length: String? in [nil, "0", "1073741825"] {
      serveModel(row, length: length)
      try expect(try await rejectedFallback(), "missing or unsafe exact size is rejected")
    }
    for code in [URLError.Code.serverCertificateUntrusted, .cancelled, .notConnectedToInternet] {
      MetadataProtocol.configure { item in
        precondition(item.request.url?.host == "api.github.com", "unexpected fallback")
        item.client?.urlProtocol(item, didFailWithError: URLError(code))
      }
      var failed = false
      do { _ = try await release() } catch { failed = true }
      try expect(failed, "no fallback for certificate issues, cancellation or offline mode")
    }

    MetadataProtocol.configure { item in
      let url = item.request.url!
      switch url.path {
      case "/repos/iDvel/rime-ice/releases/latest": item.respond(429)
      case "/iDvel/rime-ice/releases/latest":
        precondition(item.request.httpMethod == "HEAD")
        item.respond(200, data: Data(), finalURL: URL(string: "https://github.com/iDvel/rime-ice/releases/tag/nightly"))
      case "/iDvel/rime-ice/releases/expanded_assets/nightly":
        item.respond(200, data: Data(row.replacingOccurrences(of: modelPath, with: "/iDvel/rime-ice/releases/download/nightly/full.zip").utf8))
      case "/iDvel/rime-ice/releases/download/nightly/full.zip":
        precondition(item.request.httpMethod == "HEAD")
        item.respond(200, headers: ["Content-Length": "12345"], data: Data())
      default: item.respond(404)
      }
    }
    let icePage = try await QingTypeRimeIceUpdates.check(installed: nil, directory: checkDirectory, session: session)
    try expect(icePage.release == "nightly" && icePage.asset.size == 12345 && icePage.sha256 == checksum,
               "Rime Ice resolves the current official tag before selecting full.zip")

    let repo = QingTypeAppUpdates.repository
    let tag = "v0.9.0-preview.10"
    let dmg = "QingType-0.9.0-arm64.dmg"
    let appPath = "/\(repo)/releases/download/\(tag)/\(dmg)"
    MetadataProtocol.configure { item in
      let url = item.request.url!
      switch url.path {
      case "/repos/\(repo)/releases": item.respond(403, headers: ["X-RateLimit-Remaining": "0"])
      case "/\(repo)/releases":
        let list = ["\(repo)/releases/expanded_assets/\(tag)", "\(repo)/releases/expanded_assets/v0.9.0-preview.2",
                    "someone/else/releases/expanded_assets/v9.9.9"]
          .map { "<include-fragment src=\"https://github.com/\($0)\"></include-fragment>" }.joined()
        item.respond(200, data: Data(list.utf8))
      case "/\(repo)/releases/expanded_assets/\(tag)":
        item.respond(200, data: Data(row.replacingOccurrences(of: modelPath, with: appPath).utf8))
      case appPath:
        precondition(item.request.httpMethod == "HEAD")
        item.respond(200, headers: ["Content-Length": "23456"], data: Data())
      default: item.respond(404)
      }
    }
    let app = try await QingTypeAppUpdates.check(session: session)
    try expect(app?.tag == tag && app?.asset.name == dmg && app?.asset.size == 23456,
               "app page keeps numeric preview order and rejects links for other repositories")

    MetadataProtocol.configure { item in
      if item.request.url?.host == "api.github.com" { item.respond(429) }
      else { item.client?.urlProtocol(item, didFailWithError: URLError(.cancelled)) }
    }
    var fallbackCancelled = false
    do { _ = try await release() } catch is CancellationError { fallbackCancelled = true }
    try expect(fallbackCancelled, "a cancelled release page must not become a rate limit message")

    MetadataProtocol.configure { item in
      precondition(item.request.url?.host == "api.github.com", "a forbidden response is not necessarily a rate limit")
      item.respond(403)
    }
    var forbidden = false
    do { _ = try await release() } catch { forbidden = !error.localizedDescription.contains("限制") }
    try expect(forbidden, "ordinary 403 does not enter the fallback path")

    MetadataProtocol.configure { item in
      item.client?.urlProtocol(item, didFailWithError: URLError(.secureConnectionFailed))
    }
    var tlsMessage = ""
    do { _ = try await release() } catch { tlsMessage = error.localizedDescription }
    try expect(tlsMessage.contains("安全连接") && tlsMessage.contains("代理") && tlsMessage.contains("稍后重试"),
               "failure on both hosts produces an actionable localized message")

    // API timeout or unreachable host must fall back to the official release page.
    for code in [URLError.Code.timedOut, .cannotConnectToHost, .networkConnectionLost] {
      MetadataProtocol.configure { item in
        let url = item.request.url!
        if url.host == "api.github.com" {
          item.client?.urlProtocol(item, didFailWithError: URLError(code))
        } else if url.absoluteString == "https://github.com/amzxyz/rime-wanxiang-data/releases/expanded_assets/LTS" {
          item.respond(200, data: Data(row.utf8))
        } else if url.absoluteString == "https://github.com" + modelPath && item.request.httpMethod == "HEAD" {
          item.respond(200, headers: ["Content-Length": "383997996"], data: Data())
        } else { item.respond(404) }
      }
      let recovered = try await release()
      try expect(recovered.assets.first?.size == 383997996 && recovered.assets.first?.digest == "sha256:" + checksum,
                 "API \(code.rawValue) falls back cleanly to official release page")
    }

    // A hung API connection (blackholed TCP) hits the soft API timeout and falls back within seconds.
    MetadataProtocol.configure { item in
      let url = item.request.url!
      if url.host == "api.github.com" {
        return // Deliberately hang without responding.
      } else if url.absoluteString == "https://github.com/amzxyz/rime-wanxiang-data/releases/expanded_assets/LTS" {
        item.respond(200, data: Data(row.utf8))
      } else if url.absoluteString == "https://github.com" + modelPath && item.request.httpMethod == "HEAD" {
        item.respond(200, headers: ["Content-Length": "383997996"], data: Data())
      } else { item.respond(404) }
    }
    let hangStart = Date()
    let hungRecovered: QingTypeRelease = try await QingTypeGitHubReleases.fetch(
      path: "\(QingTypeWanxiang.repository)/releases/tags/LTS", session: session, apiTimeout: 0.2
    ) { source in
      try await source.asset(repository: QingTypeWanxiang.repository, tag: "LTS", name: modelName, limit: QingTypeWanxiang.downloadLimit)
    }
    try expect(hungRecovered.assets.first?.size == 383997996 && Date().timeIntervalSince(hangStart) < 2.0,
               "blackholed API connection switches to official release page once soft API budget expires")

    MetadataProtocol.configure { item in
      item.client?.urlProtocol(item, didFailWithError: URLError(.cannotConnectToHost))
    }
    var unreachableMessage = ""
    do { _ = try await release() } catch { unreachableMessage = error.localizedDescription }
    try expect(unreachableMessage.contains("超时或中断") && unreachableMessage.contains("官方发布页"),
               "failure on both hosts after unreachable API reports actionable localized message")

    MetadataProtocol.configure { item in
      if item.request.url?.host == "api.github.com" { item.respond(429) }
      else if item.request.httpMethod == "HEAD" {
        item.respond(200, headers: ["Content-Length": "123"], data: Data(), finalURL: URL(string: "https://example.invalid/file"))
      } else { item.respond(200, data: Data(row.utf8)) }
    }
    try expect(try await rejectedFallback(), "a foreign response cannot supply the file size")

    let file = FileManager.default.temporaryDirectory.appendingPathComponent("qingtype-hash-cancel-\(UUID())")
    try Data("isolated hash cancellation fixture".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let original = try QingTypeContent.digest(of: file)
    let gate = HashGate()
    let hashTask = Task.detached { await gate.wait(); return try QingTypeContent.digest(of: file, checkingCancellation: true) }
    hashTask.cancel(); await gate.release()
    var hashCancelled = false
    do { _ = try await hashTask.value } catch is CancellationError { hashCancelled = true }
    try expect(hashCancelled, "local model hashing also honors cancellation")
    let recoveryGate = HashGate()
    let recoveryHash = Task.detached { await recoveryGate.wait(); return try QingTypeContent.digest(of: file) }
    recoveryHash.cancel(); await recoveryGate.release()
    try expect(try await recoveryHash.value == original, "recovery hashes keep their existing non-interruptible behavior")
    print("PASS: \(checks) metadata deadline, rate-limit, cancellation and hash recovery checks")
  }
}

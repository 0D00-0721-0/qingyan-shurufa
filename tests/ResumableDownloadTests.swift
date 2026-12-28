import CryptoKit
import Foundation

private final class MockDownloadProtocol: URLProtocol {
  struct RequestRecord {
    let url: URL
    let range: String?
  }

  static let lock = NSLock()
  static var handler: ((MockDownloadProtocol) -> Void)?
  static var requests: [RequestRecord] = []
  static var inFlight = 0
  static var maxInFlight = 0
  private var stopped = false
  private var activeWork: DispatchWorkItem?

  static func reset(_ handler: @escaping (MockDownloadProtocol) -> Void) {
    lock.lock()
    self.handler = handler
    requests = []
    inFlight = 0
    maxInFlight = 0
    lock.unlock()
  }

  static func recordedRequests() -> [RequestRecord] {
    lock.lock(); defer { lock.unlock() }
    return requests
  }

  static func peakConcurrency() -> Int {
    lock.lock(); defer { lock.unlock() }
    return maxInFlight
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let callback: ((MockDownloadProtocol) -> Void)? = Self.lock.withLock {
      if let url = request.url {
        Self.requests.append(.init(url: url, range: request.value(forHTTPHeaderField: "Range")))
      }
      Self.inFlight += 1
      if Self.inFlight > Self.maxInFlight { Self.maxInFlight = Self.inFlight }
      return Self.handler
    }
    DispatchQueue.global(qos: .userInitiated).async {
      callback?(self)
    }
  }

  override func stopLoading() {
    Self.lock.withLock {
      if !stopped {
        stopped = true
        Self.inFlight = max(0, Self.inFlight - 1)
      }
      activeWork?.cancel()
      activeWork = nil
    }
  }

  var isStopped: Bool {
    Self.lock.withLock { stopped }
  }

  func markFinished() {
    Self.lock.withLock {
      if !stopped {
        stopped = true
        Self.inFlight = max(0, Self.inFlight - 1)
      }
    }
  }

  func respondRedirect(to location: URL, status: Int = 302) {
    guard !isStopped, let url = request.url else { return }
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: "HTTP/1.1",
      headerFields: ["Location": location.absoluteString])!
    var next = URLRequest(url: location)
    if let range = request.value(forHTTPHeaderField: "Range") {
      next.setValue(range, forHTTPHeaderField: "Range")
    }
    markFinished()
    client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
  }

  func respondStatus(_ status: Int, headers: [String: String] = [:], body: Data = Data()) {
    guard !isStopped, let url = request.url else { return }
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if !body.isEmpty {
      client?.urlProtocol(self, didLoad: body)
    }
    markFinished()
    client?.urlProtocolDidFinishLoading(self)
  }

  func streamData(
    status: Int,
    headers: [String: String],
    payload: Data,
    sliceSize: Int = 8192,
    delayPerSlice: TimeInterval = 0,
    failAfterBytes: Int? = nil,
    failError: Error = URLError(.networkConnectionLost)
  ) {
    guard !isStopped, let url = request.url else { return }
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

    var offset = 0
    while offset < payload.count {
      if isStopped { return }
      if let failAfterBytes, offset >= failAfterBytes {
        if delayPerSlice == 0 { Thread.sleep(forTimeInterval: 0.02) }
        if isStopped { return }
        markFinished()
        client?.urlProtocol(self, didFailWithError: failError)
        return
      }
      let remaining = payload.count - offset
      let limit = failAfterBytes.map { max(0, $0 - offset) } ?? remaining
      let step = min(sliceSize, min(remaining, max(1, limit)))
      let slice = payload.subdata(in: offset..<(offset + step))
      if delayPerSlice > 0 {
        Thread.sleep(forTimeInterval: delayPerSlice)
        if isStopped { return }
      }
      client?.urlProtocol(self, didLoad: slice)
      offset += step
    }
    if isStopped { return }
    markFinished()
    client?.urlProtocolDidFinishLoading(self)
  }

  func fail(with error: Error) {
    guard !isStopped else { return }
    markFinished()
    client?.urlProtocol(self, didFailWithError: error)
  }
}

private func parseRangeHeader(_ header: String?, total: Int) -> (Int, Int)? {
  guard let header, header.hasPrefix("bytes=") else { return nil }
  let body = header.dropFirst(6)
  let parts = body.split(separator: "-", omittingEmptySubsequences: false)
  guard parts.count == 2, let start = Int(parts[0]), start >= 0, start < total else { return nil }
  let end = parts[1].isEmpty ? (total - 1) : (Int(parts[1]) ?? -1)
  guard end >= start, end < total else { return nil }
  return (start, end)
}

private func makeFixturePayload(byteCount: Int) -> (data: Data, sha256: String) {
  var bytes = [UInt8](repeating: 0, count: byteCount)
  var state: UInt64 = 0x51_49_4E_47_54_59_50_45
  for i in 0..<byteCount {
    state = state &* 6364136223846793005 &+ 1442695040888963407
    bytes[i] = UInt8((state >> 56) & 0xff)
  }
  let data = Data(bytes)
  let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  return (data, digest)
}

private final class ProgressCollector: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [QingTypeTransferProgress] = []
  func append(_ item: QingTypeTransferProgress) {
    lock.withLock { items.append(item) }
  }
  func snapshot() -> [QingTypeTransferProgress] {
    lock.withLock { items }
  }
}

@main
struct ResumableDownloadTests {
  static func main() async throws {
    let fm = FileManager.default
    let runID = UUID()
    let root = fm.temporaryDirectory.appendingPathComponent("qingtype-resumable-tests-\(runID)")
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }

    var checks = 0
    func expect(_ condition: Bool, _ name: String) throws {
      guard condition else { throw SettingsError.invalid("FAIL: \(name)") }
      checks += 1
    }

    // 1. Download configuration removes the 30-minute resource timeout ceiling.
    let downloadConfig = QingTypeDownloads.downloadConfiguration()
    try expect(downloadConfig.timeoutIntervalForResource > 1800 && downloadConfig.timeoutIntervalForResource >= 86400,
               "download configuration removes the 30-minute resource timeout ceiling")
    try expect(downloadConfig.timeoutIntervalForRequest == 30 && !downloadConfig.waitsForConnectivity && downloadConfig.httpMaximumConnectionsPerHost >= 6 && downloadConfig.urlCache == nil,
               "download configuration uses bounded idle timeout, multi-connection support and zero URLCache")

    // 2. Content-Range parsing and redirect allowlist.
    try expect(QingTypeResumableDownloader.parseContentRange("bytes 0-99/1000") == .init(start: 0, end: 99, total: 1000),
               "valid Content-Range parses exact bounds")
    try expect(QingTypeResumableDownloader.parseContentRange("bytes 500-999/1000") == .init(start: 500, end: 999, total: 1000),
               "tail Content-Range parses exact bounds")
    for invalid in [nil, "", "bytes 0-1000/1000", "bytes 10-5/100", "bytes */100", "bytes 0-9/*", "items 0-9/100", "bytes -1-9/100"] {
      try expect(QingTypeResumableDownloader.parseContentRange(invalid) == nil, "invalid Content-Range '\(invalid ?? "nil")' is rejected")
    }
    for allowed in [
      "https://github.com/amzxyz/rime-wanxiang-data/releases/download/LTS/model.gram",
      "https://release-assets.githubusercontent.com/github-production-release-asset/123?sig=abc",
      "https://objects.githubusercontent.com/github-production-release-asset-2e65be/456"
    ] {
      try expect(QingTypeResumableDownloader.isAllowedDownloadURL(URL(string: allowed)!), "official GitHub download host allowed: \(allowed)")
    }
    for blocked in [
      "http://github.com/a/b",
      "https://evilgithubusercontent.com/a/b",
      "https://example.com/model.gram",
      "https://user:pass@github.com/a/b",
      "https://github.com:8443/a/b",
      "https://.githubusercontent.com/a/b"
    ] {
      try expect(!QingTypeResumableDownloader.isAllowedDownloadURL(URL(string: blocked)!), "untrusted download URL blocked: \(blocked)")
    }

    // 3. Speed estimator and ETA formatting.
    var estimator = QingTypeTransferSpeedEstimator(windowSeconds: 5.0)
    let initialSnap = estimator.snapshot(remainingBytes: 1_000_000, at: 10.0)
    try expect(initialSnap.bytesPerSecond == nil && initialSnap.remainingSeconds == nil,
               "speed estimator reports nil before any bytes arrive in this session")
    estimator.record(bytes: 500_000, at: 10.0)
    estimator.record(bytes: 500_000, at: 11.0)
    let activeSnap = estimator.snapshot(remainingBytes: 2_000_000, at: 11.0)
    try expect((activeSnap.bytesPerSecond ?? 0) > 500_000 && (activeSnap.remainingSeconds ?? 0) > 1.0 && (activeSnap.remainingSeconds ?? 0) < 5.0,
               "speed estimator computes realistic speed and remaining time")
    // After 6s of stall, speed decays toward zero and ETA clears once speed drops below 1 B/s.
    var stalledSnap = estimator.snapshot(remainingBytes: 2_000_000, at: 17.0)
    for t in stride(from: 18.0, through: 35.0, by: 1.0) {
      stalledSnap = estimator.snapshot(remainingBytes: 2_000_000, at: t)
    }
    try expect((stalledSnap.bytesPerSecond ?? 1) == 0 && stalledSnap.remainingSeconds == nil,
               "stalled transfer decays speed to zero instead of sticking at old peak")
    try expect(QingTypeTransferProgress.formattedRemaining(nil) == nil, "nil ETA formats as nil")
    try expect(QingTypeTransferProgress.formattedRemaining(0.6) == "即将完成", "sub-second ETA says 即将完成")
    try expect(QingTypeTransferProgress.formattedRemaining(5.0) == "剩余约 5 秒", "seconds ETA formats accurately")
    try expect(QingTypeTransferProgress.formattedRemaining(59.2) == "剩余约 1 分钟", "59.2s rounds up cleanly to 1 minute")
    try expect(QingTypeTransferProgress.formattedRemaining(125.0) == "剩余约 2 分 5 秒", "minutes and seconds format cleanly")
    try expect(QingTypeTransferProgress.formattedRemaining(3600.0) == "剩余约 1 小时", "exact hours omit zero minutes")
    try expect(QingTypeTransferProgress.formattedRemaining(3661.0) == "剩余约 1 小时 2 分", "hours and minutes round up cleanly")
    try expect(QingTypeTransferProgress.formattedRemaining(200_000.0) == "剩余时间较长", "extreme ETA shows bounded copy")
    let resumedProgress = QingTypeTransferProgress(received: 100, total: 200, bytesPerSecond: nil, estimatedRemainingSeconds: nil, resumedBytes: 100)
    try expect(resumedProgress.sizeSummary.contains("已续传") && resumedProgress.transferSummary == "正在连接…",
               "resumed progress displays resumed marker and connecting hint before new bytes arrive")
    let zeroProgress = QingTypeTransferProgress(received: 0, total: 24_500_000, bytesPerSecond: 0)
    try expect(zeroProgress.sizeSummary.hasPrefix("0 B / ") && QingTypeTransferProgress.formattedSpeed(0) == "0 B/s",
               "zero byte counts and zero speed avoid localized 'Zero KB' phrasing")

    // Helper to construct isolated mock config and asset.
    let repo = QingTypeWanxiang.repository
    let assetName = "wanxiang-lts-zh-hans.gram"
    let officialURL = URL(string: "https://github.com/\(repo)/releases/download/LTS/\(assetName)")!
    let cdnURL = URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/1?sig=fresh")!

    func mockConfig(options: QingTypeDownloadOptions) -> URLSessionConfiguration {
      let cfg = QingTypeDownloads.downloadConfiguration(options: options)
      cfg.protocolClasses = [MockDownloadProtocol.self]
      return cfg
    }

    let fixture = makeFixturePayload(byteCount: 256 * 1024) // 256 KiB -> 8 chunks of 32 KiB
    let asset = QingTypeRelease.Asset(
      name: assetName, browser_download_url: officialURL,
      size: Int64(fixture.data.count), digest: "sha256:" + fixture.sha256)

    let resumeOptions = QingTypeDownloadOptions(
      chunkSize: 32 * 1024, maxConcurrency: 2, requestTimeout: 10, stallTimeout: 10,
      maxConsecutiveFailuresPerChunk: 3, retryBaseDelay: 0.02, progressInterval: 0.05, statePersistInterval: 0.05)
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--resume-fixture",
       let parent = UUID(uuidString: CommandLine.arguments[2]) {
      let cacheDir = fm.temporaryDirectory.appendingPathComponent("qingtype-resumable-tests-\(parent)/cache-resume")
      let options = resumeOptions
      let stateURL = cacheDir.appendingPathComponent("\(fixture.sha256).json")
      let savedBytes = try JSONDecoder().decode(QingTypeDownloadState.self, from: Data(contentsOf: stateURL)).totalWritten
      // Resume download and verify completed bytes are not requested again.
      let resumeProgress = ProgressCollector()
      let bytesServedLock = NSLock()
      var bytesServedOnResume: Int64 = 0
      MockDownloadProtocol.reset { proto in
        guard let url = proto.request.url else { proto.fail(with: URLError(.badURL)); return }
        if url == officialURL {
          proto.respondRedirect(to: cdnURL)
          return
        }
        guard let (start, end) = parseRangeHeader(proto.request.value(forHTTPHeaderField: "Range"), total: fixture.data.count) else {
          proto.respondStatus(400)
          return
        }
        let chunk = fixture.data.subdata(in: start..<(end + 1))
        bytesServedLock.withLock { bytesServedOnResume += Int64(chunk.count) }
        proto.streamData(
          status: 206,
          headers: ["Content-Range": "bytes \(start)-\(end)/\(fixture.data.count)", "Content-Length": "\(chunk.count)"],
          payload: chunk, sliceSize: 8 * 1024, delayPerSlice: 0.01)
      }

      let resumed = try await QingTypeDownloads.download(
        asset: asset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
        cacheDirectory: cacheDir, configuration: mockConfig(options: options), options: options
      ) { resumeProgress.append($0) }
      defer { try? fm.removeItem(at: resumed.directory) }

      try expect(try Data(contentsOf: resumed.file) == fixture.data,
                 "resumed download produces byte-identical verified file")
      let expectedRemaining = Int64(fixture.data.count) - savedBytes
      let served = bytesServedLock.withLock { bytesServedOnResume }
      try expect(served == expectedRemaining,
                 "resume only transfers remaining bytes (\(served) == \(expectedRemaining)), never redownloading completed chunks")
      let firstResumeEvent = resumeProgress.snapshot().first
      try expect(firstResumeEvent?.received == savedBytes && firstResumeEvent?.resumedBytes == savedBytes && firstResumeEvent?.bytesPerSecond == nil,
                 "initial resume progress shows saved offset immediately without inflating live speed")
      print("PASS: fresh process resumed only the remaining bytes and verified the complete fixture")
      return
    }

    // 4. Multi-chunk concurrent download with 302 redirect, live progress/speed/ETA and cache cleanup.
    do {
      let cacheDir = root.appendingPathComponent("cache-concurrent")
      let options = QingTypeDownloadOptions(
        chunkSize: 32 * 1024, maxConcurrency: 4, requestTimeout: 10, stallTimeout: 10,
        maxConsecutiveFailuresPerChunk: 3, retryBaseDelay: 0.02, progressInterval: 0.05, statePersistInterval: 0.1)
      let progressEvents = ProgressCollector()

      MockDownloadProtocol.reset { proto in
        guard let url = proto.request.url else { proto.fail(with: URLError(.badURL)); return }
        if url == officialURL {
          proto.respondRedirect(to: cdnURL)
          return
        }
        guard url == cdnURL,
              let (start, end) = parseRangeHeader(proto.request.value(forHTTPHeaderField: "Range"), total: fixture.data.count) else {
          proto.respondStatus(400)
          return
        }
        let chunk = fixture.data.subdata(in: start..<(end + 1))
        proto.streamData(
          status: 206,
          headers: [
            "Content-Range": "bytes \(start)-\(end)/\(fixture.data.count)",
            "Content-Length": "\(chunk.count)"
          ],
          payload: chunk,
          sliceSize: 8 * 1024,
          delayPerSlice: 0.025
        )
      }

      let result = try await QingTypeDownloads.download(
        asset: asset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
        cacheDirectory: cacheDir, configuration: mockConfig(options: options), options: options
      ) { progressEvents.append($0) }
      defer { try? fm.removeItem(at: result.directory) }

      let downloadedBytes = try Data(contentsOf: result.file)
      try expect(downloadedBytes == fixture.data && result.sha256 == fixture.sha256,
                 "concurrent chunked download assembles exact verified bytes")
      try expect(MockDownloadProtocol.peakConcurrency() >= 2,
                 "concurrent chunk download keeps multiple range requests in flight simultaneously")
      let reqs = MockDownloadProtocol.recordedRequests()
      let githubReqs = reqs.filter { $0.url == officialURL }.count
      let cdnReqs = reqs.filter { $0.url == cdnURL }.count
      try expect(githubReqs == 1 && cdnReqs == 8,
                 "subsequent chunks reuse the resolved CDN URL instead of repeatedly hitting github.com")
      let events = progressEvents.snapshot()
      try expect(events.count >= 3, "download progress callback fires repeatedly during transfer")
      try expect(events.contains { $0.received > 0 && $0.received < $0.total },
                 "intermediate progress values are reported before completion")
      try expect(events.contains { ($0.bytesPerSecond ?? 0) > 0 && $0.estimatedRemainingSeconds != nil },
                 "live transfer speed and remaining time are reported during download")
      try expect(events.last?.received == Int64(fixture.data.count) && events.last?.fraction == 1.0,
                 "final progress reaches 100%")
      let leftovers = try fm.contentsOfDirectory(atPath: cacheDir.path)
      try expect(leftovers.isEmpty, "completed download cleans up .part, .json and .lock cache files")
    }

    // 5. Resumable download: cancel mid-flight (with partial chunk progress), resume without re-downloading completed bytes.
    do {
      let cacheDir = root.appendingPathComponent("cache-resume")
      let options = resumeOptions

      let signalLock = NSLock()
      var reachedHalf = false
      MockDownloadProtocol.reset { proto in
        guard let url = proto.request.url else { proto.fail(with: URLError(.badURL)); return }
        if url == officialURL {
          proto.respondRedirect(to: cdnURL)
          return
        }
        guard let (start, end) = parseRangeHeader(proto.request.value(forHTTPHeaderField: "Range"), total: fixture.data.count) else {
          proto.respondStatus(400)
          return
        }
        // Serve first 3 chunks (0..<96 KiB) completely, deliver half of chunk 3 (96 KiB..<112 KiB), then wait for cancel.
        if start < 96 * 1024 {
          let chunk = fixture.data.subdata(in: start..<(end + 1))
          proto.streamData(
            status: 206,
            headers: ["Content-Range": "bytes \(start)-\(end)/\(fixture.data.count)", "Content-Length": "\(chunk.count)"],
            payload: chunk, sliceSize: 8 * 1024, delayPerSlice: 0.005)
        } else if start == 96 * 1024 {
          let firstHalf = fixture.data.subdata(in: start..<(start + 16 * 1024))
          let response = HTTPURLResponse(
            url: url, statusCode: 206, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes \(start)-\(end)/\(fixture.data.count)", "Content-Length": "\(end - start + 1)"])!
          proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
          proto.client?.urlProtocol(proto, didLoad: firstHalf)
          signalLock.withLock { reachedHalf = true }
          while !proto.isStopped { Thread.sleep(forTimeInterval: 0.01) }
        } else {
          while !proto.isStopped { Thread.sleep(forTimeInterval: 0.01) }
        }
      }

      let firstTask = Task {
        try await QingTypeDownloads.download(
          asset: asset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
          cacheDirectory: cacheDir, configuration: mockConfig(options: options), options: options)
      }
      let deadline = Date().addingTimeInterval(5)
      while Date() < deadline {
        if signalLock.withLock({ reachedHalf }) { break }
        try await Task.sleep(nanoseconds: 20_000_000)
      }
      let gotHalf = signalLock.withLock { reachedHalf }
      if !gotHalf {
        firstTask.cancel()
        let reqSummary = MockDownloadProtocol.recordedRequests().map { "\($0.url.host ?? "?") [\($0.range ?? "none")]" }
        var taskErr = "none"
        do { _ = try await firstTask.value } catch { taskErr = "\(error)" }
        throw SettingsError.invalid("FAIL: did not reach partial chunk; reqs=\(reqSummary), err=\(taskErr)")
      }
      try expect(gotHalf, "first download attempt reached partial-chunk boundary before cancel")
      // Allow delegate queue to finish writing the delivered 16 KiB slice before cancelling.
      try await Task.sleep(nanoseconds: 100_000_000)
      firstTask.cancel()
      var wasCancelled = false
      do { _ = try await firstTask.value }
      catch { wasCancelled = error is CancellationError || (error as? URLError)?.code == .cancelled }
      try expect(wasCancelled, "cancelling an active download ends cleanly with cancellation")

      let stateURL = cacheDir.appendingPathComponent("\(fixture.sha256).json")
      let partURL = cacheDir.appendingPathComponent("\(fixture.sha256).part")
      try expect(fm.fileExists(atPath: stateURL.path) && fm.fileExists(atPath: partURL.path),
                 "cancelled download preserves .part data and .json resume state")
      let savedState = try JSONDecoder().decode(QingTypeDownloadState.self, from: Data(contentsOf: stateURL))
      let savedBytes = savedState.totalWritten
      try expect(savedBytes >= 96 * 1024 + 16 * 1024 && savedBytes < Int64(fixture.data.count),
                 "saved resume state retains completed chunks and mid-chunk written bytes (\(savedBytes))")

      // A new process cannot rely on retained URLSession or in-memory offsets.
      let child = Process()
      child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      child.arguments = ["--resume-fixture", runID.uuidString]
      try child.run()
      child.waitUntilExit()
      try expect(child.terminationStatus == 0, "a fresh process resumes a partially written chunk from disk")
      try expect(!fm.fileExists(atPath: stateURL.path) && !fm.fileExists(atPath: partURL.path),
                 "cross-process completion removes both partial files")
    }

    // 6. Fault tolerance: mid-chunk disconnect, stall watchdog timeout, expired CDN 403 refresh, and HTTP 503 retry.
    do {
      let cacheDir = root.appendingPathComponent("cache-recovery")
      let options = QingTypeDownloadOptions(
        chunkSize: 64 * 1024, maxConcurrency: 2, requestTimeout: 5, stallTimeout: 0.25,
        maxConsecutiveFailuresPerChunk: 4, retryBaseDelay: 0.02, progressInterval: 0.05, statePersistInterval: 0.1)
      let expiredCDN = URL(string: "https://release-assets.githubusercontent.com/asset/1?sig=expired")!
      let refreshedCDN = URL(string: "https://release-assets.githubusercontent.com/asset/1?sig=refreshed")!

      let faultLock = NSLock()
      var redirectCount = 0
      var droppedChunk0Once = false
      var stalledChunk1Once = false
      var returned503Chunk2Once = false
      var expiredCDN403Once = false

      MockDownloadProtocol.reset { proto in
        guard let url = proto.request.url else { proto.fail(with: URLError(.badURL)); return }
        if url == officialURL {
          let target: URL = faultLock.withLock {
            redirectCount += 1
            return redirectCount == 1 ? expiredCDN : refreshedCDN
          }
          proto.respondRedirect(to: target)
          return
        }
        guard let (start, end) = parseRangeHeader(proto.request.value(forHTTPHeaderField: "Range"), total: fixture.data.count) else {
          proto.respondStatus(400)
          return
        }

        // Simulate expired signed CDN URL on chunk 3 (192 KiB).
        if url == expiredCDN && start == 192 * 1024 {
          let trigger403 = faultLock.withLock {
            if !expiredCDN403Once { expiredCDN403Once = true; return true }
            return false
          }
          if trigger403 {
            proto.respondStatus(403)
            return
          }
        }
        // Simulate HTTP 503 on chunk 2 (128 KiB).
        if start == 128 * 1024 {
          let trigger503 = faultLock.withLock {
            if !returned503Chunk2Once { returned503Chunk2Once = true; return true }
            return false
          }
          if trigger503 {
            proto.respondStatus(503)
            return
          }
        }
        // Simulate silent stall on chunk 1 (64 KiB) to verify stall watchdog.
        if start == 64 * 1024 {
          let triggerStall = faultLock.withLock {
            if !stalledChunk1Once { stalledChunk1Once = true; return true }
            return false
          }
          if triggerStall {
            while !proto.isStopped { Thread.sleep(forTimeInterval: 0.01) }
            return
          }
        }
        // Simulate mid-chunk connection reset on chunk 0 after 20 KiB.
        let chunk = fixture.data.subdata(in: start..<(end + 1))
        if start == 0 {
          let triggerDrop = faultLock.withLock {
            if !droppedChunk0Once { droppedChunk0Once = true; return true }
            return false
          }
          if triggerDrop {
            proto.streamData(
              status: 206,
              headers: ["Content-Range": "bytes \(start)-\(end)/\(fixture.data.count)", "Content-Length": "\(chunk.count)"],
              payload: chunk, sliceSize: 10 * 1024, delayPerSlice: 0.005, failAfterBytes: 20 * 1024)
            return
          }
        }
        proto.streamData(
          status: 206,
          headers: ["Content-Range": "bytes \(start)-\(end)/\(fixture.data.count)", "Content-Length": "\(chunk.count)"],
          payload: chunk, sliceSize: 16 * 1024, delayPerSlice: 0.002)
      }

      let recovered = try await QingTypeDownloads.download(
        asset: asset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
        cacheDirectory: cacheDir, configuration: mockConfig(options: options), options: options)
      defer { try? fm.removeItem(at: recovered.directory) }

      try expect(try Data(contentsOf: recovered.file) == fixture.data,
                 "download recovers from mid-chunk drop, stall timeout, HTTP 503 and expired CDN 403")
      let sawRefreshed = MockDownloadProtocol.recordedRequests().contains { $0.url == refreshedCDN }
      let sawChunk0Resume = MockDownloadProtocol.recordedRequests().contains { $0.range == "bytes=20480-65535" }
      try expect(sawRefreshed, "expired CDN 403 refreshes redirected URL from github.com")
      try expect(sawChunk0Resume, "dropped chunk retries from exact in-chunk offset instead of restarting chunk 0")
    }

    // 7. Full-stream 200 OK fallback when server ignores Range (including when stale resume cache existed).
    do {
      let cacheDir = root.appendingPathComponent("cache-fallback-200")
      let options = QingTypeDownloadOptions(
        chunkSize: 64 * 1024, maxConcurrency: 4, requestTimeout: 10, stallTimeout: 10,
        maxConsecutiveFailuresPerChunk: 2, retryBaseDelay: 0.02, progressInterval: 0.05, statePersistInterval: 0.1)

      // Seed a partial resume state at chunk 0 to ensure 200 OK fallback resets cleanly instead of corrupting offsets.
      try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
      var seeded = QingTypeDownloadState.fresh(
        sha256: fixture.sha256, totalBytes: Int64(fixture.data.count),
        repository: repo, assetName: assetName, chunkSize: 64 * 1024)
      seeded.chunks[0].written = 64 * 1024
      try Data(repeating: 0xFF, count: fixture.data.count).write(to: cacheDir.appendingPathComponent("\(fixture.sha256).part"))
      try JSONEncoder().encode(seeded).write(to: cacheDir.appendingPathComponent("\(fixture.sha256).json"))

      let progressEvents = ProgressCollector()
      MockDownloadProtocol.reset { proto in
        proto.streamData(
          status: 200,
          headers: ["Content-Length": "\(fixture.data.count)"],
          payload: fixture.data, sliceSize: 32 * 1024, delayPerSlice: 0.005)
      }

      let result = try await QingTypeDownloads.download(
        asset: asset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
        cacheDirectory: cacheDir, configuration: mockConfig(options: options), options: options
      ) { progressEvents.append($0) }
      defer { try? fm.removeItem(at: result.directory) }

      try expect(try Data(contentsOf: result.file) == fixture.data,
                 "server returning 200 OK falls back cleanly to verified single-stream download without offset corruption")
      try expect(MockDownloadProtocol.recordedRequests().count == 1,
                 "200 OK fallback reuses the initial response stream with zero wasted connections")
      try expect(progressEvents.snapshot().last?.fraction == 1.0,
                 "200 OK fallback still emits live progress up to 100%")
    }

    // 8. Exhausted network failures keep resume cache and report actionable message.
    do {
      let cacheDir = root.appendingPathComponent("cache-offline-preserve")
      let options = QingTypeDownloadOptions(
        chunkSize: 64 * 1024, maxConcurrency: 1, requestTimeout: 5, stallTimeout: 5,
        maxConsecutiveFailuresPerChunk: 2, retryBaseDelay: 0.01, progressInterval: 0.05, statePersistInterval: 0.1)

      var calls = 0
      MockDownloadProtocol.reset { proto in
        calls += 1
        if calls == 1 {
          let chunk = fixture.data.subdata(in: 0..<(64 * 1024))
          proto.streamData(
            status: 206,
            headers: ["Content-Range": "bytes 0-65535/\(fixture.data.count)", "Content-Length": "\(chunk.count)"],
            payload: chunk, sliceSize: 32 * 1024, delayPerSlice: 0)
        } else {
          proto.fail(with: URLError(.secureConnectionFailed))
        }
      }

      var errorMessage = ""
      do {
        _ = try await QingTypeDownloads.download(
          asset: asset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
          cacheDirectory: cacheDir, configuration: mockConfig(options: options), options: options)
      } catch { errorMessage = error.localizedDescription }
      try expect(errorMessage.contains("安全连接") && errorMessage.contains("已保存当前进度"),
                 "persistent TLS failure explains saved progress and keeps existing settings safe")
      let stateURL = cacheDir.appendingPathComponent("\(fixture.sha256).json")
      let saved = try JSONDecoder().decode(QingTypeDownloadState.self, from: Data(contentsOf: stateURL))
      try expect(saved.totalWritten == 64 * 1024, "failed download retains completed chunk progress on disk")
    }

    // 9. Already-complete cached file finishes with zero network traffic; corrupted cache is purged on checksum mismatch.
    do {
      let cacheDir = root.appendingPathComponent("cache-complete-and-corrupt")
      try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
      var complete = QingTypeDownloadState.fresh(
        sha256: fixture.sha256, totalBytes: Int64(fixture.data.count),
        repository: repo, assetName: assetName, chunkSize: 64 * 1024)
      for idx in complete.chunks.indices { complete.chunks[idx].written = complete.chunks[idx].length }
      try fixture.data.write(to: cacheDir.appendingPathComponent("\(fixture.sha256).part"))
      try JSONEncoder().encode(complete).write(to: cacheDir.appendingPathComponent("\(fixture.sha256).json"))

      let options = QingTypeDownloadOptions(chunkSize: 64 * 1024, maxConcurrency: 2)
      MockDownloadProtocol.reset { proto in proto.respondStatus(500) }

      let verified = try await QingTypeDownloads.download(
        asset: asset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
        cacheDirectory: cacheDir, configuration: mockConfig(options: options), options: options)
      defer { try? fm.removeItem(at: verified.directory) }
      try expect(MockDownloadProtocol.recordedRequests().isEmpty && (try Data(contentsOf: verified.file) == fixture.data),
                 "already-complete cached download verifies and completes with zero network requests")

      // Corrupt cached bytes -> checksum failure must delete bad cache files so retries never loop on corrupt data.
      var badBytes = fixture.data
      badBytes[10] ^= 0xFF
      try badBytes.write(to: cacheDir.appendingPathComponent("\(fixture.sha256).part"))
      try JSONEncoder().encode(complete).write(to: cacheDir.appendingPathComponent("\(fixture.sha256).json"))
      var mismatchFailed = false
      do {
        _ = try await QingTypeDownloads.download(
          asset: asset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
          cacheDirectory: cacheDir, configuration: mockConfig(options: options), options: options)
      } catch { mismatchFailed = error.localizedDescription.contains("SHA-256") }
      try expect(mismatchFailed && !fm.fileExists(atPath: cacheDir.appendingPathComponent("\(fixture.sha256).part").path) &&
                 !fm.fileExists(atPath: cacheDir.appendingPathComponent("\(fixture.sha256).json").path),
                 "checksum mismatch purges corrupt resume cache files before reporting error")
    }

    // 10. Security boundaries: untrusted redirect, untrusted TLS cert, stale-hash cache pruning, and symlink cache rejection.
    do {
      let cacheDir = root.appendingPathComponent("cache-security")
      let options = QingTypeDownloadOptions(chunkSize: 64 * 1024, maxConcurrency: 2, maxConsecutiveFailuresPerChunk: 2, retryBaseDelay: 0.01)

      // Seed an obsolete partial cache for the same component with an older SHA-256.
      try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
      let oldHash = String(repeating: "c", count: 64)
      let oldState = QingTypeDownloadState.fresh(sha256: oldHash, totalBytes: 1024, repository: repo, assetName: assetName, chunkSize: 1024)
      try Data(repeating: 0, count: 1024).write(to: cacheDir.appendingPathComponent("\(oldHash).part"))
      try JSONEncoder().encode(oldState).write(to: cacheDir.appendingPathComponent("\(oldHash).json"))

      // Untrusted redirect must be refused immediately without retries.
      MockDownloadProtocol.reset { proto in
        proto.respondRedirect(to: URL(string: "https://evil.example.com/model.gram")!)
      }
      var redirectRejected = false
      do {
        _ = try await QingTypeDownloads.download(
          asset: asset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
          cacheDirectory: cacheDir, configuration: mockConfig(options: options), options: options)
      } catch { redirectRejected = error.localizedDescription.contains("不受信任") }
      try expect(redirectRejected && MockDownloadProtocol.recordedRequests().count == 1,
                 "untrusted redirect host is rejected immediately on the first attempt")
      try expect(!fm.fileExists(atPath: cacheDir.appendingPathComponent("\(oldHash).part").path) &&
                 !fm.fileExists(atPath: cacheDir.appendingPathComponent("\(oldHash).json").path),
                 "starting a newer version of the same component prunes obsolete partial cache files")

      // Untrusted server certificate must fail closed with zero retries.
      MockDownloadProtocol.reset { proto in
        proto.fail(with: URLError(.serverCertificateUntrusted))
      }
      var certRejected = false
      do {
        _ = try await QingTypeDownloads.download(
          asset: asset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
          cacheDirectory: cacheDir, configuration: mockConfig(options: options), options: options)
      } catch { certRejected = error.localizedDescription.contains("证书") }
      try expect(certRejected && MockDownloadProtocol.recordedRequests().count == 1,
                 "untrusted TLS certificate fails closed without retrying")

      // Symlink cache directory must be rejected.
      let realTarget = root.appendingPathComponent("real-target")
      try fm.createDirectory(at: realTarget, withIntermediateDirectories: true)
      let linkedCache = root.appendingPathComponent("linked-cache")
      try fm.createSymbolicLink(at: linkedCache, withDestinationURL: realTarget)
      var symlinkRejected = false
      do {
        _ = try await QingTypeDownloads.download(
          asset: asset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
          cacheDirectory: linkedCache, configuration: mockConfig(options: options), options: options)
      } catch { symlinkRejected = true }
      try expect(symlinkRejected && (try fm.contentsOfDirectory(atPath: realTarget.path).isEmpty),
                 "symlink download cache directory is rejected without touching target")
    }

    // 11. Partial sub-range 206 responses (server caps single 206 payload smaller than requested chunk).
    do {
      let cacheDir = root.appendingPathComponent("cache-subrange")
      let options = QingTypeDownloadOptions(
        chunkSize: 64 * 1024, maxConcurrency: 2, requestTimeout: 10, stallTimeout: 10,
        maxConsecutiveFailuresPerChunk: 3, retryBaseDelay: 0.01, progressInterval: 0.05, statePersistInterval: 0.1)

      MockDownloadProtocol.reset { proto in
        guard let (start, end) = parseRangeHeader(proto.request.value(forHTTPHeaderField: "Range"), total: fixture.data.count) else {
          proto.respondStatus(400)
          return
        }
        // Cap each 206 response to at most 16 KiB regardless of requested chunk end.
        let cappedEnd = min(end, start + 16 * 1024 - 1)
        let slice = fixture.data.subdata(in: start..<(cappedEnd + 1))
        proto.streamData(
          status: 206,
          headers: ["Content-Range": "bytes \(start)-\(cappedEnd)/\(fixture.data.count)", "Content-Length": "\(slice.count)"],
          payload: slice, sliceSize: 8 * 1024, delayPerSlice: 0)
      }

      let subrangeResult = try await QingTypeDownloads.download(
        asset: asset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
        cacheDirectory: cacheDir, configuration: mockConfig(options: options), options: options)
      defer { try? fm.removeItem(at: subrangeResult.directory) }
      try expect(try Data(contentsOf: subrangeResult.file) == fixture.data && MockDownloadProtocol.recordedRequests().count == 16,
                 "shortened 206 sub-ranges continue seamlessly to assemble every chunk")
    }

    // 12. Small single-chunk file resumes via Range after mid-stream disconnect, and concurrent lock prevents clobbering.
    do {
      let small = makeFixturePayload(byteCount: 48 * 1024)
      let smallAsset = QingTypeRelease.Asset(
        name: "small.gram",
        browser_download_url: URL(string: "https://github.com/\(repo)/releases/download/LTS/small.gram")!,
        size: Int64(small.data.count), digest: "sha256:" + small.sha256)
      let cacheDir = root.appendingPathComponent("cache-small-resume")
      let options = QingTypeDownloadOptions(
        chunkSize: 128 * 1024, maxConcurrency: 4, requestTimeout: 10, stallTimeout: 10,
        maxConsecutiveFailuresPerChunk: 3, retryBaseDelay: 0.01, progressInterval: 0.05, statePersistInterval: 0.1)

      let smallLock = NSLock()
      var firstCall = true
      MockDownloadProtocol.reset { proto in
        let isFirst = smallLock.withLock {
          let value = firstCall
          firstCall = false
          return value
        }
        if isFirst {
          proto.streamData(
            status: 200,
            headers: ["Content-Length": "\(small.data.count)"],
            payload: small.data, sliceSize: 8 * 1024, delayPerSlice: 0, failAfterBytes: 16 * 1024)
        } else {
          guard let (start, end) = parseRangeHeader(proto.request.value(forHTTPHeaderField: "Range"), total: small.data.count) else {
            proto.respondStatus(400)
            return
          }
          let slice = small.data.subdata(in: start..<(end + 1))
          proto.streamData(
            status: 206,
            headers: ["Content-Range": "bytes \(start)-\(end)/\(small.data.count)", "Content-Length": "\(slice.count)"],
            payload: slice, sliceSize: 8 * 1024, delayPerSlice: 0)
        }
      }

      let smallResult = try await QingTypeDownloads.download(
        asset: smallAsset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
        cacheDirectory: cacheDir, configuration: mockConfig(options: options), options: options)
      defer { try? fm.removeItem(at: smallResult.directory) }
      try expect(try Data(contentsOf: smallResult.file) == small.data,
                 "single-chunk asset resumes via Range after mid-stream disconnect")
      let smallReqs = MockDownloadProtocol.recordedRequests()
      try expect(smallReqs.count == 2 && smallReqs[0].range == nil && smallReqs[1].range == "bytes=16384-49151",
                 "small file starts without Range and automatically resumes from exact written offset")

      // Active download lock rejects overlapping download of the exact same asset hash.
      let lockCache = root.appendingPathComponent("cache-lock")
      let lockGate = NSLock()
      var firstStarted = false
      MockDownloadProtocol.reset { proto in
        lockGate.withLock { firstStarted = true }
        while !proto.isStopped { Thread.sleep(forTimeInterval: 0.01) }
      }
      let holder = Task {
        try await QingTypeDownloads.download(
          asset: smallAsset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
          cacheDirectory: lockCache, configuration: mockConfig(options: options), options: options)
      }
      let startDeadline = Date().addingTimeInterval(3)
      while Date() < startDeadline && !lockGate.withLock({ firstStarted }) {
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      var duplicateRejected = false
      do {
        _ = try await QingTypeDownloads.download(
          asset: smallAsset, repository: repo, release: "LTS", limit: QingTypeWanxiang.downloadLimit,
          cacheDirectory: lockCache, configuration: mockConfig(options: options), options: options)
      } catch { duplicateRejected = error.localizedDescription.contains("正在进行中") }

      // Clearing cache while download still holds the lock must fail safely.
      var clearWhileActiveRejected = false
      do {
        try QingTypeDownloads.clearDownloadCache(sha256: small.sha256, cacheDirectory: lockCache)
      } catch { clearWhileActiveRejected = error.localizedDescription.contains("正在进行中") }

      holder.cancel()
      _ = try? await holder.value
      try expect(duplicateRejected, "overlapping download of the same asset hash is blocked by exclusive lock")
      try expect(clearWhileActiveRejected, "clearing cache while download is active is refused by exclusive lock")

      // After pause/cancellation completes, cancel-and-clear removes .part, .json and .lock completely.
      try expect(fm.fileExists(atPath: lockCache.appendingPathComponent("\(small.sha256).part").path),
                 "paused download retains cache until explicitly cleared")
      try QingTypeDownloads.clearDownloadCache(sha256: small.sha256, cacheDirectory: lockCache)
      try expect(try fm.contentsOfDirectory(atPath: lockCache.path).isEmpty,
                 "cancel-and-clear deletes .part, .json and .lock completely")
      // Second clear is an idempotent no-op.
      try QingTypeDownloads.clearDownloadCache(sha256: small.sha256, cacheDirectory: lockCache)
      checks += 1

      // Invalid sha256 or symlink cache directory must be rejected by clearDownloadCache.
      var invalidHashRejected = false
      do {
        try QingTypeDownloads.clearDownloadCache(sha256: "../etc/passwd", cacheDirectory: lockCache)
      } catch { invalidHashRejected = true }
      try expect(invalidHashRejected, "clearDownloadCache rejects non-SHA256 identifiers")

      let linkedClearTarget = root.appendingPathComponent("linked-clear-target")
      try fm.createDirectory(at: linkedClearTarget, withIntermediateDirectories: true)
      let sentinelFile = linkedClearTarget.appendingPathComponent("\(small.sha256).part")
      try Data("keep".utf8).write(to: sentinelFile)
      let linkedClearDir = root.appendingPathComponent("linked-clear-cache")
      try fm.createSymbolicLink(at: linkedClearDir, withDestinationURL: linkedClearTarget)
      var symlinkClearRejected = false
      do {
        try QingTypeDownloads.clearDownloadCache(sha256: small.sha256, cacheDirectory: linkedClearDir)
      } catch { symlinkClearRejected = true }
      try expect(symlinkClearRejected && fm.fileExists(atPath: sentinelFile.path),
                 "clearDownloadCache rejects symlink cache directories without removing external files")
    }

    print("PASS: \(checks) resumable chunked download, concurrency, speed/ETA, recovery and security checks")
  }
}

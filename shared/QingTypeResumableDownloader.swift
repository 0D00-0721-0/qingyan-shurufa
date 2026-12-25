import Darwin
import Foundation

struct QingTypeDownloadOptions: Sendable {
  var chunkSize: Int64? = nil
  var maxConcurrency: Int? = nil
  var requestTimeout: TimeInterval = 30
  var stallTimeout: TimeInterval = 45
  var maxConsecutiveFailuresPerChunk: Int = 5
  var retryBaseDelay: TimeInterval = 0.8
  var progressInterval: TimeInterval = 0.25
  var statePersistInterval: TimeInterval = 2.0
  var cacheRetentionSeconds: TimeInterval = 14 * 24 * 3600

  static let `default` = Self()

  func resolvedChunkSize(for totalBytes: Int64) -> Int64 {
    if let chunkSize, chunkSize > 0 { return min(chunkSize, max(1, totalBytes)) }
    if totalBytes < 2 * 1024 * 1024 { return max(1, totalBytes) }
    if totalBytes < 16 * 1024 * 1024 { return 2 * 1024 * 1024 }
    return 4 * 1024 * 1024
  }

  func resolvedConcurrency(for totalBytes: Int64, pendingChunks: Int) -> Int {
    guard pendingChunks > 1 else { return 1 }
    let desired: Int
    if let maxConcurrency {
      desired = max(1, maxConcurrency)
    } else if totalBytes < 2 * 1024 * 1024 {
      desired = 1
    } else if totalBytes < 8 * 1024 * 1024 {
      desired = 2
    } else if totalBytes < 32 * 1024 * 1024 {
      desired = 4
    } else {
      desired = 6
    }
    return min(desired, pendingChunks)
  }
}

struct QingTypeTransferSpeedEstimator: Sendable {
  private struct Sample: Sendable {
    var time: TimeInterval
    var bytes: Int64
  }

  let windowSeconds: TimeInterval
  private var startedAt: TimeInterval?
  private var samples: [Sample] = []
  private var windowBytes: Int64 = 0
  private var smoothedSpeed: Double?

  init(windowSeconds: TimeInterval = 5.0) {
    self.windowSeconds = max(1.0, windowSeconds)
  }

  mutating func reset() {
    startedAt = nil
    samples.removeAll(keepingCapacity: true)
    windowBytes = 0
    smoothedSpeed = nil
  }

  mutating func record(bytes: Int64, at now: TimeInterval) {
    guard bytes > 0 else { return }
    if startedAt == nil { startedAt = now }
    samples.append(.init(time: now, bytes: bytes))
    windowBytes += bytes
    prune(at: now)
  }

  mutating func snapshot(remainingBytes: Int64, at now: TimeInterval) -> (bytesPerSecond: Double?, remainingSeconds: TimeInterval?) {
    prune(at: now)
    guard let startedAt else { return (nil, nil) }
    let elapsed = max(0.25, now - startedAt)
    let span = min(windowSeconds, elapsed)
    let instant = Double(windowBytes) / span
    if let previous = smoothedSpeed {
      if windowBytes == 0 {
        smoothedSpeed = previous < 64 ? 0 : previous * 0.4
      } else {
        smoothedSpeed = previous * 0.65 + instant * 0.35
      }
    } else if windowBytes > 0 {
      smoothedSpeed = instant
    }
    guard let speed = smoothedSpeed else { return (nil, nil) }
    let remaining = max(0, remainingBytes)
    if remaining == 0 { return (speed, 0) }
    guard speed >= 1 else { return (speed, nil) }
    return (speed, Double(remaining) / speed)
  }

  private mutating func prune(at now: TimeInterval) {
    let cutoff = now - windowSeconds
    var removeCount = 0
    while removeCount < samples.count && samples[removeCount].time < cutoff {
      windowBytes -= samples[removeCount].bytes
      removeCount += 1
    }
    if removeCount > 0 {
      samples.removeFirst(removeCount)
      if windowBytes < 0 { windowBytes = 0 }
    }
  }
}

struct QingTypeDownloadState: Codable, Equatable, Sendable {
  struct Chunk: Codable, Equatable, Sendable {
    var index: Int
    var offset: Int64
    var length: Int64
    var written: Int64

    var nextOffset: Int64 { offset + min(written, length) }
    var endOffset: Int64 { offset + length - 1 }
    var remaining: Int64 { max(0, length - written) }
    var isComplete: Bool { written >= length }
  }

  var version: Int = 1
  var sha256: String
  var totalBytes: Int64
  var repository: String
  var assetName: String
  var chunkSize: Int64
  var chunks: [Chunk]
  var updatedAt: Date

  var totalWritten: Int64 {
    chunks.reduce(0) { $0 + min(max(0, $1.written), $1.length) }
  }

  var isComplete: Bool {
    !chunks.isEmpty && chunks.allSatisfy(\.isComplete) && totalWritten == totalBytes
  }

  static func fresh(sha256: String, totalBytes: Int64, repository: String, assetName: String, chunkSize: Int64) -> Self {
    let effectiveChunk = max(1, min(chunkSize, totalBytes))
    var chunks: [Chunk] = []
    var offset: Int64 = 0
    var index = 0
    while offset < totalBytes {
      let length = min(effectiveChunk, totalBytes - offset)
      chunks.append(.init(index: index, offset: offset, length: length, written: 0))
      offset += length
      index += 1
    }
    return .init(version: 1, sha256: sha256, totalBytes: totalBytes, repository: repository,
                 assetName: assetName, chunkSize: effectiveChunk, chunks: chunks, updatedAt: Date())
  }

  func isValid(expectedSHA256: String, expectedSize: Int64, repository: String, assetName: String) -> Bool {
    guard version == 1, sha256 == expectedSHA256, totalBytes == expectedSize,
          self.repository == repository, self.assetName == assetName,
          chunkSize > 0, !chunks.isEmpty else { return false }
    var cursor: Int64 = 0
    for (idx, chunk) in chunks.enumerated() {
      guard chunk.index == idx, chunk.offset == cursor, chunk.length > 0,
            chunk.written >= 0, chunk.written <= chunk.length else { return false }
      cursor += chunk.length
    }
    return cursor == expectedSize
  }
}

enum QingTypeResumableDownloader {
  struct ContentRange: Equatable, Sendable {
    let start: Int64
    let end: Int64
    let total: Int64
  }

  static var defaultCacheDirectory: URL {
    QingTypePaths.userDirectory.appendingPathComponent("downloads", isDirectory: true)
  }

  static func clearCache(sha256: String, cacheDirectory: URL? = nil) throws {
    guard sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
      throw SettingsError.invalid("无效的下载缓存校验标识。")
    }
    let cacheRoot = cacheDirectory ?? defaultCacheDirectory
    if cacheDirectory == nil {
      try QingTypePaths.checkDirectory(QingTypePaths.userDirectory)
    }
    try QingTypePaths.checkDirectory(cacheRoot)
    let fm = FileManager.default
    guard fm.fileExists(atPath: cacheRoot.path) else { return }
    let rootValues = try cacheRoot.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else {
      throw SettingsError.invalid("下载缓存目录不是有效文件夹，已停止清理。")
    }

    let lockFile = cacheRoot.appendingPathComponent("\(sha256).lock")
    let partFile = cacheRoot.appendingPathComponent("\(sha256).part")
    let stateFile = cacheRoot.appendingPathComponent("\(sha256).json")
    guard fm.fileExists(atPath: partFile.path) || fm.fileExists(atPath: stateFile.path) || fm.fileExists(atPath: lockFile.path) else {
      return
    }
    let lockFD = try acquireAssetLock(at: lockFile)
    defer { Darwin.close(lockFD) }
    clearCache(partFile: partFile, stateFile: stateFile)
    try? fm.removeItem(at: lockFile)
  }

  static func isAllowedDownloadURL(_ url: URL) -> Bool {
    guard url.scheme == "https", url.port == nil, url.user == nil, url.password == nil,
          let host = url.host?.lowercased() else { return false }
    if host == "github.com" { return true }
    let suffix = ".githubusercontent.com"
    return host.hasSuffix(suffix) && host.count > suffix.count && !host.hasPrefix(".")
  }

  static func parseContentRange(_ header: String?) -> ContentRange? {
    guard let raw = header?.trimmingCharacters(in: .whitespaces),
          raw.lowercased().hasPrefix("bytes ") else { return nil }
    let body = raw.dropFirst(6).trimmingCharacters(in: .whitespaces)
    let slashParts = body.split(separator: "/", omittingEmptySubsequences: false)
    guard slashParts.count == 2, let total = Int64(slashParts[1]), total > 0 else { return nil }
    let rangeParts = slashParts[0].split(separator: "-", omittingEmptySubsequences: false)
    guard rangeParts.count == 2,
          let start = Int64(rangeParts[0]),
          let end = Int64(rangeParts[1]),
          start >= 0, end >= start, end < total else { return nil }
    return ContentRange(start: start, end: end, total: total)
  }

  static func download(
    asset: QingTypeRelease.Asset,
    repository: String,
    release: String,
    limit: Int64,
    cacheDirectory: URL? = nil,
    configuration: URLSessionConfiguration? = nil,
    options: QingTypeDownloadOptions = .default,
    progress: @escaping @Sendable (QingTypeTransferProgress) -> Void = { _ in }
  ) async throws -> QingTypeDownloadedAsset {
    let expectedHash = try QingTypeDownloads.validateDownload(asset, repository: repository, limit: limit)
    let cacheRoot = cacheDirectory ?? defaultCacheDirectory
    try prepareCacheDirectory(cacheRoot, checkUserRoot: cacheDirectory == nil)

    let lockFile = cacheRoot.appendingPathComponent("\(expectedHash).lock")
    let partFile = cacheRoot.appendingPathComponent("\(expectedHash).part")
    let stateFile = cacheRoot.appendingPathComponent("\(expectedHash).json")

    let lockFD = try acquireAssetLock(at: lockFile)
    var removeLockOnExit = false
    defer {
      close(lockFD)
      if removeLockOnExit { try? FileManager.default.removeItem(at: lockFile) }
    }

    pruneCache(in: cacheRoot, keepingHash: expectedHash, repository: repository,
               assetName: asset.name, retention: options.cacheRetentionSeconds)

    let (initialState, partFD) = try openOrCreateCache(
      partFile: partFile, stateFile: stateFile, expectedHash: expectedHash,
      asset: asset, repository: repository, options: options)

    let tracker = StateTracker(state: initialState, persistInterval: options.statePersistInterval)
    let emitProgress: @Sendable () -> Void = {
      let snapshot = tracker.progressSnapshot(now: monotonicNow())
      progress(snapshot)
    }

    // Report initial progress right away (including any resumed bytes) so the UI
    // shows a determinate progress bar immediately instead of a blank strip.
    emitProgress()

    var closedFD = false
    func flushAndClose() {
      guard !closedFD else { return }
      closedFD = true
      if let snapshot = tracker.stateSnapshot(force: true, now: monotonicNow()) {
        try? persistState(snapshot, to: stateFile)
      }
      _ = Darwin.fsync(partFD)
      Darwin.close(partFD)
    }

    do {
      if !initialState.isComplete {
        try checkDiskSpace(at: cacheRoot, neededBytes: asset.size - initialState.totalWritten)
        let config = configuration ?? QingTypeDownloads.downloadConfiguration(options: options)
        let sessionBox = StreamTransferSession(configuration: config, partFD: partFD, options: options)
        let ticker = Task.detached(priority: .utility) {
          let nanos = UInt64(max(0.05, options.progressInterval) * 1_000_000_000)
          while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { break }
            let now = monotonicNow()
            if let snapshot = tracker.stateSnapshot(force: false, now: now) {
              try? persistState(snapshot, to: stateFile)
            }
            progress(tracker.progressSnapshot(now: now))
          }
        }
        defer {
          sessionBox.invalidate()
        }

        do {
          try await transferPendingChunks(
            asset: asset, tracker: tracker, session: sessionBox,
            stateFile: stateFile, options: options, emitProgress: emitProgress)
          ticker.cancel()
          await ticker.value
        } catch {
          ticker.cancel()
          await ticker.value
          throw error
        }
      }
    } catch {
      flushAndClose()
      throw error
    }

    flushAndClose()
    emitProgress()
    try Task.checkCancellation()

    let actualSize = Int64((try? partFile.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)
    guard actualSize == asset.size else {
      clearCache(partFile: partFile, stateFile: stateFile)
      removeLockOnExit = true
      throw SettingsError.invalid("下载的组件与官方大小不符，已清理缓存并停止安装，请重试。")
    }

    let actualDigest = try QingTypeContent.digest(of: partFile, checkingCancellation: true)
    guard actualDigest == expectedHash else {
      clearCache(partFile: partFile, stateFile: stateFile)
      removeLockOnExit = true
      throw SettingsError.invalid("下载的组件与官方 SHA-256 不符，已清理缓存并停止安装，请重试。")
    }

    try Task.checkCancellation()
    let destinationDir = FileManager.default.temporaryDirectory.appendingPathComponent("qingtype-download-\(UUID())")
    try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)
    do {
      let target = destinationDir.appendingPathComponent(asset.name)
      try FileManager.default.moveItem(at: partFile, to: target)
      try? FileManager.default.removeItem(at: stateFile)
      removeLockOnExit = true
      return QingTypeDownloadedAsset(
        directory: destinationDir, file: target, sha256: expectedHash,
        release: release, repository: repository)
    } catch {
      try? FileManager.default.removeItem(at: destinationDir)
      throw error
    }
  }

  // MARK: - Transfer orchestration

  private enum ProbeDecision: Sendable {
    case rangeSupported
    case fullStream
    case ended
  }

  private final class ProbeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var decision: ProbeDecision?
    private var continuation: CheckedContinuation<ProbeDecision, Never>?

    func signal(_ value: ProbeDecision) {
      let cont: CheckedContinuation<ProbeDecision, Never>? = lock.withLock {
        guard decision == nil else { return nil }
        decision = value
        let pending = continuation
        continuation = nil
        return pending
      }
      cont?.resume(returning: value)
    }

    func wait() async -> ProbeDecision {
      await withCheckedContinuation { cont in
        let ready: ProbeDecision? = lock.withLock {
          if let decision { return decision }
          continuation = cont
          return nil
        }
        if let ready { cont.resume(returning: ready) }
      }
    }
  }

  private static func transferPendingChunks(
    asset: QingTypeRelease.Asset,
    tracker: StateTracker,
    session: StreamTransferSession,
    stateFile: URL,
    options: QingTypeDownloadOptions,
    emitProgress: @escaping @Sendable () -> Void
  ) async throws {
    let pendingCount = tracker.pendingChunkCount()
    guard pendingCount > 0 else { return }
    let concurrency = options.resolvedConcurrency(for: asset.size, pendingChunks: pendingCount)
    let useSingleRequestWithoutRange = pendingCount == 1 && tracker.resumedBytes == 0 && tracker.totalWritten() == 0

    if useSingleRequestWithoutRange {
      try await runSingleStreamLoop(asset: asset, tracker: tracker, session: session,
                                    stateFile: stateFile, options: options, emitProgress: emitProgress)
      return
    }

    let probe = ProbeSignal()
    try await withThrowingTaskGroup(of: Void.self) { group in
      // Worker 0 starts immediately with the first pending chunk. As soon as its
      // HTTP response headers arrive, we either fan out the remaining concurrent
      // chunk workers (206 Partial Content) or continue seamlessly as a single
      // full-file stream (200 OK).
      group.addTask {
        defer { probe.signal(.ended) }
        try await runWorkerLoop(
          asset: asset, tracker: tracker, session: session, stateFile: stateFile,
          options: options, isLeadWorker: true, probe: probe, emitProgress: emitProgress)
      }

      let decision = await probe.wait()
      if decision == .rangeSupported && concurrency > 1 {
        let extraWorkers = min(concurrency - 1, tracker.unclaimedPendingChunkCount())
        for _ in 0..<extraWorkers {
          group.addTask {
            try await runWorkerLoop(
              asset: asset, tracker: tracker, session: session, stateFile: stateFile,
              options: options, isLeadWorker: false, probe: nil, emitProgress: emitProgress)
          }
        }
      }

      try await group.waitForAll()
    }
  }

  private static func runSingleStreamLoop(
    asset: QingTypeRelease.Asset,
    tracker: StateTracker,
    session: StreamTransferSession,
    stateFile: URL,
    options: QingTypeDownloadOptions,
    emitProgress: @escaping @Sendable () -> Void
  ) async throws {
    var consecutiveFailures = 0
    while true {
      try Task.checkCancellation()
      let alreadyWritten = tracker.totalWritten()
      if alreadyWritten >= asset.size { return }
      let rangeDisabled = tracker.isFullStreamMode()
      let range: (Int64, Int64)? = (!rangeDisabled && alreadyWritten > 0) ? (alreadyWritten, asset.size - 1) : nil
      let requestURL = tracker.requestURL(fallback: asset.browser_download_url)
      tracker.adjustActiveConnections(by: 1)
      let outcome = await session.performTransfer(
        url: requestURL,
        range: range,
        allowFullFallback: true,
        expectedTotal: asset.size,
        onHeader: { mode in
          switch mode {
          case .partial(_, _, let finalURL):
            tracker.updateResolvedURL(finalURL, original: asset.browser_download_url)
          case .full(let finalURL):
            tracker.updateResolvedURL(finalURL, original: asset.browser_download_url)
            if range != nil {
              // We requested a Range and the server still replied 200 OK: disable Range for this transfer.
              tracker.enterFullStreamMode(now: monotonicNow())
            }
          }
          emitProgress()
        },
        onBytes: { delta, mode in
          let now = monotonicNow()
          let shouldPersist: Bool
          switch mode {
          case .partial:
            shouldPersist = tracker.recordChunkBytes(index: 0, delta: delta, now: now)
          case .full:
            shouldPersist = tracker.recordFullStreamBytes(delta: delta, now: now)
          }
          if shouldPersist, let snapshot = tracker.stateSnapshot(force: false, now: now) {
            try? persistState(snapshot, to: stateFile)
          }
        }
      )
      tracker.adjustActiveConnections(by: -1)

      switch outcome {
      case .completed(_, let bytesWritten):
        if tracker.totalWritten() >= asset.size { return }
        if bytesWritten > 0 { consecutiveFailures = 0; continue }
        consecutiveFailures += 1
        try await handleRetryOrThrow(
          error: URLError(.networkConnectionLost), failures: consecutiveFailures,
          retryAfter: nil, tracker: tracker, options: options)
      case .httpError(let status, let retryAfter, let usedURL):
        if [401, 403, 410].contains(status), usedURL != asset.browser_download_url {
          tracker.invalidateResolvedURL(matching: usedURL)
          consecutiveFailures += 1
          if consecutiveFailures <= options.maxConsecutiveFailuresPerChunk { continue }
        }
        try await handleHTTPError(
          status: status, retryAfter: retryAfter, failures: &consecutiveFailures,
          tracker: tracker, options: options)
      case .incomplete(let mode, let bytesWritten, let error):
        if case .full = mode, tracker.isFullStreamMode() {
          tracker.enterFullStreamMode(now: monotonicNow())
          consecutiveFailures += 1
        } else if bytesWritten > 0 {
          consecutiveFailures = 0
        } else {
          consecutiveFailures += 1
        }
        try await handleRetryOrThrow(
          error: error, failures: consecutiveFailures, retryAfter: nil,
          tracker: tracker, options: options)
      case .failed(let bytesWritten, let error):
        if tracker.isFullStreamMode() {
          tracker.enterFullStreamMode(now: monotonicNow())
          consecutiveFailures += 1
        } else if bytesWritten > 0 {
          consecutiveFailures = 0
        } else {
          consecutiveFailures += 1
        }
        try await handleRetryOrThrow(
          error: error, failures: consecutiveFailures, retryAfter: nil,
          tracker: tracker, options: options)
      }
    }
  }

  private static func runWorkerLoop(
    asset: QingTypeRelease.Asset,
    tracker: StateTracker,
    session: StreamTransferSession,
    stateFile: URL,
    options: QingTypeDownloadOptions,
    isLeadWorker: Bool,
    probe: ProbeSignal?,
    emitProgress: @escaping @Sendable () -> Void
  ) async throws {
    var firstLeadAttempt = isLeadWorker
    while true {
      try Task.checkCancellation()
      if tracker.isFullStreamMode() { return }
      guard let claimed = tracker.claimNextChunk() else { return }
      defer { tracker.releaseChunk(claimed.index) }

      var consecutiveFailures = 0

      chunkLoop: while true {
        try Task.checkCancellation()
        guard let currentChunk = tracker.chunk(at: claimed.index) else { return }
        if currentChunk.isComplete { break chunkLoop }

        let allowFullFallback = firstLeadAttempt
        let requestURL = tracker.requestURL(fallback: asset.browser_download_url)
        let range = (currentChunk.nextOffset, currentChunk.endOffset)
        tracker.adjustActiveConnections(by: 1)
        let outcome = await session.performTransfer(
          url: requestURL,
          range: range,
          allowFullFallback: allowFullFallback,
          expectedTotal: asset.size,
          onHeader: { mode in
            switch mode {
            case .partial(_, _, let finalURL):
              tracker.updateResolvedURL(finalURL, original: asset.browser_download_url)
              probe?.signal(.rangeSupported)
            case .full(let finalURL):
              tracker.updateResolvedURL(finalURL, original: asset.browser_download_url)
              tracker.enterFullStreamMode(now: monotonicNow())
              probe?.signal(.fullStream)
            }
            emitProgress()
          },
          onBytes: { delta, mode in
            let now = monotonicNow()
            let shouldPersist: Bool
            switch mode {
            case .partial:
              shouldPersist = tracker.recordChunkBytes(index: claimed.index, delta: delta, now: now)
            case .full:
              shouldPersist = tracker.recordFullStreamBytes(delta: delta, now: now)
            }
            if shouldPersist, let snapshot = tracker.stateSnapshot(force: false, now: now) {
              try? persistState(snapshot, to: stateFile)
            }
          }
        )
        tracker.adjustActiveConnections(by: -1)

        if tracker.isFullStreamMode() {
          firstLeadAttempt = false
          switch outcome {
          case .completed:
            if tracker.totalWritten() >= asset.size { return }
            consecutiveFailures += 1
            tracker.enterFullStreamMode(now: monotonicNow())
            try await handleRetryOrThrow(
              error: URLError(.networkConnectionLost), failures: consecutiveFailures,
              retryAfter: nil, tracker: tracker, options: options)
          case .incomplete(_, _, let error), .failed(_, let error):
            consecutiveFailures += 1
            tracker.enterFullStreamMode(now: monotonicNow())
            try await handleRetryOrThrow(
              error: error, failures: consecutiveFailures, retryAfter: nil,
              tracker: tracker, options: options)
          case .httpError(let status, let retryAfter, let usedURL):
            if [401, 403, 410].contains(status), usedURL != asset.browser_download_url {
              tracker.invalidateResolvedURL(matching: usedURL)
            }
            tracker.enterFullStreamMode(now: monotonicNow())
            try await handleHTTPError(
              status: status, retryAfter: retryAfter, failures: &consecutiveFailures,
              tracker: tracker, options: options)
          }
          if tracker.totalWritten() >= asset.size { return }
          try await runSingleStreamLoop(asset: asset, tracker: tracker, session: session,
                                        stateFile: stateFile, options: options, emitProgress: emitProgress)
          return
        }

        switch outcome {
        case .completed(_, let bytesWritten):
          firstLeadAttempt = false
          if bytesWritten > 0 { consecutiveFailures = 0 }
          if let refreshed = tracker.chunk(at: claimed.index), refreshed.isComplete {
            if let snapshot = tracker.stateSnapshot(force: true, now: monotonicNow()) {
              try? persistState(snapshot, to: stateFile)
            }
            emitProgress()
            break chunkLoop
          }
          if bytesWritten == 0 {
            consecutiveFailures += 1
            try await handleRetryOrThrow(
              error: URLError(.networkConnectionLost), failures: consecutiveFailures,
              retryAfter: nil, tracker: tracker, options: options)
          }
          continue chunkLoop
        case .httpError(let status, let retryAfter, let usedURL):
          if [401, 403, 410].contains(status), usedURL != asset.browser_download_url {
            tracker.invalidateResolvedURL(matching: usedURL)
            consecutiveFailures += 1
            if consecutiveFailures <= options.maxConsecutiveFailuresPerChunk { continue chunkLoop }
          }
          try await handleHTTPError(
            status: status, retryAfter: retryAfter, failures: &consecutiveFailures,
            tracker: tracker, options: options)
          continue chunkLoop
        case .incomplete(_, let bytesWritten, let error):
          firstLeadAttempt = false
          if bytesWritten > 0 { consecutiveFailures = 0 }
          else { consecutiveFailures += 1 }
          try await handleRetryOrThrow(
            error: error, failures: consecutiveFailures, retryAfter: nil,
            tracker: tracker, options: options)
          continue chunkLoop
        case .failed(let bytesWritten, let error):
          if bytesWritten > 0 { consecutiveFailures = 0 }
          else { consecutiveFailures += 1 }
          try await handleRetryOrThrow(
            error: error, failures: consecutiveFailures, retryAfter: nil,
            tracker: tracker, options: options)
          continue chunkLoop
        }
      }
    }
  }

  private static func handleHTTPError(
    status: Int,
    retryAfter: TimeInterval?,
    failures: inout Int,
    tracker: StateTracker,
    options: QingTypeDownloadOptions
  ) async throws {
    let retryable = [408, 429, 500, 502, 503, 504].contains(status)
    let savedNote = tracker.totalWritten() > 0 ? "已保存当前下载进度，恢复后可继续下载。" : ""
    guard retryable else {
      throw SettingsError.invalid("下载失败（HTTP \(status)），请稍后重试。\(savedNote)")
    }
    failures += 1
    guard failures <= options.maxConsecutiveFailuresPerChunk else {
      throw SettingsError.invalid("服务器暂时繁忙或限流（HTTP \(status)），请稍后重试。\(savedNote)")
    }
    let delay = retryDelay(attempt: failures, retryAfter: retryAfter, baseDelay: options.retryBaseDelay)
    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
  }

  private static func handleRetryOrThrow(
    error: Error,
    failures: Int,
    retryAfter: TimeInterval?,
    tracker: StateTracker,
    options: QingTypeDownloadOptions
  ) async throws {
    try Task.checkCancellation()
    if error is CancellationError { throw error }
    if let urlError = error as? URLError, urlError.code == .cancelled {
      throw CancellationError()
    }
    if error is SettingsError { throw error }

    let retryable = isRetryable(error)
    guard retryable, failures <= options.maxConsecutiveFailuresPerChunk else {
      throw userFacingError(for: error, hasSavedProgress: tracker.totalWritten() > 0)
    }
    let delay = retryDelay(attempt: failures, retryAfter: retryAfter, baseDelay: options.retryBaseDelay)
    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
  }

  private static func isRetryable(_ error: Error) -> Bool {
    guard let urlError = error as? URLError else { return false }
    switch urlError.code {
    case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
         .dnsLookupFailed, .secureConnectionFailed, .notConnectedToInternet,
         .resourceUnavailable, .internationalRoamingOff, .callIsActive, .dataNotAllowed:
      return true
    default:
      return false
    }
  }

  private static func retryDelay(attempt: Int, retryAfter: TimeInterval?, baseDelay: TimeInterval) -> TimeInterval {
    if let retryAfter, retryAfter.isFinite, retryAfter > 0 {
      return min(15.0, retryAfter)
    }
    let exponent = Double(max(0, min(attempt - 1, 4)))
    return min(15.0, baseDelay * pow(2.0, exponent))
  }

  private static func userFacingError(for error: Error, hasSavedProgress: Bool) -> Error {
    if let settings = error as? SettingsError { return settings }
    if let posix = error as? POSIXError, posix.code == .ENOSPC {
      let note = hasSavedProgress ? "已保存当前进度，清理空间后可继续下载。" : "请清理磁盘空间后重试。"
      return SettingsError.invalid("磁盘空间不足，无法继续下载。\(note)")
    }
    let progressNote = hasSavedProgress ? "已保存当前进度，恢复网络后重新点击即可继续下载。" : ""
    if let urlError = error as? URLError {
      switch urlError.code {
      case .secureConnectionFailed:
        return SettingsError.invalid("下载时与 GitHub 的安全连接中断，请检查网络或代理后重试。\(progressNote)现有设置保持不变。")
      case .serverCertificateUntrusted, .serverCertificateHasBadDate,
           .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected:
        return SettingsError.invalid("与 GitHub 的安全证书验证失败，已停止下载。现有设置保持不变。")
      case .timedOut:
        return SettingsError.invalid("下载连接多次超时中断，请检查网络或代理后重试。\(progressNote)")
      case .notConnectedToInternet:
        return SettingsError.invalid("当前无法连接网络，请检查网络设置。\(progressNote)")
      default:
        return SettingsError.invalid("下载中断：\(urlError.localizedDescription) \(progressNote)")
      }
    }
    return SettingsError.invalid("下载中断：\(error.localizedDescription) \(progressNote)")
  }

  // MARK: - Shared state tracker

  private final class StateTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var state: QingTypeDownloadState
    private var inFlight: Set<Int> = []
    private var resolvedURL: URL?
    private var fullStreamMode = false
    private var fullStreamWritten: Int64 = 0
    private var activeConnections = 0
    private var estimator = QingTypeTransferSpeedEstimator()
    private var lastPersistedAt: TimeInterval
    private var dirty = false
    private let persistInterval: TimeInterval
    private var resumedBytesStorage: Int64

    var resumedBytes: Int64 {
      lock.withLock { resumedBytesStorage }
    }

    init(state: QingTypeDownloadState, persistInterval: TimeInterval) {
      self.state = state
      self.persistInterval = persistInterval
      self.resumedBytesStorage = state.totalWritten
      self.lastPersistedAt = monotonicNow()
    }

    func pendingChunkCount() -> Int {
      lock.withLock { state.chunks.filter { !$0.isComplete }.count }
    }

    func unclaimedPendingChunkCount() -> Int {
      lock.withLock { state.chunks.filter { !$0.isComplete && !inFlight.contains($0.index) }.count }
    }

    func totalWritten() -> Int64 {
      lock.withLock { state.totalWritten }
    }

    func isFullStreamMode() -> Bool {
      lock.withLock { fullStreamMode }
    }

    func claimNextChunk() -> QingTypeDownloadState.Chunk? {
      lock.withLock {
        guard !fullStreamMode,
              let chunk = state.chunks.first(where: { !$0.isComplete && !inFlight.contains($0.index) }) else {
          return nil
        }
        inFlight.insert(chunk.index)
        return chunk
      }
    }

    func releaseChunk(_ index: Int) {
      lock.withLock { _ = inFlight.remove(index) }
    }

    func chunk(at index: Int) -> QingTypeDownloadState.Chunk? {
      lock.withLock {
        guard index >= 0 && index < state.chunks.count else { return nil }
        return state.chunks[index]
      }
    }

    func requestURL(fallback original: URL) -> URL {
      lock.withLock { resolvedURL ?? original }
    }

    func updateResolvedURL(_ candidate: URL, original: URL) {
      guard candidate != original, isAllowedDownloadURL(candidate) else { return }
      lock.withLock { resolvedURL = candidate }
    }

    func invalidateResolvedURL(matching url: URL) {
      lock.withLock {
        if resolvedURL == url { resolvedURL = nil }
      }
    }

    func adjustActiveConnections(by delta: Int) {
      lock.withLock { activeConnections = max(0, activeConnections + delta) }
    }

    func enterFullStreamMode(now: TimeInterval) {
      lock.withLock {
        fullStreamMode = true
        fullStreamWritten = 0
        resumedBytesStorage = 0
        for idx in state.chunks.indices { state.chunks[idx].written = 0 }
        estimator.reset()
        dirty = true
        lastPersistedAt = now
      }
    }

    func recordChunkBytes(index: Int, delta: Int64, now: TimeInterval) -> Bool {
      guard delta > 0 else { return false }
      return lock.withLock {
        guard index >= 0 && index < state.chunks.count else { return false }
        let chunk = state.chunks[index]
        let updated = min(chunk.length, chunk.written + delta)
        let effectiveDelta = updated - chunk.written
        state.chunks[index].written = updated
        if effectiveDelta > 0 {
          estimator.record(bytes: effectiveDelta, at: now)
          dirty = true
        }
        return state.chunks[index].isComplete || (now - lastPersistedAt >= persistInterval)
      }
    }

    func recordFullStreamBytes(delta: Int64, now: TimeInterval) -> Bool {
      guard delta > 0 else { return false }
      return lock.withLock {
        let updatedTotal = min(state.totalBytes, fullStreamWritten + delta)
        let effectiveDelta = updatedTotal - fullStreamWritten
        fullStreamWritten = updatedTotal
        var remaining = updatedTotal
        for idx in state.chunks.indices {
          let take = min(state.chunks[idx].length, remaining)
          state.chunks[idx].written = take
          remaining -= take
        }
        if effectiveDelta > 0 {
          estimator.record(bytes: effectiveDelta, at: now)
          dirty = true
        }
        return updatedTotal >= state.totalBytes || (now - lastPersistedAt >= persistInterval)
      }
    }

    func progressSnapshot(now: TimeInterval) -> QingTypeTransferProgress {
      lock.withLock {
        let received = state.totalWritten
        let (speed, remaining) = estimator.snapshot(remainingBytes: state.totalBytes - received, at: now)
        return QingTypeTransferProgress(
          received: received,
          total: state.totalBytes,
          bytesPerSecond: speed,
          estimatedRemainingSeconds: remaining,
          resumedBytes: resumedBytesStorage,
          activeConnections: activeConnections
        )
      }
    }

    func stateSnapshot(force: Bool, now: TimeInterval) -> QingTypeDownloadState? {
      lock.withLock {
        guard force || (dirty && now - lastPersistedAt >= persistInterval) else { return nil }
        dirty = false
        lastPersistedAt = now
        state.updatedAt = Date()
        return state
      }
    }
  }

  // MARK: - Streaming URLSessionDataDelegate transport

  private enum ResponseMode: Sendable {
    case partial(start: Int64, end: Int64, finalURL: URL)
    case full(finalURL: URL)
  }

  private enum TransferOutcome: Sendable {
    case completed(mode: ResponseMode, bytesWritten: Int64)
    case incomplete(mode: ResponseMode, bytesWritten: Int64, error: Error)
    case httpError(statusCode: Int, retryAfter: TimeInterval?, usedURL: URL)
    case failed(bytesWritten: Int64, error: Error)
  }

  private final class CancelBox: @unchecked Sendable {
    var cancelled = false
    var task: URLSessionDataTask?
  }

  private final class TaskRecord {
    let requestURL: URL
    let expectedTotal: Int64
    let requestedRange: (start: Int64, end: Int64)?
    let allowFullFallback: Bool
    var mode: ResponseMode?
    var nextWriteOffset: Int64 = 0
    var maxExpectedBytes: Int64 = 0
    var bytesWritten: Int64 = 0
    var lastActivityAt: TimeInterval
    var stalled = false
    var terminalError: Error?
    var httpError: (Int, TimeInterval?, URL)?
    var onHeader: ((ResponseMode) -> Void)?
    let onBytes: @Sendable (Int64, ResponseMode) -> Void
    var continuation: CheckedContinuation<TransferOutcome, Never>?
    var finished = false

    init(requestURL: URL, expectedTotal: Int64, requestedRange: (start: Int64, end: Int64)?,
         allowFullFallback: Bool, onHeader: @escaping @Sendable (ResponseMode) -> Void,
         onBytes: @escaping @Sendable (Int64, ResponseMode) -> Void) {
      self.requestURL = requestURL
      self.expectedTotal = expectedTotal
      self.requestedRange = requestedRange
      self.allowFullFallback = allowFullFallback
      self.lastActivityAt = monotonicNow()
      self.onHeader = onHeader
      self.onBytes = onBytes
    }
  }

  private final class StreamTransferSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let partFD: Int32
    private let options: QingTypeDownloadOptions
    private let delegateQueue: OperationQueue
    private var session: URLSession!
    private var records: [Int: TaskRecord] = [:]

    init(configuration: URLSessionConfiguration, partFD: Int32, options: QingTypeDownloadOptions) {
      self.partFD = partFD
      self.options = options
      let queue = OperationQueue()
      queue.name = "org.qingtype.download.delegate"
      queue.maxConcurrentOperationCount = 1
      queue.qualityOfService = .utility
      self.delegateQueue = queue
      super.init()
      self.session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func invalidate() {
      session.invalidateAndCancel()
    }

    func performTransfer(
      url: URL,
      range: (start: Int64, end: Int64)?,
      allowFullFallback: Bool,
      expectedTotal: Int64,
      onHeader: @escaping @Sendable (ResponseMode) -> Void,
      onBytes: @escaping @Sendable (Int64, ResponseMode) -> Void
    ) async -> TransferOutcome {
      var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: options.requestTimeout)
      request.httpMethod = "GET"
      request.setValue("QingType", forHTTPHeaderField: "User-Agent")
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      if let range {
        request.setValue("bytes=\(range.start)-\(range.end)", forHTTPHeaderField: "Range")
      }
      let task = session.dataTask(with: request)
      let taskID = task.taskIdentifier
      let record = TaskRecord(
        requestURL: url, expectedTotal: expectedTotal, requestedRange: range,
        allowFullFallback: allowFullFallback, onHeader: onHeader, onBytes: onBytes)
      let cancelBox = CancelBox()

      let stallLimit = max(0.05, options.stallTimeout)
      let watchdog = Task.detached(priority: .utility) { [weak self] in
        let poll = UInt64(min(1.0, max(0.05, stallLimit / 3)) * 1_000_000_000)
        while !Task.isCancelled {
          try? await Task.sleep(nanoseconds: poll)
          guard !Task.isCancelled, let self else { break }
          let timedOut: Bool = self.lock.withLock {
            guard let active = self.records[taskID], !active.finished else { return false }
            if monotonicNow() - active.lastActivityAt >= stallLimit {
              active.stalled = true
              return true
            }
            return false
          }
          if timedOut {
            task.cancel()
            break
          }
        }
      }
      defer { watchdog.cancel() }

      return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          let alreadyCancelled: Bool = lock.withLock {
            if cancelBox.cancelled || Task.isCancelled {
              record.finished = true
              return true
            }
            record.continuation = continuation
            records[taskID] = record
            cancelBox.task = task
            return false
          }
          if alreadyCancelled {
            continuation.resume(returning: .failed(bytesWritten: 0, error: CancellationError()))
          } else {
            task.resume()
          }
        }
      } onCancel: {
        let taskToCancel: URLSessionDataTask? = lock.withLock {
          cancelBox.cancelled = true
          return cancelBox.task
        }
        taskToCancel?.cancel()
      }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
      guard let url = request.url, isAllowedDownloadURL(url) else {
        lock.withLock {
          if let record = records[task.taskIdentifier] {
            record.terminalError = SettingsError.invalid("下载被重定向到不受信任的地址，已停止。")
          }
        }
        completionHandler(nil)
        task.cancel()
        return
      }
      var next = request
      next.httpMethod = "GET"
      next.setValue("QingType", forHTTPHeaderField: "User-Agent")
      next.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      if let range = task.originalRequest?.value(forHTTPHeaderField: "Range") {
        next.setValue(range, forHTTPHeaderField: "Range")
      }
      lock.withLock { records[task.taskIdentifier]?.lastActivityAt = monotonicNow() }
      completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
      let taskID = dataTask.taskIdentifier
      guard let http = response as? HTTPURLResponse,
            let finalURL = http.url, isAllowedDownloadURL(finalURL) else {
        lock.withLock {
          if let record = records[taskID], record.terminalError == nil {
            record.terminalError = SettingsError.invalid("下载响应来自不受信任的地址，已停止。")
          }
        }
        completionHandler(.cancel)
        return
      }

      var headerCallback: ((ResponseMode) -> Void)?
      var resolvedMode: ResponseMode?
      let disposition: URLSession.ResponseDisposition = lock.withLock {
        guard let record = records[taskID], record.terminalError == nil else { return .cancel }
        record.lastActivityAt = monotonicNow()

        if http.statusCode == 206 {
          guard let range = record.requestedRange,
                let parsed = parseContentRange(http.value(forHTTPHeaderField: "Content-Range")),
                parsed.total == record.expectedTotal,
                parsed.start == range.start,
                parsed.end >= range.start,
                parsed.end <= range.end else {
            record.terminalError = SettingsError.invalid("服务器返回的分片范围无效，已停止下载。")
            return .cancel
          }
          let mode = ResponseMode.partial(start: parsed.start, end: parsed.end, finalURL: finalURL)
          record.mode = mode
          record.nextWriteOffset = parsed.start
          record.maxExpectedBytes = parsed.end - parsed.start + 1
          headerCallback = record.onHeader
          record.onHeader = nil
          resolvedMode = mode
          return .allow
        }

        if http.statusCode == 200 {
          if let headerLength = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
             headerLength >= 0, headerLength != record.expectedTotal {
            record.terminalError = SettingsError.invalid("服务器返回的文件大小与官方清单不符，已停止下载。")
            return .cancel
          }
          guard record.requestedRange == nil || record.allowFullFallback else {
            record.terminalError = SettingsError.invalid("服务器未按分片范围返回数据，已停止当前分片。")
            return .cancel
          }
          let mode = ResponseMode.full(finalURL: finalURL)
          record.mode = mode
          record.nextWriteOffset = 0
          record.maxExpectedBytes = record.expectedTotal
          headerCallback = record.onHeader
          record.onHeader = nil
          resolvedMode = mode
          return .allow
        }

        let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
        record.httpError = (http.statusCode, retryAfter, record.requestURL)
        return .cancel
      }

      if disposition == .allow, let mode = resolvedMode {
        headerCallback?(mode)
      }
      completionHandler(disposition)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      guard !data.isEmpty else { return }
      let taskID = dataTask.taskIdentifier
      let writeSpec: (offset: Int64, mode: ResponseMode, onBytes: @Sendable (Int64, ResponseMode) -> Void)? = lock.withLock {
        guard let record = records[taskID], !record.finished, record.terminalError == nil,
              let mode = record.mode else { return nil }
        let count = Int64(data.count)
        if record.bytesWritten + count > record.maxExpectedBytes {
          record.terminalError = SettingsError.invalid("下载的数据超出预期大小，已停止下载。")
          return nil
        }
        return (record.nextWriteOffset, mode, record.onBytes)
      }

      guard let spec = writeSpec else {
        dataTask.cancel()
        return
      }

      do {
        try writeAll(fd: partFD, data: data, at: spec.offset)
      } catch {
        lock.withLock {
          if let record = records[taskID], record.terminalError == nil {
            record.terminalError = error
          }
        }
        dataTask.cancel()
        return
      }

      let count = Int64(data.count)
      lock.withLock {
        guard let record = records[taskID] else { return }
        record.nextWriteOffset += count
        record.bytesWritten += count
        record.lastActivityAt = monotonicNow()
      }
      spec.onBytes(count, spec.mode)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
      let taskID = task.taskIdentifier
      let completion: (CheckedContinuation<TransferOutcome, Never>, TransferOutcome)? = lock.withLock {
        guard let record = records.removeValue(forKey: taskID), !record.finished,
              let continuation = record.continuation else { return nil }
        record.finished = true
        record.continuation = nil

        let outcome: TransferOutcome
        if let httpError = record.httpError {
          outcome = .httpError(statusCode: httpError.0, retryAfter: httpError.1, usedURL: httpError.2)
        } else if let terminalError = record.terminalError {
          outcome = .failed(bytesWritten: record.bytesWritten, error: terminalError)
        } else if record.stalled {
          if let mode = record.mode {
            outcome = .incomplete(mode: mode, bytesWritten: record.bytesWritten, error: URLError(.timedOut))
          } else {
            outcome = .failed(bytesWritten: record.bytesWritten, error: URLError(.timedOut))
          }
        } else if let error {
          if let mode = record.mode {
            outcome = .incomplete(mode: mode, bytesWritten: record.bytesWritten, error: error)
          } else {
            outcome = .failed(bytesWritten: record.bytesWritten, error: error)
          }
        } else if let mode = record.mode {
          if record.bytesWritten == record.maxExpectedBytes {
            outcome = .completed(mode: mode, bytesWritten: record.bytesWritten)
          } else {
            outcome = .incomplete(mode: mode, bytesWritten: record.bytesWritten, error: URLError(.networkConnectionLost))
          }
        } else {
          outcome = .failed(bytesWritten: record.bytesWritten, error: URLError(.badServerResponse))
        }
        return (continuation, outcome)
      }
      completion?.0.resume(returning: completion!.1)
    }
  }

  // MARK: - Filesystem cache helpers

  private static func monotonicNow() -> TimeInterval {
    ProcessInfo.processInfo.systemUptime
  }

  private static func prepareCacheDirectory(_ directory: URL, checkUserRoot: Bool) throws {
    if checkUserRoot {
      try QingTypePaths.checkDirectory(QingTypePaths.userDirectory)
    }
    try QingTypePaths.checkDirectory(directory)
    let fm = FileManager.default
    if fm.fileExists(atPath: directory.path) {
      let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard values.isDirectory == true, values.isSymbolicLink != true else {
        throw SettingsError.invalid("下载缓存目录不是有效文件夹，已停止操作。")
      }
    } else {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    try QingTypePaths.checkDirectory(directory)
  }

  private static func acquireAssetLock(at url: URL) throws -> Int32 {
    let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
    guard fd >= 0 else {
      throw SettingsError.invalid("无法创建下载锁文件，请检查目录权限。")
    }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
      Darwin.close(fd)
      throw SettingsError.invalid("下载锁文件不是普通文件，已停止操作。")
    }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
      Darwin.close(fd)
      throw SettingsError.invalid("同一资源的下载正在进行中，请等待当前任务完成。")
    }
    return fd
  }

  private static func openOrCreateCache(
    partFile: URL,
    stateFile: URL,
    expectedHash: String,
    asset: QingTypeRelease.Asset,
    repository: String,
    options: QingTypeDownloadOptions
  ) throws -> (QingTypeDownloadState, Int32) {
    if let existing = loadValidState(stateFile: stateFile, partFile: partFile,
                                     expectedHash: expectedHash, asset: asset, repository: repository) {
      let fd = Darwin.open(partFile.path, O_RDWR | O_NOFOLLOW)
      if fd >= 0 {
        var st = stat()
        if fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size == asset.size {
          return (existing, fd)
        }
        Darwin.close(fd)
      }
    }

    clearCache(partFile: partFile, stateFile: stateFile)
    let fd = Darwin.open(partFile.path, O_RDWR | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else {
      throw SettingsError.invalid("无法创建下载缓存文件，请检查磁盘空间和权限。")
    }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
      Darwin.close(fd)
      throw SettingsError.invalid("下载缓存文件不是普通文件，已停止操作。")
    }
    guard Darwin.ftruncate(fd, off_t(asset.size)) == 0 else {
      let code = POSIXErrorCode(rawValue: errno) ?? .EIO
      Darwin.close(fd)
      try? FileManager.default.removeItem(at: partFile)
      if code == .ENOSPC {
        throw SettingsError.invalid("磁盘空间不足，无法开始下载。请清理空间后重试。")
      }
      throw POSIXError(code)
    }

    let chunkSize = options.resolvedChunkSize(for: asset.size)
    let fresh = QingTypeDownloadState.fresh(
      sha256: expectedHash, totalBytes: asset.size,
      repository: repository, assetName: asset.name, chunkSize: chunkSize)
    do {
      try persistState(fresh, to: stateFile)
    } catch {
      Darwin.close(fd)
      clearCache(partFile: partFile, stateFile: stateFile)
      throw error
    }
    return (fresh, fd)
  }

  private static func loadValidState(
    stateFile: URL,
    partFile: URL,
    expectedHash: String,
    asset: QingTypeRelease.Asset,
    repository: String
  ) -> QingTypeDownloadState? {
    let fm = FileManager.default
    guard fm.fileExists(atPath: stateFile.path), fm.fileExists(atPath: partFile.path),
          let stateMeta = try? stateFile.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
          stateMeta.isRegularFile == true, stateMeta.isSymbolicLink != true,
          (stateMeta.fileSize ?? 0) > 0, (stateMeta.fileSize ?? 0) < 4 * 1024 * 1024,
          let partMeta = try? partFile.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
          partMeta.isRegularFile == true, partMeta.isSymbolicLink != true,
          Int64(partMeta.fileSize ?? -1) == asset.size,
          let data = try? Data(contentsOf: stateFile),
          let state = try? JSONDecoder().decode(QingTypeDownloadState.self, from: data),
          state.isValid(expectedSHA256: expectedHash, expectedSize: asset.size,
                        repository: repository, assetName: asset.name) else {
      return nil
    }
    return state
  }

  private static func persistState(_ state: QingTypeDownloadState, to stateFile: URL) throws {
    let data = try JSONEncoder().encode(state)
    let directory = stateFile.deletingLastPathComponent()
    let temp = directory.appendingPathComponent(".state-\(UUID().uuidString).tmp")
    try data.write(to: temp, options: .withoutOverwriting)
    _ = try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
    if Darwin.rename(temp.path, stateFile.path) != 0 {
      try? FileManager.default.removeItem(at: temp)
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
  }

  private static func clearCache(partFile: URL, stateFile: URL) {
    try? FileManager.default.removeItem(at: partFile)
    try? FileManager.default.removeItem(at: stateFile)
  }

  private static func pruneCache(
    in directory: URL,
    keepingHash: String,
    repository: String,
    assetName: String,
    retention: TimeInterval
  ) {
    let fm = FileManager.default
    guard let entries = try? fm.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
    ) else { return }
    let cutoff = Date().addingTimeInterval(-retention)
    var hashesToRemove = Set<String>()
    for url in entries where url.pathExtension == "json" {
      let hash = url.deletingPathExtension().lastPathComponent
      guard hash != keepingHash, hash.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { continue }
      guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
            values.isRegularFile == true, values.isSymbolicLink != true else { continue }
      if let data = try? Data(contentsOf: url),
         let state = try? JSONDecoder().decode(QingTypeDownloadState.self, from: data) {
        if (state.repository == repository && state.assetName == assetName) || state.updatedAt < cutoff {
          hashesToRemove.insert(hash)
        }
      } else if let modified = values.contentModificationDate, modified < cutoff {
        hashesToRemove.insert(hash)
      }
    }
    for hash in hashesToRemove {
      let lockURL = directory.appendingPathComponent("\(hash).lock")
      let fd = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
      guard fd >= 0 else { continue }
      let locked = flock(fd, LOCK_EX | LOCK_NB) == 0
      if locked {
        try? fm.removeItem(at: directory.appendingPathComponent("\(hash).part"))
        try? fm.removeItem(at: directory.appendingPathComponent("\(hash).json"))
        Darwin.close(fd)
        try? fm.removeItem(at: lockURL)
      } else {
        Darwin.close(fd)
      }
    }
  }

  private static func checkDiskSpace(at directory: URL, neededBytes: Int64) throws {
    guard neededBytes > 0 else { return }
    let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
    let available = values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
    if let available, available < neededBytes + 16 * 1024 * 1024 {
      throw SettingsError.invalid("磁盘可用空间不足，请清理空间后再下载。")
    }
  }

  private static func writeAll(fd: Int32, data: Data, at offset: Int64) throws {
    try data.withUnsafeBytes { rawBuffer in
      guard let base = rawBuffer.baseAddress else { return }
      var written = 0
      let total = rawBuffer.count
      while written < total {
        let result = Darwin.pwrite(fd, base.advanced(by: written), total - written, off_t(offset + Int64(written)))
        if result < 0 {
          if errno == EINTR { continue }
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if result == 0 {
          throw SettingsError.invalid("写入下载缓存失败，请检查磁盘空间后重试。")
        }
        written += result
      }
    }
  }
}

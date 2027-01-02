import AppKit

enum QingTypeSystemDiagnostics {
  static func report(api: RimeApi_stdbool, installer: SquirrelInstaller) throws -> [String: Any] {
    var result: [String: Any] = ["format": "org.qingtype.diagnostics", "version": 1,
      "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
      "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
      "architecture": QingTypeAppUpdates.architecture,
      "rimeVersion": api.get_version().map { String(cString: $0) } ?? "unknown",
      "inputSources": try installer.status(), "dataLocation": "~/Library/QingType"]
    if let settings = try? QingTypeSettings.load() {
      result["settingsReadable"] = true; result["configuration"] = QingTypeDiagnosticSummary.configuration(settings)
    } else { result["settingsReadable"] = false }
    result["screens"] = NSScreen.screens.map { ["width": $0.frame.width, "height": $0.frame.height, "scale": $0.backingScaleFactor] }
    let catalog: [(String, String, [String])] = [
      ("TextEdit", "com.apple.TextEdit", ["/System/Applications/TextEdit.app"]),
      ("Safari", "com.apple.Safari", ["/Applications/Safari.app"]),
      ("Chrome", "com.google.Chrome", ["/Applications/Google Chrome.app"]),
      ("Notes", "com.apple.Notes", ["/System/Applications/Notes.app"]),
      ("Terminal", "com.apple.Terminal", ["/System/Applications/Utilities/Terminal.app"]),
      ("QQ", "com.tencent.qq", ["/Applications/QQ.app"]),
      ("WeChat", "com.tencent.xinWeChat", ["/Applications/WeChat.app", "/Applications/微信.app"]),
      ("VS Code", "com.microsoft.VSCode", ["/Applications/Visual Studio Code.app"]),
      ("Word", "com.microsoft.Word", ["/Applications/Microsoft Word.app"]),
      ("Pages", "com.apple.iWork.Pages", ["/Applications/Pages.app"])]
    result["applications"] = catalog.map { name, id, paths -> [String: Any] in
      let bundle = paths.compactMap { Bundle(path: $0) }.first { $0.bundleIdentifier == id }
      var app: [String: Any] = ["name": name, "foundAtStandardLocation": bundle != nil]
      if let version = bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
         version.range(of: "^[0-9][0-9A-Za-z.() -]{0,50}$", options: .regularExpression) != nil { app["version"] = version }
      return app
    }
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: QingTypeAppInstallation.bundleID).filter { $0.processIdentifier != getpid() }
    result["runningServiceCount"] = running.count
    if let first = running.first, let rss = residentKB(first.processIdentifier) { result["serviceResidentMB"] = Double(rss) / 1024 }
    return result
  }

  static func residentKB(_ pid: pid_t) -> Int? {
    let task = Process(); task.executableURL = URL(fileURLWithPath: "/bin/ps"); task.arguments = ["-o", "rss=", "-p", String(pid)]
    let output = Pipe(); task.standardOutput = output; task.standardError = FileHandle.nullDevice
    guard (try? task.run()) != nil else { return nil }
    let data = output.fileHandleForReading.readDataToEndOfFile(); task.waitUntilExit()
    return Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
  }

  private struct Latency {
    var count = 0
    var samples: [Double] = []

    mutating func record(since start: UInt64) {
      let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
      count += 1
      if samples.count < 8192 { samples.append(ms) }
      else {
        let slot = Int.random(in: 0..<count)
        if slot < samples.count { samples[slot] = ms }
      }
    }

    var summary: [String: Any] {
      let sorted = samples.sorted()
      func percentile(_ fraction: Double) -> Double {
        sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]
      }
      return ["count": count, "sampleCount": samples.count, "p50MS": percentile(0.5),
              "p95MS": percentile(0.95), "p99MS": percentile(0.99)]
    }
  }

  private static func memoryReading() throws -> [String: Int] {
    var usage = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &usage) { pointer in
      pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
      }
    }
    var peak = rusage()
    guard result == 0, getrusage(RUSAGE_SELF, &peak) == 0, usage.ri_resident_size > 0, usage.ri_phys_footprint > 0 else {
      throw SettingsError.invalid("压力测试无法确认进程内存，未生成成功结果。")
    }
    return ["residentKB": Int(usage.ri_resident_size / 1024), "footprintKB": Int(usage.ri_phys_footprint / 1024),
            "processPeakResidentKB": Int(peak.ru_maxrss / 1024),
            "processPeakFootprintKB": Int(usage.ri_lifetime_max_phys_footprint / 1024)]
  }

  static func stress(api: RimeApi_stdbool, cycles: Int, minimumSeconds: Double,
                     profile: QingTypeEngineBenchmark, separateDeploy: Bool, corpus: URL?) throws {
    let id = UUID()
    let directory = QingTypeEngineBenchmark.directory(id)
    var initialized = false
    var session: RimeSessionId = 0
    defer {
      if session != 0 { _ = api.destroy_session(session) }
      if initialized { api.finalize() }
      try? FileManager.default.removeItem(at: directory)
    }
    do {
      var stages = ["start": try memoryReading()]
      try autoreleasepool {
        if separateDeploy { try profile.prepareInWorker(id: id) }
        else { try profile.prepare(api: api, id: id) }
      }
      let settings = try QingTypeSettings.load(from: directory)
      stages["afterDeploy"] = try memoryReading()
      QingTypeLearningDiagnostics.initialize(api: api, directory: directory); initialized = true
      session = api.create_session()
      guard session != 0, api.select_schema(session, settings.schema) else { throw SettingsError.invalid("压力测试无法创建输入会话。") }
      stages["session"] = try memoryReading()
      let app = NSApplication.shared; app.setActivationPolicy(.accessory)
      let presenter = QingTypeCandidatePresenter(showsWindow: false)
      stages["presenter"] = try memoryReading()
      let words = ["nihao", "xuexi", "zhongguo", "jisuanji", "wojintianxuexijisuanjiwangluo"]
      var times: [Double] = []
      var totalMS = 0.0, measuredCycles = 0
      var verifiedCommits = 0, editedCompositions = 0, cancelledCompositions = 0
      var typing = Latency(), longTyping = Latency(), backspace = Latency(), sessionRestart = Latency()
      var selected: Int?
      presenter.onSelect = { index in
        if api.select_candidate(session, index) { selected = index }
      }
      var memory: [[String: Any]] = []
      var memoryTruncated = false
      var started: UInt64?
      // Retain coverage across the whole requested duration, including 24h.
      let interval = max(1, ceil(minimumSeconds / 1000))
      var nextSample = interval
      var lastWallTime: Date?
      var maximumGap = 0.0
      func elapsed() -> Double {
        started.map { Double(DispatchTime.now().uptimeNanoseconds - $0) / 1_000_000_000 } ?? 0
      }
      func sampleMemory() throws {
        var point: [String: Any] = try memoryReading()
        point["elapsedSeconds"] = elapsed()
        point["measuredCycles"] = measuredCycles
        let now = Date()
        if let lastWallTime { maximumGap = max(maximumGap, now.timeIntervalSince(lastWallTime)) }
        lastWallTime = now
        if memory.count < 1024 { memory.append(point) }
        else { memory[memory.count - 1] = point; memoryTruncated = true }
      }
      var index = 0
      // Time key processing through the offscreen candidate layout, without
      // posting events to IMK, switching apps or including display refresh.
      func timedKey(_ key: Int32, into metric: inout Latency) throws {
        let start = DispatchTime.now().uptimeNanoseconds
        _ = api.process_key(session, key, 0)
        var context = RimeContext_stdbool.rimeStructInit()
        guard api.get_context(session, &context) else { throw SettingsError.invalid("无法读取压力测试候选。") }
        defer { _ = api.free_context(&context) }
        let menu = context.menu
        let items = (0..<Int(menu.num_candidates)).map { menu.candidates[$0].text.map { String(cString: $0) } ?? "" }
        let comments = (0..<Int(menu.num_candidates)).map { menu.candidates[$0].comment.map { String(cString: $0) } ?? "" }
        let base = Int(menu.page_no) * Int(menu.page_size)
        let highlight = Int(menu.highlighted_candidate_index)
        let batch = QingTypeCandidateSource.collapsedBatch(api: api, session: session, pageCandidates: items, comments: comments,
          startingAt: base, highlightedOffset: highlight, pageSize: settings.pageSize, lastPage: menu.is_last_page)
        presenter.update(candidates: batch.candidates, highlighted: base + highlight, hasMore: batch.hasMore,
                         settings: QingTypeCandidateSettings(settings),
                         caretRect: NSRect(x: 300, y: 500, width: 0, height: 24),
                         composition: context.composition.preedit.map { String(cString: $0) } ?? "")
        if index >= 100 { metric.record(since: start) }
      }
      while index < cycles + 100 || elapsed() < minimumSeconds {
        try autoreleasepool {
          if index > 0 && index.isMultiple(of: 50) {
            let start = DispatchTime.now().uptimeNanoseconds
            presenter.hide()
            guard api.destroy_session(session), !api.find_session(session) else {
              throw SettingsError.invalid("旧压力测试会话未释放。")
            }
            session = api.create_session()
            guard session != 0, api.select_schema(session, settings.schema) else {
              throw SettingsError.invalid("重建压力测试会话失败。")
            }
            if index >= 100 { sessionRestart.record(since: start) }
          }
          let start = DispatchTime.now().uptimeNanoseconds
          _ = api.process_key(session, Int32(XK_Escape), 0)
          let input = words[index % words.count]
          for key in input.utf8 {
            if input.utf8.count > 12 { try timedKey(Int32(key), into: &longTyping) }
            else { try timedKey(Int32(key), into: &typing) }
          }
          if index % 7 == 0 {
            for key in "xue".utf8 { try timedKey(Int32(key), into: &typing) }
            for _ in 0..<3 { try timedKey(XK_BackSpace, into: &backspace) }
            guard api.get_input(session).map({ String(cString: $0) }) == input else {
              throw SettingsError.invalid("压力测试退格后的输入不一致。")
            }
            if index >= 100 { editedCompositions += 1 }
          }
          let candidates = QingTypeCandidateSource.read(api: api, session: session, startingAt: 0, limit: 64)
          guard !candidates.isEmpty else { throw SettingsError.invalid("压力测试出现空候选。") }
          presenter.update(candidates: candidates, highlighted: candidates[0].index, settings: QingTypeCandidateSettings(settings),
                           caretRect: NSRect(x: 300, y: 500, width: 1, height: 24), composition: input)
          if index % 10 == 0 { presenter.expand() } else { presenter.collapse() }
          if index % words.count == words.count - 1 {
            _ = api.process_key(session, Int32(XK_Escape), 0)
            presenter.hide()
            guard api.get_input(session).map({ String(cString: $0) }) ?? "" == "" else {
              throw SettingsError.invalid("压力测试取消组合未完成。")
            }
            if index >= 100 { cancelledCompositions += 1 }
          } else {
            selected = nil
            guard presenter.handleKey(code: 49, text: " "),
                  let selected, let expected = candidates.first(where: { $0.index == selected })?.text else {
              throw SettingsError.invalid("压力测试无法选择当前候选。")
            }
            var commit = RimeCommit.rimeStructInit()
            guard api.get_commit(session, &commit) else { throw SettingsError.invalid("压力测试没有收到上屏文字。") }
            let text = commit.text.map { String(cString: $0) }
            _ = api.free_commit(&commit)
            guard text == expected else { throw SettingsError.invalid("压力测试上屏文字与候选不一致。") }
            presenter.hide()
            if index >= 100 { verifiedCommits += 1 }
          }
          if index >= 100 {
            let duration = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            measuredCycles += 1; totalMS += duration
            if times.count < 8192 {
              times.append(duration)
            } else {
              // Uniform reservoir sampling avoids unbounded timing storage and
              // does not alias the periodic expand/edit/cancel workload.
              let replacement = Int.random(in: 0..<measuredCycles)
              if replacement < times.count { times[replacement] = duration }
            }
          }
        }
        if index == 99 {
          try profile.verifyModel(settings: settings, directory: directory)
          started = DispatchTime.now().uptimeNanoseconds
          try sampleMemory()
        }
        if index >= 100, elapsed() >= nextSample { try sampleMemory(); nextSample = elapsed() + interval }
        index += 1
        if index > 100, minimumSeconds > 0 { Thread.sleep(forTimeInterval: 0.01) }
      }
      presenter.hide()
      try sampleMemory()
      let sorted = times.sorted()
      var report: [String: Any] = ["format": "org.qingtype.engine-stress", "formatVersion": 2, "workloadVersion": 3,
        "cycles": measuredCycles, "requestedCycles": cycles, "minimumSeconds": minimumSeconds, "elapsedSeconds": elapsed(),
        "dataIsolated": true, "hostKeyboardEvents": false, "optionalModelLoaded": settings.activeModel != nil,
        "profile": profile.rawValue, "schema": settings.schema, "separateDeploy": separateDeploy,
        "realApplicationInputVerified": false, "candidateButtonsCreated": presenter.window.createdCellCount,
        "verifiedCommits": verifiedCommits, "editedCompositions": editedCompositions, "cancelledCompositions": cancelledCompositions,
        "offscreenLatency": ["typing": typing.summary, "longTyping": longTyping.summary,
                             "backspace": backspace.summary, "sessionRestart": sessionRestart.summary],
        "averageEngineAndLayoutMS": totalMS / Double(measuredCycles),
        "p95EngineAndLayoutMS": sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))],
        "latencySampleCount": times.count, "latencySampling": "reservoir-up-to-8192",
        "warmResidentKB": memory[0]["residentKB"]!, "finalResidentKB": memory.last!["residentKB"]!,
        "memoryStages": stages, "memorySampleIntervalSeconds": interval, "maximumWallGapSeconds": maximumGap,
        "memorySamplesTruncated": memoryTruncated, "memorySamples": memory]
      if let model = settings.activeModel { report["modelSHA256"] = model.sha256 }
      if let corpus {
        report["quality"] = try QingTypeInputQuality.evaluate(api: api, schema: settings.schema, corpus: corpus)
      }
      print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
    }
  }
}

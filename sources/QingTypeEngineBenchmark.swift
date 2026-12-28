import CryptoKit
import Foundation

/// Explicit developer profiles. None read installed settings, user dictionaries
/// or learning databases. The default never consumes optional test assets.
enum QingTypeEngineBenchmark: String {
  case basic, ice, iceModel = "ice-model"

  static func directory(_ id: UUID) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("qingtype-stress-\(id.uuidString)")
  }

  func prepare(api: RimeApi_stdbool, id: UUID) throws {
    let directory = Self.directory(id)
    // Even the worker entry point only accepts a UUID and creates a fresh
    // directory. Never deploy into an existing path supplied by the caller.
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                           attributes: [.posixPermissions: 0o700])
    let environment = ProcessInfo.processInfo.environment
    func fixture(_ key: String) throws -> URL {
      guard let path = environment[key], !path.isEmpty else {
        throw SettingsError.invalid("测试方案 \(rawValue) 缺少 \(key)。")
      }
      return URL(fileURLWithPath: path)
    }
    var settings = QingTypeSettings()
    settings.learningEnabled = false
    settings.pageSize = 7
    if self != .basic {
      settings.schema = "rime_ice"
      settings.rimeIce = try QingTypeRimeIce.install(from: fixture("QINGTYPE_RIME_ICE_TEST_PACKAGE"),
                                                   into: directory, provenance: "isolated benchmark")
    }
    if self == .iceModel {
      let model = try QingTypeContent.importGrammar(from: fixture("QINGTYPE_RIME_ICE_TEST_MODEL"), into: directory,
                                                   expectedSHA256: environment["QINGTYPE_RIME_ICE_TEST_MODEL_SHA256"])
      settings.models = [model]
      settings.activeModelID = model.id
    }
    try settings.save(to: directory)
    guard try QingTypeMaintenance.deploy(api: api, directory: directory).success else {
      throw SettingsError.invalid("压力测试初始化失败。")
    }
  }

  func prepareInWorker(id: UUID) throws {
    let worker = Process()
    worker.executableURL = Bundle.main.executableURL
    worker.arguments = ["--prepare-engine-benchmark", id.uuidString, rawValue]
    worker.standardOutput = FileHandle.nullDevice
    try worker.run()
    worker.waitUntilExit()
    guard worker.terminationReason == .exit && worker.terminationStatus == 0 else {
      throw SettingsError.invalid("隔离编译进程失败，未开始测量。")
    }
  }

  /// A configured model is not proof of use. Check the live engine process
  /// after warm-up, before starting any timers.
  func verifyModel(settings: QingTypeSettings, directory: URL) throws {
    guard (settings.activeModel != nil) == (self == .iceModel), !settings.learningEnabled,
          settings.schema == (self == .basic ? "luna_pinyin_simp" : "rime_ice") else {
      throw SettingsError.invalid("隔离测试配置与请求的方案不符。")
    }
    guard let model = settings.activeModel else { return }
    let expected = directory.appendingPathComponent(model.language + ".gram").resolvingSymlinksInPath()
    let task = Process(), pipe = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
    task.arguments = ["-nP", "-a", "-p", String(getpid()), "-Fn", expected.path]
    task.standardOutput = pipe
    try task.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus == 0, String(decoding: data, as: UTF8.self).split(separator: "\n").contains(where: {
      $0.first == "n" && URL(fileURLWithPath: String($0.dropFirst())).resolvingSymlinksInPath() == expected
    }) else { throw SettingsError.invalid("未确认引擎映射了指定模型，已停止测量。") }
  }
}

enum QingTypeInputQuality {
  /// Feed a single uninterrupted keystroke sequence per row. Only credit an
  /// exact candidate if selection commits the entire target without a suffix.
  static func evaluate(api: RimeApi_stdbool, schema: String, corpus: URL) throws -> [String: Any] {
    let info = try corpus.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard info.isRegularFile == true, let size = info.fileSize, (1...1_048_576).contains(size) else {
      throw SettingsError.invalid("请提供 1 MiB 以内的非空 TSV 评测文件。")
    }
    let data = try Data(contentsOf: corpus)
    guard let text = String(data: data, encoding: .utf8) else { throw SettingsError.invalid("评测文件必须使用 UTF-8。") }
    let rows = text.split(whereSeparator: \.isNewline)
    guard rows.first == "group\tinput\texpected", (2...10001).contains(rows.count) else {
      throw SettingsError.invalid("评测文件表头或条数错误。")
    }
    let session = api.create_session()
    defer { if session != 0 { _ = api.destroy_session(session) } }
    guard session != 0, api.select_schema(session, schema) else { throw SettingsError.invalid("评测会话创建失败。") }
    var ranks: [String: [Int]] = [:]
    for (line, row) in rows.dropFirst().enumerated() {
      try autoreleasepool {
        let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 3, ["common", "sentence", "mixed", "term", "typo"].contains(String(fields[0])),
              (1...128).contains(fields[1].utf8.count), fields[1].utf8.allSatisfy({ (97...122).contains($0) }),
              !fields[2].isEmpty else { throw SettingsError.invalid("评测文件第 \(line + 2) 行无效。") }
        let expected = String(fields[2])
        api.clear_composition(session)
        var consumed = true
        for key in fields[1].utf8 {
          if !api.process_key(session, Int32(key), 0) { consumed = false }
        }
        // Auto-committed text must neither count as a full candidate nor
        // contaminate the next sample's commit buffer.
        var early = RimeCommit.rimeStructInit()
        if api.get_commit(session, &early) { _ = api.free_commit(&early); consumed = false }
        let candidates = QingTypeCandidateSource.read(api: api, session: session, startingAt: 0, limit: 5)
        var rank = 0
        if consumed, let match = candidates.firstIndex(where: { $0.text == expected }),
           api.select_candidate(session, candidates[match].index) {
          var commit = RimeCommit.rimeStructInit()
          if api.get_commit(session, &commit) {
            defer { _ = api.free_commit(&commit) }
            if commit.text.map({ String(cString: $0) }) == expected,
               (api.get_input(session).map { String(cString: $0) } ?? "").isEmpty {
              rank = match + 1
            }
          }
        }
        ranks[String(fields[0]), default: []].append(rank)
      }
    }
    let groups = ranks.mapValues { values in
      ["count": values.count, "top1": values.filter { $0 == 1 }.count,
       "top5": values.filter { $0 > 0 }.count, "ranks": values] as [String: Any]
    }
    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return ["corpusSHA256": hash, "groups": groups,
            "count": rows.count - 1, "metric": "exact-whole-commit", "learningEnabled": false]
  }
}

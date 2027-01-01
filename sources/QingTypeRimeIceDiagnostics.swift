import AppKit
import Yams

enum QingTypeRimeIceDiagnostics {
  static func run(api: RimeApi_stdbool, package: URL) -> Bool {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("qingtype-ice-engine-\(UUID())")
    var initialized = false
    var session: RimeSessionId = 0
    func stop() {
      if session != 0 { _ = api.destroy_session(session); session = 0 }
      if initialized { api.finalize(); initialized = false }
    }
    defer { stop(); try? FileManager.default.removeItem(at: directory) }
    do {
      var checks = 0
      func expect(_ condition: Bool, _ name: String) throws {
        guard condition else { throw SettingsError.invalid("FAIL: \(name)") }
        checks += 1; print("PASS: \(name)")
      }
      var settings = QingTypeSettings()
      settings.rimeIce = try QingTypeRimeIce.install(from: package, into: directory, provenance: "isolated test")
      settings.schema = "rime_ice"
      settings.pageSize = 7
      settings.useShift = false
      settings.personalWords = [.init(text: "清言星河样词", pinyin: "qing yan xing he yang ci", weight: 50000)]
      settings.phrases = [.init(code: "qqing", text: "清言快捷短语"),
                          .init(code: "pdfhetong", text: "清言合同短语")]
      if let path = ProcessInfo.processInfo.environment["QINGTYPE_RIME_ICE_TEST_MODEL"] {
        let model = try QingTypeContent.importGrammar(from: URL(fileURLWithPath: path), into: directory)
        settings.models = [model]; settings.activeModelID = model.id
      }
      func save() throws {
        try settings.save(to: directory)
        let path = directory.appendingPathComponent("rime_ice.custom.yaml")
        var object = try Yams.load(yaml: String(contentsOf: path, encoding: .utf8)) as! [String: Any]
        var patch = object["patch"] as! [String: Any]
        patch["translator/enable_user_dict"] = false
        object["patch"] = patch
        try (QingTypeSettings.managedHeader + Yams.dump(object: object)).write(to: path, atomically: true, encoding: .utf8)
      }
      func deploy() throws {
        stop()
        let report = try QingTypeMaintenance.deploy(api: api, directory: directory)
        try expect(report.success, "full Rime Ice package compiles with all dependencies")
        api.initialize(nil); initialized = true
        session = api.create_session()
        try expect(session != 0 && api.select_schema(session, "rime_ice"), "Rime Ice schema starts in an isolated real engine")
      }
      func candidates(_ input: String) -> [QingTypeCandidate] {
        _ = api.process_key(session, Int32(XK_Escape), 0)
        for key in input.utf8 { _ = api.process_key(session, Int32(key), 0) }
        return QingTypeCandidateSource.read(api: api, session: session, startingAt: 0, limit: 128)
      }
      try save()
      // Give the shared patch a distinct timestamp so the test detects an
      // unnecessary rewrite even when both saves happen within one second.
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
        ofItemAtPath: directory.appendingPathComponent("default.custom.yaml").path)
      try deploy()
      let dependencyPrisms = ["melt_eng", "radical_pinyin"].map {
        directory.appendingPathComponent("build/\($0).prism.bin").path
      }
      let originalPrismDates = try dependencyPrisms.map {
        try FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date
      }
      try expect(candidates("nihao").contains { $0.text == "你好" }, "official Chinese dictionary produces nihao candidates")
      var context = RimeContext_stdbool.rimeStructInit()
      let gotContext = api.get_context(session, &context)
      let pageSize = context.menu.page_size
      if gotContext { _ = api.free_context(&context) }
      try expect(gotContext && pageSize == 7, "QingType candidate page size survives package-default isolation")
      let personal = candidates("qingyanxingheyangci")
      try expect(personal.contains { $0.text == "清言星河样词" }, "personal entries join the actual Rime Ice main dictionary")
      try expect(api.select_candidate(session, personal.first { $0.text == "清言星河样词" }!.index), "personal Rime Ice candidate can be selected")
      var commit = RimeCommit.rimeStructInit()
      let got = api.get_commit(session, &commit)
      let text = commit.text.map { String(cString: $0) }
      if got { _ = api.free_commit(&commit) }
      try expect(got && text == "清言星河样词", "personal Rime Ice selection commits exact text")
      checks += try QingTypeInputModeDiagnostics.checkCapsLock(api: api, session: session, profile: "Rime Ice with Shift disabled")
      checks += try QingTypeInputModeDiagnostics.checkEditingKeys(api: api, session: session, profile: "Rime Ice", useShift: settings.useShift)
      checks += try QingTypeInputModeDiagnostics.checkCandidatePunctuation(api: api, session: session, profile: "Rime Ice", settings: settings)
      let config = SquirrelConfig()
      try expect(config.open(schemaID: settings.schema, baseConfig: nil), "open deployed digit recognizers")
      let bindings = config.keyBindings()
      config.close()
      let presenter = QingTypeCandidatePresenter(showsWindow: false)
      let digitIsInput: (String) -> Bool = { bindings.acceptsDigit($0, api: api, session: session) }
      var picked: Int?
      presenter.onSelect = { picked = $0 }
      for (code, expected) in [("R12345", "一万二千三百四十五"), ("U4e2d", "中"),
                               ("N20260101", "年"), ("cC1+2", "3"), ("v10", "十")] {
        api.clear_composition(session)
        presenter.hide()
        for byte in code.utf8 {
          let char = String(UnicodeScalar(byte))
          let digit = (48...57).contains(byte)
          if digit && presenter.handleKey(code: 18, text: char, digitIsInput: digitIsInput) { break }
          let shift = (65...90).contains(byte) || char == "+"
          _ = api.process_key(session, Int32(byte), shift ? Int32(kShiftMask.rawValue) : 0)
          let words = QingTypeCandidateSource.read(api: api, session: session, startingAt: 0)
          presenter.update(candidates: words, highlighted: 0, settings: QingTypeCandidateSettings(settings),
                           caretRect: NSRect(x: 200, y: 400, width: 0, height: 20))
        }
        try expect(picked == nil && api.get_input(session).map { String(cString: $0) } == code &&
                   presenter.window.numberedCandidates.contains { $0.text.contains(expected) },
                   "\(code) passes matching digits to the Rime Ice translator")
      }
      _ = candidates("R12")
      api.set_caret_pos(session, 2)
      try expect(bindings.acceptsDigit("3", api: api, session: session), "recognizer accepts a mid-code digit")
      let ordinary = candidates("ni")
      presenter.update(candidates: ordinary, highlighted: 0, settings: QingTypeCandidateSettings(settings),
                       caretRect: NSRect(x: 200, y: 400, width: 0, height: 20))
      try expect(presenter.handleKey(code: 19, text: "2", digitIsInput: digitIsInput) && picked == 1,
                 "ordinary pinyin retains visible numeric selection")
      presenter.hide()
      try expect(candidates("hello").contains { $0.text.lowercased() == "hello" }, "English dependency is loaded")
      let dates = candidates("rq").map(\.text)
      try expect(dates.contains { $0.range(of: "^20[0-9]{2}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil }, "Lua date translator executes")
      try expect(candidates("nl").contains { $0.text.contains("年") && $0.text.contains("月") }, "Lua lunar translator loads its static database")
      try expect(candidates("qqing").contains { $0.text == "清言快捷短语" }, "existing quick phrases work with Rime Ice")
      // Exercise complete first-choice commits, including collisions
      // with a shortcut, a native mixed phrase and genuine full pinyin.
      var commits = [
        ("rustdaima", "Rust代码"), ("baocunpdf", "保存PDF"), ("chakanpdfhetong", "查看PDF合同"),
        ("gognzuo", "工作"), ("zhongwenn", "中文"), ("zhonfwen", "中文"), ("zhngwen", "中文"),
        // A competing edit, legal syllables without a matching word, and a long omission.
        ("jeshu", "结束"), ("cepiao", "车票"), ("hangjinglu", "长颈鹿"), ("ianjin", "天津"),
        // Legal syllables after a swap, plus competing swaps and omissions.
        ("hunajing", "环境"), ("jinacha", "检查"), ("ranou", "然后"), ("baniaoshi", "半小时"),
        ("miabaodian", "面包店"), ("zoune", "走呢"), ("zaijianne", "再见呢"),
        // Plausible insertions must not displace the original words or a short sentence.
        ("jidian", "几点"), ("zijin", "资金"), ("tayaoqu", "他要去"),
        ("pdfhetong", "清言合同短语"), ("usbjiekou", "USB接口"), ("aihuahua", "爱画画"),
        ("nihaoa", "你好啊"), ("iphone", "iPhone")
      ]
      if settings.activeModel?.sha256 == QingTypeRimeIce.tunedWanxiangHansSHA256 {
        commits += [
          ("jintianwanshanghaixuyaokanyibianketangbiji", "今天晚上还需要看一遍课堂笔记"),
          ("wodasuanzhoumozaijiatingyinyue", "我打算周末在家听音乐"),
          ("zhedaotihaiyoubiedejiefama", "这道题还有别的解法吗")
        ]
      }
      for (code, expected) in commits {
        let first = candidates(code).first
        guard first?.text == expected, api.select_candidate(session, 0) else {
          throw SettingsError.invalid("FAIL: Rime Ice first candidate for \(code) should be \(expected)")
        }
        var selected = RimeCommit.rimeStructInit()
        let committed = api.get_commit(session, &selected)
        defer { if committed { _ = api.free_commit(&selected) } }
        try expect(committed && selected.text.map { String(cString: $0) } == expected &&
                   (api.get_input(session).map { String(cString: $0) } ?? "").isEmpty,
                   "Rime Ice commits the entire first candidate for \(code)")
      }
      let ambiguous = candidates("bobao").prefix(5)
      try expect(ambiguous.first?.text == "播报" && ambiguous.dropFirst().contains { $0.text == "宝宝" },
                 "Rime Ice keeps an exact word ahead of a missing-key alternative in the first five")
      let homophones = candidates("ijngdian").prefix(5).map(\.text)
      try expect(homophones.first == "经典" && homophones.contains("景点"),
                 "a second full-word homophone is available for the same corrected spelling")
      let ticket = candidates("chepiao").prefix(5).map(\.text)
      try expect(ticket.first == "车票" && !ticket.contains("车皮薄"),
                 "a weak insertion does not clutter a correctly typed word")
      stop()
      api.initialize(nil); initialized = true; session = api.create_session()
      _ = api.select_schema(session, "rime_ice")
      try expect(candidates("qingyanxingheyangci").contains { $0.text == "清言星河样词" }, "personal entries remain after engine restart")
      stop()
      settings.phrases[0].text = "清言更新短语"
      try save(); try deploy()
      let updatedPrismDates = try dependencyPrisms.map {
        try FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date
      }
      try expect(originalPrismDates.allSatisfy { $0 != nil } && originalPrismDates == updatedPrismDates,
                 "phrase-only saves reuse both Rime Ice dependency prisms")
      try expect(candidates("qqing").first?.text == "清言更新短语", "a phrase-only save updates the first candidate after redeployment")
      stop()
      settings.personalWords = []
      try save(); try deploy()
      try expect(!candidates("qingyanxingheyangci").contains { $0.text == "清言星河样词" }, "removing the fixed personal source works after Rime Ice redeployment")
      let compiled = try Yams.load(yaml: String(contentsOf: directory.appendingPathComponent("build/rime_ice.schema.yaml"), encoding: .utf8)) as! [String: Any]
      let translator = compiled["translator"] as? [String: Any]
      try expect(translator?["user_dict"] as? String == "rime_ice", "Rime Ice learning database identity is stable")
      if let model = settings.activeModel {
        try expect((compiled["grammar"] as? [String: Any])?["language"] as? String == model.language, "selected local language model is preserved in Rime Ice")
      }
      print("PASS: \(checks) Rime Ice engine integration checks; actual application typing remains manual acceptance")
      return true
    } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
  }
}

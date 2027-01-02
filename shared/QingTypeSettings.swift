import CryptoKit
import Foundation
import Yams

/// Minimal candidate appearance settings held by the candidate presenter.
struct QingTypeCandidateSettings: Equatable {
  var layout = "linear"
  var fontSize = 16
  var pageSize = 5

  var isVertical: Bool { layout != "linear" }

  var isValid: Bool {
    ["linear", "stacked"].contains(layout) && (12...32).contains(fontSize) && (3...9).contains(pageSize)
  }

  init(layout: String = "linear", fontSize: Int = 16, pageSize: Int = 5) {
    self.layout = layout
    self.fontSize = fontSize
    self.pageSize = pageSize
  }

  init(_ settings: QingTypeSettings) {
    self.layout = settings.layout
    self.fontSize = settings.fontSize
    self.pageSize = settings.pageSize
  }
}

/// Minimal runtime settings needed by the input controller. Decodes only UI
/// fields from settings.json without decoding or normalizing personalWords,
/// phrases, dictionaries, models, or component metadata.
struct QingTypeInputSettings: Codable, Equatable {
  var layout = "linear"
  var fontSize = 16
  var pageSize = 5
  var useSystemCandidates = true

  var candidateSettings: QingTypeCandidateSettings {
    QingTypeCandidateSettings(layout: layout, fontSize: fontSize, pageSize: pageSize)
  }

  init(layout: String = "linear", fontSize: Int = 16, pageSize: Int = 5, useSystemCandidates: Bool = true) {
    self.layout = layout
    self.fontSize = fontSize
    self.pageSize = pageSize
    self.useSystemCandidates = useSystemCandidates
  }

  init(_ settings: QingTypeSettings) {
    self.layout = settings.layout
    self.fontSize = settings.fontSize
    self.pageSize = settings.pageSize
    self.useSystemCandidates = settings.useSystemCandidates
  }

  enum CodingKeys: String, CodingKey {
    case layout, fontSize, pageSize, useSystemCandidates
  }

  init(from decoder: Decoder) throws {
    self.init()
    let values = try decoder.container(keyedBy: CodingKeys.self)
    if values.contains(.layout) { layout = try values.decode(String.self, forKey: .layout) }
    if values.contains(.fontSize) { fontSize = try values.decode(Int.self, forKey: .fontSize) }
    if values.contains(.pageSize) { pageSize = try values.decode(Int.self, forKey: .pageSize) }
    if values.contains(.useSystemCandidates) {
      useSystemCandidates = try values.decode(Bool.self, forKey: .useSystemCandidates)
    }
    guard candidateSettings.isValid else { throw SettingsError.invalid("候选设置值超出支持范围。") }
  }

  static func load(from directory: URL = QingTypePaths.userDirectory) throws -> Self {
    try read(from: directory) ?? Self()
  }

  fileprivate static func read(from directory: URL) throws -> Self? {
    try QingTypePaths.checkDirectory(directory)
    let url = directory.appendingPathComponent("settings.json")
    return try autoreleasepool {
      do {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(Self.self, from: data)
      } catch CocoaError.fileReadNoSuchFile {
        return nil
      }
    }
  }
}

/// The service reloads after startup and deployment. Switching clients or
/// schemas only reads the published snapshot, even during a failed reload.
final class QingTypeInputSettingsCache {
  private let directory: URL
  private let lock = NSLock()
  private var cached = QingTypeInputSettings()
  private(set) var loadCount = 0

  init(directory: URL = QingTypePaths.userDirectory) {
    self.directory = directory
  }

  var current: QingTypeInputSettings {
    lock.lock()
    defer { lock.unlock() }
    return cached
  }

  func reload() throws {
    guard let loaded = try QingTypeInputSettings.read(from: directory) else { return }
    lock.lock()
    defer { lock.unlock() }
    cached = loaded
    loadCount += 1
  }
}

enum QingTypePaths {
  static let userDirectory = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/QingType", isDirectory: true)
  static let reloadNotification = Notification.Name("QingTypeReloadNotification")
  static func checkDirectory(_ directory: URL) throws {
    guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
      throw SettingsError.invalid("清言数据目录包含符号链接，已停止操作以保护原始文件。")
    }
  }
}

struct QuickPhrase: Codable, Equatable, Identifiable {
  var id = UUID()
  var code: String
  var text: String
}

struct QingTypeSettings: Codable, Equatable {
  var schema = "luna_pinyin_simp"
  var layout = "linear"
  var fontSize = 16
  var pageSize = 5
  var inlinePreedit = true
  var useShift = true
  var learningEnabled = true
  var fuzzyPinyin = QingTypeFuzzyPinyin()
  var phrases: [QuickPhrase] = []
  var personalWords: [PersonalWord] = []
  var useSystemCandidates = true
  var dictionaries: [DictionaryAsset] = []
  var models: [GrammarAsset] = []
  var activeModelID: String?
  var rimeIce: RimeIceAsset?

  var activeModel: GrammarAsset? { models.first { $0.id == activeModelID } }
  var managedSchemaIDs: [String] {
    ["luna_pinyin_simp", "luna_pinyin", "qingtype_double_pinyin"] + (rimeIce == nil ? [] : ["rime_ice"])
  }

  init() {}

  enum CodingKeys: String, CodingKey {
    case schema, layout, fontSize, pageSize, inlinePreedit, useShift, learningEnabled, phrases, personalWords
    case useSystemCandidates, dictionaries, models, activeModelID, rimeIce, fuzzyPinyin
  }

  init(from decoder: Decoder) throws {
    self.init()
    let values = try decoder.container(keyedBy: CodingKeys.self)
    schema = try values.decodeIfPresent(String.self, forKey: .schema) ?? schema
    layout = try values.decodeIfPresent(String.self, forKey: .layout) ?? layout
    fontSize = try values.decodeIfPresent(Int.self, forKey: .fontSize) ?? fontSize
    pageSize = try values.decodeIfPresent(Int.self, forKey: .pageSize) ?? pageSize
    inlinePreedit = try values.decodeIfPresent(Bool.self, forKey: .inlinePreedit) ?? inlinePreedit
    useShift = try values.decodeIfPresent(Bool.self, forKey: .useShift) ?? useShift
    learningEnabled = try values.decodeIfPresent(Bool.self, forKey: .learningEnabled) ?? true
    fuzzyPinyin = try values.decodeIfPresent(QingTypeFuzzyPinyin.self, forKey: .fuzzyPinyin) ?? QingTypeFuzzyPinyin()
    phrases = try values.decodeIfPresent([QuickPhrase].self, forKey: .phrases) ?? []
    personalWords = try (values.decodeIfPresent([PersonalWord].self, forKey: .personalWords) ?? []).map { try $0.normalized() }
    useSystemCandidates = try values.decodeIfPresent(Bool.self, forKey: .useSystemCandidates) ?? true
    dictionaries = try values.decodeIfPresent([DictionaryAsset].self, forKey: .dictionaries) ?? []
    models = try values.decodeIfPresent([GrammarAsset].self, forKey: .models) ?? []
    activeModelID = try values.decodeIfPresent(String.self, forKey: .activeModelID)
    rimeIce = try values.decodeIfPresent(RimeIceAsset.self, forKey: .rimeIce)
  }

  static let managedHeader = "# Managed by QingType Settings.\n"

  private static func readJSON(from directory: URL) throws -> Data? {
    try QingTypePaths.checkDirectory(directory)
    let url = directory.appendingPathComponent("settings.json")
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return try Data(contentsOf: url)
  }

  private static func decode(_ data: Data?) throws -> Self {
    guard let data else { return Self() }
    return try JSONDecoder().decode(Self.self, from: data)
  }

  static func load(from directory: URL = QingTypePaths.userDirectory) throws -> Self {
    try decode(readJSON(from: directory))
  }

  private func encodedSettings() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return try encoder.encode(self)
  }

  // Codable ignores unknown keys, including nested ones. A decoded equality
  // check alone can silently discard settings written by another version.
  // Allow old files with missing defaults and harmless formatting changes.
  private func canRewrite(_ source: Data?) throws -> Bool {
    guard let source else { return true }
    let encoded = try encodedSettings()
    if source == encoded { return true }
    func covered(_ input: Any, by output: Any) -> Bool {
      if let fields = input as? [String: Any] {
        guard let known = output as? [String: Any] else { return false }
        return fields.allSatisfy { key, value in
          guard let target = known[key] else { return false }
          return covered(value, by: target)
        }
      }
      if let elements = input as? [Any] {
        guard let targets = output as? [Any], elements.count == targets.count else { return false }
        return zip(elements, targets).allSatisfy { covered($0, by: $1) }
      }
      return true
    }
    return try covered(JSONSerialization.jsonObject(with: source), by: JSONSerialization.jsonObject(with: encoded))
  }

  static func checkExistingSettings(_ data: Data?) throws {
    guard let data else { return }
    guard try decode(data).canRewrite(data) else {
      throw SettingsError.invalid("settings.json 含有当前版本无法保留的字段，已停止写入。请使用支持这些字段的版本。")
    }
  }

  /// Keep a fingerprint of the exact bytes read or generated, never a later
  /// read of the path. A formatting-only edit still gets a semantic comparison.
  struct Snapshot {
    let settings: QingTypeSettings
    private let digest: SHA256.Digest?

    init(_ settings: QingTypeSettings) {
      self.settings = settings
      digest = nil
    }

    fileprivate init(_ settings: QingTypeSettings, json: Data?) {
      self.settings = settings
      digest = json.map { SHA256.hash(data: $0) }
    }

    init(from directory: URL) throws {
      let data = try QingTypeSettings.readJSON(from: directory)
      let settings = try QingTypeSettings.decode(data)
      // Only grant the fast path to a snapshot we can write without losing keys.
      self.init(settings, json: try settings.canRewrite(data) ? data : nil)
    }

    func matches(_ data: Data?) throws -> Bool {
      if let digest, let data, SHA256.hash(data: data) == digest { return true }
      return try QingTypeSettings.decode(data) == settings && settings.canRewrite(data)
    }

    /// Recovery must still inspect the restored file if its parent task was
    /// cancelled. Only preflight checks should honour caller cancellation.
    func matchesFile(in directory: URL) async throws -> Bool {
      try await Task.detached(priority: .userInitiated) {
        try self.matches(QingTypeSettings.readJSON(from: directory))
      }.value
    }

    func requireCurrent(in directory: URL = QingTypePaths.userDirectory,
                        message: String = "设置已被其他程序修改，请重开清言后重试。") async throws {
      try Task.checkCancellation()
      let matches = try await matchesFile(in: directory)
      try Task.checkCancellation()
      guard matches else { throw SettingsError.invalid(message) }
    }
  }

  static func ensureInitialConfiguration() throws {
    let directory = QingTypePaths.userDirectory
    let settings = try load(from: directory)
    let files = ["settings.json", "default.custom.yaml", "squirrel.custom.yaml", "custom_phrase.txt", "qingtype_main.dict.yaml"] +
      (settings.personalWords.isEmpty ? [] : [QingTypePersonalDictionary.tableName + ".dict.yaml"])
    if files.contains(where: { !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }) {
      try settings.save(to: directory)
    }
  }

  func validate() throws {
    try QingTypePersonalDictionary.validate(personalWords)
    try validateOptions()
  }

  private func validateOptions() throws {
    if let rimeIce { try QingTypeRimeIce.validate(rimeIce) }
    guard schema != "rime_ice" || rimeIce != nil else { throw SettingsError.invalid("请先安装完整雾凇方案，再选择雾凇拼音。") }
    guard managedSchemaIDs.contains(schema), QingTypeCandidateSettings(self).isValid else {
      throw SettingsError.invalid("设置值超出支持范围。")
    }
    var codes = Set<String>()
    for dictionary in dictionaries {
      guard !dictionary.tables.isEmpty, dictionary.tables.allSatisfy({
        $0.range(of: "^qingtype_dict_[a-f0-9]+_[0-9]+$", options: .regularExpression) != nil
      }) else { throw SettingsError.invalid("词库清单中的文件名不合法，请重新导入。") }
    }
    if let activeModelID {
      guard let model = models.first(where: { $0.id == activeModelID }),
            model.language == "qingtype_model_" + model.sha256,
            model.sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
        throw SettingsError.invalid("未找到所选模型，请重新导入。")
      }
      if (model.variant == "hans" && schema == "luna_pinyin") ||
          (model.variant == "hant" && schema != "luna_pinyin") {
        throw SettingsError.invalid("所选模型的简繁类型与输入方案不同，请更换模型或输入方案。")
      }
    }
    for phrase in phrases {
      let text = phrase.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !phrase.code.isEmpty, phrase.code.utf8.allSatisfy({ (97...122).contains($0) }),
            !text.isEmpty, !text.hasPrefix("#"),
            phrase.text.rangeOfCharacter(from: .newlines) == nil,
            !phrase.text.contains("\t"), !phrase.text.contains("\0") else {
        throw SettingsError.invalid("短语编码只支持小写英文字母。内容不能为空、以 # 开头或包含换行、制表符、空字符。")
      }
      guard codes.insert(phrase.code).inserted else {
        throw SettingsError.invalid("短语编码“\(phrase.code)”重复，请使用不同编码。")
      }
    }
  }

  func generatedFiles() throws -> [String: Data] {
    try validateOptions()
    // dictionaryData validates every word and checks duplicate IDs and keys.
    let personalDictionary = try QingTypePersonalDictionary.dictionaryData(personalWords)
    let shift = useShift ? "inline_ascii" : "noop"
    let defaults = """
    \(Self.managedHeader)patch:
      schema_list:
        - schema: \(schema)
      menu/page_size: \(pageSize)
      ascii_composer/switch_key/Caps_Lock: commit_code
      ascii_composer/switch_key/Shift_L: \(shift)
      ascii_composer/switch_key/Shift_R: \(shift)

    """
    let appearance = """
    \(Self.managedHeader)patch:
      show_notifications_when: never
      style/color_scheme: native
      style/color_scheme_dark: native
      style/candidate_list_layout: \(layout)
      style/text_orientation: horizontal
      style/inline_preedit: \(useSystemCandidates || inlinePreedit)
      style/inline_candidate: false
      style/font_point: \(fontSize)
      style/label_font_point: \(max(11, fontSize - 5))
      style/comment_font_point: \(max(12, fontSize - 3))
      style/candidate_format: "[label]  [candidate] [comment]"
      style/corner_radius: 10
      style/hilited_corner_radius: 6
      style/border_width: -4
      style/border_height: -4
      style/line_spacing: 5
      style/spacing: 7
      style/translucency: true
      style/memorize_size: true
      style/show_paging: false

    """
    let phraseText = Self.managedHeader + "# 编码需为小写英文字母。\n" +
      phrases.map { "\($0.text)\t\($0.code)\t10000\n" }.joined()
    var files = ["settings.json": try encodedSettings(),
            "default.custom.yaml": Data(defaults.utf8),
            "squirrel.custom.yaml": Data(appearance.utf8),
            "custom_phrase.txt": Data(phraseText.utf8)]
    files[QingTypePersonalDictionary.tableName + ".dict.yaml"] = personalDictionary
    let personalTables = personalWords.isEmpty ? [] : [QingTypePersonalDictionary.tableName]
    let tables = personalTables + ["luna_pinyin"] + dictionaries.filter(\.enabled).flatMap(\.tables)
    let dictionary: [String: Any] = ["name": "qingtype_main", "version": "0.2", "sort": "by_weight",
                                     "use_preset_vocabulary": true, "import_tables": tables]
    files["qingtype_main.dict.yaml"] = Data((Self.managedHeader + "---\n" + (try Yams.dump(object: dictionary)) + "...\n").utf8)
    if let rimeIce {
      var iceDictionary = dictionary
      iceDictionary["name"] = QingTypeRimeIce.dictionaryName
      iceDictionary["import_tables"] = personalTables + rimeIce.tables + dictionaries.filter(\.enabled).flatMap(\.tables)
      files[QingTypeRimeIce.dictionaryName + ".dict.yaml"] = Data((Self.managedHeader + "---\n" + (try Yams.dump(object: iceDictionary)) + "...\n").utf8)
    }
    for schemaID in managedSchemaIDs {
      let prism = "qingtype_" + schemaID
      var patch: [String: Any] = ["translator/dictionary": schemaID == "rime_ice" ? QingTypeRimeIce.dictionaryName : "qingtype_main", "translator/prism": prism,
                                   "translator/user_dict": schemaID == "rime_ice" ? "rime_ice" : "qingtype_main",
                                   "translator/enable_user_dict": learningEnabled,
                                   "grammar/language": activeModel?.language ?? ""]
      if schemaID == "rime_ice" {
        patch["translator/user_dict"] = "rime_ice"
        patch["radical_reverse_lookup/dictionary"] = QingTypeRimeIce.dictionaryName
        // Probe full readings without opening a second learning database or
        // recursively running the rest of the scheme's translators.
        patch["engine/translators/@next"] = "lua_translator@*qingtype_assist"
        patch["qingtype_lookup/dictionary"] = QingTypeRimeIce.dictionaryName
        patch["qingtype_lookup/prism"] = prism
        patch["qingtype_lookup/enable_user_dict"] = false
        patch["qingtype_lookup/enable_completion"] = false
        patch["qingtype_lookup/enable_word_completion"] = false
        patch["qingtype_lookup/spelling_hints"] = 12
        patch["qingtype_lookup/always_show_comments"] = true
        if activeModel?.sha256 == QingTypeRimeIce.tunedWanxiangHansSHA256 {
          // Keep alternatives at each word boundary and reduce the advantage
          // of incidental collocations. Leave the spelling probe unchanged.
          patch["translator/max_homophones"] = 5
          for (key, value) in QingTypeRimeIce.wanxiangPenalties { patch["grammar/" + key] = value }
          // Keep Rime Ice's final uniquifier after the optional second sentence.
          patch["engine/filters/@before last"] = QingTypeRimeIce.sentenceFilter
        }
      }
      if activeModel != nil {
        patch["grammar/collocation_prism"] = prism + ".prism"
        patch["translator/contextual_suggestions"] = false
      }
      // The simplified schema inherits luna_pinyin including its custom patch.
      // Insert once on the parent; inserting again here would duplicate rules.
      if schemaID != "luna_pinyin_simp" {
        for (key, rule) in fuzzyPinyin.schemaPatch { patch[key] = rule }
      }
      files[schemaID + ".custom.yaml"] = Data((Self.managedHeader + (try Yams.dump(object: ["patch": patch]))).utf8)
    }
    return files
  }

  func verifyActiveModel(in directory: URL) throws {
    if let activeModel {
      let url = directory.appendingPathComponent(activeModel.language + ".gram")
      let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard values.isRegularFile == true, values.isSymbolicLink != true,
            try QingTypeContent.digest(of: url) == activeModel.sha256 else {
        throw SettingsError.invalid("已选模型校验失败，请重新导入；原设置未更改。")
      }
    }
  }

  /// A draft and its validated output travel together through preflight,
  /// the write and recovery. Callers cannot substitute arbitrary file names.
  struct PreparedSave {
    let snapshot: Snapshot
    let files: [String: Data]

    init(_ settings: QingTypeSettings) throws {
      files = try settings.generatedFiles()
      snapshot = Snapshot(settings, json: files["settings.json"])
    }

    func save(to directory: URL, transactionBackup: (([String: Data]) throws -> Void)? = nil) throws {
      try snapshot.settings.write(files, to: directory, transactionBackup: transactionBackup)
    }
  }

  func prepareSave() async throws -> PreparedSave {
    try await QingTypePersonalDictionary.background { try PreparedSave(self) }
  }

  func save(to directory: URL = QingTypePaths.userDirectory) throws {
    try PreparedSave(self).save(to: directory)
  }

  // Recheck ownership and required assets at write time, even after preflight.
  private func write(_ files: [String: Data], to directory: URL,
                     transactionBackup: (([String: Data]) throws -> Void)?) throws {
    try QingTypePaths.checkDirectory(directory)
    let manager = FileManager.default
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    var required: [String] = dictionaries.filter(\.enabled).flatMap(\.tables).map { $0 + ".dict.yaml" }
    if let activeModel { required.append(activeModel.language + ".gram") }
    if let rimeIce { required.append(contentsOf: rimeIce.files.map(\.path)) }
    for name in required where !manager.fileExists(atPath: directory.appendingPathComponent(name).path) {
      throw SettingsError.invalid("缺少已启用的文件：\(name)，请重新导入。")
    }
    try verifyActiveModel(in: directory)
    var previous: [String: Data] = [:]
    for name in files.keys {
      let url = directory.appendingPathComponent(name)
      if manager.fileExists(atPath: url.path) {
        let contents = try Data(contentsOf: url)
        if name != "settings.json", !contents.starts(with: Data(Self.managedHeader.utf8)) {
          throw SettingsError.invalid("\(name) 含有手动配置。请先移走或备份这个文件，再保存设置。")
        }
        previous[name] = contents
      }
    }
    // Rime treats source timestamps as cache keys. Rewriting a shared patch
    // with identical content invalidates the compiled indexes of its dependents.
    let changed = files.keys.filter { name in
      if files[name] != previous[name] { return true }
      let url = directory.appendingPathComponent(name)
      return (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }.sorted()
    // A deployment transaction owns the rollback snapshot, even on a
    // redeploy. Standalone writes still need their own recovery copy.
    if let transactionBackup {
      try transactionBackup(previous)
    } else if !changed.isEmpty && !previous.isEmpty {
      try Self.checkExistingSettings(previous["settings.json"])
      let backup = directory.appendingPathComponent("backups/\(UUID().uuidString)", isDirectory: true)
      try manager.createDirectory(at: backup, withIntermediateDirectories: true)
      for (name, data) in previous { try data.write(to: backup.appendingPathComponent(name), options: .atomic) }
    }
    var written: [String] = []
    do {
      for name in changed {
        try files[name]!.write(to: directory.appendingPathComponent(name), options: .atomic)
        written.append(name)
      }
    } catch {
      for name in written {
        let url = directory.appendingPathComponent(name)
        if let data = previous[name] { try? data.write(to: url, options: .atomic) }
        else { try? manager.removeItem(at: url) }
      }
      throw error
    }
  }
}

enum SettingsError: LocalizedError {
  case invalid(String)
  var errorDescription: String? {
    switch self { case .invalid(let message): return message }
  }
}

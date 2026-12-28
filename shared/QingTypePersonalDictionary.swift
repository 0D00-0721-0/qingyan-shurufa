import Foundation

struct PersonalWord: Codable, Equatable, Identifiable {
  var id: UUID = UUID()
  var text: String
  var pinyin: String
  var weight: Int = 1000

  static func normalizePinyin(_ value: String) -> String {
    value.lowercased().replacingOccurrences(of: "u:", with: "v").replacingOccurrences(of: "ü", with: "v")
      .replacingOccurrences(of: "'", with: " ").replacingOccurrences(of: "’", with: " ")
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  /// Equivalent to `^[a-z]+(?: [a-z]+)*$` with length <= 256, avoiding
  /// per-entry NSRegularExpression overhead across up to 100,000 entries.
  private static func isValidNormalizedPinyin(_ value: String) -> Bool {
    let bytes = value.utf8
    guard !bytes.isEmpty, bytes.count <= 256 else { return false }
    var previousWasSpace = true
    for byte in bytes {
      if byte >= 97 && byte <= 122 {
        previousWasSpace = false
      } else if byte == 32 && !previousWasSpace {
        previousWasSpace = true
      } else {
        return false
      }
    }
    return !previousWasSpace
  }

  var key: String { text.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines) + "\0" + Self.normalizePinyin(pinyin) }

  func normalized() throws -> Self {
    var value = self
    value.text = text.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
    value.pinyin = Self.normalizePinyin(pinyin)
    guard !value.text.isEmpty, value.text.count <= 128, !value.text.hasPrefix("#"),
          !value.text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) else {
      throw SettingsError.invalid("词语不能为空、超过 128 字、以 # 开头或包含控制字符。")
    }
    guard Self.isValidNormalizedPinyin(value.pinyin) else {
      throw SettingsError.invalid("拼音应为无声调字母，音节用空格分隔；ü 可写成 v。")
    }
    guard (0...1_000_000_000).contains(weight) else {
      throw SettingsError.invalid("词频应为 0 到 1000000000 之间的整数。")
    }
    return value
  }
}

enum PersonalWordSort: String, CaseIterable {
  case pinyin = "拼音"
  case text = "词语"
  case weight = "词频从高到低"
}

/// Caches sorted and filtered personal dictionary results outside SwiftUI body
/// evaluation, normalizing the search query once per update and reusing the
/// sorted index while the user types search text or interacts with selection.
struct PersonalWordQueryState {
  private struct IndexedWord {
    let word: PersonalWord
    let loweredText: String
    let normalizedPinyin: String
    let sortKey: String
  }

  private var indexedSourceVersion: Int?
  private var indexedSort: PersonalWordSort?
  private var sortedIndex: [IndexedWord] = []
  private var cachedQuery: String?

  private(set) var visibleWords: [PersonalWord] = []
  private(set) var visibleIDs: Set<UUID> = []
  private(set) var visibleByID: [UUID: PersonalWord] = [:]
  private(set) var sortComputeCount = 0
  private(set) var filterComputeCount = 0

  func needsUpdate(sourceVersion: Int, query: String, sort: PersonalWordSort) -> Bool {
    indexedSourceVersion != sourceVersion || indexedSort != sort || cachedQuery != query
  }

  @discardableResult
  mutating func update(words: [PersonalWord], sourceVersion: Int, query: String, sort: PersonalWordSort) -> Bool {
    let needsSort = indexedSourceVersion != sourceVersion || indexedSort != sort
    let needsFilter = needsSort || cachedQuery != query
    guard needsFilter else { return false }

    if needsSort {
      let entries: [IndexedWord]
      if indexedSourceVersion == sourceVersion {
        entries = sortedIndex
      } else {
        entries = words.map { word in
          let canonicalText = word.text.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
          let normalizedPinyin = PersonalWord.normalizePinyin(word.pinyin)
          return IndexedWord(
            word: word,
            loweredText: word.text.lowercased(),
            normalizedPinyin: normalizedPinyin,
            sortKey: canonicalText + "\0" + normalizedPinyin
          )
        }
      }
      sortedIndex = entries.sorted { lhs, rhs in
        if sort == .weight && lhs.word.weight != rhs.word.weight { return lhs.word.weight > rhs.word.weight }
        let first = sort == .text ? lhs.word.text : lhs.word.pinyin
        let second = sort == .text ? rhs.word.text : rhs.word.pinyin
        if first != second { return first.localizedStandardCompare(second) == .orderedAscending }
        return lhs.sortKey < rhs.sortKey
      }
      indexedSourceVersion = sourceVersion
      indexedSort = sort
      sortComputeCount += 1
    }

    let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let loweredQuery = trimmedQuery.lowercased()
    let normalizedPinyinQuery = loweredQuery.isEmpty ? "" : PersonalWord.normalizePinyin(loweredQuery)

    if loweredQuery.isEmpty {
      visibleWords = sortedIndex.map(\.word)
    } else {
      visibleWords = sortedIndex.compactMap { entry in
        if entry.loweredText.contains(loweredQuery) { return entry.word }
        if !normalizedPinyinQuery.isEmpty && entry.normalizedPinyin.contains(normalizedPinyinQuery) { return entry.word }
        return nil
      }
    }
    visibleIDs = Set(visibleWords.map(\.id))
    visibleByID = Dictionary(visibleWords.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    cachedQuery = query
    filterComputeCount += 1
    return true
  }
}

enum PersonalDictionaryFormat: String, CaseIterable, Identifiable {
  case csv, tsv, txt
  var id: String { rawValue }
  var delimiter: Character { self == .csv ? "," : "\t" }
  var title: String { self == .txt ? "TXT（制表符分隔）" : rawValue.uppercased() }
}

enum PersonalImportPolicy: String, CaseIterable, Identifiable {
  case keepExisting, replaceExisting, higherWeight
  var id: String { rawValue }
  var title: String {
    switch self {
    case .keepExisting: return "保留原记录"
    case .replaceExisting: return "使用导入记录"
    case .higherWeight: return "保留较高词频"
    }
  }
}

struct PersonalImportRow: Identifiable {
  let id = UUID()
  var line: Int
  var word: PersonalWord?
  var error: String?
}
struct PersonalImportPreview: Identifiable {
  let id = UUID()
  var name: String
  var rows: [PersonalImportRow]
  var ignoredLines: Int
}
struct PersonalImportDecision: Identifiable {
  enum Action: String { case added = "新增", updated = "更新", skipped = "跳过", failed = "失败" }
  var id: UUID
  var line: Int
  var word: PersonalWord?
  var action: Action
  var reason: String
}
struct PersonalImportResult {
  var words: [PersonalWord]
  var decisions: [PersonalImportDecision]
  private let addedCount: Int
  private let updatedCount: Int
  private let skippedCount: Int
  private let failedCount: Int

  init(words: [PersonalWord], decisions: [PersonalImportDecision],
       addedCount: Int, updatedCount: Int, skippedCount: Int, failedCount: Int) {
    self.words = words
    self.decisions = decisions
    self.addedCount = addedCount
    self.updatedCount = updatedCount
    self.skippedCount = skippedCount
    self.failedCount = failedCount
  }

  func count(_ action: PersonalImportDecision.Action) -> Int {
    switch action {
    case .added: return addedCount
    case .updated: return updatedCount
    case .skipped: return skippedCount
    case .failed: return failedCount
    }
  }
  var changedCount: Int { addedCount + updatedCount }
  var summary: String { "新增 \(addedCount) · 更新 \(updatedCount) · 跳过 \(skippedCount) · 失败 \(failedCount)" }
}

/// Caches merge results per conflict policy so import previews do not re-run
/// full merges on SwiftUI re-renders or when switching back to a prior policy.
struct PersonalImportMergeCache {
  let preview: PersonalImportPreview
  let existing: [PersonalWord]
  private var results: [PersonalImportPolicy: PersonalImportResult] = [:]
  private(set) var computeCount = 0

  init(preview: PersonalImportPreview, existing: [PersonalWord]) {
    self.preview = preview
    self.existing = existing
  }

  func cachedResult(for policy: PersonalImportPolicy) -> PersonalImportResult? {
    results[policy]
  }

  mutating func result(for policy: PersonalImportPolicy) -> PersonalImportResult {
    if let cached = results[policy] { return cached }
    let computed = QingTypePersonalDictionary.merge(preview, into: existing, policy: policy)
    results[policy] = computed
    computeCount += 1
    return computed
  }

  mutating func store(_ result: PersonalImportResult, for policy: PersonalImportPolicy) {
    if results[policy] == nil { computeCount += 1 }
    results[policy] = result
  }
}

enum QingTypePersonalDictionary {
  static let tableName = "qingtype_personal"
  // A legal full-capacity export (100,000 max-length entries) can reach ~78 MB
  // in UTF-8 or ~106 MB in UTF-16 BOM. Keep a bounded 128 MB safety ceiling so
  // any legal export round-trips while oversized non-dictionary files are blocked.
  static let maxImportBytes = 128 * 1024 * 1024
  static var maxImportMegabytes: Int { maxImportBytes / (1024 * 1024) }
  static let maxEntries = 100_000
  static let maxIgnoredLines = 100_000

  private static func normalizedAndValidated(_ words: [PersonalWord]) throws -> [(word: PersonalWord, key: String)] {
    guard words.count <= maxEntries else { throw SettingsError.invalid("个人词库最多支持 \(maxEntries) 条。") }
    var keys = Set<String>(minimumCapacity: words.count)
    var ids = Set<UUID>(minimumCapacity: words.count)
    var result: [(word: PersonalWord, key: String)] = []
    result.reserveCapacity(words.count)
    for word in words {
      let normalized = try word.normalized()
      let key = normalized.text + "\0" + normalized.pinyin
      guard keys.insert(key).inserted, ids.insert(word.id).inserted else {
        throw SettingsError.invalid("个人词条“\(word.text)”与已有记录重复（词语和拼音均相同）。")
      }
      result.append((normalized, key))
    }
    return result
  }

  static func validate(_ words: [PersonalWord]) throws {
    _ = try normalizedAndValidated(words)
  }

  static func upsert(_ word: PersonalWord, in words: [PersonalWord]) throws -> [PersonalWord] {
    let value = try word.normalized()
    guard !words.contains(where: { $0.id != value.id && $0.key == value.key }) else {
      throw SettingsError.invalid("已有相同词语和拼音的记录，请直接编辑那条记录。")
    }
    var result = words
    if let index = result.firstIndex(where: { $0.id == value.id }) { result[index] = value }
    else { result.append(value) }
    try validate(result)
    return result
  }

  static func dictionaryData(_ words: [PersonalWord]) throws -> Data {
    let validated = try normalizedAndValidated(words)
    let header = QingTypeSettings.managedHeader + "---\nname: \(tableName)\nversion: '1'\nsort: by_weight\nuse_preset_vocabulary: false\ncolumns: [text, code, weight]\n...\n"
    var output = header
    output.reserveCapacity(header.utf8.count + validated.count * 24)
    for item in validated {
      output += item.word.text
      output += "\t"
      output += item.word.pinyin
      output += "\t"
      output += String(item.word.weight)
      output += "\n"
    }
    return Data(output.utf8)
  }

  static func preview(url: URL) throws -> PersonalImportPreview {
    guard let format = PersonalDictionaryFormat(rawValue: url.pathExtension.lowercased()) else {
      throw SettingsError.invalid("请选择 CSV、TSV 或 TXT 个人词库文件。")
    }
    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard size <= maxImportBytes else { throw SettingsError.invalid("导入文件不能超过 \(maxImportMegabytes) MB。") }
    return try autoreleasepool {
      let data = try Data(contentsOf: url)
      guard data.count <= maxImportBytes else { throw SettingsError.invalid("导入文件不能超过 \(maxImportMegabytes) MB。") }
      let text: String?
      if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) { text = String(data: data, encoding: .utf16) }
      else { text = String(data: data, encoding: .utf8) }
      guard let text else { throw SettingsError.invalid("请使用 UTF-8，或带 BOM 的 UTF-16 编码保存词库。") }
      return try preview(text: text, format: format, name: url.lastPathComponent)
    }
  }

  static func preview(text: String, format: PersonalDictionaryFormat, name: String = "导入文件") throws -> PersonalImportPreview {
    guard text.utf8.count <= maxImportBytes else { throw SettingsError.invalid("导入文件不能超过 \(maxImportMegabytes) MB。") }
    var rows: [PersonalImportRow] = [], ignored = 0
    var columns = ["text", "pinyin", "weight"]
    var examinedHeader = false
    let aliases = ["word": "text", "text": "text", "词语": "text", "词条": "text", "pinyin": "pinyin", "code": "pinyin", "拼音": "pinyin", "编码": "pinyin", "weight": "weight", "frequency": "weight", "词频": "weight"]
    let startIndex = text.hasPrefix("\u{feff}") ? text.index(after: text.startIndex) : text.startIndex
    try parse(text: text[startIndex...], delimiter: format.delimiter) { record in
      if record.error == nil && (record.fields.allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty } || record.fields.first?.trimmingCharacters(in: .whitespaces).hasPrefix("#") == true) {
        ignored += 1
        guard ignored <= maxIgnoredLines else { throw SettingsError.invalid("导入文件包含过多空行或注释行。") }
        return
      }
      if !examinedHeader {
        examinedHeader = true
        let mapped = record.fields.map { aliases[$0.trimmingCharacters(in: .whitespaces).lowercased()] ?? "" }
        if mapped.contains("text") && mapped.contains("pinyin") {
          guard record.error == nil, !mapped.contains(""), Set(mapped).count == mapped.count else {
            throw SettingsError.invalid("表头仅支持词语、拼音、词频三种列，不能重复。")
          }
          columns = mapped
          return
        }
      }
      guard rows.count < maxEntries else { throw SettingsError.invalid("导入文件最多支持 \(maxEntries) 条记录。") }
      do {
        if let error = record.error { throw SettingsError.invalid(error) }
        guard record.fields.count >= 2, record.fields.count <= columns.count,
              let textIndex = columns.firstIndex(of: "text"), textIndex < record.fields.count,
              let pinyinIndex = columns.firstIndex(of: "pinyin"), pinyinIndex < record.fields.count else {
          throw SettingsError.invalid("需要词语、拼音两列和可选的词频列；TSV/TXT 请用制表符分列。")
        }
        let weightText = columns.firstIndex(of: "weight").flatMap { $0 < record.fields.count ? record.fields[$0] : nil }?.trimmingCharacters(in: .whitespaces) ?? ""
        guard weightText.isEmpty || Int(weightText) != nil else { throw SettingsError.invalid("词频不是整数。") }
        let word = try PersonalWord(text: record.fields[textIndex], pinyin: record.fields[pinyinIndex], weight: Int(weightText) ?? 1000).normalized()
        rows.append(PersonalImportRow(line: record.line, word: word))
      } catch { rows.append(PersonalImportRow(line: record.line, error: error.localizedDescription)) }
    }
    return PersonalImportPreview(name: name, rows: rows, ignoredLines: ignored)
  }

  static func merge(_ preview: PersonalImportPreview, into existing: [PersonalWord], policy: PersonalImportPolicy) -> PersonalImportResult {
    var words = existing
    var indices = Dictionary<String, Int>(minimumCapacity: words.count)
    for (index, word) in words.enumerated() { indices[word.key] = index }
    var decisions: [PersonalImportDecision] = []
    decisions.reserveCapacity(preview.rows.count)
    var added = 0, updated = 0, skipped = 0, failed = 0
    for row in preview.rows {
      guard var value = row.word else {
        failed += 1
        decisions.append(.init(id: row.id, line: row.line, action: .failed, reason: row.error ?? "无法读取词条。"))
        continue
      }
      let key = value.text + "\0" + value.pinyin
      if let index = indices[key] {
        let replace = policy == .replaceExisting || (policy == .higherWeight && value.weight > words[index].weight)
        if replace && value.weight != words[index].weight {
          value.id = words[index].id
          words[index] = value
          updated += 1
          decisions.append(.init(id: row.id, line: row.line, word: value, action: .updated, reason: "更新相同词语和拼音的词频。"))
        } else {
          skipped += 1
          decisions.append(.init(id: row.id, line: row.line, word: value, action: .skipped, reason: "重复记录，按所选策略保留已有值。"))
        }
      } else if words.count >= maxEntries {
        failed += 1
        decisions.append(.init(id: row.id, line: row.line, word: value, action: .failed, reason: "个人词库已达到 \(maxEntries) 条上限。"))
      } else {
        indices[key] = words.count
        words.append(value)
        added += 1
        decisions.append(.init(id: row.id, line: row.line, word: value, action: .added, reason: ""))
      }
    }
    return PersonalImportResult(words: words, decisions: decisions,
                                addedCount: added, updatedCount: updated, skippedCount: skipped, failedCount: failed)
  }

  static func export(_ words: [PersonalWord], format: PersonalDictionaryFormat) throws -> Data {
    let values = try normalizedAndValidated(words).sorted { $0.key < $1.key }
    let separator = String(format.delimiter)
    func quote(_ value: String) -> String {
      value.contains(format.delimiter) || value.contains("\"") || value.contains("\n") || value.contains("\r")
        ? "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : value
    }
    var output = "text\(separator)pinyin\(separator)weight\r\n"
    output.reserveCapacity(output.utf8.count + values.count * 28)
    for item in values {
      output += quote(item.word.text)
      output += separator
      output += quote(item.word.pinyin)
      output += separator
      output += String(item.word.weight)
      output += "\r\n"
    }
    return Data(output.utf8)
  }

  static func inspectionReport(_ result: PersonalImportResult) -> Data {
    func quote(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
    let rows = [["line", "action", "text", "pinyin", "weight", "reason"]] + result.decisions.map {
      [String($0.line), $0.action.rawValue, $0.word?.text ?? "", $0.word?.pinyin ?? "", $0.word.map { String($0.weight) } ?? "", $0.reason]
    }
    return Data((rows.map { $0.map(quote).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n").utf8)
  }

  private struct Record { var line: Int; var fields: [String]; var error: String? }
  private enum ParseState { case start, unquoted, quoted, closed }
  private static func parse(text: Substring, delimiter: Character, onRecord: (Record) throws -> Void) throws {
    var fields: [String] = [], field = "", error: String?
    var state = ParseState.start, line = 1, startLine = 1
    var index = text.startIndex
    func finish() throws {
      fields.append(field)
      try onRecord(Record(line: startLine, fields: fields, error: error))
      fields = []; field = ""; error = nil; state = .start
    }
    while index < text.endIndex {
      let char = text[index]
      let next = text.index(after: index)
      if char == "\n" || char == "\r" || char == "\r\n" {
        if state == .quoted { field += "\n" }
        else { try finish() }
        line += 1
        if state != .quoted { startLine = line }
        if char == "\r", next < text.endIndex, text[next] == "\n" { index = text.index(after: next) }
        else { index = next }
        continue
      }
      if state == .quoted {
        if char == "\"" { state = .closed } else { field.append(char) }
      } else if state == .closed {
        if char == "\"" { field.append(char); state = .quoted }
        else if char == delimiter { fields.append(field); field = ""; state = .start }
        else if char != " " { error = "引号结束后只能接分隔符或换行。"; field.append(char) }
      } else if char == delimiter {
        fields.append(field); field = ""; state = .start
      } else if char == "\"", state == .start {
        state = .quoted
      } else {
        if char == "\"" { error = "字段中的引号需要用双引号转义。" }
        field.append(char); state = .unquoted
      }
      index = next
    }
    if state == .quoted { error = "引号未闭合。" }
    if !fields.isEmpty || !field.isEmpty || state != .start || error != nil { try finish() }
  }
}

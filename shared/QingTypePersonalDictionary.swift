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
    #if QINGTYPE_DICTIONARY_TESTS
    Self.normalizationCount.withLock { $0 += 1 }
    #endif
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
  struct Request: Equatable {
    let sourceVersion: Int
    let query: String
    let sort: PersonalWordSort
  }

  func results(for request: Request, words: [PersonalWord]) async throws -> Self {
    if !request.query.isEmpty && cachedQuery != request.query {
      try await Task.sleep(nanoseconds: 180_000_000)
    }
    return try await QingTypePersonalDictionary.background {
      var next = self
      try next.update(words: words, sourceVersion: request.sourceVersion, query: request.query, sort: request.sort)
      return next
    }
  }

  private struct IndexedWord {
    let word: PersonalWord
    let loweredText: String
    let normalizedPinyin: String
    let sortKey: String

    init(_ word: PersonalWord) {
      self.word = word
      loweredText = word.text.lowercased()
      normalizedPinyin = PersonalWord.normalizePinyin(word.pinyin)
      sortKey = word.text.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        + "\0" + normalizedPinyin
    }

    func precedes(_ other: Self, by sort: PersonalWordSort) -> Bool {
      if sort == .weight && word.weight != other.word.weight { return word.weight > other.word.weight }
      let first = sort == .text ? word.text : word.pinyin
      let second = sort == .text ? other.word.text : other.word.pinyin
      if first != second {
        let order = first.localizedStandardCompare(second)
        if order != .orderedSame { return order == .orderedAscending }
      }
      return sortKey < other.sortKey
    }
  }

  private var indexedSourceVersion: Int?
  private var indexedSort: PersonalWordSort?
  private var sortedIndex: [IndexedWord] = []
  // Always index the full source, including rows hidden by the search filter.
  private var sourceOffsets: [UUID: Int] = [:]
  private var keyCounts: [String: Int] = [:]
  private var cachedQuery: String?

  private(set) var visibleWords: [PersonalWord] = []
  private(set) var visibleRows: [UUID: Int] = [:]
  private(set) var resultID = UUID()

  func visibleWord(id: UUID) -> PersonalWord? {
    visibleRows[id].map { visibleWords[$0] }
  }
  private(set) var sortComputeCount = 0
  private(set) var filterComputeCount = 0

  func needsUpdate(sourceVersion: Int, query: String, sort: PersonalWordSort) -> Bool {
    indexedSourceVersion != sourceVersion || indexedSort != sort || cachedQuery != query
  }

  @discardableResult
  mutating func update(words: [PersonalWord], sourceVersion: Int, query: String, sort: PersonalWordSort) throws -> Bool {
    let needsSort = indexedSourceVersion != sourceVersion || indexedSort != sort
    let needsFilter = needsSort || cachedQuery != query
    guard needsFilter else { return false }

    if needsSort {
      let entries: [IndexedWord]
      if indexedSourceVersion == sourceVersion {
        entries = sortedIndex
      } else {
        sourceOffsets = Dictionary(minimumCapacity: words.count)
        keyCounts = Dictionary(minimumCapacity: words.count)
        entries = try words.enumerated().map { offset, word in
          try Task.checkCancellation()
          let entry = IndexedWord(word)
          sourceOffsets[word.id] = offset
          keyCounts[entry.sortKey, default: 0] += 1
          return entry
        }
      }
      var comparisons = 0
      sortedIndex = try entries.sorted { lhs, rhs in
        comparisons += 1
        if comparisons.isMultiple(of: 256) { try Task.checkCancellation() }
        return lhs.precedes(rhs, by: sort)
      }
      indexedSourceVersion = sourceVersion
      indexedSort = sort
      sortComputeCount += 1
    }

    let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let loweredQuery = trimmedQuery.lowercased()
    let normalizedPinyinQuery = loweredQuery.isEmpty ? "" : PersonalWord.normalizePinyin(loweredQuery)

    var matches: [PersonalWord] = []
    var rows: [UUID: Int] = [:]
    if loweredQuery.isEmpty {
      matches.reserveCapacity(sortedIndex.count)
      rows.reserveCapacity(sortedIndex.count)
    }
    for entry in sortedIndex {
      try Task.checkCancellation()
      guard loweredQuery.isEmpty || entry.loweredText.contains(loweredQuery) ||
              (!normalizedPinyinQuery.isEmpty && entry.normalizedPinyin.contains(normalizedPinyinQuery)) else { continue }
      rows[entry.word.id] = matches.count
      matches.append(entry.word)
    }
    visibleWords = matches
    visibleRows = rows
    resultID = UUID()
    cachedQuery = query
    filterComputeCount += 1
    return true
  }

  /// Publish the edited source and its index together. Array copies and the
  /// filter pass stay off the main actor, even for a full dictionary.
  func upserting(_ word: PersonalWord, in words: [PersonalWord], for request: Request) async throws
    -> (words: [PersonalWord], state: Self) {
    try await QingTypePersonalDictionary.background {
      let value = try word.normalized()
      var next = self
      if next.indexedSourceVersion != request.sourceVersion || next.indexedSort != request.sort {
        try next.update(words: words, sourceVersion: request.sourceVersion, query: request.query, sort: request.sort)
      }
      guard next.sourceOffsets.count == words.count else {
        throw SettingsError.invalid("词条标识重复，请先检查个人词库。")
      }
      let entry = IndexedWord(value)
      let offset = next.sourceOffsets[value.id]
      let previous = offset.map { IndexedWord(words[$0]) }
      let allowed = previous?.sortKey == entry.sortKey ? 1 : 0
      guard next.keyCounts[entry.sortKey, default: 0] <= allowed else {
        throw SettingsError.invalid("已有相同词语和拼音的记录，请直接编辑那条记录。")
      }
      guard offset != nil || words.count < QingTypePersonalDictionary.maxEntries else {
        throw SettingsError.invalid("个人词库最多支持 \(QingTypePersonalDictionary.maxEntries) 条。")
      }
      var updated = words
      if let offset, let previous {
        let position = next.insertionIndex(of: previous, sort: request.sort)
        guard position < next.sortedIndex.count, next.sortedIndex[position].word.id == value.id else {
          throw SettingsError.invalid("词库已变更，请重新选择要编辑的词条。")
        }
        next.sortedIndex.remove(at: position)
        if next.keyCounts[previous.sortKey] == 1 { next.keyCounts.removeValue(forKey: previous.sortKey) }
        else { next.keyCounts[previous.sortKey, default: 0] -= 1 }
        updated[offset] = value
      } else {
        next.sourceOffsets[value.id] = words.count
        updated.append(value)
      }
      next.keyCounts[entry.sortKey, default: 0] += 1
      let position = next.insertionIndex(of: entry, sort: request.sort)
      next.sortedIndex.insert(entry, at: position)
      try next.refreshAfterEdit(updated, for: request)
      return (updated, next)
    }
  }

  /// The selection belongs to a specific filtered result. Preserve source
  /// order and reuse the remaining sorted entries without normalizing again.
  func removing(_ ids: Set<UUID>, in words: [PersonalWord], for request: Request) async throws
    -> (words: [PersonalWord], state: Self) {
    try await QingTypePersonalDictionary.background {
      guard !self.needsUpdate(sourceVersion: request.sourceVersion, query: request.query, sort: request.sort),
            self.sourceOffsets.count == words.count, !ids.isEmpty,
            ids.allSatisfy({ self.visibleRows[$0] != nil }) else {
        throw SettingsError.invalid("词库或选择已变更，请重新选择要删除的词条。")
      }
      let count = words.count - ids.count
      var updated: [PersonalWord] = []
      updated.reserveCapacity(count)
      var next = self
      next.sourceOffsets = Dictionary(minimumCapacity: count)
      for (offset, word) in words.enumerated() {
        try Task.checkCancellation()
        guard self.sourceOffsets[word.id] == offset else {
          throw SettingsError.invalid("词库已变更，请重新选择要删除的词条。")
        }
        if ids.contains(word.id) { continue }
        next.sourceOffsets[word.id] = updated.count
        updated.append(word)
      }
      next.keyCounts = Dictionary(minimumCapacity: count)
      next.sortedIndex = []
      next.sortedIndex.reserveCapacity(count)
      for entry in self.sortedIndex {
        try Task.checkCancellation()
        if ids.contains(entry.word.id) { continue }
        next.keyCounts[entry.sortKey, default: 0] += 1
        next.sortedIndex.append(entry)
      }
      try next.refreshAfterEdit(updated, for: request)
      return (updated, next)
    }
  }

  private mutating func refreshAfterEdit(_ words: [PersonalWord], for request: Request) throws {
    let revision = request.sourceVersion &+ 1
    indexedSourceVersion = revision
    cachedQuery = nil
    try update(words: words, sourceVersion: revision, query: request.query, sort: request.sort)
  }

  private func insertionIndex(of entry: IndexedWord, sort: PersonalWordSort) -> Int {
    var lower = 0, upper = sortedIndex.count
    while lower < upper {
      let mid = lower + (upper - lower) / 2
      if sortedIndex[mid].precedes(entry, by: sort) { lower = mid + 1 }
      else { upper = mid }
    }
    return lower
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
  // A detached task keeps heavy Foundation work off the UI actor. Forward
  // cancellation so a replaced SwiftUI task also stops its worker.
  static func background<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    try Task.checkCancellation()
    let worker = Task.detached(priority: .userInitiated) {
      try Task.checkCancellation()
      return try operation()
    }
    return try await withTaskCancellationHandler {
      let result = try await worker.value
      try Task.checkCancellation()
      return result
    } onCancel: {
      worker.cancel()
    }
  }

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
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var reader = ChunkReader(file: file)
    return try preview(format: format, name: url.lastPathComponent) {
      // FileHandle can autorelease each NSData until the enclosing task ends.
      // Drain each block here, not just once after processing the whole file.
      try autoreleasepool { try reader.next() }
    }
  }

  // Keep at most one block and the incomplete scalar at its end. Reject
  // malformed input instead of silently replacing bytes with U+FFFD.
  private struct ChunkReader {
    let file: FileHandle
    var tail = Data()
    var byteCount = 0
    var encoding: String.Encoding?

    mutating func next() throws -> String? {
      let invalid = SettingsError.invalid("请使用 UTF-8，或带 BOM 的 UTF-16 编码保存词库。")
      while true {
        try Task.checkCancellation()
        guard let data = try file.read(upToCount: 64 * 1024), !data.isEmpty else {
          guard !tail.isEmpty else { return nil }
          guard encoding == nil, let text = String(data: tail, encoding: .utf8) else { throw invalid }
          tail.removeAll()
          return text
        }
        byteCount += data.count
        guard byteCount <= maxImportBytes else { throw SettingsError.invalid("导入文件不能超过 \(maxImportMegabytes) MB。") }
        var block = tail
        block.append(data)
        if encoding == nil {
          guard block.count >= 2 else { tail = block; continue }
          if block.starts(with: [0xff, 0xfe]) { encoding = .utf16LittleEndian }
          else if block.starts(with: [0xfe, 0xff]) { encoding = .utf16BigEndian }
          else { encoding = .utf8 }
        }
        var end = block.count
        if encoding == .utf8 {
          var start = end - 1
          while start > 0 && end - start < 4 && block[start] & 0xc0 == 0x80 { start -= 1 }
          let lead = block[start]
          let length = lead >= 0xf0 ? 4 : lead >= 0xe0 ? 3 : lead >= 0xc0 ? 2 : 1
          if end - start < length { end = start }
        } else {
          end -= end % 2
          if end >= 2 {
            let highByte = block[end - (encoding == .utf16LittleEndian ? 1 : 2)]
            if (0xd8...0xdb).contains(highByte) { end -= 2 }
          }
        }
        tail = Data(block.dropFirst(end))
        if end == 0 { continue }
        guard let encoding, let text = String(data: block.prefix(end), encoding: encoding) else { throw invalid }
        return text
      }
    }
  }

  static func preview(text: String, format: PersonalDictionaryFormat, name: String = "导入文件") throws -> PersonalImportPreview {
    guard text.utf8.count <= maxImportBytes else { throw SettingsError.invalid("导入文件不能超过 \(maxImportMegabytes) MB。") }
    var pending: String? = text
    return try preview(format: format, name: name) {
      defer { pending = nil }
      return pending
    }
  }

  private static func preview(format: PersonalDictionaryFormat, name: String,
                              next: () throws -> String?) throws -> PersonalImportPreview {
    var rows: [PersonalImportRow] = [], ignored = 0
    var columns = ["text", "pinyin", "weight"]
    var examinedHeader = false
    let aliases = ["word": "text", "text": "text", "词语": "text", "词条": "text", "pinyin": "pinyin", "code": "pinyin", "拼音": "pinyin", "编码": "pinyin", "weight": "weight", "frequency": "weight", "词频": "weight"]
    try parse(next: next, delimiter: format.delimiter) { record in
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
    merge(preview, into: existing, policy: policy, checkCancellation: {})
  }

  static func merge(_ preview: PersonalImportPreview, into existing: [PersonalWord], policy: PersonalImportPolicy,
                    checkCancellation: () throws -> Void) rethrows -> PersonalImportResult {
    try checkCancellation()
    var words = existing
    var indices = Dictionary<String, Int>(minimumCapacity: words.count)
    for (index, word) in words.enumerated() {
      if index.isMultiple(of: 128) { try checkCancellation() }
      indices[word.key] = index
    }
    var decisions: [PersonalImportDecision] = []
    decisions.reserveCapacity(preview.rows.count)
    var added = 0, updated = 0, skipped = 0, failed = 0
    for (offset, row) in preview.rows.enumerated() {
      if offset.isMultiple(of: 128) { try checkCancellation() }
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
  private static func parse(next: () throws -> String?, delimiter: Character,
                            onRecord: (Record) throws -> Void) throws {
    var fields: [String] = [], field = "", error: String?
    var state = ParseState.start, line = 1, startLine = 1
    var first = true, previousCR = false, recordBytes = 0
    func finish() throws {
      fields.append(field)
      try autoreleasepool { try onRecord(Record(line: startLine, fields: fields, error: error)) }
      fields = []; field = ""; error = nil; state = .start; recordBytes = 0
    }
    let separator = delimiter.unicodeScalars.first!
    while let chunk = try next() {
      for char in chunk.unicodeScalars {
        if first {
          first = false
          if char == "\u{feff}" { continue }
        }
        let skipLF = previousCR && char == "\n"
        previousCR = char == "\r"
        if skipLF { continue }
        if char == "\n" || char == "\r" {
          if state == .quoted { field += "\n"; recordBytes += 1 }
          else { try finish() }
          line += 1
          if state != .quoted { startLine = line }
        } else {
          recordBytes += char.utf8.count
          if state == .quoted {
            if char == "\"" { state = .closed } else { field.unicodeScalars.append(char) }
          } else if char == separator {
            if fields.count < 3 { fields.append(field) }
            else { error = "词条列数过多。" }
            field = ""; state = .start
          } else if state == .closed {
            if char == "\"" { field.append("\""); state = .quoted }
            else if char != " " { error = "引号结束后只能接分隔符或换行。"; field.unicodeScalars.append(char) }
          } else if char == "\"", state == .start {
            state = .quoted
          } else {
            if char == "\"" { error = "字段中的引号需要用双引号转义。" }
            field.unicodeScalars.append(char); state = .unquoted
          }
        }
        // A malformed, unterminated CSV field must not accumulate the whole file.
        guard recordBytes <= 1024 * 1024 else {
          throw SettingsError.invalid("第 \(startLine) 行记录超过 1 MB，请检查引号或换行。")
        }
      }
    }
    if state == .quoted { error = "引号未闭合。" }
    if !fields.isEmpty || !field.isEmpty || state != .start || error != nil { try finish() }
  }
}

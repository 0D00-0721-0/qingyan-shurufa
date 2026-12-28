import Foundation
import Yams

@main
struct PersonalDictionaryTests {
  static func main() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("qingtype-personal-tests-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var checks = 0
    func expect(_ value: @autoclosure () throws -> Bool, _ name: String) throws {
      guard try value() else { throw SettingsError.invalid("FAIL: \(name)") }
      checks += 1
    }
    func rejects(_ operation: () throws -> Void, _ name: String) throws {
      do { try operation() } catch { checks += 1; return }
      throw SettingsError.invalid("FAIL: accepted invalid content: \(name)")
    }
    let original = try PersonalWord(text: "  绿洲  ", pinyin: "  LÜ  ZHOU  ", weight: 2000).normalized()
    try expect(original.text == "绿洲" && original.pinyin == "lv zhou", "normalization preserves Unicode and canonicalizes pinyin")
    try expect(PersonalWord.normalizePinyin("nu:'er") == "nv er", "u-colon and apostrophe normalize")
    for word in [PersonalWord(text: "", pinyin: "ci"), .init(text: "词\n条", pinyin: "ci"), .init(text: "#注释", pinyin: "ci"),
                 .init(text: "词", pinyin: "ci2"), .init(text: "词", pinyin: "ci", weight: -1), .init(text: "词", pinyin: "ci", weight: 1_000_000_001)] {
      try rejects({ _ = try word.normalized() }, "word validation")
    }
    let second = PersonalWord(text: "重行", pinyin: "chong xing")
    var words = try QingTypePersonalDictionary.upsert(original, in: [])
    words = try QingTypePersonalDictionary.upsert(second, in: words)
    var edited = original
    edited.weight = 7000
    words = try QingTypePersonalDictionary.upsert(edited, in: words)
    try expect(words.count == 2 && words[0].id == original.id && words[0].weight == 7000, "editing retains stable identity")
    try rejects({ _ = try QingTypePersonalDictionary.upsert(.init(text: "绿洲", pinyin: "lv zhou"), in: words) }, "normalized duplicate")
    let polyphone = try QingTypePersonalDictionary.upsert(.init(text: "重行", pinyin: "zhong hang"), in: words)
    try expect(polyphone.count == 3, "same text with distinct pinyin remains valid")

    let csv = "\u{feff}拼音,词语,词频\r\nlv zhou,绿洲,3000\r\nqing yan,清言,5000\r\nwrong1,错误,12\r\nqing yan,清言,9000\r\n\r\n# comment\r\n"
    let preview = try QingTypePersonalDictionary.preview(text: csv, format: .csv)
    try expect(preview.rows.count == 4 && preview.ignoredLines == 2 && preview.rows[2].line == 4 && preview.rows[2].error != nil,
               "BOM, reordered header, CRLF and invalid line numbers are preserved")
    let keep = QingTypePersonalDictionary.merge(preview, into: [original], policy: .keepExisting)
    try expect(keep.count(.added) == 1 && keep.count(.skipped) == 2 && keep.count(.failed) == 1 && keep.words[0].weight == 2000,
               "keep-existing policy handles file and stored duplicates without hiding failures")
    let replace = QingTypePersonalDictionary.merge(preview, into: [original], policy: .replaceExisting)
    try expect(replace.words[0].id == original.id && replace.words[0].weight == 3000 && replace.words[1].weight == 9000,
               "replace policy is deterministic and preserves existing IDs")
    let higher = QingTypePersonalDictionary.merge(preview, into: [edited], policy: .higherWeight)
    try expect(higher.words[0].weight == 7000 && higher.words[1].weight == 9000, "higher-weight policy retains the maximum")
    let quoted = try QingTypePersonalDictionary.preview(text: "text,pinyin,weight\n\"词,条\"\"\",ci tiao,12\n\"跨\n行\",kua hang,20\n\"未闭合,wei bi he,4", format: .csv)
    try expect(quoted.rows[0].word?.text == "词,条\"" && quoted.rows[1].error != nil && quoted.rows[2].line == 5 && quoted.rows[2].error != nil,
               "quoted delimiters and escaped quotes parse; multiline/control and unterminated fields report their starting lines")
    try rejects({ _ = try QingTypePersonalDictionary.preview(text: "text,pinyin,other\n词,ci,1", format: .csv) }, "unknown header")
    for format in PersonalDictionaryFormat.allCases {
      let exported = try QingTypePersonalDictionary.export(replace.words, format: format)
      let roundTrip = try QingTypePersonalDictionary.preview(text: String(decoding: exported, as: UTF8.self), format: format)
      try expect(roundTrip.rows.allSatisfy { $0.error == nil } && Set(roundTrip.rows.compactMap(\.word).map(\.key)) == Set(replace.words.map(\.key)),
                 "\(format.rawValue) exports round-trip without entry loss")
    }
    let tsv = root.appendingPathComponent("词库.tsv")
    try "词语\t拼音\t词频\r\n清言\tqing yan\t42\r\n".data(using: .utf16)!.write(to: tsv)
    try expect(try QingTypePersonalDictionary.preview(url: tsv).rows.first?.word?.weight == 42, "UTF-16 BOM imports from disk")
    try Data([0xff, 0x00, 0xfe]).write(to: root.appendingPathComponent("bad.csv"))
    try rejects({ _ = try QingTypePersonalDictionary.preview(url: root.appendingPathComponent("bad.csv")) }, "invalid encoding")
    let report = String(decoding: QingTypePersonalDictionary.inspectionReport(keep), as: UTF8.self)
    try expect(report.contains("失败") && report.contains("拼音应为"), "inspection export includes every failed row and reason")

    var settings = QingTypeSettings()
    settings.personalWords = replace.words
    let directory = root.appendingPathComponent("user")
    try settings.save(to: directory)
    try expect(try QingTypeSettings.load(from: directory).personalWords == settings.personalWords, "personal records survive persistence and reload")
    let files = try settings.generatedFiles()
    let header = try Yams.load(yaml: String(decoding: files["qingtype_main.dict.yaml"]!, as: UTF8.self)) as! [String: Any]
    try expect((header["import_tables"] as! [String]).contains("qingtype_personal") && String(decoding: files["qingtype_personal.dict.yaml"]!, as: UTF8.self).contains("清言\tqing yan\t9000"),
               "managed personal dictionary is integrated into the existing main table")
    let legacy = try JSONDecoder().decode(QingTypeSettings.self, from: Data("{\"fontSize\":21}".utf8))
    try expect(legacy.personalWords.isEmpty && legacy.fontSize == 21, "previous settings migrate without a personal-word field")
    var deleted = settings
    deleted.personalWords = []
    let removed = try deleted.generatedFiles()
    let removedHeader = try Yams.load(yaml: String(decoding: removed["qingtype_main.dict.yaml"]!, as: UTF8.self)) as! [String: Any]
    try expect(!(removedHeader["import_tables"] as! [String]).contains("qingtype_personal"), "deleting all personal entries removes the dictionary from active imports")

    let learning = directory.appendingPathComponent("qingtype_main.userdb/CURRENT")
    try FileManager.default.createDirectory(at: learning.deletingLastPathComponent(), withIntermediateDirectories: true)
    let sentinel = Data("private-learning-sentinel".utf8)
    try sentinel.write(to: learning)
    let before = try settings.generatedFiles()
    var draft = settings
    draft.personalWords.append(.init(text: "新词", pinyin: "xin ci", weight: 100))
    var deployCalls = 0
    func deployment(_ success: Bool) -> QingTypeDeploymentReport {
      .init(success: success, settingsHash: "test", schema: "luna_pinyin_simp", dictionaryCount: 0, message: success ? "ok" : "simulated compile failure", logDirectory: root.path)
    }
    let repeated = root.appendingPathComponent("repeated")
    let backups = repeated.appendingPathComponent("backups")
    var edits = settings
    try edits.save(to: repeated)
    let historical = backups.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: historical, withIntermediateDirectories: true)
    for size in 17...26 {
      edits.fontSize = size
      _ = try await QingTypeConfigurationApply.apply(edits, to: repeated) { deployment(true) }
      _ = try QingTypeBackupRetention.prune(in: backups, prefixes: ["install-", "apply-"], keeping: 3)
    }
    let retained = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
    let transactions = retained.filter { $0.lastPathComponent.hasPrefix("apply-") }
    try expect(retained.count == 4 && transactions.count == 3 && FileManager.default.fileExists(atPath: historical.path),
               "ten edits leave only three managed backups and preserve the unmarked historical directory")
    try expect(try transactions.contains { try QingTypeSettings.load(from: $0).fontSize == 25 },
               "the retained transaction includes the configuration before the last edit")
    let blocked = root.appendingPathComponent("blocked")
    try settings.save(to: blocked)
    try Data("existing file".utf8).write(to: blocked.appendingPathComponent("backups"))
    var deployedWithoutBackup = false
    do {
      _ = try await QingTypeConfigurationApply.apply(draft, to: blocked) {
        deployedWithoutBackup = true
        return deployment(true)
      }
      throw SettingsError.invalid("FAIL: accepted a transaction without a writable backup directory")
    } catch is CocoaError {
      try expect(!deployedWithoutBackup && (try QingTypeSettings.load(from: blocked)) == settings,
                 "a failed transaction backup blocks all settings writes and deployment")
    }
    do {
      _ = try await QingTypeConfigurationApply.apply(draft, to: directory) {
        deployCalls += 1
        return deployment(deployCalls > 1)
      }
      throw SettingsError.invalid("failed deploy was reported as successful")
    } catch let error as QingTypeApplyError {
      try expect(error.configurationRestored && error.recoveryVerified && deployCalls == 2, "failed deployment restores and verifies the previous configuration")
      let backup = URL(fileURLWithPath: error.backupDirectory)
      try expect(try before.allSatisfy { try Data(contentsOf: backup.appendingPathComponent($0.key)) == $0.value },
                 "failed deployment keeps the original transaction backup intact")
    }
    try expect(try before.allSatisfy { try Data(contentsOf: directory.appendingPathComponent($0.key)) == $0.value }, "rollback restores all generated files byte-for-byte")
    try expect(try Data(contentsOf: learning) == sentinel, "save and rollback never mutate learning data")
    _ = try await QingTypeConfigurationApply.apply(draft, to: directory) { deployment(true) }
    try expect(try QingTypeSettings.load(from: directory).personalWords == draft.personalWords, "successful transaction persists new records")

    do {
      _ = try await QingTypeConfigurationApply.apply(settings, to: directory) { deployment(false) }
      throw SettingsError.invalid("expected recovery failure")
    } catch let error as QingTypeApplyError {
      try expect(error.configurationRestored && !error.recoveryVerified, "failed recovery compilation is distinguished from verified rollback")
    }
    let manual = Data("patch:\n  menu/page_size: 8\n".utf8)
    do {
      _ = try await QingTypeConfigurationApply.apply(settings, to: directory) {
        try manual.write(to: directory.appendingPathComponent("default.custom.yaml"), options: .atomic)
        return deployment(false)
      }
      throw SettingsError.invalid("expected concurrent edit detection")
    } catch let error as QingTypeApplyError {
      try expect(!error.configurationRestored && !error.recoveryVerified, "concurrent external changes stop rollback rather than being overwritten")
    }
    try expect(try Data(contentsOf: directory.appendingPathComponent("default.custom.yaml")) == manual && Data(contentsOf: learning) == sentinel,
               "external manual configuration and learning data remain intact")
    var unexpectedDeployment = false
    var rejectedManualConfiguration = false
    do {
      _ = try await QingTypeConfigurationApply.apply(settings, to: directory) {
        unexpectedDeployment = true
        return deployment(true)
      }
    } catch is SettingsError {
      rejectedManualConfiguration = true
    }
    try expect(rejectedManualConfiguration && !unexpectedDeployment && (try Data(contentsOf: directory.appendingPathComponent("default.custom.yaml"))) == manual,
               "rejected writes leave configuration unchanged and never invoke deployment")

    // Issue 04: full-capacity (100,000 entries) export exceeding 10 MB must round-trip cleanly.
    let fullWords: [PersonalWord] = (0..<QingTypePersonalDictionary.maxEntries).map { i in
      let suffix = String(format: "%05d", i)
      return PersonalWord(
        text: "清言满容量测试长词条样例文本清言满容量测试长词条\(suffix)",
        pinyin: "qing yan man rong liang ce shi chang ci tiao yang li wen ben",
        weight: 1000 + (i % 9000)
      )
    }
    let fullExported = try QingTypePersonalDictionary.export(fullWords, format: .csv)
    try expect(fullExported.count > 10 * 1024 * 1024 && fullExported.count <= QingTypePersonalDictionary.maxImportBytes,
               "legal full-capacity export exceeds the old 10 MB limit and stays within maxImportBytes")
    let fullCSVURL = root.appendingPathComponent("full-capacity.csv")
    try fullExported.write(to: fullCSVURL, options: .atomic)
    let fullPreview = try QingTypePersonalDictionary.preview(url: fullCSVURL)
    try expect(fullPreview.rows.count == QingTypePersonalDictionary.maxEntries && fullPreview.rows.allSatisfy { $0.error == nil },
               "full-capacity 100000-entry export with header and >10 MB size re-imports without error")
    let fullMerged = QingTypePersonalDictionary.merge(fullPreview, into: [], policy: .keepExisting)
    try expect(fullMerged.words.count == QingTypePersonalDictionary.maxEntries &&
               fullMerged.count(.added) == QingTypePersonalDictionary.maxEntries &&
               fullMerged.count(.failed) == 0 && fullMerged.changedCount == QingTypePersonalDictionary.maxEntries,
               "full-capacity re-import merges all 100000 entries with O(1) summary counts")

    // Header + blank/comment lines do not count against maxEntries, while 100,001 data rows are rejected.
    var commentedFull = "# comment\r\n\r\n" + String(decoding: fullExported, as: UTF8.self)
    let commentedPreview = try QingTypePersonalDictionary.preview(text: commentedFull, format: .csv)
    try expect(commentedPreview.rows.count == QingTypePersonalDictionary.maxEntries && commentedPreview.ignoredLines == 2,
               "header, comments and blank lines do not reduce the 100000-entry import capacity")
    commentedFull += "超出上限词,chao chu shang xian ci,1000\r\n"
    try rejects({ _ = try QingTypePersonalDictionary.preview(text: commentedFull, format: .csv) }, "100001 data rows with header")
    let headerlessOverflow = (0...QingTypePersonalDictionary.maxEntries).map { "词\($0),ci,1" }.joined(separator: "\n")
    try rejects({ _ = try QingTypePersonalDictionary.preview(text: headerlessOverflow, format: .csv) }, "100001 data rows without header")

    // Oversized file beyond maxImportBytes is still rejected before loading into memory.
    let oversizedURL = root.appendingPathComponent("oversized.csv")
    FileManager.default.createFile(atPath: oversizedURL.path, contents: nil)
    let oversizedHandle = try FileHandle(forWritingTo: oversizedURL)
    try oversizedHandle.truncate(atOffset: UInt64(QingTypePersonalDictionary.maxImportBytes + 1))
    try oversizedHandle.close()
    try rejects({ _ = try QingTypePersonalDictionary.preview(url: oversizedURL) }, "file larger than maxImportBytes")

    // Issue 05: PersonalWordQueryState caches sorting and filtering across repeated refreshes.
    let sampleWords = [
      try PersonalWord(text: "绿洲", pinyin: "lv zhou", weight: 2000).normalized(),
      try PersonalWord(text: "清言", pinyin: "qing yan", weight: 9000).normalized(),
      try PersonalWord(text: "Alpha词", pinyin: "alpha ci", weight: 5000).normalized(),
      try PersonalWord(text: "重行", pinyin: "chong xing", weight: 5000).normalized(),
    ]
    var queryState = PersonalWordQueryState()
    try expect(queryState.update(words: sampleWords, sourceVersion: 1, query: "", sort: .pinyin) &&
               queryState.sortComputeCount == 1 && queryState.filterComputeCount == 1 &&
               queryState.visibleWords.map(\.pinyin) == ["alpha ci", "chong xing", "lv zhou", "qing yan"],
               "initial query state sorts and indexes words once")
    try expect(!queryState.update(words: sampleWords, sourceVersion: 1, query: "", sort: .pinyin) &&
               queryState.sortComputeCount == 1 && queryState.filterComputeCount == 1,
               "identical UI refresh skips both sorting and filtering")
    try expect(queryState.update(words: sampleWords, sourceVersion: 1, query: "LÜ", sort: .pinyin) &&
               queryState.sortComputeCount == 1 && queryState.filterComputeCount == 2 &&
               queryState.visibleWords.map(\.text) == ["绿洲"],
               "search query filters pre-sorted index without re-sorting and normalizes ü/u: query")
    try expect(queryState.update(words: sampleWords, sourceVersion: 1, query: "alpha", sort: .pinyin) &&
               queryState.sortComputeCount == 1 && queryState.filterComputeCount == 3 &&
               queryState.visibleWords.map(\.text) == ["Alpha词"],
               "case-insensitive text search works without re-sorting")
    try expect(queryState.update(words: sampleWords, sourceVersion: 1, query: "", sort: .weight) &&
               queryState.sortComputeCount == 2 && queryState.filterComputeCount == 4 &&
               queryState.visibleWords.map(\.text) == ["清言", "Alpha词", "重行", "绿洲"],
               "changing sort re-sorts once with descending weight and pinyin tie-break")
    try expect(queryState.visibleByID[sampleWords[1].id]?.text == "清言" &&
               queryState.visibleIDs == Set(sampleWords.map(\.id)),
               "cached visible ID and lookup dictionary stay synchronized")
    let updatedWords = sampleWords + [try PersonalWord(text: "新词", pinyin: "xin ci", weight: 10000).normalized()]
    try expect(queryState.update(words: updatedWords, sourceVersion: 2, query: "", sort: .weight) &&
               queryState.sortComputeCount == 3 && queryState.visibleWords.first?.text == "新词",
               "bumping sourceVersion refreshes sorted and filtered results")

    // Issue 06: PersonalImportMergeCache avoids repeating merge() across SwiftUI re-renders.
    var mergeCache = PersonalImportMergeCache(preview: preview, existing: [original])
    let cachedKeep1 = mergeCache.result(for: .keepExisting)
    let cachedKeep2 = mergeCache.result(for: .keepExisting)
    try expect(mergeCache.computeCount == 1 && cachedKeep1.summary == cachedKeep2.summary &&
               cachedKeep1.words == cachedKeep2.words,
               "repeated merge preview lookups for the same policy reuse cached result")
    let cachedReplace = mergeCache.result(for: .replaceExisting)
    try expect(mergeCache.computeCount == 2 && cachedReplace.words[0].weight == 3000,
               "switching import conflict policy computes merge for the new policy")
    _ = mergeCache.result(for: .keepExisting)
    try expect(mergeCache.computeCount == 2,
               "switching back to a previously computed conflict policy hits the cache")

    print("PASS: \(checks) personal dictionary, import/export and deployment-transaction checks")
  }
}

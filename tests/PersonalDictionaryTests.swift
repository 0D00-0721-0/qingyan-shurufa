import Darwin
import Foundation
import Synchronization
import SwiftUI
import Yams

extension PersonalWord {
  static let normalizationCount = Mutex(0)
}

@main
struct PersonalDictionaryTests {
  @MainActor static func main() async throws {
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
    // Exercise FileHandle outside an ambient autorelease pool. Comments
    // produce no retained words, isolating the cost of streaming input.
    let memoryURL = root.appendingPathComponent("comments.csv")
    let block = Data(("#" + String(repeating: "a", count: 65_534) + "\n").utf8)
    FileManager.default.createFile(atPath: memoryURL.path, contents: nil)
    let handle = try FileHandle(forWritingTo: memoryURL)
    for _ in 0..<1024 { try handle.write(contentsOf: block) }
    try handle.close()
    var baseline = rusage(), peak = rusage()
    getrusage(RUSAGE_SELF, &baseline)
    let comments = try QingTypePersonalDictionary.preview(url: memoryURL)
    getrusage(RUSAGE_SELF, &peak)
    try expect(comments.ignoredLines == 1024 && comments.rows.isEmpty &&
               peak.ru_maxrss - baseline.ru_maxrss < 32 * 1024 * 1024,
               "64 MiB of comments must not retain file-sized input buffers")
    let original = try PersonalWord(text: "  绿洲  ", pinyin: "  LÜ  ZHOU  ", weight: 2000).normalized()
    try expect(original.text == "绿洲" && original.pinyin == "lv zhou", "normalization preserves Unicode and canonicalizes pinyin")
    try expect(PersonalWord.normalizePinyin("nu:'er") == "nv er", "u-colon and apostrophe normalize")
    for word in [PersonalWord(text: "", pinyin: "ci"), .init(text: "词\n条", pinyin: "ci"), .init(text: "#注释", pinyin: "ci"),
                 .init(text: "词", pinyin: "ci2"), .init(text: "词", pinyin: "ci", weight: -1), .init(text: "词", pinyin: "ci", weight: 1_000_000_001)] {
      try rejects({ _ = try word.normalized() }, "word validation")
    }
    let second = PersonalWord(text: "重行", pinyin: "chong xing")
    var editState = PersonalWordQueryState()
    var words = [PersonalWord]()
    var revision = 0
    func submit(_ word: PersonalWord, query: String = "") async throws {
      let request = PersonalWordQueryState.Request(sourceVersion: revision, query: query, sort: .weight)
      (words, editState) = try await editState.upserting(word, in: words, for: request)
      revision += 1
    }
    try await submit(original)
    try await submit(second)
    var edited = original
    edited.weight = 7000
    try await submit(edited, query: "重行")
    try expect(words.count == 2 && words[0].id == original.id && words[0].weight == 7000, "editing retains stable identity")
    try expect(editState.visibleWords == [second], "edited row remains hidden by the active search")
    for invalid in [PersonalWord(text: " 绿洲", pinyin: "LÜ'ZHOU"),
                    PersonalWord(id: second.id, text: "绿洲", pinyin: "lu: zhou"),
                    PersonalWord(text: "错误", pinyin: "wrong1")] {
      do {
        try await submit(invalid, query: "重行")
        throw SettingsError.invalid("FAIL: invalid edit accepted")
      } catch let error as SettingsError {
        try expect(!error.localizedDescription.hasPrefix("FAIL:") && revision == 3 && words == [edited, second],
                   "reject invalid or filtered-out duplicate without publishing a partial change")
      }
    }
    try await submit(.init(text: "重行", pinyin: "zhong hang"))
    try expect(words.count == 3, "same text with distinct pinyin remains valid")
    try await submit(.init(id: original.id, text: " 新词 ", pinyin: " XIN’CI ", weight: 5))
    try await submit(original)
    try await submit(.init(text: "新词", pinyin: "xin ci", weight: 9000))
    try expect(editState.sortComputeCount == 1 && editState.visibleWords.first?.weight == 9000 &&
               editState.visibleWord(id: original.id) == original && editState.visibleRows.count == 4,
               "renames release the old key and reposition items without sorting the full dictionary again")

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
    let split = root.appendingPathComponent("split.csv")
    // Deliberately split scalars, escaped quotes and CRLF at 64 KiB.
    let utf8 = "#" + String(repeating: "a", count: 65_533) + "\n词语甲,ci yu jia,1\r\n"
    try Data(utf8.utf8).write(to: split)
    try expect(try QingTypePersonalDictionary.preview(url: split).rows.first?.word?.text == "词语甲",
               "split UTF-8 scalars survive block boundaries")
    for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
      let text = "\u{feff}#" + String(repeating: "a", count: 32_764) + "\n𠀀词,ci,7"
      try text.data(using: encoding)!.write(to: split)
      let result = try QingTypePersonalDictionary.preview(url: split)
      try expect(result.rows.count == 1 && result.rows.first?.word?.text == "𠀀词",
                 "split UTF-16 surrogate pairs survive either byte order")
    }
    for (count, suffix) in [(65_534, "\r\n\"a\"\"b\",ci,1"), (65_531, "\n\"a\"\"b\",ci,1")] {
      try Data(("#" + String(repeating: "x", count: count) + suffix).utf8).write(to: split)
      let result = try QingTypePersonalDictionary.preview(url: split)
      try expect(result.ignoredLines == 1 && result.rows.count == 1 &&
                 result.rows[0].word?.text == "a\"b" && result.rows[0].line == 2,
                 "escaped quotes and CRLF maintain state across blocks")
    }
    for invalid: [UInt8] in [[0xe5, 0xad], [0xff, 0xfe, 0x61], [0xfe, 0xff, 0xd8, 0x00]] {
      try Data(invalid).write(to: split)
      try rejects({ _ = try QingTypePersonalDictionary.preview(url: split) }, "truncated final scalar")
    }
    try Data(("\"" + String(repeating: "a", count: 1_048_576)).utf8).write(to: split)
    try rejects({ _ = try QingTypePersonalDictionary.preview(url: split) }, "unbounded CSV record")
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
    do {
      let target = root.appendingPathComponent("prepared")
      try settings.save(to: target)
      var baseline = try QingTypeSettings.Snapshot(from: target)
      for size in [17, 18] {
        var changed = baseline.settings
        changed.fontSize = size
        PersonalWord.normalizationCount.withLock { $0 = 0 }
        let prepared = try await changed.prepareSave()
        changed.personalWords.removeAll()
        _ = try await QingTypeConfigurationApply.apply(prepared, to: target, replacing: baseline) {
          try expect(try prepared.files.allSatisfy { try Data(contentsOf: target.appendingPathComponent($0.key)) == $0.value },
                     "deployment sees precisely the validated files, independent of later draft edits")
          return deployment(true)
        }
        #if QINGTYPE_DICTIONARY_TESTS
        try expect(PersonalWord.normalizationCount.withLock { $0 } == settings.personalWords.count,
                   "a font-only save normalizes every draft word once, including on the next save")
        #endif
        baseline = prepared.snapshot
        try expect(baseline.settings.personalWords == settings.personalWords && baseline.settings.fontSize == size,
                   "the prepared save binds the original draft and file contents")
      }
      let json = target.appendingPathComponent("settings.json")
      PersonalWord.normalizationCount.withLock { $0 = 0 }
      try await baseline.requireCurrent(in: target)
      let sameAfterRecovery = try await baseline.matchesFile(in: target)
      try expect(sameAfterRecovery && PersonalWord.normalizationCount.withLock { $0 } == 0,
                 "component preflight and recovery reuse unchanged settings without normalizing words")
      let reformatted = try JSONEncoder().encode(baseline.settings)
      try expect(try baseline.matches(reformatted), "a differently formatted but equivalent baseline still matches")
      try reformatted.write(to: json, options: .atomic)
      try await baseline.requireCurrent(in: target)
      let cancelledCheck = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        do {
          try await baseline.requireCurrent(in: target)
          return false
        } catch is CancellationError {
          return try await baseline.matchesFile(in: target)
        }
      }
      let checkedRecovery = try await cancelledCheck.value
      try expect(checkedRecovery, "cancelled preflight stops, but rollback can still verify equivalent settings")
      try rejects({ _ = try baseline.matches(Data("{".utf8)) }, "malformed baseline must not bypass the snapshot check")
      for nested in [false, true] {
        var object = try JSONSerialization.jsonObject(with: reformatted) as! [String: Any]
        if nested {
          var list = object["personalWords"] as! [[String: Any]]
          list[0]["futureWordField"] = "keep"
          object["personalWords"] = list
        } else {
          object["futureOption"] = ["keep": true]
        }
        let edited = try JSONSerialization.data(withJSONObject: object)
        try edited.write(to: json, options: .atomic)
        let reopened = try QingTypeSettings.Snapshot(from: target)
        try expect(try !baseline.matches(edited) && !reopened.matches(edited),
                   "a new top-level or nested key cannot look like reformatting, even on reopen")
        try rejects({ try draft.save(to: target) }, "standalone save must not drop unsupported fields")
        do {
          _ = try await QingTypeConfigurationApply.apply(QingTypeSettings.PreparedSave(draft), to: target, replacing: baseline) {
            deployCalls += 1
            return deployment(true)
          }
          throw SettingsError.invalid("FAIL: ignored unknown fields")
        } catch let error as SettingsError {
          try expect(error.localizedDescription.contains("settings.json") && deployCalls == 0 &&
                     (try Data(contentsOf: json)) == edited, "external keys survive a blocked configuration transaction")
        }
      }
      print("PASS: external keys survive a blocked configuration transaction")
      var external = baseline.settings
      external.personalWords[0].weight += 1
      let prepared = try QingTypeSettings.PreparedSave(draft)
      let externalData = try JSONEncoder().encode(external)
      try externalData.write(to: json, options: .atomic)
      do {
        try await baseline.requireCurrent(in: target, message: "external change")
        throw SettingsError.invalid("FAIL: stale component installation accepted")
      } catch let error as SettingsError {
        try expect(error.localizedDescription == "external change", "component preflight rejects changed personal words")
      }
      do {
        _ = try await QingTypeConfigurationApply.apply(prepared, to: target, replacing: baseline) {
          deployCalls += 1
          return deployment(true)
        }
        throw SettingsError.invalid("FAIL: stale prepared save accepted")
      } catch let error as SettingsError {
        try expect(error.localizedDescription.contains("settings.json") && deployCalls == 0 &&
                   (try Data(contentsOf: json)) == externalData, "a personal word edited after preflight blocks the prepared save")
      }
      for invalid in [PersonalWord(text: " 绿洲 ", pinyin: "LÜ’ZHOU"), .init(id: original.id, text: "其他", pinyin: "qi ta"),
                      .init(text: "错误", pinyin: "cuo4")] {
        var bad = settings
        bad.personalWords = [original, invalid]
        try rejects({ _ = try QingTypeSettings.PreparedSave(bad) }, "invalid or duplicate records at save preflight")
      }
      var bad = settings
      bad.fontSize = 99
      try rejects({ _ = try QingTypeSettings.PreparedSave(bad) }, "non-dictionary options at save preflight")
    }
    let repeated = root.appendingPathComponent("repeated")
    let backups = repeated.appendingPathComponent("backups")
    var edits = settings
    try edits.save(to: repeated)
    var staleBaseline = settings
    staleBaseline.fontSize += 1
    for _ in 0..<2 {
      do {
        _ = try await QingTypeConfigurationApply.apply(draft, to: repeated, replacing: staleBaseline) {
          deployCalls += 1
          return deployment(true)
        }
        throw SettingsError.invalid("FAIL: replaced external edit")
      } catch let error as SettingsError {
        try expect(error.localizedDescription.contains("settings.json") && deployCalls == 0 &&
                   (try QingTypeSettings.load(from: repeated)) == settings,
                   "a stale settings window cannot overwrite a manual edit, even on retry")
      }
    }
    let historical = backups.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: historical, withIntermediateDirectories: true)
    for size in 17...26 {
      edits.fontSize = size
      let baseline = try QingTypeSettings.load(from: repeated)
      _ = try await QingTypeConfigurationApply.apply(edits, to: repeated, replacing: baseline) { deployment(true) }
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
    do {
      let request = PersonalWordQueryState.Request(sourceVersion: 1, query: "", sort: .pinyin)
      let full = try await PersonalWordQueryState().results(for: request, words: fullWords)
      let start = DispatchTime.now().uptimeNanoseconds
      var last = fullWords.last!
      last.pinyin = "a"
      let result = try await full.upserting(last, in: fullWords, for: request)
      print("Full dictionary edit (ms): \(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)")
      try expect(result.words.last == last && result.state.visibleWords.first == last &&
                 result.state.sortComputeCount == 1 && !result.state.needsUpdate(sourceVersion: 2, query: "", sort: .pinyin),
                 "at capacity the last word can move to the first visible row without rebuilding the index")
      _ = NSApplication.shared.setActivationPolicy(.accessory)
      let table = NSTableView()
      let coordinator = PersonalWordTable.Coordinator()
      table.dataSource = coordinator
      table.delegate = coordinator
      var selected = Set([last.id])
      func show(_ state: PersonalWordQueryState) {
        let snapshot = PersonalWordTable(words: state.visibleWords, rows: state.visibleRows, resultID: state.resultID,
          selection: Binding(get: { selected }, set: { selected = $0 }))
        coordinator.display(snapshot, in: table)
      }
      show(full)
      try expect(table.numberOfRows == 100_000 && table.selectedRow == 99_999,
                 "native table selects a full dictionary row by stable identity")
      show(result.state)
      try expect(table.selectedRow == 0 && selected == [last.id],
                 "reloading after an edit moves selection without sending transient deselections")
      table.allowsMultipleSelection = true
      table.selectRowIndexes(IndexSet([1, 2]), byExtendingSelection: false)
      try expect(selected == Set(result.state.visibleWords[1...2].map(\.id)),
                 "native multi-selection maps to the current sorted words")
      let editedRequest = PersonalWordQueryState.Request(sourceVersion: 2, query: "", sort: .pinyin)
      let batch = Set(result.state.visibleWords.prefix(50_000).map(\.id))
      let deletionStart = DispatchTime.now().uptimeNanoseconds
      let deletion = try await result.state.removing(batch, in: result.words, for: editedRequest)
      print("Full dictionary batch delete (ms): \(Double(DispatchTime.now().uptimeNanoseconds - deletionStart) / 1_000_000)")
      try expect(deletion.words.count == 50_000 && deletion.words == result.words.filter { !batch.contains($0.id) } &&
                 deletion.state.visibleWords == Array(result.state.visibleWords.suffix(50_000)) &&
                 deletion.state.sortComputeCount == result.state.sortComputeCount &&
                 !deletion.state.needsUpdate(sourceVersion: 3, query: "", sort: .pinyin),
                 "bulk deletion keeps source and sorted orders without rebuilding the full index")
      selected = []
      show(deletion.state)
      try expect(table.numberOfRows == 50_000 && table.selectedRowIndexes.isEmpty,
                 "the native table clears selection after a batch delete")
      show(result.state)
      try expect(table.numberOfRows == 100_000 && result.words.count == 100_000,
                 "discarding a deletion leaves the original result intact")
      let cancelled = Task {
        try await result.state.removing(batch, in: result.words, for: editedRequest)
      }
      cancelled.cancel()
      do {
        _ = try await cancelled.value
        throw SettingsError.invalid("cancelled deletion published a result")
      } catch is CancellationError { checks += 1 }
      table.selectRowIndexes(IndexSet([1, 2]), byExtendingSelection: false)
      let filtered = try await result.state.results(for: .init(sourceVersion: 2, query: "99999", sort: .pinyin),
                                                    words: result.words)
      selected = selected.filter { filtered.visibleRows[$0] != nil }
      show(filtered)
      try expect(table.numberOfRows == 1 && table.selectedRow == -1 && selected.isEmpty,
                 "filtering out selected rows cannot select a different word at a reused index")
      do {
        _ = try await full.upserting(original, in: fullWords, for: request)
        throw SettingsError.invalid("FAIL: inserted beyond capacity")
      } catch let error as SettingsError {
        try expect(error.localizedDescription.contains("100000"), "insertion beyond capacity is rejected")
      }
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
    try expect(queryState.visibleWord(id: sampleWords[1].id)?.text == "清言" &&
               Set(queryState.visibleRows.keys) == Set(sampleWords.map(\.id)) &&
               queryState.visibleWords.enumerated().allSatisfy { queryState.visibleRows[$0.element.id] == $0.offset },
               "cached visible ID and lookup dictionary stay synchronized")
    let updatedWords = sampleWords + [try PersonalWord(text: "新词", pinyin: "xin ci", weight: 10000).normalized()]
    try expect(queryState.update(words: updatedWords, sourceVersion: 2, query: "", sort: .weight) &&
               queryState.sortComputeCount == 3 && queryState.visibleWords.first?.text == "新词",
               "bumping sourceVersion refreshes sorted and filtered results")

    let snapshot = queryState
    let stale = Task {
      try await snapshot.results(for: .init(sourceVersion: 2, query: "l", sort: .weight), words: updatedWords)
    }
    stale.cancel()
    do {
      _ = try await stale.value
      throw SettingsError.invalid("cancelled search returned a result")
    } catch is CancellationError { checks += 1 }
    let latest = try await snapshot.results(for: .init(sourceVersion: 2, query: "lü", sort: .weight), words: updatedWords)
    try expect(latest.visibleWords.map(\.text) == ["绿洲"] && latest.sortComputeCount == snapshot.sortComputeCount,
               "the latest debounced request reuses the index and returns matching IDs only")
    do {
      let request = PersonalWordQueryState.Request(sourceVersion: 2, query: "lü", sort: .weight)
      let first = updatedWords[0], hidden = updatedWords[1]
      let stale = PersonalWordQueryState.Request(sourceVersion: 3, query: "lü", sort: .weight)
      let invalidSelections: [(Set<UUID>, PersonalWordQueryState.Request)] = [
        ([first.id], stale), ([first.id, hidden.id], request), ([UUID()], request), ([], request)
      ]
      for (ids, selectionRequest) in invalidSelections {
        do {
          _ = try await latest.removing(ids, in: updatedWords, for: selectionRequest)
          throw SettingsError.invalid("FAIL: invalid selection accepted")
        } catch let error as SettingsError {
          try expect(!error.localizedDescription.hasPrefix("FAIL:") && latest.visibleWord(id: first.id) == first,
                     "empty, stale, unknown or hidden selection never publishes a partial deletion")
        }
      }
      let removed = try await latest.removing([first.id], in: updatedWords, for: request)
      try expect(removed.words == Array(updatedWords.dropFirst()) && removed.state.visibleRows.isEmpty &&
                 removed.state.visibleWords.isEmpty && !removed.state.needsUpdate(sourceVersion: 3, query: "lü", sort: .weight),
                 "deleting a filtered result preserves hidden words and the current search")
      let all = PersonalWordQueryState.Request(sourceVersion: 3, query: "", sort: .weight)
      let reinserted = try await removed.state.upserting(first, in: removed.words, for: all)
      try expect(reinserted.words.last == first && reinserted.state.visibleWord(id: first.id) == first,
                 "deleted words release their identifier and duplicate key")
      var edited = hidden
      edited.weight += 1
      let changed = try await removed.state.upserting(edited, in: removed.words, for: all)
      try expect(changed.words.first == edited && changed.state.visibleRows.count == removed.words.count,
                 "the first survivor is editable at its new source offset")
      let cleared = try await changed.state.removing(Set(changed.words.map(\.id)), in: changed.words,
        for: .init(sourceVersion: 4, query: "", sort: .weight))
      try expect(cleared.words.isEmpty && cleared.state.visibleWords.isEmpty && cleared.state.visibleRows.isEmpty,
                 "deleting all remaining records clears the index and visible table")
    }
    let exported = try await QingTypePersonalDictionary.background {
      (Thread.isMainThread, try QingTypePersonalDictionary.export(sampleWords, format: .tsv))
    }
    try expect(!exported.0 && exported.1 == QingTypePersonalDictionary.export(sampleWords, format: .tsv),
               "the background export preserves sorted bytes off the main thread")
    for (existing, incoming) in [(fullWords, preview), ([], fullPreview)] {
      var probes = 0
      do {
        _ = try QingTypePersonalDictionary.merge(incoming, into: existing, policy: .higherWeight) {
          probes += 1
          if probes == 3 { throw CancellationError() }
        }
        throw SettingsError.invalid("cancelled merge unexpectedly completed")
      } catch is CancellationError {
        try expect(probes == 3, "policy cancellation interrupts both indexing and row processing")
      }
    }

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

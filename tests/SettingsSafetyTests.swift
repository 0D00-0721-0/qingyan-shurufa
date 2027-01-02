import Foundation
import Yams

@main
struct SettingsSafetyTests {
  static func main() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("qingtype-settings-test-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var checks = 0
    func expect(_ value: Bool, _ message: String) throws {
      guard value else { throw SettingsError.invalid("FAIL: \(message)") }
      checks += 1
    }
    func rejects(_ operation: () throws -> Void) throws {
      do { try operation() }
      catch { checks += 1; return }
      throw SettingsError.invalid("Expected a rejected write")
    }

    var settings = QingTypeSettings()
    settings.phrases = [.init(code: "jj", text: "继续加油")]
    try settings.save(to: root)
    let restored = try QingTypeSettings.load(from: root)
    try expect(restored == settings, "settings and Unicode phrases survive restart")

    let defaultsURL = root.appendingPathComponent("default.custom.yaml")
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                          ofItemAtPath: defaultsURL.path)
    let previousDate = try FileManager.default.attributesOfItem(atPath: defaultsURL.path)[.modificationDate] as? Date
    settings.phrases[0].text = "继续加油呀"
    try settings.save(to: root)
    let updatedDate = try FileManager.default.attributesOfItem(atPath: defaultsURL.path)[.modificationDate] as? Date
    try expect(previousDate != nil && updatedDate == previousDate, "a phrase edit preserves the timestamp of unchanged shared Rime defaults")
    let updatedPhrase = try String(contentsOf: root.appendingPathComponent("custom_phrase.txt"), encoding: .utf8)
    try expect(updatedPhrase.contains("继续加油呀\tjj\t"), "a phrase edit still writes the changed phrase table")

    for useShift in [true, false] {
      var configured = settings
      configured.useShift = useShift
      let files = try configured.generatedFiles()
      let object = try Yams.load(yaml: String(decoding: files["default.custom.yaml"] ?? Data(), as: UTF8.self)) as? [String: Any]
      let patch = object?["patch"] as? [String: Any]
      try expect(patch?["ascii_composer/switch_key/Caps_Lock"] as? String == "commit_code" &&
                 patch?["ascii_composer/switch_key/Shift_L"] as? String == (useShift ? "inline_ascii" : "noop") &&
                 patch?["ascii_composer/switch_key/Shift_R"] as? String == (useShift ? "inline_ascii" : "noop"),
                 "Caps Lock preserves raw input independently of the Shift preference")
    }

    let originalJSON = try Data(contentsOf: root.appendingPathComponent("settings.json"))
    let phraseFile = root.appendingPathComponent("custom_phrase.txt")
    for text in ["#注释", "  #注释", "第一行\r\n第二行", "第一行\u{2028}第二行", "甲\t乙", "甲\0乙"] {
      var invalid = settings
      invalid.phrases[0].text = text
      try rejects { try invalid.save(to: root) }
      try expect(try Data(contentsOf: root.appendingPathComponent("settings.json")) == originalJSON &&
                 String(contentsOf: phraseFile, encoding: .utf8) == updatedPhrase,
                 "invalid shortcut text leaves both settings and deployed phrases intact")
    }
    var valid = settings
    valid.phrases[0].text = "语言 C#"
    try valid.validate()
    print("PASS: invalid shortcut text leaves both settings and deployed phrases intact")
    settings.phrases.append(.init(code: "bad\ncode", text: "不能写入"))
    try rejects { try settings.save(to: root) }
    let unchanged = try Data(contentsOf: root.appendingPathComponent("settings.json"))
    try expect(originalJSON == unchanged, "invalid data leaves saved state intact")
    settings.phrases.removeLast()

    settings.phrases.append(.init(code: "jj", text: "重复编码"))
    try rejects { try settings.save(to: root) }
    settings.phrases.removeLast()

    let patchURL = root.appendingPathComponent("squirrel.custom.yaml")
    let handEdited = Data("patch:\n  style/font_point: 23\n".utf8)
    try handEdited.write(to: patchURL)
    settings.fontSize = 24
    try rejects { try settings.save(to: root) }
    let retained = try Data(contentsOf: patchURL)
    let retainedJSON = try Data(contentsOf: root.appendingPathComponent("settings.json"))
    try expect(retained == handEdited && retainedJSON == originalJSON,
               "manual configuration remains untouched and no partial settings commit occurs")

    try FileManager.default.removeItem(at: patchURL)
    try settings.save(to: root)
    let backups = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("backups"), includingPropertiesForKeys: nil)
    try expect(try backups.contains { try Data(contentsOf: $0.appendingPathComponent("settings.json")) == originalJSON },
               "previous configuration can be recovered from backup")
    try Data("broken JSON".utf8).write(to: root.appendingPathComponent("settings.json"))
    try rejects { _ = try QingTypeSettings.load(from: root) }
    try rejects { _ = try QingTypeInputSettings.load(from: root) }
    try expect(QingTypePaths.userDirectory.lastPathComponent == "QingType", "dedicated user directory")

    // Runtime settings cache & lightweight decoding (avoids reloading full
    // settings.json or normalizing personalWords on app switch / schema change).
    let runtimeDir = root.appendingPathComponent("runtime-cache")
    try FileManager.default.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
    let cache = QingTypeInputSettingsCache(directory: runtimeDir)
    try cache.reload()
    let missingDefaults = cache.current
    try expect(missingDefaults == QingTypeInputSettings() && cache.loadCount == 0,
               "missing settings.json returns lightweight defaults without decoding")
    try expect(cache.current == missingDefaults && cache.loadCount == 0,
               "repeated loads while settings.json is absent stay cached")

    var large = QingTypeSettings()
    large.layout = "stacked"
    large.fontSize = 20
    large.pageSize = 7
    large.useSystemCandidates = false
    large.personalWords = (0..<2_000).map {
      PersonalWord(text: "词条\($0)", pinyin: "ci tiao", weight: 1000 + $0)
    }
    try large.save(to: runtimeDir)
    try cache.reload()
    let firstLoaded = cache.current
    try expect(firstLoaded == QingTypeInputSettings(large) && cache.loadCount == 1,
               "first cached load decodes runtime UI fields accurately")
    for _ in 0..<25 {
      let again = cache.current
      try expect(again == firstLoaded, "cached runtime settings remain consistent across repeated app switches")
    }
    try expect(cache.loadCount == 1, "repeated runtime loads reuse cache without re-reading settings.json")

    large.fontSize = 18
    large.layout = "linear"
    large.useSystemCandidates = true
    try large.save(to: runtimeDir)
    try expect(cache.current == firstLoaded, "app switches never poll the settings file")
    try cache.reload()
    let refreshed = cache.current
    try expect(refreshed == QingTypeInputSettings(large) && cache.loadCount == 2,
               "atomic settings.json update refreshes cached runtime settings once")
    try expect(cache.current == refreshed && cache.loadCount == 2,
               "post-refresh loads hit cache again")
    try cache.reload()
    try expect(cache.current == refreshed && cache.loadCount == 3,
               "explicit reload decodes a fresh snapshot")

    // Verify lightweight decoder ignores personalWords without normalizing them.
    let unnormalizedPersonal = Data("""
    {"fontSize":19,"pageSize":6,"layout":"stacked","useSystemCandidates":true,"personalWords":[{"text":"#unnormalized","pinyin":"BAD123","weight":-5}]}
    """.utf8)
    try unnormalizedPersonal.write(to: runtimeDir.appendingPathComponent("settings.json"), options: .atomic)
    try cache.reload()
    let lightweight = cache.current
    try expect(lightweight == QingTypeInputSettings(layout: "stacked", fontSize: 19, pageSize: 6, useSystemCandidates: true),
               "lightweight runtime decode skips personalWords normalization")

    let runtimeURL = runtimeDir.appendingPathComponent("settings.json")
    for bad in ["{", #"{"layout":"other"}"#, #"{"fontSize":11}"#, #"{"fontSize":33}"#,
                #"{"pageSize":2}"#, #"{"pageSize":10}"#, #"{"pageSize":null}"#,
                #"{"pageSize":9223372036854775807}"#, #"{"useSystemCandidates":1}"#] {
      try Data(bad.utf8).write(to: runtimeURL, options: .atomic)
      try rejects { try cache.reload() }
      try expect(cache.current == lightweight, "malformed or unsafe values retain the last good snapshot")
    }
    try FileManager.default.removeItem(at: runtimeURL)
    try cache.reload()
    try expect(cache.current == lightweight, "a transiently missing file preserves the previous snapshot")
    for (font, size) in [(12, 3), (32, 9)] {
      try Data("{\"fontSize\":\(font),\"pageSize\":\(size)}".utf8).write(to: runtimeURL, options: .atomic)
      try cache.reload()
      try expect(cache.current == QingTypeInputSettings(fontSize: font, pageSize: size),
                 "valid boundary values restore normal loading and legacy defaults")
    }

    let symlinkDir = root.appendingPathComponent("runtime-symlink")
    try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: runtimeDir)
    let symlinkCache = QingTypeInputSettingsCache(directory: symlinkDir)
    try rejects { _ = try QingTypeInputSettings.load(from: symlinkDir) }
    try rejects { try symlinkCache.reload() }

    print("PASS: \(checks) settings safety checks")
  }
}

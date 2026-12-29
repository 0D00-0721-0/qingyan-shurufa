import Foundation

@main @MainActor
struct SettingsPerformanceTests {
  static func main() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("qingtype-status-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var checks = 0
    func expect(_ condition: Bool, _ name: String) throws {
      guard condition else { throw SettingsError.invalid("FAIL: \(name)") }
      checks += 1
    }
    func waitFor(_ name: String, _ condition: () -> Bool) async throws {
      for _ in 0..<500 {
        if condition() { checks += 1; return }
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      throw SettingsError.invalid("FAIL: timed out waiting for \(name)")
    }

    var saved = QingTypeSettings()
    saved.personalWords = (0..<100_000).map { PersonalWord(text: "测试词条\($0)", pinyin: "ce shi ci tiao") }
    let prepared = try await saved.prepareSave()
    try prepared.save(to: root)
    let url = root.appendingPathComponent("settings.json")
    let json = prepared.files["settings.json"]!
    let digest = try QingTypeContent.digest(of: url)
    let file = DeploymentSettingsFile(directory: root)
    let model = SettingsModel(testing: prepared.snapshot, deploymentFile: file)
    model.deployment = .init(success: true, settingsHash: digest, schema: saved.schema,
                             dictionaryCount: 0, message: "ok", logDirectory: root.path)
    try expect(!model.deploymentIsCurrent && !model.isDirty, "a report must be verified before display")
    let observer = Task { await model.observeDeploymentFile() }
    defer { observer.cancel() }
    try await waitFor("initial deployment verification") { model.deploymentIsCurrent }
    try expect(await file.hashCount == 1, "one initial digest")

    // The last record forces a complete equality check if cache reuse regresses.
    var words = saved.personalWords
    words[words.count - 1].weight += 1
    model.settings.personalWords = words
    try expect(model.isDirty && !model.deploymentIsCurrent, "pending comparison cannot authorize clean-only actions")
    await model.waitForWordComparison()
    try expect(model.isDirty, "changing only the last word dirties the draft")
    words[words.count - 1].weight -= 1
    model.settings.personalWords = words
    model.settings.fontSize += 1
    await model.waitForWordComparison()
    try expect(model.isDirty, "an equal independent word buffer cannot mask another option edit")
    model.settings.fontSize -= 1
    try expect(!model.isDirty && model.deploymentIsCurrent, "restoring all values clears dirty status")
    let comparisons = model.wordComparisonCount
    try expect(comparisons == 2, "only the two word replacements need deep comparisons")
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<10_000 {
      guard !model.isDirty && model.deploymentIsCurrent else { throw SettingsError.invalid("FAIL: unstable cached state") }
    }
    print("10,000 paired settings status reads (ms): \(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)")
    for _ in 0..<100 {
      model.settings.inlinePreedit.toggle()
      model.sampleText = UUID().uuidString
    }
    try expect(await file.hashCount == 1 && model.wordComparisonCount == comparisons && !model.isDirty,
               "status reads, unrelated edits and SwiftUI notifications reuse both results")

    model.settings.personalWords.removeLast()
    try expect(model.isDirty && model.wordComparisonCount == comparisons, "different counts need no deep comparison")
    model.settings = model.saved
    try expect(!model.isDirty && model.wordComparisonCount == comparisons, "reverting reuses the saved buffer immediately")
    model.settings.personalWords = words
    model.settings.personalWords[0].weight += 1
    await model.waitForWordComparison()
    try expect(model.isDirty, "a superseded equal comparison cannot clear a later edit")
    model.savedSnapshot = .init(model.settings)
    try expect(!model.isDirty, "a successful save resets the comparison baseline")
    model.savedSnapshot = prepared.snapshot
    model.settings = saved
    await Task.yield()
    try expect(!model.isDirty, "a replaced baseline cannot publish a stale comparison")

    // Keep file size and mtime stable to test inode/ctime invalidation.
    let mtime = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
    var changed = json
    guard let range = changed.range(of: Data("\n".utf8)) else { throw SettingsError.invalid("Expected formatted JSON") }
    changed.replaceSubrange(range, with: Data("\t".utf8))
    let handle = try FileHandle(forWritingTo: url)
    try handle.seek(toOffset: UInt64(range.lowerBound))
    try handle.write(contentsOf: changed[range])
    try handle.close()
    try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
    try await waitFor("in-place edit with restored mtime") { !model.deploymentIsCurrent }
    try json.write(to: url, options: .atomic)
    try await waitFor("atomic restore") { model.deploymentIsCurrent }
    try changed.write(to: url, options: .atomic)
    try await waitFor("atomic replacement") { !model.deploymentIsCurrent }
    try json.write(to: url, options: .atomic)
    try await waitFor("second restore") { model.deploymentIsCurrent }
    try FileManager.default.removeItem(at: url)
    try await waitFor("file removal") { !model.deploymentIsCurrent }
    try json.write(to: url, options: .atomic)
    try await waitFor("file recreation") { model.deploymentIsCurrent }
    let reads = await file.hashCount
    try Data().write(to: root.appendingPathComponent("unrelated"), options: .atomic)
    try await Task.sleep(nanoseconds: 100_000_000)
    try expect(await file.hashCount == reads, "unrelated directory events do not rehash settings")
    observer.cancel()
    await observer.value
    try expect(!model.deploymentIsCurrent, "a hidden page cannot retain a stale deployment verdict")
    let unchanged = Task { await model.observeDeploymentFile() }
    try await waitFor("reopening an unchanged file") { model.deploymentIsCurrent }
    try expect(await file.hashCount == reads, "reopening an unchanged file reuses its digest")
    unchanged.cancel()
    await unchanged.value
    try changed.write(to: url, options: .atomic)
    model.deployment?.settingsHash = try QingTypeContent.digest(of: url)
    let reopened = Task { await model.observeDeploymentFile() }
    defer { reopened.cancel() }
    try await waitFor("reopening after external change") { model.deploymentIsCurrent }
    try expect(await file.hashCount == reads + 1, "reopening a replaced file hashes it once")
    reopened.cancel()
    await reopened.value
    print("PASS: \(checks) deployment hash, external edit and large-dictionary dirty-state checks")
  }
}

import Foundation

@main
struct DevInstallBackupTests {
  static func expect(_ condition: @autoclosure () throws -> Bool, _ reason: String) throws {
    guard try condition() else { throw SettingsError.invalid("FAIL: " + reason) }
  }

  static func reject(_ reason: String, _ action: () throws -> Void) throws {
    do { try action() } catch { return }
    throw SettingsError.invalid("FAIL: " + reason)
  }

  static func main() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("qingtype-dev-\(UUID())")
    let build = root.appendingPathComponent("build")
    let history = build.appendingPathComponent("install-backups")
    let user = root.appendingPathComponent("data")
    let trash = root.appendingPathComponent("test-trash")
    let marker = ".qingtype-owned-backup.json"
    func mkdir(_ path: URL) throws { try fm.createDirectory(at: path, withIntermediateDirectories: true) }
    func write(_ path: URL, _ value: String) throws {
      try mkdir(path.deletingLastPathComponent())
      try Data(value.utf8).write(to: path)
    }
    func fakeBundle(_ name: String, _ kind: QingTypeProgramKind) throws -> URL {
      let app = root.appendingPathComponent(name)
      let exe = app.appendingPathComponent("Contents/MacOS/" + kind.executable)
      try write(exe, "test executable")
      try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
      let info = ["CFBundleIdentifier": kind.bundleID, "CFBundleExecutable": kind.executable,
                  "CFBundleShortVersionString": "0.6.8"]
      try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: app.appendingPathComponent("Contents/Info.plist"))
      return app
    }
    try mkdir(build)
    defer { try? fm.removeItem(at: root) }
    try mkdir(trash)
    let service = try fakeBundle("QingType.app", .inputService)
    let source = try fakeBundle("source.app", .inputService)
    let settings = try fakeBundle("清言.app", .application)
    let sentinel = root.appendingPathComponent("outside")
    try write(sentinel, "untouched")
    try write(user.appendingPathComponent("backups/older/profile/backups/old"), "history")
    try write(user.appendingPathComponent("learning-backups/old.qinglearning"), "learning history")
    try write(user.appendingPathComponent("dictionary/backups/keep"), "dictionary")
    try write(user.appendingPathComponent("settings.json"), "{}")
    try write(user.appendingPathComponent("test.gram"), "model")
    try mkdir(user.appendingPathComponent("deployment-logs"))
    try fm.createSymbolicLink(at: user.appendingPathComponent("deployment-logs/log"), withDestinationURL: sentinel)
    try fm.createSymbolicLink(atPath: user.appendingPathComponent("deployment-logs/dangling").path,
                              withDestinationPath: "missing")
    try fm.createSymbolicLink(at: user.appendingPathComponent("link-to-backups"),
                              withDestinationURL: user.appendingPathComponent("backups"))

    var recycled: [String] = []
    func recycle(_ url: URL) throws {
      try expect(url.deletingLastPathComponent().standardizedFileURL.path == history.standardizedFileURL.path,
                 "recycle bounded to test history")
      try fm.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
      recycled.append(url.lastPathComponent)
    }
    func prepare(_ index: Int, failActivation: Bool = false) async throws -> DevInstallBackup {
      let backup = try DevInstallBackup(build: build, user: user)
      try write(user.appendingPathComponent("test.userdb/record"), String(index))
      try backup.saveApplication(settings)
      try await QingTypeAppInstallation.install(source: source, destination: service, backups: backup.directory,
        verifyArchive: { old, archive in
          try backup.verifyArchive(old, archive)
          try backup.saveProfile()
        }) {
          if failActivation { throw SettingsError.invalid("injected activation failure") }
          try write(backup.directory.appendingPathComponent("input-source-cache/old"), "cache")
        }
      return backup
    }
    func complete(_ i: Int) async throws -> URL {
      let backup = try await prepare(i)
      _ = try backup.finish(recycle: recycle)
      try expect(fm.fileExists(atPath: backup.directory.appendingPathComponent(marker).path), "success marker")
      return backup.directory
    }

    var successful: [URL] = []
    for i in 1...3 { successful.append(try await complete(i)) }
    let first = successful[0]
    let copy = first.appendingPathComponent("profile")
    try expect(!fm.fileExists(atPath: copy.appendingPathComponent("backups").path), "history nested in backup")
    try expect(!fm.fileExists(atPath: copy.appendingPathComponent("learning-backups").path), "learning history nested in backup")
    try expect(!fm.fileExists(atPath: copy.appendingPathComponent(".qingtype-data.lock").path), "copied live lock")
    for (file, value) in ["test.userdb/record":"1", "dictionary/backups/keep":"dictionary",
                          "test.gram":"model", "settings.json":"{}"] {
      try expect(try Data(contentsOf: copy.appendingPathComponent(file)) == Data(value.utf8), "profile content")
    }
    for link in ["deployment-logs/log", "deployment-logs/dangling", "link-to-backups"] {
      try expect(try fm.destinationOfSymbolicLink(atPath: copy.appendingPathComponent(link).path) ==
                 fm.destinationOfSymbolicLink(atPath: user.appendingPathComponent(link).path), "link followed")
    }
    try expect(fm.fileExists(atPath: first.appendingPathComponent("Settings.zip").path) &&
               fm.fileExists(atPath: first.appendingPathComponent("QingType.zip").path), "both archive files")
    print("PASS: development install verifies two archives, preserves profile files and literal links, excludes only top-level history and lock")

    let manual = history.appendingPathComponent("full-\(UUID())")
    let renamed = history.appendingPathComponent("full-\(UUID())")
    let link = history.appendingPathComponent("full-\(UUID())")
    try mkdir(manual)
    try fm.copyItem(at: first, to: renamed)
    try fm.createSymbolicLink(at: link, withDestinationURL: manual)
    try fm.setAttributes([.modificationDate: Date.distantFuture], ofItemAtPath: first.path)
    var failed = false
    do { _ = try await prepare(4, failActivation: true) }
    catch { failed = error.localizedDescription.contains("injected activation failure") }
    try expect(failed && recycled.isEmpty, "failed activation evicted a good backup")
    let incomplete = try await prepare(5)
    try write(incomplete.directory.appendingPathComponent("profile/test.userdb/record"), "modified")
    try reject("tampered copy received a marker") { _ = try incomplete.finish(recycle: recycle) }
    try expect(recycled.isEmpty, "no pruning on a bad snapshot")
    successful.append(try await complete(6))
    try expect(recycled == [first.lastPathComponent], "the fourth valid backup must evict only the oldest")
    try write(successful[1].appendingPathComponent("profile/settings.json"), "custom")
    successful.append(try await complete(7))
    successful.append(try await complete(8))
    try expect(recycled == [first.lastPathComponent, successful[2].lastPathComponent], "modified backup counted or removed")
    for kept in [manual, renamed, link, incomplete.directory, successful[1]] + successful.suffix(3) {
      try expect(fm.fileExists(atPath: kept.path), "lost a protected backup")
    }
    try expect(try Data(contentsOf: sentinel) == Data("untouched".utf8), "symlink target changed")
    print("PASS: newest three verified successes survive, ignoring mtime, failed, modified, unmarked, renamed and linked backups")

    let blocked = try DevInstallBackup(build: build, user: user)
    try withExtendedLifetime(QingTypeDataLock(directory: user, exclusive: false)) {
      try reject("snapshot despite shared data lock") { try blocked.saveProfile() }
    }
    try expect(try blocked.finish(recycle: recycle).isEmpty, "incomplete backup counted")
    let archiveFailure = try DevInstallBackup(build: build, user: user)
    try write(source.appendingPathComponent("Contents/new-only"), "new version")
    var refused = false, activated = false
    do {
      try await QingTypeAppInstallation.install(source: source, destination: service, backups: archiveFailure.directory,
        verifyArchive: { old, archive in
          try Data("invalid zip".utf8).write(to: archive)
          do { try archiveFailure.verifyArchive(old, archive) }
          catch { refused = true; throw error }
        }) { activated = true }
    } catch { if !refused { throw error } }
    try expect(refused && !activated && !fm.fileExists(atPath: service.appendingPathComponent("Contents/new-only").path),
               "bad archive did not stop replacement before activation")
    try reject("nested backup destination accepted") {
      _ = try DevInstallBackup(build: user.appendingPathComponent("backups"), user: user)
    }
    let redirected = root.appendingPathComponent("redirected")
    try mkdir(redirected)
    try fm.createSymbolicLink(at: redirected.appendingPathComponent("install-backups"), withDestinationURL: user)
    try reject("linked backup root accepted") { _ = try DevInstallBackup(build: redirected, user: user) }
    try expect(try Data(contentsOf: user.appendingPathComponent("backups/older/profile/backups/old")) == Data("history".utf8),
               "original backup history changed")
    try expect(try Data(contentsOf: user.appendingPathComponent("learning-backups/old.qinglearning")) == Data("learning history".utf8),
               "original learning backups changed")
    let last = try await prepare(9)
    try reject("failed recycling not reported") {
      _ = try last.finish { _ in throw SettingsError.invalid("trash unavailable") }
    }
    try expect((successful.suffix(3) + [last.directory]).allSatisfy { fm.fileExists(atPath: $0.path) },
               "recycling failure deleted a backup")
    print("PASS: data lock, damaged archive, overlapping paths, linked root and failed recycling protect prior backups")
  }
}

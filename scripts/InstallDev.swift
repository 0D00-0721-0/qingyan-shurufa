import Foundation

@main
struct InstallDev {
  static func main() async {
    let build = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("build")
    let source = build.appendingPathComponent("QingType.app")
    let home = FileManager.default.homeDirectoryForCurrentUser
    let destination = home.appendingPathComponent("Library/Input Methods/QingType.app")
    do {
      let version = try QingTypeAppInstallation.version(at: source)
      try QingTypeInstallCommands.verifySignature(source)
      let lock = try QingTypeInstallLock(destination: destination)
      defer { withExtendedLifetime(lock) {} }
      let before = try await QingTypeInstallationSession.state(app: source)
      let backup = try DevInstallBackup(build: build, user: QingTypePaths.userDirectory)
      print("开发安装备份：\(backup.directory.path)")
      let session = QingTypeInstallationSession(before: before, cacheRoot: try QingTypeInstallCommands.cacheRoot(),
        cacheBackup: backup.directory.appendingPathComponent("input-source-cache"))
      if FileManager.default.fileExists(atPath: destination.path) {
        try backup.saveApplication(home.appendingPathComponent("Applications/清言.app"))
      }
      _ = try await QingTypeInstallCommands.run(["--quit"], app: source)
      try await QingTypeAppInstallation.install(source: source, destination: destination, backups: backup.directory, lock: lock,
        validate: QingTypeInstallCommands.verifySignature,
        verifyArchive: { old, archive in
          try backup.verifyArchive(old, archive)
          try backup.saveProfile()
        },
        rollback: { existed in try await session.restore(app: existed ? destination : source, existed: existed) }) {
          try QingTypeInstallationCheck.verify(destination: destination, expectedVersion: version,
                                               signature: QingTypeInstallCommands.verifySignature)
          try await session.activate(app: destination)
        }
      do {
        let recycled = try backup.finish()
        if !recycled.isEmpty { print("已将 \(recycled.count) 份较早的完整备份移到废纸篓。") }
      } catch {
        fputs("安装已完成，备份保留检查未完成，请检查 \(backup.directory.path)。\(error.localizedDescription)\n", stderr)
      }
      print("已安装清言。请在系统输入菜单中选择清言。")
    } catch {
      fputs("安装失败：\(error.localizedDescription)\n", stderr)
      exit(1)
    }
  }
}

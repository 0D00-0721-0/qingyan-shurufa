import AppKit

enum DeploymentService {
  /// Stops the running input service so an exclusive deployment can take the
  /// data lock. Enabling an input source can make macOS launch the service
  /// again, so callers stop it immediately before each deployment.
  @MainActor
  @discardableResult
  static func stopInputMethod(bundleIdentifier: String = QingTypeAppInstallation.bundleID) async throws -> Bool {
    let running = QingTypeInputService.running(bundleIdentifier: bundleIdentifier)
    guard !running.isEmpty else { return false }
    let pids = running.map(\.processIdentifier)
    for app in running { app.terminate() }
    for _ in 0..<40 {
      if pids.allSatisfy(QingTypeInputService.hasExited) { break }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    guard pids.allSatisfy(QingTypeInputService.hasExited),
          QingTypeInputService.running(bundleIdentifier: bundleIdentifier).isEmpty else {
      throw SettingsError.invalid("清言输入服务仍在运行。请确认或取消当前候选，切换到系统的 ABC 输入法后重试。")
    }
    return true
  }

  /// Starts the installed input service in the background. Failure is not fatal:
  /// macOS starts the service on demand and the install has already committed.
  static func startInputMethod(at url: URL) {
    NSWorkspace.shared.openApplication(at: url, configuration: QingTypeInputService.launchConfiguration()) { _, error in
      if let error { NSLog("QingType service launch failed: %@", error.localizedDescription) }
    }
  }

  static func inputMethodURL() -> URL {
    let own = Bundle.main.bundleURL
    let nestedParent = own.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    if nestedParent.pathExtension == "app" { return nestedParent }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods/QingType.app")
  }

  @MainActor
  static func installRimeIce(from source: URL, replacing baseline: QingTypeSettings.Snapshot,
                             provenance: String, sha256: String?, activate: Bool = false) async throws
    -> (snapshot: QingTypeSettings.Snapshot, report: QingTypeDeploymentReport, backupWarning: String?) {
    let saved = baseline.settings
    let directory = QingTypePaths.userDirectory
    let lock = try QingTypeInstallLock(destination: InstallationService.installedURL)
    defer { withExtendedLifetime(lock) {} }
    guard try QingTypeSettings.load() == saved else { throw SettingsError.invalid("设置文件已被其他程序修改，请重开设置后再安装。") }
    let wasRunning = try await stopInputMethod()
    var restart = true
    defer {
      if restart && wasRunning { startInputMethod(at: inputMethodURL()) }
    }
    let installation: RimeIceInstallation
    do {
      installation = try await Task.detached {
        try QingTypeRimeIce.installPackage(from: source, into: directory, provenance: provenance, archiveSHA256: sha256)
      }.value
    } catch {
      if error is RimeIceRecoveryError { restart = false }
      throw error
    }
    var updated = saved
    updated.rimeIce = installation.asset
    if activate { updated.schema = "rime_ice" }
    do {
      let prepared = try await updated.prepareSave()
      let report = try await QingTypeConfigurationApply.apply(prepared, to: directory, replacing: baseline) {
        try await runWorker(appURL: inputMethodURL())
      }
      do {
        try await Task.detached(priority: .utility) {
          try QingTypeRimeIce.retainRollbackPoint(installation, in: directory)
        }.value
        return (prepared.snapshot, report, nil)
      } catch {
        return (prepared.snapshot, report, "雾凇已部署，但新回退备份校验失败，较早的备份仍保留。\(error.localizedDescription)")
      }
    } catch {
      let reason = error.localizedDescription
      restart = false
      do {
        try QingTypeRimeIce.rollback(installation, in: directory)
        // A concurrent settings edit must never be silently reverted here.
        guard try QingTypeSettings.load() == saved else { throw SettingsError.invalid("设置文件未恢复到安装前状态。") }
        let recovery = try await runWorker(appURL: inputMethodURL())
        guard recovery.success else { throw SettingsError.invalid(recovery.message) }
        restart = true
      } catch {
        throw SettingsError.invalid("雾凇安装失败，恢复尚未通过，输入服务保持停止。备份：\(installation.backup.path)。\(reason)；\(error.localizedDescription)")
      }
      throw SettingsError.invalid("雾凇安装失败，已恢复上一版方案与配置。\(reason)")
    }
  }

  @MainActor
  static func apply(_ settings: QingTypeSettings, replacing saved: QingTypeSettings.Snapshot) async throws
    -> (snapshot: QingTypeSettings.Snapshot, report: QingTypeDeploymentReport) {
    // Finish validation and rendering off the UI actor before stopping input.
    let prepared = try await settings.prepareSave()
    let wasRunning = try await stopInputMethod()
    let appURL = inputMethodURL()
    var shouldRestart = true
    defer {
      if shouldRestart && wasRunning { startInputMethod(at: appURL) }
    }
    do {
      let report = try await QingTypeConfigurationApply.apply(prepared, to: QingTypePaths.userDirectory, replacing: saved) {
        try await runWorker(appURL: appURL)
      }
      _ = try? QingTypeBackupRetention.prune(in: QingTypePaths.userDirectory.appendingPathComponent("backups"),
                                             prefixes: ["install-", "apply-"], keeping: 3)
      return (prepared.snapshot, report)
    } catch {
      if let failure = error as? QingTypeApplyError { shouldRestart = failure.recoveryVerified }
      throw error
    }
  }

  static func runWorker(appURL: URL) async throws -> QingTypeDeploymentReport {
    do {
      return try await executeWorker(appURL: appURL)
    } catch let error where QingTypeBuildRecovery.isCompileFailure(error) {
      // A truncated table or prism from an interrupted compile poisons every
      // later deployment. Move the derived artifacts aside, rebuild once, and
      // put them back if the rebuild still fails.
      let build = QingTypePaths.userDirectory.appendingPathComponent("build")
      let backup = QingTypePaths.userDirectory.appendingPathComponent("backups/build-recovery-\(UUID())")
      let moved = try QingTypeBuildRecovery.moveDerivedArtifacts(in: build, to: backup)
      guard moved > 0 else { throw error }
      do {
        let report = try await executeWorker(appURL: appURL)
        // Keep the old artifacts as a recoverable backup. Another process may
        // have added files here, so do not recursively delete the directory.
        return report
      } catch {
        let reason = error.localizedDescription
        do { try QingTypeBuildRecovery.restore(from: backup, to: build) }
        catch { throw SettingsError.invalid("重建失败且编译文件恢复未完成，请保留备份 \(backup.path)。\(reason)；\(error.localizedDescription)") }
        throw SettingsError.invalid("重建失败，已恢复原编译文件。\(reason)")
      }
    }
  }

  private static func executeWorker(appURL: URL) async throws -> QingTypeDeploymentReport {
    let result = try await Task.detached {
      let task = Process()
      task.executableURL = appURL.appendingPathComponent("Contents/MacOS/QingType")
      task.arguments = ["--deploy-user-data"]
      let output = Pipe()
      task.standardOutput = output
      let errorURL = FileManager.default.temporaryDirectory.appendingPathComponent("qingtype-deploy-\(UUID()).log")
      FileManager.default.createFile(atPath: errorURL.path, contents: nil)
      let errors = try FileHandle(forWritingTo: errorURL)
      defer { try? errors.close(); try? FileManager.default.removeItem(at: errorURL) }
      task.standardError = errors
      try task.run()
      let data = output.fileHandleForReading.readDataToEndOfFile()
      task.waitUntilExit()
      try errors.synchronize()
      let detail = (try? String(contentsOf: errorURL, encoding: .utf8)) ?? ""
      guard task.terminationStatus == 0 else {
        throw SettingsError.invalid("部署失败：\(detail.suffix(1200))")
      }
      return (try JSONDecoder().decode(QingTypeDeploymentReport.self, from: data), detail)
    }.value
    var report = result.0
    try result.1.write(to: URL(fileURLWithPath: report.logDirectory).appendingPathComponent("plugin-output.log"), atomically: true, encoding: .utf8)
    if report.modelLanguage != nil {
      let files = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: report.logDirectory), includingPropertiesForKeys: nil)) ?? []
      let logs = files.filter { $0.lastPathComponent.contains(".log.INFO.") }.compactMap {
        try? String(contentsOf: $0, encoding: .utf8)
      }.joined(separator: "\n") + "\n" + result.1
      report.modelVerified = report.modelWasLoaded(in: logs)
      if !report.modelVerified {
        report.success = false
        report.message = "词库已编译，但尚未确认模型加载成功，请查看部署日志。"
      } else { report.message = "词库已编译，语言模型已由引擎加载。" }
    }
    let data = try JSONEncoder().encode(report)
    try data.write(to: QingTypePaths.userDirectory.appendingPathComponent("deployment.json"), options: .atomic)
    return report
  }
}

//
//  SquirrelApplicationDelegate.swift
//  Squirrel
//
//  Created by Leo Liu on 5/6/24.
//

import AppKit

final class SquirrelApplicationDelegate: NSObject, NSApplicationDelegate {
  static let rimeWikiURL = URL(string: "https://github.com/rime/home/wiki")!

  let rimeAPI: RimeApi_stdbool = rime_get_api_stdbool().pointee
  var config: SquirrelConfig?
  var panel: SquirrelPanel?
  var enableNotifications = false
  private var modelFallbackWorkspace: URL?
  private var rimeInitialized = false
  private var launchMarker: (url: URL, record: Data)?
  private let inputSettingsCache = QingTypeInputSettingsCache()

  func applicationWillFinishLaunching(_ notification: Notification) {
    panel = SquirrelPanel(position: .zero)
    addObservers()
  }

  func applicationWillTerminate(_ notification: Notification) {
    // swiftlint:disable:next notification_center_detachment
    NotificationCenter.default.removeObserver(self)
    DistributedNotificationCenter.default().removeObserver(self)
    panel?.hide()
    markCleanExit()
  }

  func cleanupModelFallback() {
    if let modelFallbackWorkspace { try? FileManager.default.removeItem(at: modelFallbackWorkspace) }
    modelFallbackWorkspace = nil
  }

  func shutdownRime() {
    config?.close()
    if rimeInitialized { rimeAPI.finalize(); rimeInitialized = false }
    cleanupModelFallback()
  }

  func deploy() {
    print("Start maintenance...")
    self.shutdownRime()
    guard self.startRime(fullCheck: true) else { NSApp.terminate(nil); return }
    self.loadSettings()
  }

  func syncUserData() {
    print("Sync user data")
    _ = rimeAPI.sync_user_data()
  }

  func openLogFolder() {
    NSWorkspace.shared.open(SquirrelApp.logDir)
  }

  func openRimeFolder() {
    NSWorkspace.shared.open(SquirrelApp.userDir)
  }

  func openSettings() {
    let fallback = Bundle.main.bundleURL.appendingPathComponent("Contents/Applications/QingType Settings.app")
    let candidates = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/清言.app"), URL(fileURLWithPath: "/Applications/清言.app")]
    let settings = candidates.first {
      guard let bundle = Bundle(url: $0), bundle.bundleIdentifier == "org.qingtype.app",
            let current = QingTypeAppVersion.current, let info = bundle.infoDictionary,
            let version = QingTypeAppVersion(info: info) else { return false }
      return version.compare(current) != .orderedAscending
    } ?? fallback
    NSWorkspace.shared.openApplication(at: settings, configuration: .init()) { _, error in
      if let error { NSLog("Cannot open settings: \(error)") }
    }
  }

  func openWiki() {
    NSWorkspace.shared.open(Self.rimeWikiURL)
  }

  static func showMessage(msgText: String?) {
    if let msgText { NSLog("QingType: \(msgText)") }
  }

  func setupRime(userDirectory: URL = SquirrelApp.userDir, logDirectory: URL = SquirrelApp.logDir, stagingDirectory: URL? = nil) {
    createDirIfNotExist(path: userDirectory)
    createDirIfNotExist(path: logDirectory)
    // swiftlint:disable identifier_name
    let notification_handler: @convention(c) (UnsafeMutableRawPointer?, RimeSessionId, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void = notificationHandler
    let context_object = Unmanaged.passUnretained(self).toOpaque()
    // swiftlint:enable identifier_name
    rimeAPI.set_notification_handler(notification_handler, context_object)

    var squirrelTraits = RimeTraits.rimeStructInit()
    squirrelTraits.setCString(Bundle.main.sharedSupportPath!, to: \.shared_data_dir)
    squirrelTraits.setCString(userDirectory.path(), to: \.user_data_dir)
    squirrelTraits.setCString(logDirectory.path(), to: \.log_dir)
    if let stagingDirectory {
      squirrelTraits.setCString(stagingDirectory.path, to: \.staging_dir)
      squirrelTraits.setCString(stagingDirectory.path, to: \.prebuilt_data_dir)
    }
    squirrelTraits.setCString("QingType", to: \.distribution_code_name)
    squirrelTraits.setCString("清言输入法", to: \.distribution_name)
    squirrelTraits.setCString(Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as! String, to: \.distribution_version)
    squirrelTraits.setCString("rime.qingtype", to: \.app_name)
    rimeAPI.setup(&squirrelTraits)
  }

  @discardableResult
  func startRime(fullCheck: Bool, directory: URL = SquirrelApp.userDir, logDirectory: URL = SquirrelApp.logDir) -> Bool {
    let preparation: QingTypeRuntimeModel.Preparation
    do { preparation = try QingTypeRuntimeModel.prepare(in: directory) }
    catch {
      let message = "输入服务未启动：无法安全准备语言模型。请打开清言设置检查模型。\(error.localizedDescription)"
      NSLog("%@", message)
      try? QingTypeRuntimeModel.recordStatus(message, in: directory)
      return false
    }
    modelFallbackWorkspace = preparation.stagingDirectory?.deletingLastPathComponent()
    setupRime(userDirectory: directory, logDirectory: logDirectory, stagingDirectory: preparation.stagingDirectory)
    if let warning = preparation.warning { NSLog("%@", warning) }
    do { try QingTypeRuntimeModel.recordStatus(preparation.warning, in: directory) }
    catch { NSLog("无法记录模型状态：%@", error.localizedDescription) }
    print("Initializing la rime...")
    rimeAPI.initialize(nil)
    rimeInitialized = true
    // Recompilation would restore the original model reference into the
    // temporary schema. Keep the fallback strictly on the verified snapshot.
    if preparation.stagingDirectory != nil { return true }
    // check for configuration updates
    if rimeAPI.start_maintenance(fullCheck) {
      // update squirrel config
      // print("[DEBUG] maintenance suceeds")
      _ = rimeAPI.deploy_config_file("squirrel.yaml", "config_version")
    } else {
      // print("[DEBUG] maintenance fails")
    }
    return true
  }

  func loadSettings() {
    do { try inputSettingsCache.reload() }
    catch { NSLog("清言候选配置读取失败，继续使用上一次有效设置。") }
    config = SquirrelConfig()
    if !config!.openBaseConfig() {
      return
    }

    enableNotifications = config!.getString("show_notifications_when") != "never"
    if let panel = panel, let config = self.config {
      panel.load(config: config, forDarkMode: false)
      panel.load(config: config, forDarkMode: true)
    }
  }

  func currentInputSettings() -> QingTypeInputSettings {
    inputSettingsCache.current
  }

  func loadSettings(for schemaID: String) -> QingTypePagingBindings {
    if schemaID.count == 0 || schemaID.first == "." {
      return QingTypePagingBindings()
    }
    let schema = SquirrelConfig()
    if let panel = panel, let config = self.config {
      if schema.open(schemaID: schemaID, baseConfig: config) && schema.has(section: "style") {
        panel.load(config: schema, forDarkMode: false)
        panel.load(config: schema, forDarkMode: true)
      } else {
        panel.load(config: config, forDarkMode: false)
        panel.load(config: config, forDarkMode: true)
      }
    }
    defer { schema.close() }
    return schema.pagingBindings()
  }

  // AppKit can terminate without returning from run(). In-process Rime
  // reloads leave the marker intact so a crash there is still detected.
  func markCleanExit() {
    guard let marker = launchMarker else { return }
    launchMarker = nil
    guard (try? Data(contentsOf: marker.url)) == marker.record else { return }
    do { try FileManager.default.removeItem(at: marker.url) }
    catch { NSLog("Cannot clear QingType launch marker: %@", error.localizedDescription) }
  }

  func problematicLaunchDetected(in directory: URL = FileManager.default.temporaryDirectory, now: Date = Date()) -> Bool {
    let logFile = directory.appendingPathComponent("qingtype_launch.json", conformingTo: .json)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .millisecondsSince1970
    let previous = try? decoder.decode(Date.self, from: Data(contentsOf: logFile))
    do {
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .millisecondsSince1970
      let record = try encoder.encode(now)
      try record.write(to: logFile, options: .atomic)
      launchMarker = (logFile, record)
    } catch {
      NSLog("Cannot record QingType launch: %@", error.localizedDescription)
    }
    return previous.map { (0...2).contains(now.timeIntervalSince($0)) } ?? false
  }

  // add an awakeFromNib item so that we can set the action method.  Note that
  // any menuItems without an action will be disabled when displayed in the Text
  // Input Menu.
  func addObservers() {
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: nil, using: workspaceWillPowerOff)

    let notifCenter = DistributedNotificationCenter.default()
    notifCenter.addObserver(forName: .init("QingTypeReloadNotification"), object: nil, queue: nil, using: rimeNeedsReload)
    notifCenter.addObserver(forName: .init("QingTypeSyncNotification"), object: nil, queue: nil, using: rimeNeedsSync)
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    print("Squirrel is quitting.")
    if rimeInitialized { rimeAPI.cleanup_all_sessions() }
    return .terminateNow
  }

}

private func notificationHandler(contextObject: UnsafeMutableRawPointer?, sessionId: RimeSessionId, messageTypeC: UnsafePointer<CChar>?, messageValueC: UnsafePointer<CChar>?) {
  let delegate: SquirrelApplicationDelegate = Unmanaged<SquirrelApplicationDelegate>.fromOpaque(contextObject!).takeUnretainedValue()

  let messageType = messageTypeC.map { String(cString: $0) }
  let messageValue = messageValueC.map { String(cString: $0) }
  if messageType == "deploy" {
    switch messageValue {
    case "start":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_start", comment: ""))
    case "success":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_success", comment: ""))
    case "failure":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_failure", comment: ""))
    default:
      break
    }
    return
  }
  // off
  if !delegate.enableNotifications {
    return
  }

  if messageType == "schema", let messageValue = messageValue, let schemaName = try? /^[^\/]*\/(.*)$/.firstMatch(in: messageValue)?.output.1 {
    delegate.showStatusMessage(msgTextLong: String(schemaName), msgTextShort: String(schemaName))
    return
  } else if messageType == "option" {
    let state = messageValue?.first != "!"
    let optionName = if state {
      messageValue
    } else {
      String(messageValue![messageValue!.index(after: messageValue!.startIndex)...])
    }
    if let optionName = optionName {
      optionName.withCString { name in
        let stateLabelLong = delegate.rimeAPI.get_state_label_abbreviated(sessionId, name, state, false)
        let stateLabelShort = delegate.rimeAPI.get_state_label_abbreviated(sessionId, name, state, true)
        let longLabel = stateLabelLong.str.map { String(cString: $0) }
        let shortLabel = stateLabelShort.str.map { String(cString: $0) }
        delegate.showStatusMessage(msgTextLong: longLabel, msgTextShort: shortLabel)
      }
    }
  }
}

private extension SquirrelApplicationDelegate {
  func showStatusMessage(msgTextLong: String?, msgTextShort: String?) {
    if !(msgTextLong ?? "").isEmpty || !(msgTextShort ?? "").isEmpty {
      panel?.updateStatus(long: msgTextLong ?? "", short: msgTextShort ?? "")
    }
  }

  func workspaceWillPowerOff(_: Notification) {
    print("Finalizing before logging out.")
    self.shutdownRime()
  }

  func rimeNeedsReload(_: Notification) {
    print("Reloading rime on demand.")
    self.deploy()
  }

  func rimeNeedsSync(_: Notification) {
    print("Sync rime on demand.")
    self.syncUserData()
  }

  func createDirIfNotExist(path: URL) {
    let fileManager = FileManager.default
    if !fileManager.fileExists(atPath: path.path()) {
      do {
        try fileManager.createDirectory(at: path, withIntermediateDirectories: true)
      } catch {
        print("Error creating user data directory: \(path.path())")
      }
    }
  }
}

extension NSApplication {
  var squirrelAppDelegate: SquirrelApplicationDelegate {
    self.delegate as! SquirrelApplicationDelegate
  }
}

import AppKit
import Carbon
import SwiftUI
import UniformTypeIdentifiers

#if !QINGTYPE_SETTINGS_TESTS
@main
#endif
struct QingTypeSettingsApp: App {
  @StateObject private var model = SettingsModel()
  var body: some Scene {
    WindowGroup("清言设置") {
      SettingsView(model: model).frame(minWidth: 770, minHeight: 560)
    }
    .windowResizability(.contentMinSize)
    .defaultSize(width: 880, height: 684)
    .commands { CommandGroup(replacing: .newItem) {} }
  }
}

@MainActor
final class SettingsModel: ObservableObject {
  @Published var sampleText = ""
  @Published var section: SettingsSection = .welcome
  @Published var settings = QingTypeSettings() {
    didSet {
      let replaced = !Self.samePersonalWordsBuffer(settings.personalWords, oldValue.personalWords)
      if replaced { personalWordsRevision &+= 1 }
      refreshDirtyState(compareWords: replaced)
    }
  }
  private(set) var personalWordsRevision = 0
  @Published var savedSnapshot = QingTypeSettings.Snapshot(QingTypeSettings()) {
    didSet { refreshDirtyState(compareWords: true) }
  }
  var saved: QingTypeSettings { savedSnapshot.settings }

  func reloadSettings() throws {
    savedSnapshot = try .init(from: QingTypePaths.userDirectory)
    settings = saved
  }

  private static func samePersonalWordsBuffer(_ lhs: [PersonalWord], _ rhs: [PersonalWord]) -> Bool {
    lhs.count == rhs.count && lhs.withUnsafeBufferPointer { a in
      rhs.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
    }
  }

  private var optionsChanged = false
  @Published private var wordsChanged = false
  private var wordComparison: Task<Void, Never>?
  private(set) var wordComparisonCount = 0
  var isDirty: Bool { optionsChanged || wordsChanged }

  private func refreshDirtyState(compareWords: Bool) {
    // Compare all other settings only on mutation. Clearing the array in
    // these value copies leaves both original word buffers untouched.
    var draft = settings, baseline = saved
    draft.personalWords = []
    baseline.personalWords = []
    optionsChanged = draft != baseline
    guard compareWords else { return }

    wordComparison?.cancel()
    wordComparison = nil
    let current = settings.personalWords, original = saved.personalWords
    let needsComparison = !(current.isEmpty && original.isEmpty) && !Self.samePersonalWordsBuffer(current, original)
    // Keep destructive actions blocked until an independent copy is known
    // to equal the saved array, including after editing a word back.
    if wordsChanged != needsComparison { wordsChanged = needsComparison }
    guard needsComparison, current.count == original.count else { return }
    wordComparisonCount += 1
    wordComparison = Task { [weak self] in
      guard let different = try? await QingTypePersonalDictionary.background({ current != original }),
            !Task.isCancelled, let self else { return }
      if self.wordsChanged != different { self.wordsChanged = different }
      self.wordComparison = nil
    }
  }
  @Published var message: String?
  @Published var failed = false
  @Published var loadFailed = false
  @Published var busy = false
  @Published var deployment: QingTypeDeploymentReport?
  private let deploymentFile: DeploymentSettingsFile
  @Published private var deploymentFileHash: String?
  private var deploymentObservers = 0
  @Published var installedVersion: String?
  @Published var installationStatus: QingTypeInstallationStatus?
  @Published var inputEnabled = false
  @Published var inputSelected = false
  @Published var uninstallDecision: QingTypeUninstallDecision = .checking
  var uninstallRefreshGeneration = 0
  enum TransferStopAction {
    case pause
    case cancelAndClear
  }

  @Published var transferProgress: QingTypeTransferProgress?
  @Published var canCancelDownload = false
  @Published var checkingComponentUpdate = false
  private var transferSessionID = UUID()
  private var activeTransferSHA256: String?
  private var transferStopAction: TransferStopAction = .pause
  private(set) var lastTransferReceived: Int64 = 0
  @Published var pendingRimeIceUpdate: QingTypeRimeIceUpdate?
  @Published var learningSummary = "正在读取本机学习数据…"
  @Published var maintenance = QingTypeMaintenancePreferences()
  @Published var appUpdate: QingTypeAppUpdate?
  @Published var updateSummary: String?
  @Published var runtimeModelWarning: String?
  @Published var modelFileStates: [String: QingTypeModelFileState] = [:]
  var componentTask: Task<Void, Never>?


  init() {
    deploymentFile = DeploymentSettingsFile()
    do {
      try reloadSettings()
      if let data = try? Data(contentsOf: QingTypePaths.userDirectory.appendingPathComponent("deployment.json")) {
        deployment = try? JSONDecoder().decode(QingTypeDeploymentReport.self, from: data)
      }
    }
    catch { loadFailed = true; failed = true; message = "无法读取设置：\(error.localizedDescription)" }
    refreshInstallation()
    do {
      maintenance = try .load()
      if try ProgramMaintenanceService.pendingUpdate() != nil { completePendingAppUpdate() }
      else if maintenance.checkUpdatesOnLaunch { checkAppUpdates(automatic: true) }
    } catch { failed = true; message = error.localizedDescription }
  }

  #if QINGTYPE_SETTINGS_TESTS
  func waitForWordComparison() async { await wordComparison?.value }

  init(testing snapshot: QingTypeSettings.Snapshot, deploymentFile: DeploymentSettingsFile) {
    self.deploymentFile = deploymentFile
    savedSnapshot = snapshot
    settings = snapshot.settings
  }
  #endif
  func refreshRuntimeModelStatus() {
    runtimeModelWarning = QingTypeRuntimeModel.readStatus(in: QingTypePaths.userDirectory)?.message
  }

  /// Hashing a model is expensive (hundreds of MB), so it never runs from a
  /// SwiftUI body: the result is cached and refreshed in the background.
  private var modelCheck: Task<Void, Never>?
  private var checkingModels: [GrammarAsset]?
  func refreshModelFileStates() {
    let models = settings.models
    guard models != checkingModels else { return }
    modelCheck?.cancel()
    checkingModels = models
    let directory = QingTypePaths.userDirectory
    modelCheck = Task.detached(priority: .utility) {
      var states: [String: QingTypeModelFileState] = [:]
      for model in models {
        guard !Task.isCancelled else { return }
        states[model.id] = QingTypeContent.modelFileState(model, in: directory)
      }
      let result = states
      await MainActor.run {
        guard !Task.isCancelled else { return }
        self.checkingModels = nil
        self.modelFileStates = result
      }
    }
  }
  var inputReady: Bool {
    guard inputEnabled, installAction != .repair, let installedVersion, let current = QingTypeAppVersion.current else { return false }
    return installationStatus?.state != .installedOlderVersion && installedVersion.compare(current.number, options: .numeric) != .orderedAscending
  }
  var deploymentIsCurrent: Bool {
    guard let deployment, !loadFailed, !isDirty else { return false }
    return deploymentFileHash == deployment.settingsHash
  }

  func observeDeploymentFile() async {
    guard deployment != nil else { return }
    deploymentObservers += 1
    defer {
      deploymentObservers -= 1
      // Never display a result from before an unobserved interval.
      if deploymentObservers == 0, deploymentFileHash != nil { deploymentFileHash = nil }
    }
    await deploymentFile.observe { [weak self] hash in
      guard !Task.isCancelled, let self, self.deploymentFileHash != hash else { return }
      self.deploymentFileHash = hash
    }
  }

  func save() {
    guard !busy, !loadFailed else { return }
    let draft = settings, baseline = savedSnapshot
    busy = true
    failed = false
    message = "正在编译词库并检查语言模型…"
    Task {
      defer { busy = false }
      do {
        let result = try await DeploymentService.apply(draft, replacing: baseline)
        savedSnapshot = result.snapshot
        deployment = result.report
        message = result.report.message
        refreshModelFileStates()
      } catch {
        failed = true
        message = error.localizedDescription
      }
    }
  }

  func chooseImport(model: Bool) {
    let panel = NSOpenPanel()
    panel.title = model ? "导入语言模型" : "导入词库"
    panel.prompt = "导入"
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = !model
    panel.allowedContentTypes = [UTType(filenameExtension: model ? "gram" : "yaml") ?? .data]
    panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Rime")
    guard panel.runModal() == .OK else { return }
    importFiles(panel.urls, model: model)
  }

  var existingWanxiang: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Rime/wanxiang-lts-zh-hans.gram")
  }

  func importFiles(_ urls: [URL], model: Bool) {
    guard !busy else { return }
    busy = true
    failed = false
    message = model ? "正在校验并导入语言模型…" : "正在导入词库与依赖…"
    Task {
      defer { busy = false }
      do {
        if model {
          let imported = try await Task.detached {
            try urls.map { try QingTypeContent.importGrammar(from: $0, into: QingTypePaths.userDirectory) }
          }.value
          for item in imported {
            if !settings.models.contains(where: { $0.id == item.id }) { settings.models.append(item) }
            settings.activeModelID = item.id
          }
        } else {
          let imported = try await Task.detached {
            try urls.map { try QingTypeContent.importDictionary(from: $0, into: QingTypePaths.userDirectory) }
          }.value
          settings.dictionaries.append(contentsOf: imported)
        }
        refreshModelFileStates()
        message = "已导入，点击“保存并应用”后生效。"
      } catch { failed = true; message = error.localizedDescription }
    }
  }

  func beginTransfer(totalBytes: Int64? = nil, sha256: String? = nil, message: String) -> UUID {
    let id = UUID()
    transferSessionID = id
    activeTransferSHA256 = sha256
    transferStopAction = .pause
    lastTransferReceived = 0
    checkingComponentUpdate = false
    canCancelDownload = true
    self.message = message
    if let totalBytes, totalBytes > 0 {
      transferProgress = QingTypeTransferProgress(received: 0, total: totalBytes)
    } else {
      transferProgress = nil
    }
    return id
  }

  func updateTransferProgress(_ progress: QingTypeTransferProgress, sessionID: UUID, message: String? = nil) {
    guard canCancelDownload, transferSessionID == sessionID else { return }
    if let current = transferProgress,
       progress.total == current.total,
       progress.received < current.received,
       !(progress.resumedBytes == 0 && current.resumedBytes > 0) {
      return
    }
    transferProgress = progress
    lastTransferReceived = max(lastTransferReceived, progress.received)
    if let message { self.message = message }
  }

  func pauseDownload() {
    transferStopAction = .pause
    componentTask?.cancel()
  }

  func cancelAndClearDownload() {
    transferStopAction = .cancelAndClear
    componentTask?.cancel()
  }

  func handleCancelledTransfer(
    checkMessage: String,
    pausedMessage: String = "已暂停下载，当前输入设置保持不变。",
    pausedWithProgressMessage: String = "已暂停下载，已保存当前进度，下次可继续下载。",
    clearedMessage: String = "已取消下载并清除缓存，当前输入设置保持不变。"
  ) {
    if checkingComponentUpdate {
      message = checkMessage
      return
    }
    if transferStopAction == .cancelAndClear {
      if let sha256 = activeTransferSHA256 {
        do {
          try QingTypeDownloads.clearDownloadCache(sha256: sha256)
          message = clearedMessage
        } catch {
          failed = true
          message = "已取消下载，但清理临时缓存失败：\(error.localizedDescription)"
        }
      } else {
        message = clearedMessage
      }
      return
    }
    message = lastTransferReceived > 0 ? pausedWithProgressMessage : pausedMessage
  }

  func endTransfer() {
    transferSessionID = UUID()
    activeTransferSHA256 = nil
    transferStopAction = .pause
    canCancelDownload = false
    transferProgress = nil
  }

  func previewSystemCandidates() {
    let task = Process()
    task.executableURL = DeploymentService.inputMethodURL().appendingPathComponent("Contents/MacOS/QingType")
    task.arguments = ["--preview-system"]
    do { try task.run() }
    catch { failed = true; message = error.localizedDescription }
  }

  func showFolder() {
    do {
      try FileManager.default.createDirectory(at: QingTypePaths.userDirectory, withIntermediateDirectories: true)
      NSWorkspace.shared.open(QingTypePaths.userDirectory)
    } catch { failed = true; message = error.localizedDescription }
  }

}

struct SettingsView: View {
  @ObservedObject var model: SettingsModel

  var body: some View {
    HStack(spacing: 0) {
      SettingsSidebar(selection: $model.section)
      Divider()
      VStack(spacing: 0) {
        GeometryReader { viewport in
          let compact = viewport.size.height < 575
          ScrollView {
            VStack(alignment: .leading, spacing: compact ? 13 : 19) {
              if model.section != .welcome {
                Text(model.section.rawValue).font(.system(size: 23, weight: .bold)).accessibilityAddTraits(.isHeader)
              }
              if model.section.requiresInput && !model.inputReady {
                GroupBox {
                  SettingsRow(title: "需要先启用清言", note: "在“开始使用”中安装或启用输入法，再回来调整设置。") {
                    Button("开始使用") { model.section = .welcome }
                  }
                }
              } else {
                page.disabled(model.section.requiresInput && (model.busy || model.loadFailed))
              }
            }
            .padding(.horizontal, 26).padding(.vertical, compact ? 14 : 26)
            .frame(maxWidth: 794, alignment: .leading)
            .frame(maxWidth: .infinity)
          }
          .id(model.section)
        }
        Divider()
        SettingsFooter(model: model)
      }
      .background(.primary.opacity(0.025))
      .background(Color(nsColor: .windowBackgroundColor))
    }
    .groupBoxStyle(SettingsBoxStyle())
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      model.refreshRuntimeModelStatus()
      model.refreshUninstallState()
    }
    .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String))
      .merge(with: DistributedNotificationCenter.default().publisher(for: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)))
      .receive(on: RunLoop.main)) { _ in
      model.refreshUninstallState()
    }
    .onChange(of: model.section) { _, section in
      if section == .models || section == .welcome {
        model.refreshRuntimeModelStatus()
        model.refreshModelFileStates()
      }
    }
  }

  @ViewBuilder private var page: some View {
    switch model.section {
    case .welcome: WelcomePage(model: model)
    case .input: InputPage(model: model)
    case .appearance: AppearancePage(model: model)
    case .fuzzy: FuzzyPinyinSection(settings: $model.settings.fuzzyPinyin)
    case .personal: PersonalDictionaryPage(model: model)
    case .phrases: phrasesPage
    case .dictionaries: dictionariesPage
    case .learning: LearningPage(model: model)
    case .ice: RimeIceSection(model: model)
    case .models: modelsPage
    case .maintenance: MaintenancePage(model: model)
    case .about: aboutPage
    }
  }
  private var dictionariesPage: some View {
    VStack(alignment: .leading, spacing: 18) {
      GroupBox("基础词库") {
        Label("明月拼音 · 内置", systemImage: "checkmark.circle.fill")
          .frame(maxWidth: .infinity, alignment: .leading).padding(10)
      }
      GroupBox("我的词库") {
        VStack(alignment: .leading, spacing: 14) {
          if model.settings.dictionaries.isEmpty {
            Text("导入 .dict.yaml 格式的 Rime 词库，可包含同一文件夹内的依赖词库。")
              .foregroundStyle(.secondary)
          }
          ForEach($model.settings.dictionaries) { $dictionary in
            Toggle(isOn: $dictionary.enabled) {
              VStack(alignment: .leading, spacing: 4) {
                Text(dictionary.name)
                Text("\(dictionary.wordCount) 条 · \(dictionary.tables.count) 个词库文件")
                  .font(.caption).foregroundStyle(.secondary)
              }
            }
          }
          Button("导入词库…", systemImage: "plus") { model.chooseImport(model: false) }
            .disabled(model.busy)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
      }
      Text("勾选需要启用的词库，再点“保存并应用”。导入的词条会与基础词库一起参与全拼和双拼输入。")
        .font(.callout).foregroundStyle(.secondary)
      deploymentStatus
    }
  }

  private var modelsPage: some View {
    VStack(alignment: .leading, spacing: 18) {
      GroupBox("本地模型") {
        VStack(alignment: .leading, spacing: 14) {
          HStack {
            Text("当前选择").fontWeight(.medium)
            Spacer()
            SettingsBadge(status: model.modelStatus)
          }
          Picker("当前模型", selection: Binding(
            get: { model.settings.activeModelID ?? "" },
            set: { model.settings.activeModelID = $0.isEmpty ? nil : $0 })) {
              Text("不使用模型").tag("")
              ForEach(model.settings.models) { asset in Text(asset.name).tag(asset.id) }
            }.labelsHidden()
          if let asset = model.settings.activeModel {
            Text("\(ByteCountFormatter.string(fromByteCount: asset.byteCount, countStyle: .file)) · \(asset.variant == "hant" ? "繁体中文" : asset.variant == "hans" ? "简体中文" : "自定义模型")")
              .font(.callout).foregroundStyle(.secondary)
            if let state = model.modelFileStates[asset.id], state != .present {
              Label("模型文件缺失或已损坏，请重新导入或检查模型更新。", systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(.orange)
            }
          }
          Divider()
          HStack(spacing: 10) {
            Button("导入 .gram 文件…", systemImage: "square.and.arrow.down") { model.chooseImport(model: true) }
            if FileManager.default.fileExists(atPath: model.existingWanxiang.path) {
              Button("从现有 Rime 导入万象") { model.importFiles([model.existingWanxiang], model: true) }
            }
          }
          Text("模型的简繁体应与输入方案一致。更换后请保存并应用。").font(.callout).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
      }
      WanxiangCard(model: model)
      deploymentStatus
    }
  }

  private var deploymentStatus: some View {
    GroupBox("上次部署") {
      VStack(alignment: .leading, spacing: 10) {
        if let warning = model.runtimeModelWarning {
          Label("最近一次输入服务启动：\(warning)", systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(Color.orange)
        }
        if let report = model.deployment, model.deploymentIsCurrent {
          Label(report.message, systemImage: report.success ? "checkmark.circle.fill" : "exclamationmark.circle")
            .foregroundStyle(report.success ? Color.secondary : Color.orange)
          Text(report.completedAt.formatted(date: .abbreviated, time: .shortened))
            .font(.caption).foregroundStyle(.secondary)
          Button("查看部署日志") { NSWorkspace.shared.open(URL(fileURLWithPath: report.logDirectory)) }
        } else {
          Text("保存并应用后，这里会显示实际的词库编译和模型加载结果。")
            .font(.callout).foregroundStyle(.secondary)
        }
      }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
    }
    .task(id: model.deployment?.settingsHash) { await model.observeDeploymentFile() }
  }

  private var phrasesPage: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("编码使用小写英文字母，例如输入“jj”得到“继续加油”。")
        .font(.callout).foregroundStyle(.secondary)
      if model.settings.phrases.isEmpty {
        SettingsEmptyState(item: .phrases, title: "添加第一条快捷短语", note: "常用句、地址和专业术语都可以放在这里。") {
          Button("添加短语", systemImage: "plus", action: addPhrase).buttonStyle(.borderedProminent)
        }
      }
      ForEach($model.settings.phrases) { $phrase in
        HStack(alignment: .top) {
          TextField("编码", text: $phrase.code).frame(width: 90)
            .accessibilityLabel("短语编码")
          TextField("短语内容", text: $phrase.text).accessibilityLabel("短语内容")
          Button {
            model.settings.phrases.removeAll { $0.id == phrase.id }
          } label: { Image(systemName: "minus.circle") }
            .buttonStyle(.borderless).help("删除短语").accessibilityLabel("删除短语")
        }.textFieldStyle(.roundedBorder)
      }
      if !model.settings.phrases.isEmpty {
        Button("添加短语", systemImage: "plus", action: addPhrase)
      }
    }
  }

  private func addPhrase() {
    model.settings.phrases.append(QuickPhrase(code: "", text: ""))
  }

  private var aboutPage: some View {
    VStack(alignment: .leading, spacing: 20) {
      HStack(spacing: 16) {
        QingTypeMark(size: 54)
        VStack(alignment: .leading, spacing: 6) {
          Text("清言输入法").font(.title2.bold())
          Text("QingType · \(QingTypeAppVersion.current?.display ?? "版本未知")").foregroundStyle(.secondary)
        }
      }.frame(maxWidth: .infinity, alignment: .leading).padding(22)
        .background { QingTypeLandscape() }
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
      GroupBox("安装信息") {
        VStack(spacing: 7) {
          SettingsRow(title: "输入服务", note: model.installedVersion.map { "已安装 " + $0 } ?? "未检测到可用的输入服务") {
            Button("打开键盘设置", action: model.openKeyboardSettings)
          }
          Divider()
          SettingsLink(model: model, item: .maintenance, note: "检查应用更新、导出诊断或反馈问题")
        }
      }
      GroupBox("配置与词库") {
        VStack(alignment: .leading, spacing: 10) {
          Text("配置保存在 ~/Library/QingType。更改前会备份旧设置，快捷短语与用户词频保留在本机。")
            .font(.callout).foregroundStyle(.secondary)
          Button("打开配置文件夹", action: model.showFolder)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
      }
      Text("致谢 Rime、鼠须管及小鹤双拼方案的贡献者。项目沿用 GPL-3.0 许可；组件来源见项目内 THIRD_PARTY.md。")
        .font(.caption).foregroundStyle(.secondary)
    }
  }
}

private struct SettingsFooter: View {
  @ObservedObject var model: SettingsModel
  @State private var confirmRevert = false
  @State private var confirmCancelAndClear = false

  private var cachedBytesForPrompt: Int64 {
    max(model.transferProgress?.received ?? 0, model.lastTransferReceived)
  }

  private func requestCancelAndClear() {
    if cachedBytesForPrompt > 0 {
      confirmCancelAndClear = true
    } else {
      model.cancelAndClearDownload()
    }
  }

  var body: some View {
    VStack(spacing: 9) {
      if model.canCancelDownload {
        if model.checkingComponentUpdate {
          HStack(spacing: 10) {
            Spacer()
            Button("取消检查") { model.pauseDownload() }
              .controlSize(.small)
          }
        } else if let progress = model.transferProgress {
          VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
              ProgressView(value: progress.fraction, total: 1)
                .progressViewStyle(.linear)
                .frame(maxWidth: .infinity)
              Text("\(Int((progress.fraction * 100).rounded(.down)))%")
                .font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(.secondary)
                .frame(minWidth: 34, alignment: .trailing)
              Button("暂停下载") { model.pauseDownload() }
                .controlSize(.small)
                .help("暂停下载并保留当前进度，下次可继续下载")
              Button("取消并清除", action: requestCancelAndClear)
                .controlSize(.small)
                .help("取消下载并清除已下载的临时缓存")
            }
            HStack(spacing: 8) {
              Text(progress.sizeSummary)
              Spacer(minLength: 8)
              Text(progress.transferSummary)
            }
            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            .lineLimit(1)
          }
        } else {
          HStack(spacing: 8) {
            ProgressView()
              .progressViewStyle(.linear)
              .frame(maxWidth: .infinity)
            Button("暂停下载") { model.pauseDownload() }
              .controlSize(.small)
              .help("暂停下载并保留当前进度，下次可继续下载")
            Button("取消并清除", action: requestCancelAndClear)
              .controlSize(.small)
              .help("取消下载并清除已下载的临时缓存")
          }
        }
      }
      HStack(spacing: 12) {
        if model.busy {
          ProgressView().controlSize(.small)
          Text(model.message ?? "正在处理…")
        } else if model.failed, let message = model.message {
          Label(message, systemImage: "exclamationmark.circle.fill").foregroundStyle(Color.red).textSelection(.enabled)
        } else if model.isDirty {
          Label("有未保存的更改", systemImage: "pencil.circle.fill")
        } else if let message = model.message {
          Label(message, systemImage: "info.circle").textSelection(.enabled)
        } else {
          Label("输入与学习数据保存在本机", systemImage: "lock")
        }
        Spacer(minLength: 0)
        if model.isDirty {
          Button("撤销更改") { confirmRevert = true }
            .disabled(model.loadFailed || model.busy)
        }
        Button("保存并应用", action: model.save)
          .buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: .command)
          .disabled(model.loadFailed || model.busy || !model.inputReady)
          .help("保存设置并重新部署输入法 (⌘S)")
      }.font(.callout).controlSize(.regular)
    }
    .padding(.horizontal, 22).padding(.vertical, 13)
    .background(.bar)
    .onChange(of: model.canCancelDownload) { _, active in
      if !active { confirmCancelAndClear = false }
    }
    .alert("取消下载并清除缓存？", isPresented: $confirmCancelAndClear) {
      Button("继续下载", role: .cancel) {}
      Button("暂停下载（保留进度）") {
        guard model.canCancelDownload, !model.checkingComponentUpdate else { return }
        model.pauseDownload()
      }
      Button("取消并清除缓存", role: .destructive) {
        guard model.canCancelDownload, !model.checkingComponentUpdate else { return }
        model.cancelAndClearDownload()
      }
    } message: {
      Text("将停止当前下载并删除已缓存的 \(QingTypeTransferProgress.formatBytes(cachedBytesForPrompt)) 临时文件，下次需要重新下载。")
    }
    .alert("撤销所有未保存的更改？", isPresented: $confirmRevert) {
      Button("取消", role: .cancel) {}
      Button("撤销更改", role: .destructive) {
        model.settings = model.saved
        model.failed = false
        model.message = nil
        model.refreshModelFileStates()
      }
    } message: {
      Text("所有页面将恢复到上次保存的设置，未保存的词条和短语也会丢失。")
    }
  }
}

import AppKit
import SwiftUI

extension SettingsModel {
  func refreshInstallation() {
    refreshRuntimeModelStatus()
    installationStatus = InstallationService.status()
    installedVersion = installationStatus?.installedVersion
    refreshUninstallState()
    refreshModelFileStates()
    // The full signature check runs off the main thread; a broken install then
    // switches the button to "修复安装" instead of "已安装".
    Task.detached {
      let full = InstallationService.status(verifyingSignature: true)
      await MainActor.run {
        self.installationStatus = full
        self.installedVersion = full.installedVersion
      }
    }
  }

  var installAction: QingTypeInstallAction {
    guard let status = installationStatus else { return .install }
    return QingTypeInstallationCheck.action(for: status)
  }

  var installTitle: String {
    switch installAction {
    case .install: return "安装并启用清言"
    case .update: return "更新输入法"
    case .repair: return "修复安装"
    case .deployOnly: return inputEnabled ? "已安装" : "启用清言"
    case .blockedNewer: return "已安装较新版本"
    case .reinstall: return "重新安装"
    }
  }

  func installInputMethod() {
    guard !busy, !loadFailed else { return }
    guard !isDirty else { failed = true; message = "请先保存当前更改，再安装或修复输入法。"; return }
    busy = true; failed = false
    message = installAction == .deployOnly ? "正在重新部署基础中文输入…" : "正在安装清言并准备基础中文输入…"
    Task {
      defer { busy = false; refreshInstallation() }
      do {
        deployment = try await InstallationService.install(mode: .automatic)
        try reloadSettings()
        inputEnabled = (try? await InstallationService.inputAvailable()) ?? false
        message = inputEnabled ? "清言已安装并启用，可以从系统输入菜单选择清言开始输入。" : "清言已安装。请打开键盘设置添加清言，再开始输入。"
      } catch { failed = true; message = error.localizedDescription }
    }
  }

  func reinstallInputMethod() {
    guard !busy, !loadFailed else { return }
    guard !isDirty else { failed = true; message = "请先保存当前更改，再重新安装输入法。"; return }
    busy = true; failed = false; message = "正在重新安装清言输入法…"
    Task {
      defer { busy = false; refreshInstallation() }
      do {
        deployment = try await InstallationService.install(mode: .reinstall)
        try reloadSettings()
        inputEnabled = (try? await InstallationService.inputAvailable()) ?? false
        message = inputEnabled ? "清言输入法已重新安装并启用。" : "清言已重新安装。请打开键盘设置添加清言，再开始输入。"
      } catch { failed = true; message = error.localizedDescription }
    }
  }

  func checkWanxiangUpdate() {
    guard !busy, !loadFailed, inputReady else { return }
    guard !isDirty else { failed = true; message = "请先保存当前更改，再安装万象模型。"; return }
    let baseline = savedSnapshot
    let original = baseline.settings
    busy = true; failed = false; canCancelDownload = true
    checkingComponentUpdate = true
    transferProgress = nil; message = "正在检查万象模型更新…"
    componentTask = Task {
      defer { busy = false; checkingComponentUpdate = false; endTransfer(); componentTask = nil }
      var downloaded: QingTypeDownloadedAsset?
      defer { if let downloaded { try? FileManager.default.removeItem(at: downloaded.directory) } }
      do {
        let update = try await QingTypeWanxiang.checkUpdate(schema: original.schema, models: original.models, directory: QingTypePaths.userDirectory)
        try Task.checkCancellation()
        guard try QingTypeSettings.load() == original else { throw SettingsError.invalid("设置已被其他程序修改，请重开清言后重试。") }
        if update.installed != nil {
          message = "已安装的万象模型已是官方最新版本，无需下载。"
          return
        }
        let sha256 = try? update.asset.validate(repository: QingTypeWanxiang.repository, limit: QingTypeWanxiang.downloadLimit)
        let transferID = beginTransfer(totalBytes: update.asset.size, sha256: sha256, message: "正在下载万象模型…")
        downloaded = try await QingTypeWanxiang.download(update) { [self] progress in
          Task { @MainActor in self.updateTransferProgress(progress, sessionID: transferID, message: "正在下载万象模型…") }
        }
        try Task.checkCancellation()
        endTransfer(); message = "正在校验模型并启用…"
        guard try QingTypeSettings.load() == original else { throw SettingsError.invalid("设置已被其他程序修改，请重开清言后重试。") }
        let file = downloaded!.file
        let expectedSHA256 = downloaded!.sha256
        var model = try await Task.detached { try QingTypeContent.importGrammar(from: file, into: QingTypePaths.userDirectory, expectedSHA256: expectedSHA256) }.value
        model.source = downloaded!.repository; model.release = downloaded!.release
        var updated = original
        // An official update supersedes the previous official model for the same
        // variant. Remove that record (and later its file) so repeated updates do
        // not stack up several entries with the same display name.
        let superseded = QingTypeModelAssets.supersededOfficialModels(
          in: original.models, replacing: model, repository: QingTypeWanxiang.repository)
        updated.models.removeAll { asset in superseded.contains { $0.id == asset.id } }
        updated.models.removeAll { $0.id == model.id }
        updated.models.append(model)
        updated.activeModelID = model.id
        let result = try await DeploymentService.apply(updated, replacing: baseline)
        settings = updated; savedSnapshot = result.snapshot; deployment = result.report
        refreshModelFileStates()
        for old in superseded where !updated.models.contains(where: { $0.id == old.id }) {
          try? FileManager.default.removeItem(at: QingTypePaths.userDirectory.appendingPathComponent(old.language + ".gram"))
        }
        message = superseded.isEmpty ? "万象模型已启用，之后输入可离线使用。"
          : "万象模型已启用，并移除了 \(superseded.count) 个旧官方版本。"
      } catch {
        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
          handleCancelledTransfer(checkMessage: "已取消模型更新检查。")
        }
        else { failed = true; message = error.localizedDescription }
      }
    }
  }

  func selectInstalledIce() {
    guard !busy, settings.rimeIce != nil else { return }
    settings.schema = "rime_ice"; save()
  }
  func selectQingType() {
    guard !busy, inputReady else { return }
    Task {
      do {
        _ = try await InstallationService.command(["--select-input-source"])
        inputSelected = try await InstallationService.state().selected
        message = inputSelected ? "已选择清言，可以开始输入。" : "请从系统输入菜单选择清言。"
        failed = false
      } catch { failed = true; message = error.localizedDescription }
    }
  }
  func openKeyboardSettings() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!) }
}

extension SettingsModel {
  var savedScheme: String {
    switch saved.schema {
    case "luna_pinyin": return "全拼 · 繁体中文"
    case "qingtype_double_pinyin": return "小鹤双拼 · 简体中文"
    case "rime_ice": return "雾凇拼音 · 简体中文"
    default: return "全拼 · 简体中文"
    }
  }

  var modelStatus: SettingsStatus {
    if settings.activeModelID != saved.activeModelID {
      let state = settings.activeModel.flatMap { modelFileStates[$0.id] }
      let warning = runtimeModelWarning != nil || state == .missing || state == .invalid
      return SettingsStatus(title: "待应用", tone: warning ? .warning : .pending)
    }
    if runtimeModelWarning != nil { return SettingsStatus(title: "启动异常", tone: .warning) }
    guard let model = settings.activeModel else {
      return SettingsStatus(title: settings.models.isEmpty ? "未安装" : "未选用")
    }
    switch modelFileStates[model.id] {
    case .missing: return SettingsStatus(title: "文件缺失", tone: .warning)
    case .invalid: return SettingsStatus(title: "校验失败", tone: .warning)
    case .present: return SettingsStatus(title: "已选用", tone: .active)
    case nil: return SettingsStatus(title: "校验中", tone: .pending)
    }
  }

  var iceStatus: SettingsStatus {
    if (settings.schema == "rime_ice") != (saved.schema == "rime_ice") {
      return SettingsStatus(title: "待应用", tone: .pending)
    }
    if saved.schema == "rime_ice" { return SettingsStatus(title: "已选用", tone: .active) }
    return SettingsStatus(title: settings.rimeIce == nil ? "未安装" : "已安装")
  }
}

struct WelcomePage: View {
  @ObservedObject var model: SettingsModel
  @State private var confirmReinstall = false

  private var heading: String {
    if model.installAction == .repair { return "需要修复清言" }
    if model.installAction == .update { return "有可用的输入法更新" }
    if model.inputReady { return model.inputSelected ? "正在使用清言" : "清言已就绪" }
    return model.installedVersion == nil ? "欢迎使用清言" : "启用清言输入法"
  }

  private var banner: some View {
    VStack(alignment: .leading, spacing: 9) {
      Text(heading).font(.system(size: 24, weight: .bold))
      if model.inputReady {
        Button { model.section = .input } label: {
          HStack(spacing: 6) {
            Text(model.savedScheme)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
          }
        }.buttonStyle(.plain).foregroundStyle(.secondary).help("查看输入方案")
      } else {
        Text("内置全拼和小鹤双拼，离线即可输入。").foregroundStyle(.secondary)
      }
      HStack(spacing: 10) {
        if model.installAction == .reinstall {
          Button("重新安装…") { confirmReinstall = true }
        } else if model.installAction != .blockedNewer && !model.inputReady {
          Button(model.installTitle, action: model.installInputMethod).buttonStyle(.borderedProminent)
            .disabled(model.loadFailed || model.isDirty)
        }
        if model.inputReady && !model.inputSelected {
          Button("切换到清言", action: model.selectQingType).buttonStyle(.borderedProminent)
        }
        if model.inputReady && model.inputSelected {
          Button("调整输入方案") { model.section = .input }.buttonStyle(.borderedProminent)
        }
        if model.installAction == .deployOnly && model.inputEnabled {
          Menu("管理") {
            Button("打开键盘设置", action: model.openKeyboardSettings)
            Button("重新安装…") { confirmReinstall = true }.disabled(model.loadFailed || model.isDirty)
          }.fixedSize()
        } else {
          Button("打开键盘设置", action: model.openKeyboardSettings)
        }
      }.disabled(model.busy).padding(.top, 7)
    }
    .padding(23).frame(maxWidth: .infinity, minHeight: 146, alignment: .leading)
    .background { QingTypeLandscape() }
    .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      banner
      if model.installAction == .reinstall {
        Text("已安装的输入法与安装包版本号相同，内容不同。确认需要替换时再重新安装。")
          .font(.callout).foregroundStyle(.secondary)
      } else if model.installAction == .blockedNewer {
        Text("已安装的输入法 \(model.installedVersion ?? "") 比这个安装包更新。").foregroundStyle(.secondary)
      }
      if model.inputReady {
        PracticeField(model: model)
      } else {
        GroupBox("启用输入法") {
          VStack(alignment: .leading, spacing: 8) {
            Text("安装完成后，从菜单栏的输入法菜单中选择“清言”。")
            Text("如果没有找到清言，请打开“键盘设置”，在“文本输入”中点“编辑”，添加清言后再选择。")
              .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }.padding(8)
        }
      }
      GroupBox {
        VStack(spacing: 4) {
          SettingsLink(model: model, item: .ice, note: "扩展词库、中英混输与拼写纠错",
                       status: model.iceStatus)
          Divider().padding(.leading, 52)
          SettingsLink(model: model, item: .models, note: model.settings.activeModel?.name ?? "万象等本地模型，优化整句候选排序",
                       status: model.modelStatus)
        }
      } label: {
        HStack {
          Text("增强组件")
          Spacer()
          Text(model.inputReady ? "按需下载，安装后可离线使用" : "启用清言后可按需下载")
            .font(.caption).foregroundStyle(.secondary)
        }
      }.disabled(!model.inputReady)
    }
    .alert("重新安装清言输入法？", isPresented: $confirmReinstall) {
      Button("取消", role: .cancel) {}
      Button("重新安装") { model.reinstallInputMethod() }
    } message: {
      Text("会中断当前输入，重新复制程序并重新部署。个人词库、学习记录和设置保留。")
    }
  }
}

struct WanxiangCard: View {
  @ObservedObject var model: SettingsModel
  var body: some View {
    GroupBox("万象语言模型") {
      VStack(alignment: .leading, spacing: 12) {
        Text("按当前方案选择简体或繁体模型，下载约 400 MB。下载后自动校验并启用，日常输入可离线使用。")
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 14) {
          Button(model.settings.models.isEmpty ? "下载并启用万象" : "检查并更新万象", action: model.checkWanxiangUpdate)
            .disabled(model.busy || !model.inputReady || model.loadFailed || model.isDirty)
          Link("模型来源与许可", destination: URL(string: "https://github.com/amzxyz/rime-wanxiang-data")!)
          Link("万象项目", destination: URL(string: "https://github.com/amzxyz/RIME-LMDG")!)
        }
        if model.isDirty { Text("请先保存更改，再下载或更新模型。").font(.caption).foregroundStyle(.secondary) }
      }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
  case welcome = "开始使用", input = "输入方案", appearance = "候选外观", fuzzy = "模糊拼音"
  case personal = "个人词库", phrases = "快捷短语", dictionaries = "导入词库", learning = "自动学习"
  case ice = "雾凇拼音", models = "语言模型", maintenance = "维护与更新", about = "关于清言"

  var id: String { rawValue }
  var requiresInput: Bool { self != .welcome && self != .maintenance && self != .about }

  enum Category: String, CaseIterable {
    case home = "", typing = "输入习惯", words = "词库与学习", components = "增强组件", app = "应用管理"
  }

  var category: Category {
    switch self {
    case .welcome: return .home
    case .input, .appearance, .fuzzy: return .typing
    case .personal, .phrases, .dictionaries, .learning: return .words
    case .ice, .models: return .components
    case .maintenance, .about: return .app
    }
  }

  var icon: String {
    switch self {
    case .welcome: return "house"
    case .input: return "keyboard"
    case .appearance: return "textformat.size"
    case .fuzzy: return "waveform"
    case .personal: return "book.closed"
    case .phrases: return "text.bubble"
    case .dictionaries: return "books.vertical"
    case .learning: return "arrow.triangle.2.circlepath"
    case .ice: return "snowflake"
    case .models: return "brain"
    case .maintenance: return "gearshape"
    case .about: return "info.circle"
    }
  }

  var tint: Color {
    switch self {
    case .welcome, .input: return .blue
    case .appearance: return .indigo
    case .fuzzy, .models: return .purple
    case .personal, .learning: return .teal
    case .phrases: return .green
    case .dictionaries: return .orange
    case .ice: return .cyan
    case .maintenance, .about: return .gray
    }
  }

  private var keywords: String {
    switch self {
    case .welcome: return "主页 概览 安装 重新安装 启用 键盘设置 输入法 输入源 试打"
    case .input: return "拼音方案 简体 繁体 全拼 小鹤双拼 中英文 切换 Shift 按键 快捷键 试打 翻页"
    case .appearance: return "字体 字号 大小 候选窗 候选数 每页 数量 横排 竖排 布局 原生 预览 行内拼音"
    case .fuzzy: return "模糊音 声母 韵母 平翘舌 前后鼻音 " + FuzzyPinyinRule.allCases.map(\.example).joined(separator: " ")
    case .personal: return "词条 拼音 词频 批量 导入 导出 CSV TSV TXT"
    case .phrases: return "编码 自定义 常用语 缩写"
    case .dictionaries: return "词典 专业词 扩展词库 dict.yaml"
    case .learning: return "备份 恢复 记录 记忆 排序 清除 重置 隐私"
    case .ice: return "雾凇 雾松 rime_ice rime ice 方案 下载 安装 更新 备份 纠错 混输"
    case .models: return "万象 wanxiang gram 下载 导入 更新 排序 部署 日志"
    case .maintenance: return "版本 升级 卸载 移除 删除 数据 诊断 问题反馈"
    case .about: return "版本 配置目录 配置文件夹 协议 许可 开源 Rime QingType"
    }
  }

  static func matches(_ query: String) -> [Self] {
    let words = query.split(whereSeparator: \.isWhitespace)
    let results = allCases.filter { item in
      let searchable = "\(item.rawValue) \(item.category.rawValue) \(item.keywords)"
      return words.allSatisfy { searchable.localizedCaseInsensitiveContains(String($0)) }
    }
    // A title match should win over a keyword on another page (e.g. “更新”).
    let titles = results.filter { item in
      words.allSatisfy { item.rawValue.localizedCaseInsensitiveContains(String($0)) }
    }
    return titles + results.filter { !titles.contains($0) }
  }
}

struct SettingsSearch {
  var query = "" {
    didSet {
      guard query != oldValue else { return }
      index = 0
      results = SettingsSection.matches(query)
    }
  }
  private var index = 0
  var isFiltering: Bool { query.contains { !$0.isWhitespace } }
  private(set) var results = SettingsSection.allCases
  var target: SettingsSection? {
    guard isFiltering else { return nil }
    return results.indices.contains(index) ? results[index] : nil
  }

  mutating func move(by offset: Int) {
    guard isFiltering else { return }
    index = max(0, min(index + offset, results.count - 1))
  }
}

struct QingTypeMark: View {
  let size: CGFloat
  var body: some View {
    Text("清").font(.system(size: size * 0.64, weight: .medium)).foregroundStyle(.white)
      .frame(width: size, height: size)
      .background(LinearGradient(colors: [Color(red: 0.22, green: 0.61, blue: 0.88),
                                         Color(red: 0.10, green: 0.36, blue: 0.65)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing),
                  in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
      .accessibilityHidden(true)
  }
}

struct SectionIcon: View {
  let item: SettingsSection
  var size: CGFloat = 22
  var body: some View {
    Image(systemName: item.icon)
      .font(.system(size: size * 0.55, weight: .medium))
      .foregroundStyle(.white)
      .frame(width: size, height: size)
      .background(item.tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
      .accessibilityHidden(true)
  }
}

struct SettingsSidebar: View {
  @Binding var selection: SettingsSection
  @State private var search = SettingsSearch()
  @FocusState private var searching: Bool

  private func open(_ item: SettingsSection) {
    selection = item
    search.query = ""
    searching = false
  }

  var body: some View {
    GeometryReader { geometry in
      sidebar(compact: geometry.size.height < 640)
    }
    .frame(width: 200)
    .background(.regularMaterial)
  }

  private func sidebar(compact: Bool) -> some View {
    let results = search.results
    let target = search.target
    return VStack(spacing: 0) {
      HStack(spacing: 10) {
        QingTypeMark(size: 36)
        VStack(alignment: .leading, spacing: 1) {
          Text("清言").font(.system(size: 17, weight: .semibold))
          Text("QingType").font(.system(size: 11, design: .rounded)).foregroundStyle(.secondary)
        }
        Spacer()
      }.padding(.horizontal, 19).padding(.vertical, compact ? 9 : 15)
      HStack(spacing: 6) {
        Button { searching = true } label: {
          Image(systemName: "magnifyingglass")
        }.buttonStyle(.plain).foregroundStyle(.secondary)
          .keyboardShortcut("f", modifiers: .command).accessibilityLabel("搜索设置")
        TextField("搜索设置", text: $search.query)
          .textFieldStyle(.plain).focused($searching)
          .onKeyPress(keys: [.upArrow, .downArrow]) { key in
            guard search.target != nil, key.modifiers.intersection([.command, .option, .shift, .control]).isEmpty,
                  (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return .ignored }
            search.move(by: key.key == .upArrow ? -1 : 1)
            return .handled
          }
          .onSubmit { if let target = search.target { open(target) } }
          .onExitCommand { search.query = ""; searching = false }
        if search.query.isEmpty {
          Text("⌘F").font(.caption.monospaced()).foregroundStyle(.secondary)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(.quinary, in: RoundedRectangle(cornerRadius: 4)).accessibilityHidden(true)
        } else {
          Button { search.query = ""; searching = true } label: { Image(systemName: "xmark.circle.fill") }
            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空搜索")
        }
      }
      .padding(.horizontal, 8).frame(height: 30)
      .background(Color(nsColor: .controlBackgroundColor).opacity(0.8), in: RoundedRectangle(cornerRadius: 8))
      .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(searching ? Color.accentColor : .primary.opacity(0.12), lineWidth: searching ? 2 : 1))
      .padding(.horizontal, 13).padding(.bottom, 10)
      ScrollViewReader { proxy in
        ScrollView {
          VStack(alignment: .leading, spacing: compact ? 1 : 2) {
            if search.isFiltering {
              if results.isEmpty {
                VStack(spacing: 8) {
                  Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(.secondary)
                  Text("没有找到相关设置").font(.callout.weight(.medium))
                  Button("清空搜索") { search.query = ""; searching = true }.buttonStyle(.link)
                }.frame(maxWidth: .infinity).padding(.top, 24)
              } else {
                HStack {
                  Text("搜索结果 · \(results.count)")
                  Spacer()
                  Text("↑ ↓ 选择").accessibilityHidden(true)
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 6)
                ForEach(results) { item in row(item, compact: compact, target: target == item) }
              }
            } else {
              ForEach(SettingsSection.Category.allCases, id: \.self) { category in
                if category != .home {
                  Text(category.rawValue).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.leading, 10).padding(.top, compact ? 6 : 10).padding(.bottom, 3)
                }
                ForEach(results.filter { $0.category == category }) { item in
                  row(item, compact: compact, target: false)
                }
              }
            }
          }.padding(.horizontal, 10).padding(.bottom, compact ? 7 : 14)
        }
        .onChange(of: selection) { _, _ in search.query = "" }
        .onChange(of: search.target ?? selection) { _, item in proxy.scrollTo(item) }
        .onChange(of: search.isFiltering) { _, filtering in
          if !filtering { proxy.scrollTo(selection) }
        }
      }
    }
  }

  private func row(_ item: SettingsSection, compact: Bool, target: Bool) -> some View {
    let selected = search.isFiltering ? target : selection == item
    return Button { open(item) } label: {
      HStack(spacing: 10) {
        Image(systemName: item.icon)
          .font(.system(size: 14, weight: .medium)).frame(width: 20)
          .foregroundStyle(selected ? Color.accentColor : .secondary).accessibilityHidden(true)
        Text(item.rawValue).fontWeight(selected ? .semibold : .regular)
        Spacer(minLength: 0)
        if target { Image(systemName: "return").font(.caption).accessibilityHidden(true) }
      }.padding(.horizontal, 9).frame(height: compact ? 28 : 32).contentShape(Rectangle())
    }
    .buttonStyle(SidebarRowStyle(selected: selected))
    .accessibilityAddTraits(selected ? .isSelected : [])
    .id(item)
  }
}

private struct SidebarRowStyle: ButtonStyle {
  let selected: Bool
  @State private var hovering = false
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(Color.primary)
      .background(selected ? Color.accentColor.opacity(0.15) : Color.primary.opacity(configuration.isPressed ? 0.1 : hovering ? 0.055 : 0),
                  in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      .onHover { hovering = $0 }
  }
}

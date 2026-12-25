import SwiftUI

struct InputPage: View {
  @ObservedObject var model: SettingsModel

  var body: some View {
    GroupBox("拼音与语言") {
      VStack(spacing: 6) {
        SettingsRow(title: "输入方案") {
          Picker("输入方案", selection: $model.settings.schema) {
            Text("全拼 · 简体中文").tag("luna_pinyin_simp")
            Text("全拼 · 繁体中文").tag("luna_pinyin")
            Text("小鹤双拼 · 简体中文").tag("qingtype_double_pinyin")
            if model.settings.rimeIce != nil { Text("雾凇拼音 · 简体中文").tag("rime_ice") }
          }.labelsHidden().frame(width: 210)
        }
        Divider()
        SettingsRow(title: "按 Shift 切换中英文") {
          Toggle("按 Shift 切换中英文", isOn: $model.settings.useShift).toggleStyle(.switch).labelsHidden()
        }
        Divider()
        SettingsLink(model: model, item: .fuzzy, note: "设置容易混淆的声母和韵母",
                     status: fuzzyStatus)
      }
    }
    PracticeField(model: model)
    GroupBox("常用按键") {
      HStack {
        shortcut("空格", "确认候选")
        Spacer()
        shortcut("1 – 9", "选择可见词")
        Spacer()
        shortcut("−  /  =", "翻页")
      }.padding(9)
    }
  }

  private var fuzzyStatus: SettingsStatus {
    let fuzzy = model.settings.fuzzyPinyin
    guard fuzzy.enabled else { return SettingsStatus(title: "关闭") }
    if fuzzy.rules.isEmpty { return SettingsStatus(title: "未选规则", tone: .warning) }
    return SettingsStatus(title: "已选 \(fuzzy.rules.count) 组", tone: .active)
  }

  private func shortcut(_ key: String, _ action: String) -> some View {
    HStack(spacing: 8) {
      Text(key).font(.system(size: 12, weight: .medium, design: .rounded))
        .padding(.horizontal, 9).frame(height: 24)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary, lineWidth: 1))
      Text(action).font(.callout).foregroundStyle(.secondary)
    }
  }
}

struct AppearancePage: View {
  @ObservedObject var model: SettingsModel

  var body: some View {
    GroupBox {
      VStack(spacing: 6) {
        SettingsRow(title: "候选窗样式") {
          Picker("候选窗样式", selection: $model.settings.useSystemCandidates) {
            Text("原生样式").tag(true)
            Text("经典样式").tag(false)
          }.pickerStyle(.segmented).labelsHidden().frame(width: 184)
        }
        Divider()
        SettingsRow(title: "排列方向") {
          Picker("排列方向", selection: $model.settings.layout) {
            Text("横排").tag("linear")
            Text("竖排").tag("stacked")
          }.pickerStyle(.segmented).labelsHidden().frame(width: 184)
        }
        Divider()
        SettingsRow(title: "候选字号") {
          Stepper("\(model.settings.fontSize) 磅", value: $model.settings.fontSize, in: 12...32)
            .monospacedDigit().accessibilityLabel("候选字号")
        }
        Divider()
        SettingsRow(title: "每页候选数", note: "长词较多时会减少显示数量，保留自然宽度。") {
          Stepper("\(model.settings.pageSize) 个", value: $model.settings.pageSize, in: 3...9)
            .monospacedDigit().accessibilityLabel("每页候选数")
        }
        if !model.settings.useSystemCandidates {
          Divider()
          SettingsRow(title: "在文稿中显示正在输入的拼音") {
            Toggle("在文稿中显示正在输入的拼音", isOn: $model.settings.inlinePreedit).toggleStyle(.switch).labelsHidden()
          }
        }
      }
    }
    CandidatePreview(settings: model.settings)
    HStack {
      Text("示意随设置变化，保存后可试打查看实际效果。").font(.callout).foregroundStyle(.secondary)
      Spacer()
      Button("前往试打") { model.section = .input }.buttonStyle(.link)
    }
  }
}

private struct CandidatePreview: View {
  let settings: QingTypeSettings
  @Environment(\.colorScheme) private var scheme
  private let words = ["清", "请", "情", "轻", "青", "庆", "晴", "倾", "卿"]
  private var count: Int { min(max(1, settings.pageSize), words.count) }
  private var native: Bool { settings.useSystemCandidates }
  private var size: CGFloat { CGFloat(min(max(settings.fontSize, 12), 32)) }
  private var inline: Bool { native || settings.inlinePreedit }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("候选窗示意").font(.headline)
      VStack(alignment: .leading, spacing: 6) {
        if inline { Text("qing").font(.system(size: 17)).underline().padding(.leading, 14) }
        VStack(alignment: .leading, spacing: 4) {
          if !inline { Text("qing").font(.system(size: size)).padding(.horizontal, 12) }
          if settings.layout == "linear" {
            ViewThatFits(in: .horizontal) {
              ForEach((1...count).reversed(), id: \.self) { n in
                HStack(spacing: 0) {
                  ForEach(0..<n, id: \.self, content: candidate)
                  if native {
                    Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary).frame(width: 25)
                  }
                }.fixedSize()
              }
            }
          } else {
            VStack(alignment: .leading, spacing: 0) {
              ForEach(0..<count, id: \.self, content: candidate)
            }
          }
        }
        .padding(native ? 2 : 6)
        .background(Color(white: scheme == .dark ? 0.17 : 0.95),
                    in: RoundedRectangle(cornerRadius: native && settings.layout == "linear" ? 44 : 11, style: .circular))
        .shadow(color: .black.opacity(0.14), radius: 9, y: 3)
      }
      .frame(maxWidth: .infinity, minHeight: 80)
    }
    .padding(17)
    .background(Color.accentColor.opacity(0.075), in: RoundedRectangle(cornerRadius: 13))
    .accessibilityElement(children: .combine)
  }

  private func candidate(_ index: Int) -> some View {
    HStack(spacing: 5) {
      Text("\(index + 1)").font(.system(size: native ? max(8, size * 0.46) : max(11, size - 5)))
        .opacity(index == 0 ? 1 : 0.62)
      Text(words[index]).font(.system(size: size))
    }
    .padding(.leading, 6).padding(.trailing, 10).padding(.vertical, 3)
    .foregroundStyle(index == 0 ? Color.white : Color.primary)
    .background(index == 0 ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: native ? 24 : 6, style: .circular))
    .fixedSize()
  }
}

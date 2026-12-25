import SwiftUI

struct FuzzyPinyinSection: View {
  @Binding var settings: QingTypeFuzzyPinyin

  var body: some View {
    GroupBox {
      SettingsRow(title: "启用模糊拼音", note: "适用于全拼、小鹤双拼和雾凇拼音。关闭后保留已选规则。") {
        Toggle("启用模糊拼音", isOn: $settings.enabled).labelsHidden().toggleStyle(.switch)
      }
    }
    if settings.enabled && settings.rules.isEmpty {
      Label("请选择至少一组需要互通的读音。", systemImage: "info.circle").foregroundStyle(.secondary)
    }
    rules(initials: true, title: "声母")
    rules(initials: false, title: "韵母")
  }

  private func rules(initials: Bool, title: String) -> some View {
    let items = FuzzyPinyinRule.allCases.filter { $0.isInitial == initials }
    let selected = items.filter { settings.rules.contains($0) }.count
    return GroupBox {
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 12, alignment: .leading)], spacing: 18) {
        ForEach(items) { rule in
          Toggle(isOn: Binding(
            get: { settings.rules.contains(rule) },
            set: { enabled in
              if enabled { settings.rules.insert(rule) }
              else { settings.rules.remove(rule) }
            }
          )) {
            VStack(alignment: .leading, spacing: 3) {
              Text(rule.label).font(.system(.body, design: .rounded).weight(.medium))
              Text(rule.example).font(.caption).foregroundStyle(.secondary)
            }
          }.toggleStyle(.checkbox)
        }
      }.padding(10).disabled(!settings.enabled)
    } label: {
      HStack {
        Text(title)
        Spacer()
        Text("已选 \(selected) 组").font(.caption).foregroundStyle(.secondary)
      }
    }
  }
}

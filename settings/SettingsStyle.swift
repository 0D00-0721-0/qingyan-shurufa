import SwiftUI

struct SettingsBoxStyle: GroupBoxStyle {
  @Environment(\.colorScheme) private var scheme
  @Environment(\.colorSchemeContrast) private var contrast
  func makeBody(configuration: Configuration) -> some View {
    let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    VStack(alignment: .leading, spacing: 8) {
      configuration.label.font(.headline).padding(.horizontal, 2).accessibilityAddTraits(.isHeader)
      configuration.content
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(scheme == .dark ? Color.white.opacity(0.045) : Color(nsColor: .controlBackgroundColor),
                    in: shape)
        .overlay(shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.35 : 0.1), lineWidth: 1))
    }
  }
}

struct SettingsRow<Control: View>: View {
  let title: String
  var note: String?
  @ViewBuilder let control: () -> Control

  var body: some View {
    HStack(spacing: 18) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title).fontWeight(.medium)
        if let note {
          Text(note).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 0)
      control().fixedSize(horizontal: true, vertical: false)
    }.padding(.horizontal, 8).padding(.vertical, 7)
  }
}

struct SettingsStatus {
  enum Tone { case neutral, active, pending, warning }
  let title: String
  var tone: Tone = .neutral
}

struct SettingsBadge: View {
  let status: SettingsStatus

  private var color: Color {
    switch status.tone {
    case .neutral: return .secondary
    case .active: return .green
    case .pending: return .accentColor
    case .warning: return .orange
    }
  }

  var body: some View {
    HStack(spacing: 4) {
      Group {
        switch status.tone {
        case .neutral: EmptyView()
        case .active: Image(systemName: "checkmark.circle.fill")
        case .pending: Image(systemName: "clock")
        case .warning: Image(systemName: "exclamationmark.triangle.fill")
        }
      }.foregroundStyle(color).accessibilityHidden(true)
      Text(status.title)
    }
    .font(.caption.weight(.medium)).fixedSize()
    .padding(.horizontal, 8).padding(.vertical, 4)
    .background(color.opacity(0.1), in: Capsule())
    .overlay(Capsule().strokeBorder(color.opacity(0.18)))
  }
}

struct SettingsEmptyState<Actions: View>: View {
  let item: SettingsSection
  let title: String
  let note: String
  @ViewBuilder let actions: () -> Actions

  var body: some View {
    GroupBox {
      VStack(spacing: 8) {
        SectionIcon(item: item, size: 40)
        Text(title).font(.headline).padding(.top, 4)
        Text(note).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        HStack(spacing: 10) { actions() }.padding(.top, 8)
      }.frame(maxWidth: .infinity, minHeight: 200).padding(.horizontal, 16)
    }
  }
}

struct PracticeField: View {
  @FocusState private var focused: Bool
  @ObservedObject var model: SettingsModel
  private var hint: String {
    if !model.inputSelected { return "请先从输入法菜单切换到清言。试打文字不会保存到设置。" }
    if model.isDirty { return "试打使用上次保存的设置。保存并应用后可体验更改。" }
    return "试打文字不会保存到设置。"
  }

  var body: some View {
    GroupBox {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Label("试打", systemImage: "keyboard").font(.headline)
          Spacer()
          if !model.sampleText.isEmpty {
            Button("清空") { model.sampleText = "" }.buttonStyle(.link)
          }
        }
        TextField("试打", text: $model.sampleText, prompt: Text("在这里输入拼音，试试当前方案"), axis: .vertical)
          .font(.system(size: 16)).lineLimit(2...4)
          .textFieldStyle(.plain).focused($focused).accessibilityLabel("试打输入框")
          .padding(.horizontal, 12).padding(.vertical, 9)
          .background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 8))
          .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(focused ? Color.accentColor : .primary.opacity(0.14), lineWidth: focused ? 2 : 1)
            .allowsHitTesting(false))
          .contentShape(Rectangle()).onTapGesture { focused = true }
        Text(hint)
          .font(.caption).foregroundStyle(.secondary)
      }.padding(8)
    }
  }
}

struct SettingsLink: View {
  @ObservedObject var model: SettingsModel
  let item: SettingsSection
  let note: String
  var status: SettingsStatus?
  @State private var hovering = false
  @Environment(\.isEnabled) private var enabled

  var body: some View {
    Button { model.section = item } label: {
      HStack(spacing: 12) {
        SectionIcon(item: item, size: 32)
        VStack(alignment: .leading, spacing: 3) {
          Text(item.rawValue).fontWeight(.medium)
          Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 0)
        if let status { SettingsBadge(status: status) }
        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
      }
      .padding(8).contentShape(Rectangle())
      .background(.primary.opacity(enabled && hovering ? 0.05 : 0), in: RoundedRectangle(cornerRadius: 8))
    }.buttonStyle(.plain).onHover { hovering = $0 }
  }
}

/// A small landscape drawn at the available width, without a bitmap or network asset.
struct QingTypeLandscape: View {
  @Environment(\.colorScheme) private var scheme
  var body: some View {
    let dark = scheme == .dark
    let mist = dark ? Color(red: 0.11, green: 0.17, blue: 0.25) : Color(red: 0.90, green: 0.95, blue: 1)
    let sky = dark ? Color(red: 0.21, green: 0.36, blue: 0.49) : Color(red: 0.67, green: 0.85, blue: 0.97)
    LinearGradient(colors: [mist, mist, sky], startPoint: .leading, endPoint: .trailing)
      .overlay {
        Canvas { context, size in
          let w = size.width, h = size.height
          let r = min(w * 0.045, h * 0.16)
          let sun = CGRect(x: w * 0.77 - r, y: h * 0.33 - r, width: 2 * r, height: 2 * r)
          context.fill(Path(ellipseIn: sun), with: .color(.white.opacity(0.9)))
          // Fractional heights along the ridgeline, from the left bank to the right.
          let ridges: [[CGFloat]] = [
            [0.85, 0.72, 0.61, 0.67, 0.59, 0.42, 0.48, 0.37, 0.56, 0.62, 0.47, 0.38, 0.27],
            [0.65, 0.62, 0.54, 0.44, 0.51, 0.57, 0.7, 0.62, 0.68, 0.59, 0.54, 0.39, 0.49],
            [0.96, 0.91, 0.85, 0.84, 0.82, 0.72, 0.65, 0.72, 0.74, 0.83, 0.67, 0.57, 0.5],
            [1.1, 1, 1, 0.97, 0.92, 0.95, 0.98, 0.92, 0.89, 0.8, 0.74, 0.69, 0.61]
          ]
          let ink = dark ? Color(red: 0.015, green: 0.115, blue: 0.22) : Color(red: 0.07, green: 0.35, blue: 0.57)
          for (index, heights) in ridges.enumerated() {
            let dx = w * 0.64 / CGFloat(heights.count - 1)
            var path = Path()
            var point = CGPoint(x: w * 0.36, y: heights[0] * h)
            path.move(to: point)
            for height in heights.dropFirst() {
              let end = CGPoint(x: point.x + dx, y: height * h)
              path.addCurve(to: end, control1: CGPoint(x: point.x + dx * 0.4, y: point.y),
                            control2: CGPoint(x: end.x - dx * 0.25, y: end.y))
              point = end
            }
            path.addLine(to: CGPoint(x: w, y: h))
            path.addLine(to: CGPoint(x: w * 0.36, y: h))
            path.closeSubpath()
            let alpha = [0.19, 0.30, 0.53, 0.82][index]
            context.fill(path, with: .linearGradient(Gradient(colors: [ink.opacity(alpha), ink.opacity(alpha * 0.36)]),
                                                       startPoint: .zero, endPoint: CGPoint(x: 0, y: h)))
          }
          for (x, y, s) in [(0.61, 0.27, 5.0), (0.64, 0.22, 3.5), (0.66, 0.31, 4.0)] {
            var bird = Path()
            let mid = CGPoint(x: x * w, y: y * h)
            bird.move(to: CGPoint(x: mid.x - s, y: mid.y - 0.45 * s))
            bird.addQuadCurve(to: mid, control: CGPoint(x: mid.x - s * 0.3, y: mid.y - 0.5 * s))
            bird.addQuadCurve(to: CGPoint(x: mid.x + s, y: mid.y - 0.75 * s), control: CGPoint(x: mid.x + 0.25 * s, y: mid.y - 0.7 * s))
            context.stroke(bird, with: .color((dark ? Color.white : ink).opacity(0.65)), lineWidth: 1.1)
          }
        }
      }
      .overlay(LinearGradient(stops: [.init(color: mist, location: 0.38), .init(color: mist.opacity(0), location: 0.72)],
                              startPoint: .leading, endPoint: .trailing))
      .accessibilityHidden(true)
  }
}

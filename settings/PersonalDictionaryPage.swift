import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class PersonalDictionaryListStore: ObservableObject {
  private var queryState = PersonalWordQueryState()

  var visibleWords: [PersonalWord] { queryState.visibleWords }
  var visibleIDs: Set<UUID> { queryState.visibleIDs }
  var visibleByID: [UUID: PersonalWord] { queryState.visibleByID }

  init(model: SettingsModel) {
    queryState.update(
      words: model.settings.personalWords,
      sourceVersion: model.personalWordsRevision,
      query: "",
      sort: .pinyin
    )
  }

  @discardableResult
  func refresh(words: [PersonalWord], sourceVersion: Int, query: String, sort: PersonalWordSort) -> Bool {
    guard queryState.needsUpdate(sourceVersion: sourceVersion, query: query, sort: sort) else { return false }
    objectWillChange.send()
    return queryState.update(words: words, sourceVersion: sourceVersion, query: query, sort: sort)
  }
}

struct PersonalDictionaryPage: View {
  @ObservedObject var model: SettingsModel
  @State private var query = ""
  @State private var sort = PersonalWordSort.pinyin
  @State private var selection = Set<UUID>()
  @State private var editor: PersonalWord?
  @State private var preview: PersonalImportPreview?
  @StateObject private var listStore: PersonalDictionaryListStore

  init(model: SettingsModel) {
    self.model = model
    _listStore = StateObject(wrappedValue: PersonalDictionaryListStore(model: model))
  }

  private var selectedWord: PersonalWord? {
    selection.count == 1 ? selection.first.flatMap { listStore.visibleByID[$0] } : nil
  }

  var body: some View {
    let words = listStore.visibleWords
    VStack(alignment: .leading, spacing: 14) {
      if model.settings.personalWords.isEmpty {
        SettingsEmptyState(item: .personal, title: "添加第一条个人词语", note: "手动填写词语、拼音和词频，或从 CSV、TSV、TXT 文件导入。") {
          Button("新增词语", systemImage: "plus", action: addWord).buttonStyle(.borderedProminent)
          Button("导入…", systemImage: "square.and.arrow.down", action: chooseImport)
        }
      } else {
        HStack {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("搜索词语或拼音", text: $query).textFieldStyle(.roundedBorder).accessibilityLabel("搜索个人词条")
          Picker("排序", selection: $sort) {
            ForEach(PersonalWordSort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
          }.frame(width: 165)
        }
        HStack(spacing: 12) {
          Button("新增", systemImage: "plus", action: addWord)
          Button("编辑", systemImage: "pencil") { editor = selectedWord }.disabled(selectedWord == nil)
          Button("删除", systemImage: "minus") {
            model.settings.personalWords.removeAll { selection.contains($0.id) }
            selection = []
          }.disabled(selection.isEmpty)
          Spacer(minLength: 0)
          Button("导入…", systemImage: "square.and.arrow.down", action: chooseImport)
          Menu {
            ForEach(PersonalDictionaryFormat.allCases) { format in
              Button(format.title) { exportWords(format) }
            }
          } label: { Label("导出", systemImage: "square.and.arrow.up") }
            .disabled(model.settings.personalWords.isEmpty)
        }.controlSize(.small)
        if words.isEmpty {
          ContentUnavailableView {
            Label("没有匹配的词条", systemImage: "magnifyingglass")
          } description: {
            Text("试试词语的一部分或无声调拼音。")
          } actions: {
            Button("清空搜索") { query = "" }
          }.frame(minHeight: 215)
        } else {
          Table(words, selection: $selection) {
            TableColumn("词语", value: \.text).width(min: 120)
            TableColumn("拼音", value: \.pinyin).width(min: 140)
            TableColumn("词频") { Text(String($0.weight)).monospacedDigit() }.width(85)
          }.frame(height: 320)
        }
        HStack {
          Text("\(model.settings.personalWords.count) 条词语\(query.isEmpty ? "" : " · 显示 \(words.count) 条")")
          Spacer()
          if !selection.isEmpty { Text("已选择 \(selection.count) 条") }
        }.font(.caption).foregroundStyle(.secondary)
      }
      Text("编辑和导入后，点击“保存并应用”使词条生效。删除个人词条不会清除自动学习记录；曾经学过的同名词仍可能出现在候选中。")
        .font(.callout).foregroundStyle(.secondary)
      Text("支持无声调全拼（音节用空格分隔，ü 可写 v）。个人词库会同时用于全拼和小鹤双拼。")
        .font(.caption).foregroundStyle(.secondary)
    }
    .disabled(model.busy || model.loadFailed)
    .onAppear(perform: refreshVisibleWords)
    .onChange(of: query) { _, _ in refreshVisibleWords() }
    .onChange(of: sort) { _, _ in refreshVisibleWords() }
    .onChange(of: model.personalWordsRevision) { _, _ in refreshVisibleWords() }
    .sheet(item: $editor) { value in
      PersonalWordEditor(word: value) { word in
        model.settings.personalWords = try QingTypePersonalDictionary.upsert(word, in: model.settings.personalWords)
        selection = [word.id]
      }
    }
    .sheet(item: $preview) { value in
      PersonalImportSheet(preview: value, existing: model.settings.personalWords) { result in
        model.settings.personalWords = result.words
        model.failed = false
        model.message = "\(result.summary)。点击“保存并应用”后生效。"
        preview = nil
      }
    }
  }

  private func refreshVisibleWords() {
    let changed = listStore.refresh(
      words: model.settings.personalWords,
      sourceVersion: model.personalWordsRevision,
      query: query,
      sort: sort
    )
    if changed {
      selection.formIntersection(listStore.visibleIDs)
    }
    if model.settings.personalWords.isEmpty && !query.isEmpty {
      query = ""
    }
  }

  private func addWord() {
    editor = PersonalWord(text: "", pinyin: "")
  }

  private func chooseImport() {
    let panel = NSOpenPanel()
    panel.title = "导入个人词库"
    panel.prompt = "预检查"
    panel.allowedContentTypes = ["csv", "tsv", "txt"].compactMap { UTType(filenameExtension: $0) }
    panel.allowsMultipleSelection = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    model.busy = true
    Task {
      defer { model.busy = false }
      do {
        let result = try await Task.detached { try QingTypePersonalDictionary.preview(url: url) }.value
        preview = result
      } catch { model.failed = true; model.message = error.localizedDescription }
    }
  }

  private func exportWords(_ format: PersonalDictionaryFormat) {
    do {
      let data = try QingTypePersonalDictionary.export(model.settings.personalWords, format: format)
      if try PersonalDictionarySavePanel.write(data, name: "清言个人词库.\(format.rawValue)", extension: format.rawValue) {
        model.failed = false
        model.message = "已导出 \(model.settings.personalWords.count) 条个人词语。"
      }
    } catch { model.failed = true; model.message = error.localizedDescription }
  }
}

private struct PersonalWordEditor: View {
  let word: PersonalWord
  let onSave: (PersonalWord) throws -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var text: String
  @State private var pinyin: String
  @State private var weight: String
  @State private var error: String?

  init(word: PersonalWord, onSave: @escaping (PersonalWord) throws -> Void) {
    self.word = word
    self.onSave = onSave
    _text = State(initialValue: word.text)
    _pinyin = State(initialValue: word.pinyin)
    _weight = State(initialValue: String(word.weight))
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text(word.text.isEmpty ? "新增个人词语" : "编辑个人词语").font(.title2.bold())
      Form {
        TextField("词语", text: $text).accessibilityLabel("词语")
        TextField("拼音", text: $pinyin).accessibilityLabel("拼音")
        TextField("词频", text: $weight).accessibilityLabel("词频")
      }.textFieldStyle(.roundedBorder)
      Text("拼音示例：qing yan shu ru fa。词频为 0 到 1000000000 的整数，用于调整词表中的相对权重。")
        .font(.caption).foregroundStyle(.secondary)
      if let error { Text(error).foregroundStyle(.red).font(.callout) }
      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("完成") {
          do {
            guard let value = Int(weight.trimmingCharacters(in: .whitespaces)) else { throw SettingsError.invalid("词频不是整数。") }
            let updated = try PersonalWord(id: word.id, text: text, pinyin: pinyin, weight: value).normalized()
            try onSave(updated)
            dismiss()
          } catch { self.error = error.localizedDescription }
        }.keyboardShortcut(.defaultAction)
      }
    }.padding(24).frame(width: 450)
  }
}

private struct PersonalImportSheet: View {
  let preview: PersonalImportPreview
  let existing: [PersonalWord]
  let onImport: (PersonalImportResult) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var policy = PersonalImportPolicy.keepExisting
  @State private var mergeCache: PersonalImportMergeCache
  @State private var currentResult: PersonalImportResult?
  @State private var previewDecisions: [PersonalImportDecision] = []
  @State private var computing = false
  @State private var exportError: String?

  init(preview: PersonalImportPreview, existing: [PersonalWord], onImport: @escaping (PersonalImportResult) -> Void) {
    self.preview = preview
    self.existing = existing
    self.onImport = onImport
    _mergeCache = State(initialValue: PersonalImportMergeCache(preview: preview, existing: existing))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("导入预检查").font(.title2.bold())
      Text(preview.name).font(.callout).foregroundStyle(.secondary)
      Picker("相同词语与拼音", selection: $policy) {
        ForEach(PersonalImportPolicy.allCases) { Text($0.title).tag($0) }
      }.pickerStyle(.segmented)
      if let result = currentResult, !computing {
        Text(result.summary).font(.headline)
        List(previewDecisions) { item in
          HStack(alignment: .top, spacing: 12) {
            Text("第 \(item.line) 行").monospacedDigit().frame(width: 75, alignment: .leading)
            Text(item.action.rawValue).foregroundStyle(item.action == .failed ? Color.red : Color.secondary).frame(width: 35)
            VStack(alignment: .leading, spacing: 3) {
              if let word = item.word { Text("\(word.text) · \(word.pinyin) · \(word.weight)") }
              if !item.reason.isEmpty { Text(item.reason).font(.caption).foregroundStyle(.secondary) }
            }
          }.font(.callout)
        }.frame(height: 300)
      } else {
        Text("正在计算合并结果…").font(.headline).foregroundStyle(.secondary)
        VStack {
          ProgressView("正在计算合并预览…")
        }
        .frame(maxWidth: .infinity, minHeight: 300, maxHeight: 300)
      }
      Text("只导入检查通过的记录。预览显示前 500 条，统计与检查报告覆盖全部记录；已忽略 \(preview.ignoredLines) 个空行或注释行。")
        .font(.caption).foregroundStyle(.secondary)
      if let exportError { Text(exportError).font(.caption).foregroundStyle(.red) }
      HStack {
        Button("导出检查报告…") {
          guard let result = currentResult, !computing else { return }
          do {
            _ = try PersonalDictionarySavePanel.write(QingTypePersonalDictionary.inspectionReport(result), name: "词库导入检查.csv", extension: "csv")
          } catch { exportError = error.localizedDescription }
        }.disabled(currentResult == nil || computing)
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("导入到编辑区") {
          guard let result = currentResult, !computing else { return }
          onImport(result)
        }.keyboardShortcut(.defaultAction).disabled(computing || (currentResult?.changedCount ?? 0) == 0)
      }
    }
    .padding(24).frame(width: 650)
    .task(id: policy) {
      if let cached = mergeCache.cachedResult(for: policy) {
        currentResult = cached
        previewDecisions = Array(cached.decisions.prefix(500))
        computing = false
        return
      }
      computing = true
      let preview = self.preview
      let existing = self.existing
      let selectedPolicy = self.policy
      let computed = await Task.detached(priority: .userInitiated) {
        QingTypePersonalDictionary.merge(preview, into: existing, policy: selectedPolicy)
      }.value
      guard !Task.isCancelled else { return }
      mergeCache.store(computed, for: selectedPolicy)
      currentResult = computed
      previewDecisions = Array(computed.decisions.prefix(500))
      computing = false
    }
  }
}

private enum PersonalDictionarySavePanel {
  static func write(_ data: Data, name: String, extension suffix: String) throws -> Bool {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = name
    panel.allowedContentTypes = [UTType(filenameExtension: suffix) ?? .plainText]
    guard panel.runModal() == .OK, let url = panel.url else { return false }
    try data.write(to: url, options: .atomic)
    return true
  }
}

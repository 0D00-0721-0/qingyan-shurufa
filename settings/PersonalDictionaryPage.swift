import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PersonalDictionaryPage: View {
  @ObservedObject var model: SettingsModel
  @State private var query = ""
  @State private var sort = PersonalWordSort.pinyin
  @State private var selection = Set<UUID>()
  private struct Edit: Identifiable {
    let word: PersonalWord
    let revision: Int
    var id: UUID { word.id }
  }
  @State private var editor: Edit?
  @State private var preview: PersonalImportPreview?
  @State private var queryState = PersonalWordQueryState()

  private var request: PersonalWordQueryState.Request {
    .init(sourceVersion: model.personalWordsRevision, query: query, sort: sort)
  }

  private var selectedWord: PersonalWord? {
    selection.count == 1 ? selection.first.flatMap { queryState.visibleWord(id: $0) } : nil
  }

  var body: some View {
    let words = queryState.visibleWords
    let requested = request
    let pending = queryState.needsUpdate(sourceVersion: requested.sourceVersion, query: query, sort: sort)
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
          Button("编辑", systemImage: "pencil") {
            if let selectedWord { editor = Edit(word: selectedWord, revision: model.personalWordsRevision) }
          }.disabled(pending || selectedWord == nil)
          Button("删除", systemImage: "minus", action: deleteSelected)
            .disabled(pending || selection.isEmpty)
          Spacer(minLength: 0)
          Button("导入…", systemImage: "square.and.arrow.down", action: chooseImport)
          Menu {
            ForEach(PersonalDictionaryFormat.allCases) { format in
              Button(format.title) { exportWords(format) }
            }
          } label: { Label("导出", systemImage: "square.and.arrow.up") }
            .disabled(model.settings.personalWords.isEmpty)
        }.controlSize(.small)
        if pending && words.isEmpty {
          ProgressView("正在整理词条…").frame(maxWidth: .infinity, minHeight: 215)
        } else if words.isEmpty {
          ContentUnavailableView {
            Label("没有匹配的词条", systemImage: "magnifyingglass")
          } description: {
            Text("试试词语的一部分或无声调拼音。")
          } actions: {
            Button("清空搜索") { query = "" }
          }.frame(minHeight: 215)
        } else {
          PersonalWordTable(words: words, rows: queryState.visibleRows, resultID: queryState.resultID, selection: $selection)
            .frame(height: 320).disabled(pending)
        }
        HStack {
          Text("\(model.settings.personalWords.count) 条词语\(query.isEmpty ? "" : " · 显示 \(words.count) 条")")
          Spacer()
          if pending { ProgressView().controlSize(.small) }
          if !selection.isEmpty { Text("已选择 \(selection.count) 条") }
        }.font(.caption).foregroundStyle(.secondary)
      }
      Text("编辑和导入后，点击“保存并应用”使词条生效。删除个人词条不会清除自动学习记录；曾经学过的同名词仍可能出现在候选中。")
        .font(.callout).foregroundStyle(.secondary)
      Text("支持无声调全拼（音节用空格分隔，ü 可写 v）。个人词库会同时用于全拼和小鹤双拼。")
        .font(.caption).foregroundStyle(.secondary)
    }
    .disabled(model.busy || model.loadFailed)
    .task(id: requested) {
      if model.settings.personalWords.isEmpty && !query.isEmpty { query = ""; return }
      guard pending else { return }
      do {
        let next = try await queryState.results(for: requested, words: model.settings.personalWords)
        guard !Task.isCancelled, request == requested else { return }
        queryState = next
        selection = selection.filter { next.visibleRows[$0] != nil }
      } catch is CancellationError {
        return
      } catch {
        model.failed = true
        model.message = error.localizedDescription
      }
    }
    .sheet(item: $editor) { edit in
      PersonalWordEditor(word: edit.word) { word in
        let requested = request
        guard requested.sourceVersion == edit.revision else {
          throw SettingsError.invalid("词库已变更，请关闭编辑窗口后重试。")
        }
        let result = try await queryState.upserting(word, in: model.settings.personalWords, for: requested)
        try Task.checkCancellation()
        guard request == requested, !model.busy, !model.loadFailed else {
          throw SettingsError.invalid("词库状态已变更，请关闭编辑窗口后重试。")
        }
        model.settings.personalWords = result.words
        queryState = result.state
        selection = result.state.visibleRows[word.id] != nil ? [word.id] : []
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

  private func addWord() {
    editor = Edit(word: PersonalWord(text: "", pinyin: ""), revision: model.personalWordsRevision)
  }

  private func deleteSelected() {
    guard !model.busy, !model.loadFailed, !selection.isEmpty else { return }
    let requested = request, ids = selection, state = queryState
    let words = model.settings.personalWords
    model.busy = true
    model.failed = false
    model.message = "正在删除选中的 \(ids.count) 条词语…"
    Task {
      defer { model.busy = false }
      do {
        let result = try await state.removing(ids, in: words, for: requested)
        try Task.checkCancellation()
        guard request == requested, !model.loadFailed else {
          throw SettingsError.invalid("词库已变更，请重新选择要删除的词条。")
        }
        model.settings.personalWords = result.words
        queryState = result.state
        selection = []
        model.message = "已删除 \(ids.count) 条词语。点击“保存并应用”后生效。"
      } catch {
        model.failed = true
        model.message = error.localizedDescription
      }
    }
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
    guard let url = PersonalDictionarySavePanel.destination(name: "清言个人词库.\(format.rawValue)",
                                                            extension: format.rawValue) else { return }
    let words = model.settings.personalWords
    model.busy = true
    Task {
      defer { model.busy = false }
      do {
        try await QingTypePersonalDictionary.background {
          let data = try QingTypePersonalDictionary.export(words, format: format)
          try data.write(to: url, options: .atomic)
        }
        model.failed = false
        model.message = "已导出 \(words.count) 条个人词语。"
      } catch { model.failed = true; model.message = error.localizedDescription }
    }
  }
}

private struct PersonalWordEditor: View {
  let word: PersonalWord
  let onSave: @MainActor (PersonalWord) async throws -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var text: String
  @State private var pinyin: String
  @State private var weight: String
  @State private var error: String?
  @State private var submission: PersonalWord?

  init(word: PersonalWord, onSave: @escaping @MainActor (PersonalWord) async throws -> Void) {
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
        if submission != nil { ProgressView().controlSize(.small) }
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("完成") {
          guard let value = Int(weight.trimmingCharacters(in: .whitespaces)) else { error = "词频不是整数。"; return }
          error = nil
          submission = PersonalWord(id: word.id, text: text, pinyin: pinyin, weight: value)
        }.keyboardShortcut(.defaultAction)
      }
    }.padding(24).frame(width: 450)
    .disabled(submission != nil)
    .interactiveDismissDisabled(submission != nil)
    .task(id: submission) {
      guard let submitted = submission else { return }
      do {
        try await onSave(submitted)
        dismiss()
      } catch is CancellationError {
        submission = nil
      } catch {
        self.error = error.localizedDescription
        submission = nil
      }
    }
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
  @State private var resultPolicy: PersonalImportPolicy?
  @State private var exporting = false
  private var computing: Bool { resultPolicy != policy }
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
          guard let result = currentResult, !computing,
                let url = PersonalDictionarySavePanel.destination(name: "词库导入检查.csv", extension: "csv") else { return }
          exporting = true
          exportError = nil
          Task {
            defer { exporting = false }
            do {
              try await QingTypePersonalDictionary.background {
                try QingTypePersonalDictionary.inspectionReport(result).write(to: url, options: .atomic)
              }
            } catch { exportError = error.localizedDescription }
          }
        }.disabled(currentResult == nil || computing || exporting)
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("导入到编辑区") {
          guard let result = currentResult, !computing else { return }
          onImport(result)
        }.keyboardShortcut(.defaultAction).disabled(computing || (currentResult?.changedCount ?? 0) == 0)
      }
    }
    .padding(24).frame(width: 650)
    .task(id: policy) { [selectedPolicy = policy] in
      guard !Task.isCancelled, policy == selectedPolicy else { return }
      let computed: PersonalImportResult
      if let cached = mergeCache.cachedResult(for: selectedPolicy) {
        computed = cached
      } else {
        let preview = self.preview
        let existing = self.existing
        do {
          computed = try await QingTypePersonalDictionary.background {
            try QingTypePersonalDictionary.merge(preview, into: existing, policy: selectedPolicy,
                                                 checkCancellation: Task.checkCancellation)
          }
        } catch is CancellationError {
          return
        } catch {
          exportError = error.localizedDescription
          return
        }
        guard !Task.isCancelled, policy == selectedPolicy else { return }
        mergeCache.store(computed, for: selectedPolicy)
      }
      currentResult = computed
      previewDecisions = Array(computed.decisions.prefix(500))
      resultPolicy = selectedPolicy
    }
  }
}

private enum PersonalDictionarySavePanel {
  @MainActor static func destination(name: String, extension suffix: String) -> URL? {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = name
    panel.allowedContentTypes = [UTType(filenameExtension: suffix) ?? .plainText]
    return panel.runModal() == .OK ? panel.url : nil
  }
}

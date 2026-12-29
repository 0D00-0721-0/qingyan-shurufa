import AppKit
import SwiftUI

/// The query worker already sorted and filtered the result. Avoid diffing up
/// to 100,000 rows again on the main thread when the snapshot changes.
struct PersonalWordTable: NSViewRepresentable {
  let words: [PersonalWord]
  let rows: [UUID: Int]
  let resultID: UUID
  @Binding var selection: Set<UUID>

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    let table = NSTableView()
    table.setAccessibilityLabel("个人词库")
    table.style = .inset
    table.usesAlternatingRowBackgroundColors = true
    table.allowsMultipleSelection = true
    table.allowsColumnReordering = false
    table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    for (name, title, width) in [("text", "词语", 210), ("pinyin", "拼音", 250), ("weight", "词频", 90)] {
      let column = NSTableColumn(identifier: .init(name))
      column.title = title
      column.minWidth = name == "weight" ? 85 : 120
      column.width = CGFloat(width)
      if name == "weight" { column.resizingMask = [] }
      table.addTableColumn(column)
    }
    table.dataSource = context.coordinator
    table.delegate = context.coordinator
    scroll.documentView = table
    return scroll
  }

  func updateNSView(_ view: NSScrollView, context: Context) {
    guard let table = view.documentView as? NSTableView else { return }
    table.isEnabled = context.environment.isEnabled
    context.coordinator.display(self, in: table)
  }

  @MainActor
  final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private var resultID: UUID?
    private var words = [PersonalWord]()
    private var selection: Binding<Set<UUID>>?
    private var displayedSelection = Set<UUID>()
    private var updating = false

    func display(_ snapshot: PersonalWordTable, in table: NSTableView) {
      updating = true
      defer { updating = false }
      selection = snapshot.$selection
      let changed = resultID != snapshot.resultID
      if changed {
        resultID = snapshot.resultID
        words = snapshot.words
        table.reloadData()
      }
      // AppKit already selected these rows. A busy-state refresh while a
      // batch delete runs must not map tens of thousands of IDs back to rows.
      let ids = snapshot.selection
      guard changed || displayedSelection != ids else { return }
      displayedSelection = ids
      let selected = IndexSet(ids.compactMap { snapshot.rows[$0] })
      if table.selectedRowIndexes != selected {
        table.selectRowIndexes(selected, byExtendingSelection: false)
      }
      if changed, selected.count == 1, let row = selected.first { table.scrollRowToVisible(row) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { words.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
      guard !updating, let table = notification.object as? NSTableView, let selection else { return }
      let ids = Set(table.selectedRowIndexes.compactMap { words.indices.contains($0) ? words[$0].id : nil })
      displayedSelection = ids
      if selection.wrappedValue != ids { selection.wrappedValue = ids }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
      guard let id = tableColumn?.identifier, words.indices.contains(row) else { return nil }
      let field = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField ?? NSTextField(labelWithString: "")
      field.identifier = id
      field.lineBreakMode = .byTruncatingTail
      let word = words[row]
      switch id.rawValue {
      case "text": field.stringValue = word.text
      case "pinyin": field.stringValue = word.pinyin
      default:
        field.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.stringValue = String(word.weight)
      }
      field.toolTip = field.stringValue
      return field
    }
  }
}

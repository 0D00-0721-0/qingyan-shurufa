import AppKit

// Own both presentations in a single nonactivating window. An arrow over an
// IMKCandidates window cannot reliably share its geometry or window lifetime.
final class QingTypeCandidatePresenter {
  let window: QingTypeExpandedCandidates
  private(set) var isExpanded = false
  var onSelect: ((Int) -> Void)?
  var onPageOutsideSnapshot: ((Int) -> Void)?
  var onLoadExpandedCandidates: (() -> [QingTypeCandidate])?
  private var candidates: [QingTypeCandidate] = []
  private var hasMoreBeyondSnapshot = false
  private var menuPageSize = 1
  private var collapsing = false
  private var settings = QingTypeCandidateSettings()
  private var caretRect = NSRect.zero
  private var awaitingCaret = false
  private var highlighted = 0
  private var engineHighlight = 0
  private var composition = ""
  private let showsWindow: Bool

  init(showsWindow: Bool = true, visibleScreen: ((NSRect) -> NSRect)? = nil, reduceMotion: (() -> Bool)? = nil) {
    window = QingTypeExpandedCandidates(visibleScreen: visibleScreen, reduceMotion: reduceMotion)
    self.showsWindow = showsWindow
    window.onToggle = { [weak self] in self?.toggle() }
    window.onPick = { [weak self] index in
      guard let self, self.candidates.contains(where: { $0.index == index }) else { return }
      self.onSelect?(index)
    }
    window.onHighlight = { [weak self] index in self?.highlighted = index }
  }

  func update(candidates: [QingTypeCandidate], highlighted: Int, hasMore: Bool = false,
              settings: QingTypeCandidateSettings, caretRect: NSRect, composition: String = "",
              menuPageSize: Int? = nil) {
    guard !candidates.isEmpty else { hide(); return }
    guard QingTypeCandidatePlacement.isUsable(caretRect) else {
      // A client can return an empty line rect while changing focus. The last
      // layout belongs to a different selection, even if indices coincide.
      hide()
      awaitingCaret = true
      return
    }
    awaitingCaret = false
    self.menuPageSize = max(1, menuPageSize ?? settings.pageSize)
    let keepExpandedSnapshot = !isExpanded && !hasMoreBeyondSnapshot && hasMore &&
      self.candidates.starts(with: candidates) &&
      engineHighlight == highlighted && self.composition == composition
    if keepExpandedSnapshot {
      self.settings = settings
      self.caretRect = caretRect
      render()
      return
    }
    if isExpanded && hasMore { isExpanded = false }
    let resetSelection = self.candidates != candidates || engineHighlight != highlighted || self.composition != composition
    self.candidates = candidates
    self.hasMoreBeyondSnapshot = hasMore
    self.settings = settings
    self.composition = composition
    engineHighlight = highlighted
    if resetSelection {
      self.highlighted = candidates.contains(where: { $0.index == highlighted }) ? highlighted : candidates[0].index
    }
    self.caretRect = caretRect
    render()
  }

  private func render(animate: Bool = false) {
    guard !candidates.isEmpty, QingTypeCandidatePlacement.isUsable(caretRect) else { return }
    // Let AppKit release detached controls before the next key in a burst.
    autoreleasepool {
      // Keep the expanded cache, but wrap each Rime page independently.
      // Otherwise returning from the next menu can change the prior row.
      var displayed = candidates
      if !isExpanded, onPageOutsideSnapshot != nil, candidates.count > menuPageSize,
         let offset = candidates.firstIndex(where: { $0.index == highlighted }) {
        let start = offset / menuPageSize * menuPageSize
        displayed = Array(candidates.dropFirst(start).prefix(menuPageSize))
      }
      window.present(candidates: displayed, highlighted: highlighted, caretRect: caretRect,
                     fontSize: settings.fontSize, pageSize: settings.pageSize,
                     expanded: isExpanded, vertical: settings.isVertical,
                     hasMoreBeyondCandidates: hasMoreBeyondSnapshot || displayed.count < candidates.count,
                     show: showsWindow, animate: animate || collapsing)
    }
  }

  func toggle() { isExpanded ? collapse() : expand() }
  func expand() {
    guard !isExpanded, !candidates.isEmpty, window.hasMoreCandidates else { return }
    if hasMoreBeyondSnapshot {
      guard let loader = onLoadExpandedCandidates else { return }
      let loaded = loader()
      // A failed or stale read must not consume the disclosure or the selection.
      guard !loaded.isEmpty, loaded.starts(with: candidates) else { return }
      candidates = loaded
      hasMoreBeyondSnapshot = false
      if !window.canExpand(candidates: candidates, highlighted: highlighted, caretRect: caretRect,
                           fontSize: settings.fontSize, pageSize: settings.pageSize, vertical: settings.isVertical) {
        render(animate: false)
        return
      }
    }
    isExpanded = true
    render(animate: true)
  }
  func collapse() {
    guard isExpanded else { return }
    isExpanded = false
    if needsCompletePage(highlighted) {
      // A successful Rime request calls update and renders synchronously.
      collapsing = true
      defer { collapsing = false }
      onPageOutsideSnapshot?(highlighted)
      guard candidates.count == QingTypeCandidateSource.expandedLimit else { return }
    }
    render(animate: true)
  }

  // Both the expanded limit and a row limit larger than the engine page
  // can cut the next menu in half. Fetch it before showing its first item.
  private func needsCompletePage(_ index: Int) -> Bool {
    guard onPageOutsideSnapshot != nil, candidates.count > menuPageSize,
          hasMoreBeyondSnapshot || candidates.count == QingTypeCandidateSource.expandedLimit,
          let offset = candidates.firstIndex(where: { $0.index == index }) else { return false }
    return offset >= candidates.count - candidates.count % menuPageSize
  }

  // Browse the row we actually drew. Within the snapshot, keep Rime's
  // selection untouched just like hover. At an engine boundary ask for the
  // adjacent absolute index, never a fixed-size jump from the current hover.
  @discardableResult
  func page(up: Bool) -> Bool {
    guard !isExpanded, let first = window.numberedCandidates.first,
          let last = window.numberedCandidates.last else { return false }
    let target = up ? first.index - 1 : last.index + 1
    guard target >= 0 else { return true }
    if candidates.contains(where: { $0.index == target }) && !needsCompletePage(target) {
      highlighted = target
      render()
    } else if up || hasMoreBeyondSnapshot || candidates.count == QingTypeCandidateSource.expandedLimit {
      onPageOutsideSnapshot?(target)
    }
    if up, window.numberedCandidates.contains(where: { $0.index == target }),
       let start = window.numberedCandidates.first {
      window.highlight(start.index)
    }
    return true
  }

  func handleKey(_ event: NSEvent, digitIsInput: (String) -> Bool = { _ in false }) -> Bool {
    guard event.type == .keyDown,
          event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
    return handleKey(code: event.keyCode, text: event.charactersIgnoringModifiers, digitIsInput: digitIsInput)
  }

  func prepareForEngineKey(modifiers: UInt32, highlight: (Int) -> Bool) -> Bool {
    let passThrough = kReleaseMask.rawValue | kControlMask.rawValue | kAltMask.rawValue | kSuperMask.rawValue
    guard modifiers & passThrough == 0, !candidates.isEmpty else { return true }
    window.ensureVisibleSelection()
    guard highlighted != engineHighlight else { return true }
    guard candidates.contains(where: { $0.index == highlighted }), highlight(highlighted) else { return false }
    // Hover and grid navigation stay local. Synchronize only immediately before
    // Rime handles a key, so implicit commits use the visible selection without
    // changing the displayed page while the user is browsing it.
    engineHighlight = highlighted
    return true
  }

  func handleKey(code: UInt16, text: String?, digitIsInput: (String) -> Bool = { _ in false }) -> Bool {
    let number = text.flatMap { $0.count == 1 ? Int($0) : nil }.flatMap { (1...9).contains($0) ? $0 : nil }
    // Explicitly opening the grid restores number selection even for codes.
    if !isExpanded, number != nil, let text, digitIsInput(text) { return false }
    // Pass Space through to Rime's current highlight. Never forward an
    // invisible candidate number to the engine while waiting for placement.
    if awaitingCaret { return number != nil }
    guard !candidates.isEmpty else { return false }
    switch code {
    case 116, 121: return page(up: code == 116)
    case 53:
      guard isExpanded else { return false }
      collapse()
    case 125 where !isExpanded:
      guard window.hasMoreCandidates else { return false }
      expand()
      return true
    case 123, 124:
      guard isExpanded else { return false }
      window.move(horizontal: code == 123 ? -1 : 1, vertical: 0)
    case 125: window.move(horizontal: 0, vertical: 1)
    case 126:
      if !isExpanded { return false }
      window.move(horizontal: 0, vertical: -1)
    case 36, 76:
      // Rime uses Return to commit raw pinyin in the collapsed presentation.
      guard isExpanded else { return false }
      window.pickSelected()
    case 49: window.pickSelected()
    default:
      guard let number else { return false }
      // Never let Rime select a hidden page entry after adaptive layout has
      // reduced the number of visible choices. Unavailable digits are ignored.
      _ = window.pickNumber(number)
      return true
    }
    highlighted = window.selectedIndex
    return true
  }

  func hide() {
    window.orderOut(nil)
    awaitingCaret = false
    isExpanded = false
    candidates = []
    hasMoreBeyondSnapshot = false
    composition = ""
    caretRect = .zero
  }
}

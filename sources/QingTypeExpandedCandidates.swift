import AppKit
import QuartzCore

private enum CandidateColors {
  static func background(for appearance: NSAppearance) -> NSColor {
    let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    return NSColor(srgbRed: dark ? 0.17 : 242.0 / 255,
                   green: dark ? 0.17 : 242.0 / 255,
                   blue: dark ? 0.17 : 242.0 / 255, alpha: 1)
  }
}

// Calibrated against the supplied 2x Apple Pinyin reference: a 29 pt capsule,
// 16 pt candidate type, and the first word aligned with the marked-text origin.
enum QingTypeCandidateMetrics {
  static let leading: CGFloat = 1
  static let verticalInset: CGFloat = 0.5
  static let textInset: CGFloat = 14
  static let anchorOffset: CGFloat = 16
  static let caretGap: CGFloat = 6
  static let accessoryWidth: CGFloat = 26
  static let chromeWidth = leading * 2 + accessoryWidth
  static func nativeWidth(pointSize: CGFloat) -> CGFloat {
    max(360, 6 * (2 * pointSize + 29.5) + chromeWidth)
  }
}

// A configured page size is an upper bound. Apple Pinyin keeps long phrases
// intact and displays fewer choices, rather than shrinking every cell to fit.
private struct CollapsedCandidateLayout {
  var start = 0
  var candidates: [QingTypeCandidate] = []
  var widths: [CGFloat] = []
  var width: CGFloat = 0

  init(candidates: [QingTypeCandidate], highlighted: Int, pointSize: CGFloat, pageSize: Int,
       screenWidth: CGFloat, measureWidth: (String) -> CGFloat) {
    let chrome = QingTypeCandidateMetrics.chromeWidth
    let selected = candidates.firstIndex { $0.index == highlighted } ?? 0
    var naturalCache: [CGFloat?] = Array(repeating: nil, count: candidates.count)
    func naturalWidth(at index: Int) -> CGFloat {
      if let cached = naturalCache[index] { return cached }
      let value = max(36, ceil(measureWidth(candidates[index].text)) + 25)
      naturalCache[index] = value
      return value
    }
    var cursor = 0
    while cursor < candidates.count {
      // A single phrase wider than the usual capsule can use more of the
      // screen. It must never be forced into the old 180-point cell cap.
      var limit = min(screenWidth, max(QingTypeCandidateMetrics.nativeWidth(pointSize: pointSize), naturalWidth(at: cursor) + chrome))
      // Keep the two complete readings numbered together when both fit.
      if cursor == 0, pageSize >= 2, candidates.count >= 2, candidates[1].isSentenceAlternative {
        let pairWidth = naturalWidth(at: 0) + naturalWidth(at: 1) + chrome
        if pairWidth <= screenWidth { limit = max(limit, pairWidth) }
      }
      let maxCell = max(0, limit - chrome)
      var end = cursor
      var total = chrome
      var pageWidths: [CGFloat] = []
      pageWidths.reserveCapacity(pageSize)
      while end < candidates.count && end - cursor < pageSize {
        let cell = min(naturalWidth(at: end), maxCell)
        if end > cursor && total + cell > limit { break }
        total += cell
        pageWidths.append(cell)
        end += 1
      }
      if selected < end {
        start = cursor
        self.candidates = Array(candidates[cursor..<end])
        widths = pageWidths
        width = end < min(candidates.count, cursor + pageSize) ? limit : total
        return
      }
      cursor = end
    }
  }
}

// The native expanded panel is a six-column grid. Long candidates occupy more
// than one column, so a first row may contain three complete phrases, not six
// truncated cells. Only a phrase wider than all six columns widens the grid.
private struct ExpandedCandidateLayout {
  struct Item {
    var frame: NSRect
    var row: Int
  }
  var width: CGFloat
  var items: [Item] = []
  var headerCount: Int { items.prefix { $0.row == 0 }.count }
  var bodyRows: Int { items.last?.row ?? 0 }

  init(candidates: [QingTypeCandidate], pointSize: CGFloat, rowHeight: CGFloat, maxWidth: CGFloat,
       measureWidth: (String) -> CGFloat) {
    let widths = candidates.map { ceil(measureWidth($0.text)) + 25 }
    let chrome = QingTypeCandidateMetrics.chromeWidth
    // Six half-point columns grow in three-point steps. Round up before
    // clamping to the display so the longest phrase still fits after rounding.
    var required = ceil((widths.max() ?? 0) / 3) * 3 + chrome
    if candidates.count >= 2, candidates[1].isSentenceAlternative {
      // Both sentences need three whole columns on the expanded header.
      let pairWidth = ceil(2 * max(widths[0], widths[1]) / 3) * 3 + chrome
      if pairWidth <= maxWidth { required = max(required, pairWidth) }
    }
    width = min(maxWidth, max(QingTypeCandidateMetrics.nativeWidth(pointSize: pointSize), required))
    // Half-point boundaries are exact in binary and avoid fractional-metric
    // overlap with the chevron while matching the 2x reference's column spacing.
    let cellWidth = max(0, floor((width - chrome) / 6 * 2) / 2)
    items.reserveCapacity(candidates.count)
    var row = 0
    var column = 0
    for naturalWidth in widths {
      let span = min(6, max(1, Int(ceil(naturalWidth / max(1, cellWidth)))))
      if column + span > 6 { row += 1; column = 0 }
      items.append(Item(frame: NSRect(x: QingTypeCandidateMetrics.leading + CGFloat(column) * cellWidth,
                                     y: CGFloat(row) * rowHeight, width: CGFloat(span) * cellWidth, height: rowHeight), row: row))
      column += span
    }
  }
}

// IMKTextInput's line rectangle and NSWindow frames both use Cocoa screen
// coordinates. Never combine an IMKCandidates frame with a second window.
enum QingTypeCandidatePlacement {
  static func isUsable(_ rect: NSRect) -> Bool {
    [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) && rect.height > 0 && rect.width >= 0
  }

  // A zero-width insertion point has no intersection area. Prefer the screen
  // containing its anchor, including the right-hand screen at a shared edge.
  static func screenIndex(for caret: NSRect, frames: [NSRect]) -> Int? {
    guard isUsable(caret) else { return nil }
    let anchor = NSPoint(x: caret.minX, y: caret.midY)
    if let index = frames.firstIndex(where: { $0.contains(anchor) }) { return index }
    let probe = NSRect(x: caret.minX, y: caret.minY, width: max(1, caret.width), height: caret.height)
    return frames.firstIndex { $0.intersects(probe) }
  }

  static func frame(size: NSSize, caret: NSRect, screen: NSRect, preferAbove: Bool = false) -> NSRect {
    let width = min(size.width, screen.width)
    let height = min(size.height, screen.height)
    let below = caret.minY - QingTypeCandidateMetrics.caretGap - height
    let above = caret.maxY + QingTypeCandidateMetrics.caretGap
    let keepAbove = preferAbove && above + height <= screen.maxY
    let y = !keepAbove && below >= screen.minY ? below : above
    return NSRect(x: min(max(caret.minX - QingTypeCandidateMetrics.anchorOffset, screen.minX), screen.maxX - width),
                  y: min(max(y, screen.minY), screen.maxY - height), width: width, height: height)
  }

  static func availableHeight(caret: NSRect, screen: NSRect) -> CGFloat {
    let room = max(caret.minY - screen.minY, screen.maxY - caret.maxY) - QingTypeCandidateMetrics.caretGap
    return min(screen.height, max(0, room))
  }
}

private class CandidateContentView: NSView {
  override var isFlipped: Bool { true }
  override var allowsVibrancy: Bool { false }
}

private final class CandidateBackdrop: CandidateContentView {
  override var wantsUpdateLayer: Bool { true }
  override func updateLayer() {
    layer?.backgroundColor = CandidateColors.background(for: effectiveAppearance).cgColor
    layer?.borderColor = NSColor.separatorColor.cgColor
  }
  override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

private final class CandidateCell: NSButton {
  private(set) var candidate = QingTypeCandidate(index: -1, text: "")
  private(set) var number: Int?
  private(set) var pointSize: CGFloat = 0
  var selectedCandidate = false { didSet { needsDisplay = true } }
  var onPick: ((Int) -> Void)?
  var onHover: ((Int) -> Void)?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    isBordered = false
    refusesFirstResponder = true
    setButtonType(.momentaryPushIn)
    target = self
    action = #selector(pick)
  }

  func configure(_ candidate: QingTypeCandidate, number: Int?, pointSize: CGFloat) {
    self.candidate = candidate
    self.number = number
    self.pointSize = pointSize
    title = candidate.text
    toolTip = candidate.text
    setAccessibilityLabel(number.map { "\($0) \(candidate.text)" } ?? candidate.text)
  }

  func reset() {
    onPick = nil
    onHover = nil
    candidate = .init(index: -1, text: "")
    number = nil
    selectedCandidate = false
    title = ""
    toolTip = nil
    setAccessibilityLabel(nil)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override var isFlipped: Bool { true }
  override var allowsVibrancy: Bool { false }
  override var acceptsFirstResponder: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    // Only a real mouse movement changes selection; opening the window under
    // a stationary pointer must not select a different candidate.
    addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
  }
  override func mouseMoved(with event: NSEvent) { onHover?(candidate.index) }
  @objc private func pick() { onPick?(candidate.index) }

  private static let truncatedStyle: NSParagraphStyle = {
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    return style
  }()

  override func draw(_ dirtyRect: NSRect) {
    if selectedCandidate {
      NSColor.controlAccentColor.setFill()
      let pill = NSRect(x: 1, y: 2, width: bounds.width - 4, height: bounds.height - 4)
      NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
    }
    if let number {
      let label = NSAttributedString(string: "\(number)", attributes: [
        .font: NSFont.systemFont(ofSize: max(8, pointSize * 0.46)),
        .foregroundColor: selectedCandidate ? NSColor.white : .secondaryLabelColor
      ])
      let labelHeight = label.size().height
      label.draw(at: NSPoint(x: 4, y: (bounds.height - labelHeight) / 2))
    }
    let text = NSAttributedString(string: candidate.text, attributes: [
      .font: NSFont.systemFont(ofSize: pointSize),
      .foregroundColor: selectedCandidate ? NSColor.white : .labelColor,
      .paragraphStyle: Self.truncatedStyle
    ])
    let textHeight = text.size().height
    text.draw(in: NSRect(x: QingTypeCandidateMetrics.textInset, y: (bounds.height - textHeight) / 2,
                        width: max(0, bounds.width - 18), height: textHeight))
  }
}

private final class CandidateRowsView: CandidateContentView {
  var rowHeight: CGFloat = 28
  override func draw(_ dirtyRect: NSRect) {
    let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    (dark ? NSColor.white : .black).withAlphaComponent(0.07).setStroke()
    let lines = NSBezierPath()
    var y = rowHeight
    while y < bounds.height {
      lines.move(to: NSPoint(x: 0, y: y))
      lines.line(to: NSPoint(x: bounds.width, y: y))
      y += rowHeight
    }
    lines.lineWidth = 0.5
    lines.stroke()
  }
}

// One panel owns the row, chevron, and expanded grid. It never activates the
// input-method application or becomes the client's first responder.
final class QingTypeExpandedCandidates: NSPanel {
  var onPick: ((Int) -> Void)?
  var onHighlight: ((Int) -> Void)?
  var onToggle: (() -> Void)?
  private var candidates: [QingTypeCandidate] = []
  private var cells: [CandidateCell] = []
  private var spareCells: [CandidateCell] = []
  private(set) var createdCellCount = 0

  // AppKit creates observation state for each new button attached to a
  // window. Keep a bounded set of blank controls. Never bind a retained
  // button (e.g. a delayed click) to a candidate from another snapshot.
  private func acquireCell() -> CandidateCell {
    for i in spareCells.indices.reversed() where isKnownUniquelyReferenced(&spareCells[i]) {
      spareCells.swapAt(i, spareCells.count - 1)
      return spareCells.removeLast()
    }
    createdCellCount += 1
    return CandidateCell(frame: .zero)
  }

  private func recycleDetached(_ retired: [CandidateCell]) {
    for cell in retired where cell.window == nil {
      cell.removeFromSuperview()
      cell.reset()
      if spareCells.count < QingTypeCandidateSource.expandedLimit { spareCells.append(cell) }
    }
  }

  private let backdrop = CandidateBackdrop(frame: .zero)
  // Keep the same parent when the row changes. Reattaching a reused
  // button to a new parent on each keystroke still creates AppKit observers.
  private let header = CandidateRowsView(frame: .zero)
  private let divider = NSBox(frame: .zero)
  private let scroll = NSScrollView()
  private var layingOut = false
  private var disclosureButton: NSButton?
  private let reduceMotion: () -> Bool
  private var transitionID = 0
  private(set) var isTransitioning = false
  private(set) var numberedCandidates: [QingTypeCandidate] = []
  private var expanded = false
  private var placedAbove = false
  private var vertical = false
  private var fontSize = 18
  private var pageSize = 7
  private var caretRect = NSRect.zero
  private var renderedCandidates: [QingTypeCandidate] = []
  private var renderedStyle = ""
  private var expandedLayout: ExpandedCandidateLayout?
  private var widthCachePointSize: CGFloat = 0
  private var widthCacheAttributes: [NSAttributedString.Key: Any] = [:]
  private var widthCache: [String: CGFloat] = [:]
  private(set) var textMeasurementCount = 0
  private let visibleScreen: (NSRect) -> NSRect
  private(set) var columns = 6
  private(set) var selectedIndex = 0
  private(set) var hasMoreCandidates = false
  private(set) var toggleFrame = NSRect.zero
  private(set) var cellFrames: [NSRect] = []
  private(set) var allCellFrames: [NSRect] = []
  var scrollOrigin: NSPoint { scroll.contentView.bounds.origin }
  var bodyIdentity: ObjectIdentifier? { scroll.documentView.map(ObjectIdentifier.init) }

  init(visibleScreen: ((NSRect) -> NSRect)? = nil, reduceMotion: (() -> Bool)? = nil) {
    self.reduceMotion = reduceMotion ?? { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    self.visibleScreen = visibleScreen ?? { caret in
      let screens = NSScreen.screens
      let match = QingTypeCandidatePlacement.screenIndex(for: caret, frames: screens.map(\.frame))
      return (match.map { screens[$0] } ?? NSScreen.main)?.visibleFrame
        ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    title = "清言候选"
    level = .popUpMenu
    isOpaque = false
    backgroundColor = .clear
    hasShadow = true
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    canHide = false
    acceptsMouseMovedEvents = true
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    backdrop.wantsLayer = true
    backdrop.layer?.borderWidth = 0.5
    backdrop.layer?.masksToBounds = true
    backdrop.layer?.cornerCurve = .continuous
    contentView = backdrop
    backdrop.addSubview(header)
    divider.boxType = .separator
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.scrollerStyle = .overlay
    scroll.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
      name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    if let image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "展开候选") {
      let button = NSButton(image: image, target: self, action: #selector(toggle))
      button.isBordered = false
      button.refusesFirstResponder = true
      button.image = image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
      button.contentTintColor = .secondaryLabelColor
      disclosureButton = button
    }
  }
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  private func measureTextWidth(_ text: String, pointSize: CGFloat) -> CGFloat {
    if widthCachePointSize != pointSize {
      widthCachePointSize = pointSize
      widthCacheAttributes = [.font: NSFont.systemFont(ofSize: pointSize)]
      widthCache.removeAll(keepingCapacity: true)
    }
    if let cached = widthCache[text] { return cached }
    let measured = (text as NSString).size(withAttributes: widthCacheAttributes).width
    textMeasurementCount += 1
    if widthCache.count >= 512 { widthCache.removeAll(keepingCapacity: true) }
    widthCache[text] = measured
    return measured
  }

  private func stackCapacity(pageSize: Int, rowHeight: CGFloat, caret: NSRect, screen: NSRect) -> Int {
    let room = QingTypeCandidatePlacement.availableHeight(caret: caret, screen: screen)
    let inset = QingTypeCandidateMetrics.verticalInset * 2
    return min(pageSize, max(1, Int(floor((room - inset) / rowHeight))))
  }

  func canExpand(candidates: [QingTypeCandidate], highlighted: Int, caretRect: NSRect,
                 fontSize: Int, pageSize: Int, vertical: Bool) -> Bool {
    guard !candidates.isEmpty else { return false }
    let limit = max(1, pageSize)
    if vertical {
      return candidates.count > stackCapacity(pageSize: limit, rowHeight: max(28, CGFloat(fontSize) + 10),
                                              caret: caretRect, screen: visibleScreen(caretRect))
    }
    let pointSize = CGFloat(fontSize)
    let screen = visibleScreen(caretRect)
    let compact = CollapsedCandidateLayout(
      candidates: candidates,
      highlighted: highlighted,
      pointSize: pointSize,
      pageSize: limit,
      screenWidth: screen.width,
      measureWidth: { self.measureTextWidth($0, pointSize: pointSize) }
    )
    return candidates.count > compact.candidates.count
  }

  func present(candidates: [QingTypeCandidate], highlighted: Int, caretRect: NSRect,
               fontSize: Int, pageSize: Int, expanded: Bool, vertical: Bool = false,
               hasMoreBeyondCandidates: Bool = false, show: Bool = true,
               animate: Bool = false) {
    guard !candidates.isEmpty else { orderOut(nil); return }
    layingOut = true
    defer { layingOut = false }
    let presentationChanged = self.expanded != expanded
    // A collapsed menu can be any page of the grid, including a final
    // partial page completed by Rime. Keep the same anchor across the toggle.
    let sameCandidates = self.candidates == candidates ||
      (presentationChanged && self.selectedIndex == highlighted &&
       candidates.contains { $0.index == highlighted && self.candidates.contains($0) })
    let sameContext = sameCandidates && self.caretRect == caretRect &&
      self.fontSize == fontSize && self.pageSize == max(1, pageSize) && self.vertical == vertical
    let selectionChanged = self.selectedIndex != highlighted
    self.candidates = candidates
    self.selectedIndex = highlighted
    self.caretRect = caretRect
    self.fontSize = fontSize
    self.pageSize = max(1, pageSize)
    self.expanded = expanded
    self.vertical = vertical
    let pointSize = CGFloat(fontSize)
    let rowHeight = max(28, pointSize + 10)
    let screen = visibleScreen(caretRect)
    let maxWidth = screen.width
    // Reserve the chevron's entire hit region, even for the last candidate.
    let chromeWidth = QingTypeCandidateMetrics.chromeWidth
    let measure: (String) -> CGFloat = { self.measureTextWidth($0, pointSize: pointSize) }
    let pageStart: Int
    let row: [QingTypeCandidate]
    let widths: [CGFloat]
    let width: CGFloat
    let grid: ExpandedCandidateLayout?
    if expanded {
      let layout = ExpandedCandidateLayout(candidates: candidates, pointSize: pointSize,
                                           rowHeight: rowHeight, maxWidth: maxWidth, measureWidth: measure)
      grid = layout
      pageStart = 0
      row = []
      widths = []
      width = layout.width
    } else if vertical {
      grid = nil
      let offset = candidates.firstIndex { $0.index == highlighted } ?? 0
      let capacity = stackCapacity(pageSize: self.pageSize, rowHeight: rowHeight, caret: caretRect, screen: screen)
      pageStart = offset / capacity * capacity
      row = Array(candidates.dropFirst(pageStart).prefix(capacity))
      widths = row.map { max(36, measure($0.text) + 25) }
      width = min(maxWidth, max(160, (widths.max() ?? 100) + chromeWidth))
    } else {
      grid = nil
      let compact = CollapsedCandidateLayout(candidates: candidates, highlighted: highlighted, pointSize: pointSize,
                                             pageSize: self.pageSize, screenWidth: screen.width, measureWidth: measure)
      pageStart = compact.start
      row = compact.candidates
      widths = compact.widths
      width = compact.width
    }
    expandedLayout = grid
    columns = expanded ? 6 : (vertical ? 1 : row.count)
    let headerCount = grid?.headerCount ?? row.count
    hasMoreCandidates = candidates.count > headerCount || hasMoreBeyondCandidates
    let bodyRows = grid?.bodyRows ?? 0
    let inset = QingTypeCandidateMetrics.verticalInset
    let room = QingTypeCandidatePlacement.availableHeight(caret: caretRect, screen: screen)
    let bodyHeight = min(CGFloat(min(4, bodyRows)) * rowHeight, max(0, room - rowHeight - inset * 2))
    let height = (expanded ? rowHeight + bodyHeight : (vertical ? rowHeight * CGFloat(row.count) : rowHeight)) + inset * 2
    // Once expansion needs the upper side, keep that side while the input
    // context is unchanged. A shorter capsule must not jump below the caret
    // again on collapse or an otherwise identical refresh.
    let frame = QingTypeCandidatePlacement.frame(size: NSSize(width: width, height: height), caret: caretRect,
                                                screen: screen, preferAbove: sameContext && isVisible && placedAbove)
    placedAbove = frame.minY >= caretRect.maxY
    // An explicit disclosure also animates when its destination is above the
    // caret. Typing and caret/app changes still settle immediately.
    let willAnimate = animate && presentationChanged && sameContext && show && isVisible && !reduceMotion()
    stopTransition()
    if !willAnimate && self.frame != frame { setFrame(frame, display: false) }
    appearance = NSApp.effectiveAppearance
    setAccessibilityLabel(expanded ? "展开的清言候选" : "清言候选")
    let style = "\(fontSize):\(pageSize):\(expanded):\(vertical):\(pageStart):\(width):\(height):\(hasMoreCandidates)"
    let rebuild = renderedCandidates != candidates || renderedStyle != style
    var movingViews: [(NSView, NSRect)] = []
    let duration = expanded ? 0.18 : 0.14
    if rebuild {
      renderedCandidates = candidates
      renderedStyle = style
      let oldCells = cells
      // Keep one surface throughout the transition. New rows are revealed by
      // clipping as the window grows; glyphs are never stretched as a bitmap.
      header.subviews.forEach { $0.removeFromSuperview() }
      divider.removeFromSuperview()
      let radius = expanded ? 16 : (vertical ? 12 : height / 2)
      let previousRadius = backdrop.layer?.presentation()?.cornerRadius ?? backdrop.layer?.cornerRadius ?? radius
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      backdrop.layer?.cornerRadius = radius
      CATransaction.commit()
      if willAnimate {
        let rounding = CABasicAnimation(keyPath: "cornerRadius")
        rounding.fromValue = previousRadius
        rounding.toValue = radius
        rounding.duration = duration
        rounding.timingFunction = CAMediaTimingFunction(name: .easeOut)
        backdrop.layer?.add(rounding, forKey: "disclosureRadius")
      }
      header.frame = NSRect(x: 0, y: inset, width: width, height: expanded ? rowHeight : height - inset * 2)
      header.rowHeight = rowHeight
      header.needsDisplay = true
      let body = CandidateRowsView(frame: NSRect(x: 0, y: 0, width: width, height: CGFloat(bodyRows) * rowHeight))
      body.rowHeight = rowHeight
      if expanded {
        scroll.frame = NSRect(x: 0, y: rowHeight + inset, width: width, height: bodyHeight)
        scroll.documentView = body
        backdrop.addSubview(scroll)
      } else if !willAnimate {
        scroll.removeFromSuperview()
        scroll.documentView = nil
      }
      cells = []
      cellFrames = []
      allCellFrames = []
      let displayed = expanded ? candidates : row
      numberedCandidates = Array(displayed.prefix(headerCount))
      let leading = QingTypeCandidateMetrics.leading
      var x = leading
      for (index, candidate) in displayed.enumerated() {
        let inHeader = !expanded || index < headerCount
        let number = inHeader ? index + 1 : nil
        let reused = willAnimate && inHeader ? oldCells.first {
          $0.candidate == candidate && $0.number == number && $0.pointSize == pointSize
        } : nil
        let cell = reused ?? acquireCell()
        if reused == nil { cell.configure(candidate, number: number, pointSize: pointSize) }
        let previousFrame = cell.frame
        if let grid {
          cell.frame = grid.items[index].frame.offsetBy(dx: 0, dy: inHeader ? 0 : -rowHeight)
        } else if vertical {
          cell.frame = NSRect(x: leading, y: CGFloat(index) * rowHeight, width: width - chromeWidth, height: rowHeight)
        } else {
          cell.frame = NSRect(x: x, y: 0, width: widths[index], height: rowHeight)
          x += widths[index]
        }
        let targetFrame = cell.frame
        if reused != nil {
          cell.frame = previousFrame
          movingViews.append((cell, targetFrame))
        }
        cell.onPick = { [weak self, weak cell] index in
          guard let self, let cell, self.cells.contains(where: { $0 === cell }) else { return }
          self.onPick?(index)
        }
        cell.onHover = { [weak self, weak cell] index in
          guard let self, let cell, self.cells.contains(where: { $0 === cell }) else { return }
          self.highlight(index, scrollToSelection: false)
        }
        (inHeader ? header : body).addSubview(cell)
        cells.append(cell)
        allCellFrames.append(targetFrame.offsetBy(dx: 0, dy: inset + (inHeader ? 0 : rowHeight)))
        if inHeader { cellFrames.append(targetFrame.offsetBy(dx: 0, dy: inset)) }
      }
      toggleFrame = .zero
      if let toggle = disclosureButton, expanded || hasMoreCandidates {
        toggle.toolTip = expanded ? "收起候选（Esc）" : "展开候选（↓）"
        toggle.setAccessibilityLabel(expanded ? "收起候选" : "展开候选")
        toggleFrame = NSRect(x: width - leading - QingTypeCandidateMetrics.accessoryWidth, y: inset,
                             width: QingTypeCandidateMetrics.accessoryWidth, height: rowHeight)
        if willAnimate { movingViews.append((toggle, toggleFrame)) }
        else { toggle.frame = toggleFrame; toggle.frameCenterRotation = expanded ? 180 : 0 }
        if !expanded && !vertical {
          divider.frame = NSRect(x: toggleFrame.minX, y: 4.5, width: 0.5, height: max(0, height - 9))
          backdrop.addSubview(divider)
        }
        backdrop.addSubview(toggle)
      } else { disclosureButton?.removeFromSuperview() }
      recycleDetached(oldCells)
    }
    updateHighlight(scrollToSelection: rebuild || selectionChanged)
    if willAnimate {
      isTransitioning = true
      let id = transitionID
      NSAnimationContext.runAnimationGroup({ context in
        context.duration = duration
        context.timingFunction = CAMediaTimingFunction(name: .easeOut)
        self.animator().setFrame(frame, display: true)
        for (view, target) in movingViews { view.animator().frame = target }
        self.disclosureButton?.animator().frameCenterRotation = expanded ? 180 : 0
      }, completionHandler: { [weak self] in
        guard let self, self.transitionID == id else { return }
        self.isTransitioning = false
        if !self.expanded {
          self.scroll.removeFromSuperview()
          self.scroll.documentView = nil
        }
      })
    }
    if show {
      // The system or a manual launch may have hidden the service. Restore
      // only on a real presentation, without taking focus from the IMK client.
      let wasHidden = NSApp.isHidden
      if wasHidden { NSApp.unhideWithoutActivation() }
      if wasHidden || !isVisible { orderFrontRegardless() }
    }
  }

  private func stopTransition() {
    transitionID += 1
    guard isTransitioning else { return }
    isTransitioning = false
    // AppKit documents a zero-duration animator assignment as cancellation;
    // a later completion must never remove a newer session's rows.
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0
      self.animator().setFrame(self.frame, display: false)
      for cell in self.cells { cell.animator().frame = cell.frame }
      if let toggle = self.disclosureButton {
        toggle.animator().frame = toggle.frame
        toggle.animator().frameCenterRotation = toggle.frameCenterRotation
      }
    }
    backdrop.layer?.removeAnimation(forKey: "disclosureRadius")
  }

  override func orderOut(_ sender: Any?) {
    stopTransition()
    // Invalidate retained controls and their number mapping across sessions.
    let retired = cells
    cells = []
    candidates = []
    numberedCandidates = []
    renderedCandidates = []
    expandedLayout = nil
    scroll.documentView = nil
    header.subviews.forEach { $0.removeFromSuperview() }
    divider.removeFromSuperview()
    recycleDetached(retired)
    widthCache.removeAll(keepingCapacity: false)
    hasMoreCandidates = false
    super.orderOut(sender)
  }

  @objc private func toggle() { onToggle?() }

  @objc private func viewportChanged(_ notification: Notification) {
    ensureVisibleSelection()
  }

  // Track manual scrolling independently of mouse movement. The fixed
  // header never scrolls. Prefer a complete row over a clipped edge.
  func ensureVisibleSelection() {
    guard expanded, !layingOut, let body = scroll.documentView,
          let selected = cells.first(where: { $0.candidate.index == selectedIndex }),
          selected.superview === body else { return }
    let viewport = scroll.contentView.bounds
    guard !viewport.intersects(selected.frame) else { return }
    let visible = cells.first { $0.superview === body && viewport.contains($0.frame) }
    if let next = visible ?? cells.first { highlight(next.candidate.index, scrollToSelection: false) }
  }

  private func updateHighlight(scrollToSelection: Bool) {
    cells.forEach { $0.selectedCandidate = $0.candidate.index == selectedIndex }
    if scrollToSelection, let cell = cells.first(where: { $0.candidate.index == selectedIndex }), cell.superview === scroll.documentView {
      cell.scrollToVisible(cell.bounds)
    }
  }

  func highlight(_ index: Int, scrollToSelection: Bool = true) {
    guard candidates.contains(where: { $0.index == index }), index != selectedIndex else { return }
    selectedIndex = index
    // Selection stays in the UI until commit; hovering must not change Rime's
    // page and cause a new snapshot to start halfway through the grid.
    if !expanded && !cells.contains(where: { $0.candidate.index == index }) {
      present(candidates: candidates, highlighted: index, caretRect: caretRect, fontSize: fontSize,
              pageSize: pageSize, expanded: false, vertical: vertical, show: isVisible)
    } else { updateHighlight(scrollToSelection: scrollToSelection) }
    onHighlight?(index)
  }

  func move(horizontal: Int, vertical: Int) {
    guard let offset = candidates.firstIndex(where: { $0.index == selectedIndex }) else { return }
    if let grid = expandedLayout, vertical != 0 {
      let current = grid.items[offset]
      let row = current.row + vertical
      let options = grid.items.indices.filter { grid.items[$0].row == row }
      if let next = options.min(by: { abs(grid.items[$0].frame.midX - current.frame.midX) < abs(grid.items[$1].frame.midX - current.frame.midX) }) {
        highlight(candidates[next].index)
      }
      return
    }
    let next = min(candidates.count - 1, max(0, offset + horizontal + vertical * (self.vertical ? 1 : max(1, columns))))
    highlight(candidates[next].index)
  }
  func pickSelected() {
    ensureVisibleSelection()
    guard candidates.contains(where: { $0.index == selectedIndex }) else { return }
    onPick?(selectedIndex)
  }
  func pickNumber(_ number: Int) -> Bool {
    guard number > 0, number <= numberedCandidates.count else { return false }
    onPick?(numberedCandidates[number - 1].index)
    return true
  }
}

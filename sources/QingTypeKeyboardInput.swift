import Foundation

enum QingTypeKeyboardInput {
  // IMK may end the same composition twice. Rime also returns a non-nil
  // pointer for an idle session. Inserting "" would replace the host selection.
  static func finishComposition(api: RimeApi_stdbool, session: RimeSessionId) -> String? {
    guard session != 0, let input = api.get_input(session), input.pointee != 0 else { return nil }
    let raw = String(cString: input)
    defer { api.clear_composition(session) }

    var context = RimeContext_stdbool.rimeStructInit()
    guard api.get_context(session, &context) else { return raw }
    let partial = context.composition.sel_start > 0
    _ = api.free_context(&context)
    guard partial else { return raw }

    // Like an ordinary Return, commit_raw_input keeps confirmed segments
    // and the unconverted suffix. get_input alone loses every confirmed word.
    let key = prepare(api: api, session: session, key: UInt32(XK_Return), modifiers: 0)
    _ = api.process_key(session, Int32(key), 0)
    var result = RimeCommit.rimeStructInit()
    guard api.get_commit(session, &result) else { return raw }
    defer { _ = api.free_commit(&result) }
    guard let text = result.text, text.pointee != 0 else { return raw }
    return String(cString: text)
  }

  static func prepare(api: RimeApi_stdbool, session: RimeSessionId, key: UInt32, modifiers: UInt32) -> UInt32 {
    let passThrough = kReleaseMask.rawValue | kControlMask.rawValue | kAltMask.rawValue | kSuperMask.rawValue
    guard modifiers & passThrough == 0,
          key == UInt32(XK_Return) || key == UInt32(XK_KP_Enter),
          let input = api.get_input(session), input.pointee != 0 else { return key }
    // Rime's raw/script Return commits only up to the caret, then clears the
    // entire composition. Include the suffix before committing. The expanded
    // candidate presenter handles its own Return before reaching this path.
    api.set_caret_pos(session, strlen(input))
    // An empty keypad Enter still reaches the app unchanged. With a pending
    // composition it must finish input, just like the main Return key.
    return UInt32(XK_Return)
  }
}

struct QingTypeKeyBindings {
  private var digitPatterns = [NSRegularExpression]()

  mutating func addDigitPattern(_ pattern: String) {
    if let expression = try? NSRegularExpression(pattern: pattern) {
      digitPatterns.append(expression)
    }
  }

  // Match the prospective input, including edits in the middle. Only an
  // entire matching code can take priority over a numbered candidate.
  func acceptsDigit(_ digit: String, api: RimeApi_stdbool, session: RimeSessionId) -> Bool {
    guard !digitPatterns.isEmpty, let input = api.get_input(session), input.pointee != 0 else { return false }
    var code = String(cString: input)
    guard let caret = QingTypeInputSafety.utf8Index(in: code, offset: api.get_caret_pos(session)) else { return false }
    code.insert(contentsOf: digit, at: caret)
    let range = NSRange(code.startIndex..., in: code)
    return digitPatterns.contains { $0.firstMatch(in: code, options: .anchored, range: range)?.range == range }
  }

  private struct Binding {
    let up: Bool
    let requiresPaging: Bool
  }
  private var bindings: [String: Binding] = [:]

  mutating func add(accept: String, send: String, condition: String) {
    guard ["has_menu", "paging", "composing", "always"].contains(condition),
          send == "Page_Up" || send == "Page_Down" else { return }
    bindings[accept] = Binding(up: send == "Page_Up", requiresPaging: condition == "paging")
  }

  func direction(key: UInt32, modifiers: UInt32, paged: Bool) -> Bool? {
    guard !bindings.isEmpty else { return nil }
    let name: String
    switch (Int32(key), modifiers) {
    case (XK_minus, 0): name = "minus"
    case (XK_equal, 0): name = "equal"
    case (XK_comma, 0): name = "comma"
    case (XK_period, 0): name = "period"
    case (XK_bracketleft, 0): name = "bracketleft"
    case (XK_bracketright, 0): name = "bracketright"
    case (XK_y, kControlMask.rawValue): name = "Control+y"
    case (XK_v, kAltMask.rawValue): name = "Alt+v"
    case (XK_v, kControlMask.rawValue): name = "Control+v"
    default: return nil
    }
    guard let binding = bindings[name], paged || !binding.requiresPaging else { return nil }
    return binding.up
  }
}

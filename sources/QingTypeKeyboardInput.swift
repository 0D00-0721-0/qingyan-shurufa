import Foundation

enum QingTypeKeyboardInput {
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

struct QingTypePagingBindings {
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

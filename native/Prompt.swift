#if os(macOS)
import AppKit

func activateApplication(_ app: NSRunningApplication) {
  if #available(macOS 14.0, *) {
    app.activate()
  } else {
    app.activate(options: [.activateIgnoringOtherApps])
  }
}
func activateSelf() {
  if #available(macOS 14.0, *) {
    NSApp.activate()
  } else {
    NSApp.activate(ignoringOtherApps: true)
  }
}

// The prompt UI the engine asks for. The engine computes the completion and
// history lists once, when the prompt opens; this file owns the input and
// answers with one promptResult event per prompt. Keys are intercepted at the
// panel's sendEvent, before the field editor sees them, so Tab, the arrows,
// Return and the cancel keys never reach normal text editing.

// X11 colour names the default XPConfig and common configs use, plus the
// greyNN/grayNN percentage grays. #rrggbb goes through BorderOverlay.parse.
// Anything else is refused and the caller's fallback is used.
func promptColor(_ spec: String) -> NSColor? {
  let text = spec.trimmingCharacters(in: .whitespaces)
  if text.hasPrefix("#") { return BorderOverlay.parse(text) }
  let name = text.lowercased()
  for prefix in ["grey", "gray"] where name.hasPrefix(prefix) {
    let digits = name.dropFirst(prefix.count)
    if digits.isEmpty { return promptGray(50) }
    if let n = Int(digits), (0...100).contains(n) { return promptGray(Double(n)) }
  }
  func pure(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
    NSColor(
      srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
  }
  switch name {
  case "black": return .black
  case "white": return .white
  case "red": return pure(255, 0, 0)
  case "green": return pure(0, 255, 0)
  case "blue": return pure(0, 0, 255)
  case "cyan": return pure(0, 255, 255)
  case "magenta": return pure(255, 0, 255)
  case "yellow": return pure(255, 255, 0)
  case "orange": return pure(255, 165, 0)
  default: return nil
  }
}
private func promptGray(_ percent: Double) -> NSColor {
  let v = CGFloat(percent / 100)
  return NSColor(srgbRed: v, green: v, blue: v, alpha: 1)
}

// Pure prompt policy, separated from the panel so it can be tested.
enum PromptPolicy {
  // The last word and everything before it, as XMonad.Prompt's getLastWord
  // and skipLastWord see it: the prefix keeps the separating spaces, so
  // prefix + word is always the input. Backslash-escaped spaces inside a
  // word are not honoured here; they are rare in typed command lines.
  static func splitLastWord(_ s: String) -> (prefix: String, word: String) {
    guard let idx = s.lastIndex(of: " ") else { return ("", s) }
    return (String(s[...idx]), String(s[s.index(after: idx)...]))
  }
  // Case-insensitive by default; caseSensitive matches XMonad.Prompt's
  // ComplCaseSensitivity.
  static func matches(_ word: String, in list: [String], caseSensitive: Bool) -> [String] {
    guard !word.isEmpty else { return list }
    if caseSensitive { return list.filter { $0.hasPrefix(word) } }
    let lower = word.lowercased()
    return list.filter { $0.lowercased().hasPrefix(lower) }
  }
  // One Tab press. The list freezes at the first Tab after typing and is
  // cycled while the user keeps pressing Tab, as upstream's cached completion
  // list does; any other key resets it (the controller clears the cache).
  // The position comes from the last word's place in the list, as upstream's
  // getNextOfLastWord does. Backward cycles the other way, which upstream's
  // single-mode prompt does not: its prevCompletionKey repeats the forward
  // step. A nil cache means nothing matched and the caller should beep.
  static func complete(
    _ input: String, completions: [String], caseSensitive: Bool, backward: Bool,
    cached: [String]?
  ) -> (input: String, cache: [String]?) {
    let parts = splitLastWord(input)
    let list = cached ?? matches(parts.word, in: completions, caseSensitive: caseSensitive)
    guard !list.isEmpty else { return (input, cached) }
    let ni: Int
    if let i = list.firstIndex(of: parts.word) {
      ni = backward
        ? (i == 0 ? list.count - 1 : i - 1)
        : (i >= list.count - 1 ? 0 : i + 1)
    } else {
      ni = backward ? list.count - 1 : 0
    }
    return (parts.prefix + list[ni], list)
  }
  // One arrow press through the history, newest entry first. The caller keeps
  // the draft: it saves the typed text before the first Up, and this restores
  // it on the Down that leaves the history at the top.
  static func historyStep(
    history: [String], index: Int?, draft: String, down: Bool
  ) -> (text: String, index: Int?) {
    guard !history.isEmpty else { return ("", index) }
    if down {
      guard let i = index else { return ("", nil) }
      if i == 0 { return (draft, nil) }
      return (history[i - 1], i - 1)
    }
    let i = min((index ?? -1) + 1, history.count - 1)
    return (history[i], i)
  }
  // The panel frame for a request on a screen. The centerY fraction is from
  // the top, as X11 counts y; the panel is clamped inside the screen.
  static func frame(position: PromptPosition, height: Int, screen: NSRect) -> NSRect {
    let h = max(CGFloat(height), 18)
    switch position.kind {
    case .top:
      return NSRect(x: screen.minX, y: screen.maxY - h, width: screen.width, height: h)
    case .bottom:
      return NSRect(x: screen.minX, y: screen.minY, width: screen.width, height: h)
    case .centered:
      let w = min(max((position.width ?? 0.4) * screen.width, 200), screen.width)
      let cy = min(max(position.centerY ?? 0.5, 0), 1)
      let x = screen.minX + (screen.width - w) / 2
      let y = min(max(screen.minY + (1 - cy) * screen.height - h / 2, screen.minY), screen.maxY - h)
      return NSRect(x: x, y: y, width: w, height: h)
    }
  }
  // The config's font string, mostly "xft:<family>-<size>", mapped to a
  // macOS font. Unknown families and unparsable strings fall back to a
  // monospaced system font at the parsed size or 12pt.
  static func font(_ spec: String) -> NSFont {
    var text = spec.trimmingCharacters(in: .whitespaces)
    if text.hasPrefix("xft:") { text = String(text.dropFirst(4)) }
    var size: CGFloat?
    if let i = text.range(of: ":pixelsize=") {
      size = Double(text[i.upperBound...]).flatMap { ($0 >= 6 && $0 <= 96) ? $0 : nil }
      text = String(text[..<i.lowerBound])
    }
    if size == nil, let dash = text.lastIndex(of: "-") {
      let tail = text[text.index(after: dash)...]
      if let n = Double(tail), n >= 6, n <= 96 {
        size = n
        text = String(text[..<dash])
      }
    }
    let family = text.trimmingCharacters(in: .whitespaces)
    let pt = size ?? 12
    if !family.isEmpty {
      switch family.lowercased() {
      case "monospace", "mono", "fixed":
        if let f = NSFont(name: "Menlo", size: pt) { return f }
      case "sans", "sans-serif":
        return NSFont.systemFont(ofSize: pt)
      default:
        if let f = NSFont(name: family, size: pt) { return f }
        let descriptor = NSFontDescriptor(fontAttributes: [.family: family])
        if let f = NSFont(descriptor: descriptor, size: pt) { return f }
      }
    }
    return NSFont.monospacedSystemFont(ofSize: pt, weight: .regular)
  }
}

// The borderless panel that carries the prompt. Key events are offered to
// the controller before normal dispatch, so the prompt's keys never reach
// the field editor.
final class PromptPanel: NSPanel {
  var keyHandler: ((NSEvent) -> Bool)?  // true = consumed here
  // A borderless panel is not key by default. The prompt must take the
  // keyboard: the event tap passes keys through while it is open.
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, let keyHandler, keyHandler(event) { return }
    super.sendEvent(event)
  }
}

// The prompt's own border, stroked inside the panel's background.
final class PromptContentView: NSView {
  var borderColor: NSColor = .white
  var borderWidth: CGFloat = 0
  override func draw(_ dirtyRect: NSRect) {
    guard borderWidth > 0 else { return }
    borderColor.setStroke()
    let path = NSBezierPath(rect: bounds.insetBy(dx: borderWidth / 2, dy: borderWidth / 2))
    path.lineWidth = borderWidth
    path.stroke()
  }
}

final class PromptController {
  // One call per show: the prompt's id and the text, nil on cancel.
  var onResult: ((Int, String?) -> Void)?
  // Fires when the panel opens or closes, so the keyboard tap can pass
  // everything through while the prompt owns the keyboard.
  var onOpenChanged: ((Bool) -> Void)?
  private var panel: PromptPanel?
  private var field: NSTextField?
  private var requestId: Int?
  private var completions: [String] = []
  private var history: [String] = []
  private var caseSensitive = true
  // The completion list frozen at the first Tab after typing; any other key
  // clears it, as upstream's cached completions do.
  private var complCache: [String]?
  private var historyIndex: Int?
  private var draft = ""
  private var previousApp: NSRunningApplication?

  var isOpen: Bool { panel != nil }

  func show(_ request: PromptRequest) {
    // A second prompt replaces the first: the engine keeps only one pending
    // continuation anyway, so the old one is answered by nobody.
    dismiss()
    guard
      let screen =
        NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
        ?? NSScreen.main ?? NSScreen.screens.first
    else { return }
    requestId = request.id
    completions = request.completions
    history = request.history
    caseSensitive = request.caseSensitive
    complCache = nil
    historyIndex = nil
    draft = ""
    let font = PromptPolicy.font(request.font)
    let border = CGFloat(max(request.borderWidth, 0))
    let inset = border + 4
    // X11 draws the prompt inside the configured height; AppKit needs the
    // font's full line box, so grow a too-small request instead of clipping.
    let lineHeight = ceil(font.ascender - font.descender) + 2
    let height = max(CGFloat(request.height), lineHeight + 2 * inset)
    let frame = PromptPolicy.frame(
      position: request.position, height: Int(ceil(height)), screen: screen.frame)
    let panel = PromptPanel(
      contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.isMovable = false
    panel.isReleasedWhenClosed = false
    panel.hasShadow = true
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    let content = PromptContentView(frame: NSRect(origin: .zero, size: frame.size))
    if let bg = promptColor(request.bgColor) {
      panel.backgroundColor = bg
    } else {
      panel.backgroundColor = .clear
      let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
      effect.material = .hudWindow
      effect.blendingMode = .behindWindow
      effect.state = .followsWindowActiveState
      effect.autoresizingMask = [.width, .height]
      content.addSubview(effect)
    }
    content.borderColor = promptColor(request.borderColor) ?? .white
    content.borderWidth = border
    content.autoresizingMask = [.width, .height]
    let fg = promptColor(request.fgColor) ?? NSColor(white: 0.8, alpha: 1)
    let labelWidth = min(
      ceil((request.text as NSString).size(withAttributes: [.font: font]).width),
      max(frame.width - 2 * inset - 40, 0))
    let label = NSTextField(labelWithString: request.text)
    label.font = font
    label.textColor = fg
    label.lineBreakMode = .byClipping
    label.frame = NSRect(
      x: inset, y: (frame.height - lineHeight) / 2,
      width: labelWidth, height: lineHeight)
    content.addSubview(label)
    let field = NSTextField(frame: NSRect(
      x: inset + labelWidth, y: (frame.height - lineHeight) / 2,
      width: max(frame.width - 2 * inset - labelWidth, 40), height: lineHeight))
    field.isBezeled = false
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.isEditable = true
    field.isSelectable = true
    field.textColor = fg
    field.font = font
    (field.cell as? NSTextFieldCell)?.usesSingleLineMode = true
    (field.cell as? NSTextFieldCell)?.wraps = false
    (field.cell as? NSTextFieldCell)?.isScrollable = true
    field.stringValue = request.initial
    content.addSubview(field)
    panel.contentView = content
    panel.keyHandler = { [weak self] event in self?.handleKey(event) ?? false }
    self.panel = panel
    self.field = field
    previousApp = NSWorkspace.shared.frontmostApplication.flatMap {
      $0.processIdentifier == getpid() ? nil : $0
    }
    activateApp()
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(field)
    if !request.initial.isEmpty {
      // The initial text starts selected, as the X11 prompt's does.
      let length = (request.initial as NSString).length
      field.currentEditor()?.selectedRange = NSRange(location: 0, length: length)
    }
    onOpenChanged?(true)
  }

  // Close without answering: the session is over (pause, recompile, engine
  // restart) and the engine will not read a result.
  func close() {
    guard requestId != nil else { return }
    dismiss()
  }

  private func dismiss() {
    guard let panel = panel else { return }
    panel.orderOut(nil)
    self.panel = nil
    field = nil
    requestId = nil
    completions = []
    history = []
    complCache = nil
    historyIndex = nil
    onOpenChanged?(false)
    if let previous = previousApp, previous.processIdentifier != getpid() {
      activateApplication(previous)
    }
    previousApp = nil
  }

  private func finish(_ text: String?) {
    guard let id = requestId else { return }
    dismiss()
    onResult?(id, text)
  }

  private func handleKey(_ event: NSEvent) -> Bool {
    guard let field = field, requestId != nil else { return false }
    let code = UInt16(event.keyCode)
    let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
    switch (code, flags) {
    case (53, _): finish(nil)  // Esc
    case (5, .control), (33, .control): finish(nil)  // Ctrl-G, Ctrl-[
    case (36, _), (76, _): finish(field.stringValue)  // Return, KP_Enter
    case (125, []): stepHistory(field, down: false)  // Up
    case (126, []): stepHistory(field, down: true)  // Down
    case (48, []): cycleCompletion(field, backward: false)  // Tab
    case (48, .shift): cycleCompletion(field, backward: true)  // Shift-Tab
    default:
      // Any other key is typing: the frozen completion list is stale.
      complCache = nil
      return false
    }
    return true
  }

  private func cycleCompletion(_ field: NSTextField, backward: Bool) {
    let result = PromptPolicy.complete(
      field.stringValue, completions: completions, caseSensitive: caseSensitive,
      backward: backward, cached: complCache)
    guard result.cache != nil else {
      NSSound.beep()
      return
    }
    complCache = result.cache
    field.stringValue = result.input
    moveToEnd(of: field)
  }

  private func stepHistory(_ field: NSTextField, down: Bool) {
    // The draft is whatever the user typed before the history began.
    if historyIndex == nil && !down { draft = field.stringValue }
    let step = PromptPolicy.historyStep(
      history: history, index: historyIndex, draft: draft, down: down)
    historyIndex = step.index
    field.stringValue = step.text
    moveToEnd(of: field)
  }

  // The cursor goes to the end after a programmatic value change; the field
  // editor's selectedRange is in UTF-16 units.
  private func moveToEnd(of field: NSTextField) {
    let length = (field.stringValue as NSString).length
    field.currentEditor()?.selectedRange = NSRange(location: length, length: 0)
  }

  private func activateApp() {
    // The cooperative activation API can be refused while another app owns
    // activation; a prompt opened from a key must take the keyboard anyway.
    activateSelf()
  }
}
#endif
# FBKeyboardCore

`FBKeyboardCore` maps characters to USB HID keyboard usages (page `0x07`) without a simulator, device connection or keyboard-layout discovery. Callers supply the layout data and deliver the resulting key presses themselves.

- `KeyboardModifiers` holds left shift and left option. `usages` lists the held modifiers in press order: shift, then option. Release them in reverse order.
- `KeyboardStroke` is one key usage and its modifiers.
- `KeyboardUSLayoutMap.stroke(for:)` returns the unmodified or shifted key for a character in the US ANSI table, including line feed and tab, or `nil`. It has no fallback.
- `KeyboardLayoutMap(uchr:)` accepts trusted, HID-indexed `uchr` data, such as an iOS runtime's keyboard layouts. macOS layouts indexed by virtual key code are not interchangeable. The initializer rejects invalid table formats and truncated storage, but does not fully validate references between entries. It is not an untrusted-input validator; callers must establish the data source.
- `keystrokes(for:)` returns a direct key or a completed two-key dead-key sequence, or `nil`. Direct keys take precedence; fewer modifiers are preferred, with shift before option and lower usages breaking ties. A character with several scalars and no key of its own is mapped scalar by scalar only if every scalar can be mapped. Line feed and tab use Return and Tab.
- `text(typedBy:)` translates the complete sequence from an empty dead-key state, carrying state between strokes and converting Return's carriage return to line feed. Each call starts afresh. Callers compare this result with the requested text before sending a sequence that must have exact text parity.

Translation uses CoreServices `UCKeyTranslate`. Layout discovery, normalization, layout selection, fallback policy and event delivery belong to consumers. The unit tests use synthetic layout data and need no installed simulator runtime.

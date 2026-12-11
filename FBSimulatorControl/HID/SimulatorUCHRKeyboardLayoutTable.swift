/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

internal import FBKeyboardCore
import Foundation
import os

/// The hardware keyboard layouts of a simulator runtime, read from the layout data the guest
/// itself types with. Each layout's keys are read once, when the layout is first asked for.
final class SimulatorUCHRKeyboardLayoutTable: SimulatorKeyboardLayoutTable {

  private struct State {
    /// The file of each layout the runtime has, by the layout's name.
    var files: [String: String]?
    var keyMaps: [SimulatorKeyboardLayout: KeyboardLayoutMap] = [:]
    var inputModes: [String: InputModes] = [:]
  }

  /// What the runtime says of one language's input modes, by mode name unless noted.
  private struct InputModes {
    var hardwareLayouts: [String: [String]] = [:]
    var softwareLayouts: [String: [String]] = [:]
    /// The identifiers of the default input modes of each language or locale, such as `fr_CA`.
    var defaults: [String: [String]] = [:]
  }

  private let runtimeRoot: URL
  private let state = OSAllocatedUnfairLock(initialState: State())

  init(runtimeRoot: String) {
    self.runtimeRoot = URL(fileURLWithPath: runtimeRoot)
  }

  func keystrokes(for character: Character, layout: SimulatorKeyboardLayout) -> [SimulatorKeyStroke]? {
    keyMap(for: layout)?.keystrokes(for: character)
  }

  func text(typedBy strokes: [SimulatorKeyStroke], layout: SimulatorKeyboardLayout) -> String? {
    keyMap(for: layout)?.text(typedBy: strokes)
  }

  /// Whether the runtime has `layout`.
  func hasLayout(_ layout: SimulatorKeyboardLayout) -> Bool {
    keyMap(for: layout) != nil
  }

  /// The layout that `hw=Automatic` stands for in `inputMode`: the first hardware layout the
  /// runtime lists for the mode.
  func automaticLayout(for inputMode: SimulatorInputMode) -> SimulatorKeyboardLayout? {
    inputModes(forLanguage: inputMode.language)?.hardwareLayouts[inputMode.name]?.first.map(SimulatorKeyboardLayout.init(name:))
  }

  /// The software layout of `inputMode` where its identifier names none: the first the runtime
  /// lists for the mode.
  func defaultSoftwareLayout(for inputMode: SimulatorInputMode) -> String? {
    inputModes(forLanguage: inputMode.language)?.softwareLayouts[inputMode.name]?.first
  }

  /// The identifiers of the input modes a language such as `fr-CA` has by default, the most
  /// preferred first: those the runtime lists for the language in its region, or else for the
  /// language alone.
  func defaultInputModes(forLanguage language: String) -> [String] {
    // A language comes from the guest's preferences and goes into a path, as a mode's name does,
    // so it is held to what a mode's name can be.
    guard let name = SimulatorInputMode(identifier: language)?.name else {
      return []
    }
    var parts = name.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
    guard let base = parts.first, let defaults = inputModes(forLanguage: base)?.defaults else {
      return []
    }
    while !parts.isEmpty {
      if let modes = defaults[parts.joined(separator: "_")] {
        return modes
      }
      parts.removeLast()
    }
    return []
  }

  // MARK: - Private

  private var layoutsBundle: URL {
    runtimeRoot.appendingPathComponent("System/Library/KeyboardLayouts/USBKeyboardLayouts.bundle")
  }

  /// Only what was read is kept: a layout the runtime has, so that the names a caller asks for
  /// cannot grow the cache, and never a failure to read. The files are read outside the lock; two
  /// first askers of a layout both read it.
  private func keyMap(for layout: SimulatorKeyboardLayout) -> KeyboardLayoutMap? {
    let (files, known) = state.withLock { ($0.files, $0.keyMaps[layout]) }
    if let known {
      return known
    }
    guard let layoutFiles = files ?? loadLayoutFiles() else {
      return nil
    }
    if files == nil {
      state.withLock { $0.files = layoutFiles }
    }
    guard let file = layoutFiles[layout.name],
      let uchr = try? Data(contentsOf: layoutsBundle.appendingPathComponent("uchrs").appendingPathComponent(file)),
      let keyMap = KeyboardLayoutMap(uchr: uchr)
    else {
      return nil
    }
    state.withLock { $0.keyMaps[layout] = keyMap }
    return keyMap
  }

  private func inputModes(forLanguage language: String) -> InputModes? {
    if let known = state.withLock({ $0.inputModes[language] }) {
      return known
    }
    // A language with few modes has no bundle of its own and is described in the `mul` one.
    for bundle in [language, "mul"] {
      let url = runtimeRoot.appendingPathComponent("System/Library/TextInput/TextInput_\(bundle).bundle/InputMode_\(language).plist")
      guard let plist = Self.propertyList(at: url) else { continue }
      var inputModes = InputModes()
      for (name, mode) in plist["UIKeyboardSupportedInputModes"] as? [String: [String: Any]] ?? [:] {
        inputModes.hardwareLayouts[name] = mode["HWLayouts"] as? [String]
        inputModes.softwareLayouts[name] = mode["SWLayouts"] as? [String]
      }
      inputModes.defaults = plist["UIKeyboardDefaultLanguageInputModes"] as? [String: [String]] ?? [:]
      state.withLock { [inputModes] in $0.inputModes[language] = inputModes }
      return inputModes
    }
    return nil
  }

  private func loadLayoutFiles() -> [String: String]? {
    let layouts = Self.propertyList(at: layoutsBundle.appendingPathComponent("USBKeyboardLayouts.plist")) as? [String: [String: Any]]
    return layouts?.compactMapValues { $0["KeyLayoutFileName"] as? String }
  }

  private static func propertyList(at url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url) else {
      return nil
    }
    return unsafe (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
  }
}

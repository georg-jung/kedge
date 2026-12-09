// SPDX-License-Identifier: GPL-2.0-or-later
import KedgeCore
import SwiftUI

/// The password generator: in the entry editor (Use) and in its own window
/// (Copy). The options are kept in the app's settings, not in a database.
struct PasswordGeneratorView: View {
    /// Fills the editor's password; nil in the window, which copies instead.
    var onUse: ((String) -> Void)?

    @AppStorage("passwordGenerator") private var stored = Data()
    @State private var generator = PasswordGenerator()
    @State private var password: String?
    @FocusState private var editingCharacters: Bool
    @State private var appeared = Date.distantPast

    var body: some View {
        VStack(spacing: 0) {
            form
            if let onUse {
                HStack {
                    Spacer()
                    Button("Use Password") { if let password { onUse(password) } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(password == nil)
                        .accessibilityIdentifier("generator.use")
                        .layoutTag("generator.use")
                }
                .padding()
            }
        }
        .frame(width: 420)
        .onAppear {
            appeared = .now
            // A garbled length is ignored, so the form's messages cover the rest.
            if let saved = try? JSONDecoder().decode(PasswordGenerator.self, from: stored),
               PasswordGenerator.lengths.contains(saved.length), saved != generator {
                generator = saved // generates in onChange
            } else {
                regenerate()
            }
        }
        // macOS focuses the only text field, its text selected, when the window
        // becomes key, which is later when it's opened from the menu. Focus
        // that soon after opening is that, not a click: give it up.
        .onChange(of: editingCharacters) {
            if editingCharacters, Date.now.timeIntervalSince(appeared) < 1 { editingCharacters = false }
        }
        .onChange(of: generator) {
            stored = (try? JSONEncoder().encode(generator)) ?? Data()
            regenerate()
        }
    }

    private var form: some View {
        Form {
            Section {
                HStack {
                    Text(password ?? (generator.characterSets.isEmpty
                        ? String(localized: "Choose at least one kind of character.")
                        : String(localized: "Enter at least one usable special character, such as ! $ # %.")))
                        .font(password == nil ? .body : .body.monospaced())
                        .foregroundStyle(password == nil ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { regenerate() } label: { Label("Generate Another", systemImage: "arrow.clockwise") }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(password == nil)
                        .help("Generate Another")
                    if onUse == nil {
                        Button { if let password { Pasteboard.copy(password, secret: true) } } label: { Label("Copy", systemImage: "doc.on.doc") }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .keyboardShortcut(.defaultAction) // Return copies
                            .disabled(password == nil)
                            .help("Copy (Return)")
                    }
                }
                if password != nil {
                    LabeledContent { Text("\(Int(generator.entropyBits)) bits") } label: { Info("Strength") }
                        .help("Each bit doubles the number of guesses needed. Around 100 bits is out of reach of any attack, even offline.")
                }
            }
            Section {
                LabeledContent("Length") {
                    Stepper(value: $generator.length, in: PasswordGenerator.lengths) {
                        Text("\(generator.length)").monospacedDigit()
                    }
                }
                Toggle("Upper Case (A–Z)", isOn: $generator.upper)
                Toggle("Lower Case (a–z)", isOn: $generator.lower)
                Toggle("Digits (0–9)", isOn: $generator.digits)
                Toggle(isOn: $generator.special) { Info("Special Characters") }
                    .help("The default ! and $ are typed the same way (Shift-1, Shift-4) on US, UK and German keyboards, and unlike + % & = # they have no special meaning in web forms. Many sites require at least one.")
                if generator.special {
                    HStack {
                        // Monospace only the value: the label takes the field's font.
                        TextField(text: $generator.specialCharacters) { Info("Characters").font(.body) }
                            .font(.body.monospaced())
                            .focused($editingCharacters)
                            .help("ASCII punctuation and symbols only; anything else, such as a space, ü or €, is left out.")
                        Button("Reset") { generator.specialCharacters = PasswordGenerator.defaultSpecialCharacters }
                            .disabled(generator.specialCharacters == PasswordGenerator.defaultSpecialCharacters)
                    }
                }
                Toggle(isOn: $generator.easyToType) { Info("Easy to Read and Type") }
                    .help("Leaves out look-alikes (O 0, I l 1 |) and y and z, which swap places on German keyboards. For passwords you read off a screen or type on another computer.")
                Toggle(isOn: $generator.oneOfEach) { Info("At Least One of Each") }
                    .help("Every chosen kind appears at least once, as many sites require.")
            }
        }
        .formStyle(.grouped)
        // As tall as its rows, so the window and the popover fit them
        // instead of scrolling.
        .fixedSize(horizontal: false, vertical: true)
    }

    private func regenerate() { password = generator.generate() }
}

/// A row label with an ⓘ, a hint that the row explains itself on hover
/// (`.help` on the row, which VoiceOver reads as the hint).
private struct Info: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }
}

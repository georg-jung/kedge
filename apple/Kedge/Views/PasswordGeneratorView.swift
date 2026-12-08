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
                }
                .padding()
            }
        }
        .frame(width: 420)
        .onAppear {
            // A garbled length is ignored, so the form's messages cover the rest.
            if let saved = try? JSONDecoder().decode(PasswordGenerator.self, from: stored),
               PasswordGenerator.lengths.contains(saved.length), saved != generator {
                generator = saved // generates in onChange
            } else {
                regenerate()
            }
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
                    Button { regenerate() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .disabled(password == nil)
                        .help("Generate Another")
                    if onUse == nil {
                        Button { if let password { Pasteboard.copy(password, secret: true) } } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless)
                        .keyboardShortcut(.defaultAction) // Return, as before
                        .disabled(password == nil)
                        .help("Copy (Return)")
                    }
                }
                if password != nil {
                    LabeledContent {
                        Text("\(Int(generator.entropyBits)) bits")
                    } label: {
                        Info("Strength", "How many guesses it takes, in bits: each bit doubles them. Around 100 bits is beyond any attack, even against a stolen database file.")
                    }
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
                Toggle(isOn: $generator.special) {
                    Info("Special Characters", "The default ! and $ are on the same keys on US, UK and German keyboards, and unlike + % & = # they mean nothing in a web address or form, so sites that handle them carelessly still get them right. Many sites require at least one.")
                }
                if generator.special {
                    HStack {
                        // Monospace only the value: the label takes the field's font.
                        TextField(text: $generator.specialCharacters) {
                            Info("Characters", "Any ASCII punctuation and symbols. Others, such as letters, spaces, umlauts or €, are left out: they can be typed differently on other keyboards or changed by a site.").font(.body)
                        }
                            .font(.body.monospaced())
                        Button("Reset") { generator.specialCharacters = PasswordGenerator.defaultSpecialCharacters }
                            .disabled(generator.specialCharacters == PasswordGenerator.defaultSpecialCharacters)
                    }
                }
                Toggle(isOn: $generator.easyToType) {
                    Info("Easy to Read and Type", "Leaves out characters that look alike (O and 0, I, l, 1 and |) and the letters y and z, which German keyboards swap with English ones. For passwords you read off a screen or type on another computer.")
                }
                Toggle(isOn: $generator.oneOfEach) {
                    Info("At Least One of Each", "Every chosen kind appears at least once, as many sites require. Costs about one bit of strength.")
                }
            }
        }
        .formStyle(.grouped)
        // As tall as its rows, so the window and the popover fit them
        // instead of scrolling.
        .fixedSize(horizontal: false, vertical: true)
    }

    private func regenerate() { password = generator.generate() }
}

/// A row label with an ⓘ that explains it on hover.
private struct Info: View {
    let title: LocalizedStringKey
    let text: LocalizedStringKey

    init(_ title: LocalizedStringKey, _ text: LocalizedStringKey) {
        self.title = title
        self.text = text
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .help(text)
                .accessibilityLabel(text)
        }
    }
}

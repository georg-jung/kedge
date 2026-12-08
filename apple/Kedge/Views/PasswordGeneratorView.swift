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
        Form {
            Section {
                HStack {
                    Text(password ?? String(localized: "Choose more kinds of characters or a longer length."))
                        .font(password == nil ? .body : .body.monospaced())
                        .foregroundStyle(password == nil ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("generator.password")
                    Button { regenerate() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Generate Another")
                }
                LabeledContent("Strength", value: String(localized: "\(Int(generator.entropyBits)) bits"))
            }
            Section {
                LabeledContent("Length") {
                    HStack {
                        Slider(value: Binding(get: { Double(generator.length) }, set: { generator.length = Int($0) }),
                               in: 4...64, step: 1)
                        Stepper(value: $generator.length, in: 4...64) { Text("\(generator.length)").monospacedDigit() }
                    }
                }
                Toggle("Upper Case (A–Z)", isOn: $generator.upper)
                Toggle("Lower Case (a–z)", isOn: $generator.lower)
                Toggle("Digits (0–9)", isOn: $generator.digits)
                Toggle("Special Characters", isOn: $generator.special)
                if generator.special {
                    HStack {
                        TextField("Special Characters", text: $generator.specialCharacters).font(.body.monospaced())
                        Button("Reset") { generator.specialCharacters = PasswordGenerator.defaultSpecialCharacters }
                            .disabled(generator.specialCharacters == PasswordGenerator.defaultSpecialCharacters)
                    }
                }
                Toggle("Easy to Read and Type", isOn: $generator.easyToType)
                    .help("Leaves out O 0 I l 1 | and the letters y and z, which QWERTY and QWERTZ keyboards swap")
                Toggle("At Least One of Each", isOn: $generator.oneOfEach)
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                if let onUse {
                    Button("Use Password") { if let password { onUse(password) } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(password == nil)
                        .accessibilityIdentifier("generator.use")
                } else {
                    Button("Copy") { if let password { Pasteboard.copy(password, secret: true) } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(password == nil)
                }
            }
            .padding()
        }
        .frame(width: 420)
        .onAppear {
            if let saved = try? JSONDecoder().decode(PasswordGenerator.self, from: stored) { generator = saved }
            regenerate()
        }
        .onChange(of: generator) {
            stored = (try? JSONEncoder().encode(generator)) ?? Data()
            regenerate()
        }
    }

    private func regenerate() { password = generator.generate() }
}

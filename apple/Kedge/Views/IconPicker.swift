// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore
import SwiftUI
import UniformTypeIdentifiers

/// An entry's icon as the editor shows it: the chosen custom icon, or the
/// standard one.
struct EditorIcon: View {
    let icon: EditorForm.Icon
    /// The standard icon (PwIcon), shown when there's no custom icon.
    let standard: Int
    let index: SnapshotIndex

    var body: some View {
        switch icon {
        case .standard: Image(systemName: KeePassIcon.symbol(standard))
        case .custom(let id): ItemIcon(icon: standard, customIcon: id, customIcons: index.customIcons)
        case .image(let png):
            if let image = NSImage(data: png) {
                Image(nsImage: image).resizable().interpolation(.high).frame(width: 16, height: 16)
            }
        }
    }
}

/// The popover behind the editor's icon: one of the database's custom icons,
/// a new one from an image file or the pasteboard, or none (the standard
/// icon). Custom icons are managed nowhere else; a new one is added with the
/// edit, and only once (the engine reuses an icon with the same bytes).
struct IconPicker: View {
    @Binding var icon: EditorForm.Icon
    let index: SnapshotIndex
    let done: () -> Void
    @State private var failed = false

    private static let cell: CGFloat = 28
    private static let spacing: CGFloat = 4
    private static let columns = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if index.customIconOrder.isEmpty {
                Text("This database has no custom icons yet.")
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.cell), spacing: Self.spacing),
                                             count: Self.columns),
                              spacing: Self.spacing) {
                        ForEach(Array(index.customIconOrder.enumerated()), id: \.element) { position, id in
                            iconButton(id, number: position + 1)
                        }
                    }
                }
                .frame(width: gridWidth, height: gridHeight)
                .layoutTag("icon.grid")
            }
            if failed {
                Text("That image can't be used as an icon.")
                    .foregroundStyle(.red)
                    .font(.callout)
            }
            HStack {
                Button("Choose Image…", action: chooseImage)
                    .accessibilityIdentifier("icon.choose")
                    .layoutTag("icon.choose")
                // The system's Paste button: reading the pasteboard from a
                // button of our own could make macOS ask the user first.
                PasteButton(supportedContentTypes: [.image]) { providers in
                    guard let provider = providers.first else { return }
                    Task { @MainActor in use(await Self.image(from: provider)) }
                }
                .accessibilityIdentifier("icon.paste")
                .layoutTag("icon.paste")
                Spacer()
                Button("Use Standard Icon") { choose(.standard) }
                    .disabled(icon == .standard)
                    .accessibilityIdentifier("icon.standard")
                    .layoutTag("icon.standard")
            }
        }
        .frame(width: 340)
        .padding()
    }

    private var gridWidth: CGFloat {
        CGFloat(Self.columns) * Self.cell + CGFloat(Self.columns - 1) * Self.spacing
    }

    /// All rows up to six; more scroll.
    private var gridHeight: CGFloat {
        let rows = min((index.customIconOrder.count + Self.columns - 1) / Self.columns, 6)
        return CGFloat(rows) * Self.cell + CGFloat(max(rows - 1, 0)) * Self.spacing
    }

    private func iconButton(_ id: ItemID, number: Int) -> some View {
        Button { choose(.custom(id)) } label: {
            Label {
                Text("Custom Icon \(number)")
            } icon: {
                ItemIcon(icon: 0, customIcon: id, customIcons: index.customIcons)
            }
            .labelStyle(.iconOnly)
            .frame(width: Self.cell, height: Self.cell)
            .background(icon == .custom(id) ? Color.accentColor.opacity(0.3) : .clear, in: .rect(cornerRadius: 5))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(icon == .custom(id) ? .isSelected : [])
    }

    private func choose(_ choice: EditorForm.Icon) {
        icon = choice
        done()
    }

    private func use(_ image: NSImage?) {
        guard let png = image.flatMap(CustomIconImage.png(from:)) else {
            failed = true
            return
        }
        choose(.image(png))
    }

    private func chooseImage() {
        guard let url = FilePanels.chooseImage() else { return }
        use(NSImage(contentsOf: url))
    }

    private static func image(from provider: NSItemProvider) async -> NSImage? {
        let data: Data? = await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(for: .image) { @Sendable data, _ in
                continuation.resume(returning: data)
            }
        }
        return data.flatMap { NSImage(data: $0) }
    }
}

// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore
import SwiftUI
import UniformTypeIdentifiers

/// An entry's icon as the editor shows it.
struct EditorIcon: View {
    let icon: EditorForm.Icon
    let index: SnapshotIndex

    var body: some View {
        switch icon {
        case .standard(let id): Image(systemName: KeePassIcon.symbol(id))
        case .custom(let id): ItemIcon(icon: 0, customIcon: id, customIcons: index.customIcons)
        case .image(let new):
            Image(nsImage: new.image).resizable().interpolation(.high).frame(width: 16, height: 16)
        }
    }
}

/// The popover behind the editor's icon: one of KeePass's standard icons,
/// one of the database's custom icons, or a new custom icon from an image file,
/// the pasteboard (Paste button or ⌘V) or a drop. Custom icons are managed
/// nowhere else; a new one is added with the edit, and only once (the engine
/// reuses an icon with the same bytes).
struct IconPicker: View {
    @Binding var icon: EditorForm.Icon
    let index: SnapshotIndex
    let done: () -> Void
    @State private var failed = false
    @FocusState private var focused: Bool

    /// What Paste and drops take: image data, or an image file.
    private static let imageTypes: [UTType] = [.image, .fileURL]

    private static let cell: CGFloat = 28
    private static let spacing: CGFloat = 6
    private static let columns = 10
    private static let gridColumns = Array(repeating: GridItem(.fixed(cell), spacing: spacing), count: columns)
    /// Between the grids, and above the buttons.
    private static let gap: CGFloat = 12

    var body: some View {
        VStack(alignment: .leading, spacing: Self.gap) {
            ScrollView {
                VStack(spacing: Self.gap) {
                    grid("Standard Icons", identifier: "icon.standardIcons") {
                        ForEach(KeePassIcon.symbols.indices, id: \.self) { id in
                            iconButton(.standard(id), name: "Standard Icon \(id + 1)", identifier: "icon.standard.\(id)") {
                                Image(systemName: KeePassIcon.symbols[id])
                            }
                        }
                    }
                    if !index.customIconOrder.isEmpty {
                        Divider()
                        grid("Custom Icons", identifier: "icon.customIcons") {
                            ForEach(Array(index.customIconOrder.enumerated()), id: \.element) { position, id in
                                iconButton(.custom(id), name: "Custom Icon \(position + 1)", identifier: "icon.custom.\(position)") {
                                    ItemIcon(icon: 0, customIcon: id, customIcons: index.customIcons)
                                }
                            }
                        }
                    }
                }
            }
            .frame(width: Self.span(Self.columns), height: scrollHeight)
            .layoutTag("icon.grid")
            if failed {
                Text("That image can't be used as an icon.")
                    .foregroundStyle(.red)
                    .font(.callout)
            }
            HStack {
                Button("Choose Image…", action: chooseImage)
                    .accessibilityIdentifier("icon.choose")
                    .layoutTag("icon.choose")
                // The system's Paste button, like ⌘V and drops, reads only what
                // the user pastes: reading the pasteboard ourselves can make
                // macOS ask the user first.
                PasteButton(supportedContentTypes: Self.imageTypes) { paste($0) }
                    .labelStyle(.titleOnly) // like the button beside it, and as tall
                    .accessibilityIdentifier("icon.paste")
                    .layoutTag("icon.paste")
            }
        }
        .fixedSize() // as wide as the grid or the buttons, whichever is wider
        .padding()
        .onPasteCommand(of: Self.imageTypes) { paste($0) }
        .onDrop(of: Self.imageTypes, isTargeted: nil) { paste($0); return true }
        // Focused, so that ⌘V reaches it.
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
    }

    /// All rows of standard icons, and up to two rows of custom icons
    /// below them; with many custom icons (favicons for every entry), the
    /// rest scrolls, and the standard icons are in view first.
    private var scrollHeight: CGFloat {
        let standard = Self.span(Self.rows(KeePassIcon.symbols.count))
        let customRows = Self.rows(index.customIconOrder.count)
        guard customRows > 0 else { return standard }
        // Half of a third row shows, so that it's clear there are more.
        let custom = customRows > 2 ? Self.span(2) + Self.spacing + Self.cell / 2 : Self.span(customRows)
        return standard + Self.gap + 1 + Self.gap + custom // the divider, and the gaps around it
    }

    private static func rows(_ icons: Int) -> Int { (icons + columns - 1) / columns }

    /// The width or height of `cells` cells in a row or column, and the spacing between them.
    private static func span(_ cells: Int) -> CGFloat { CGFloat(cells) * cell + CGFloat(cells - 1) * spacing }

    private func grid(_ name: LocalizedStringKey, identifier: String, @ViewBuilder icons: () -> some View) -> some View {
        LazyVGrid(columns: Self.gridColumns, spacing: Self.spacing, content: icons)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(name)
            .accessibilityIdentifier(identifier)
    }

    private func iconButton(_ choice: EditorForm.Icon, name: LocalizedStringKey, identifier: String,
                            @ViewBuilder image: () -> some View) -> some View {
        Button { choose(choice) } label: {
            Label { Text(name) } icon: { image() }
                .labelStyle(.iconOnly)
                .frame(width: Self.cell, height: Self.cell)
                .background(icon == choice ? Color.accentColor.opacity(0.3) : .clear, in: .rect(cornerRadius: 5))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(icon == choice ? .isSelected : [])
    }

    private func choose(_ choice: EditorForm.Icon) {
        icon = choice
        done()
    }

    private func use(_ image: NSImage?) {
        guard let new = image.flatMap(CustomIconImage.icon(from:)) else {
            failed = true
            return
        }
        choose(.image(new))
    }

    private func paste(_ providers: [NSItemProvider]) {
        Task { use(await CustomIconImage.image(from: providers)) }
    }

    private func chooseImage() {
        guard let url = FilePanels.chooseImage() else { return }
        use(NSImage(contentsOf: url))
    }
}

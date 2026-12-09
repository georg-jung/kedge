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
        case .image(let new):
            Image(nsImage: new.image).resizable().interpolation(.high).frame(width: 16, height: 16)
        }
    }
}

/// The popover behind the editor's icon: one of the database's custom icons,
/// a new one from an image file, the pasteboard (Paste button or ⌘V) or a
/// drop, or none (the standard icon). Custom icons are managed nowhere else; a new one is added with the
/// edit, and only once (the engine reuses an icon with the same bytes).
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
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Custom Icons")
                    .accessibilityIdentifier("icon.grid")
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
                // The system's Paste button, like ⌘V and drops, reads only what
                // the user pastes: reading the pasteboard ourselves can make
                // macOS ask the user first.
                PasteButton(supportedContentTypes: Self.imageTypes) { paste($0) }
                    .accessibilityIdentifier("icon.paste")
                    .layoutTag("icon.paste")
                Spacer()
                Button("Use Standard Icon") { choose(.standard) }
                    .disabled(icon == .standard)
                    .accessibilityIdentifier("icon.standard")
                    .layoutTag("icon.standard")
            }
        }
        .frame(width: gridWidth)
        .padding()
        .onPasteCommand(of: Self.imageTypes) { paste($0) }
        .onDrop(of: Self.imageTypes, isTargeted: nil) { paste($0); return true }
        // Focused, so that ⌘V reaches it.
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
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
        guard let new = image.flatMap(CustomIconImage.icon(from:)) else {
            failed = true
            return
        }
        choose(.image(new))
    }

    private func paste(_ providers: [NSItemProvider]) {
        Task { use(await Self.image(from: providers)) }
    }

    /// The image pasted or dropped: image data, or an image file.
    private static func image(from providers: [NSItemProvider]) async -> NSImage? {
        for provider in providers {
            if let type = provider.registeredContentTypes.first(where: { $0.conforms(to: .image) }) {
                let data: Data? = await withCheckedContinuation { continuation in
                    _ = provider.loadDataRepresentation(for: type) { @Sendable data, _ in continuation.resume(returning: data) }
                }
                return data.flatMap { NSImage(data: $0) }
            }
            if provider.canLoadObject(ofClass: URL.self) {
                let url: URL? = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: URL.self) { @Sendable url, _ in continuation.resume(returning: url) }
                }
                return url.flatMap { $0.isFileURL ? NSImage(contentsOf: $0) : nil }
            }
        }
        return nil
    }

    private func chooseImage() {
        guard let url = FilePanels.chooseImage() else { return }
        use(NSImage(contentsOf: url))
    }
}

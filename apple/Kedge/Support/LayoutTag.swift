// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

#if DEBUG
/// The bounds of tagged views, collected as a preference. The layout tests
/// (`KedgeTests/LayoutTests`) read them to check that controls are inside
/// the view and apart: SwiftUI draws most controls itself, so AppKit's view
/// tree doesn't have them. Nothing in the app reads it; Debug builds only.
struct LayoutTags: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}
#endif

extension View {
    /// Makes this view's bounds known to the layout tests under `name`. A
    /// no-op in Release builds.
    func layoutTag(_ name: String) -> some View {
        #if DEBUG
        anchorPreference(key: LayoutTags.self, value: .bounds) { [name: $0] }
        #else
        self
        #endif
    }
}

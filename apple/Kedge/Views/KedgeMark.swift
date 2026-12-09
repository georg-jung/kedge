// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Kedge's mark, as in the app icon (AppIcon.icon/Assets/mark.svg): one ring and one
/// shank, read as an anchor on the left and as a key on the right. A shape,
/// so it takes any size and style: `KedgeMark().fill(.tint)`.
struct KedgeMark: Shape {
    /// The drawing's own square and its line width.
    private static let grid: CGFloat = 760
    private static let lineWidth: CGFloat = 64

    func path(in rect: CGRect) -> Path {
        var lines = Path()
        // Ring and shank.
        lines.addEllipse(in: CGRect(x: 320, y: 59, width: 176, height: 176))
        lines.move(to: CGPoint(x: 408, y: 235))
        lines.addLine(to: CGPoint(x: 408, y: 701))
        // Anchor: the arm, a quarter circle up to the left, and its fluke.
        lines.move(to: CGPoint(x: 196, y: 485))
        lines.addArc(tangent1End: CGPoint(x: 196, y: 701), tangent2End: CGPoint(x: 408, y: 701), radius: 212)
        lines.move(to: CGPoint(x: 142, y: 541))
        lines.addLine(to: CGPoint(x: 196, y: 477))
        lines.addLine(to: CGPoint(x: 260, y: 529))
        // Key: the two wards of the bit.
        lines.move(to: CGPoint(x: 408, y: 701))
        lines.addLine(to: CGPoint(x: 558, y: 701))
        lines.move(to: CGPoint(x: 408, y: 593))
        lines.addLine(to: CGPoint(x: 518, y: 593))

        let side = min(rect.width, rect.height)
        let scale = side / Self.grid
        let fit = CGAffineTransform(translationX: rect.midX - side / 2, y: rect.midY - side / 2)
            .scaledBy(x: scale, y: scale)
        // Stroked by Core Graphics into a plain outline, so that what is filled is
        // exactly what the path reports: SwiftUI's `strokedPath` may keep the stroke
        // as a description whose bounds are looser than the outline.
        let outline = lines.cgPath.copy(strokingWithWidth: Self.lineWidth, lineCap: .round,
                                        lineJoin: .round, miterLimit: 10)
        return Path(outline).applying(fit)
    }
}

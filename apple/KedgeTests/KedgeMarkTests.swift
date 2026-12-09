// SPDX-License-Identifier: GPL-2.0-or-later
import CoreGraphics
@testable import Kedge
import SwiftUI
import Testing

struct KedgeMarkTests {
    /// The mark is drawn whole, strokes included, inside the frame it is
    /// given: centred in the frame's largest square and filling most of it.
    @Test(arguments: [CGRect(x: 0, y: 0, width: 16, height: 16), CGRect(x: 0, y: 0, width: 40, height: 40),
                      CGRect(x: 10, y: 20, width: 120, height: 56)])
    func staysInsideItsFrame(frame: CGRect) {
        // The outline's own bounds, without control points: what is drawn.
        let bounds = KedgeMark().path(in: frame).cgPath.boundingBoxOfPath
        let side = min(frame.width, frame.height)
        let square = CGRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side)
        #expect(square.insetBy(dx: -0.01, dy: -0.01).contains(bounds))
        #expect(bounds.height > side * 0.9)
        #expect(bounds.width > side * 0.6)

        // In the drawing's 760 grid the lines span x 142...558 and y 59...701; round
        // caps and joins add half the line width (32) on every side.
        let scale = side / 760
        let expected = CGRect(x: 110, y: 27, width: 480, height: 706)
            .applying(CGAffineTransform(scaleX: scale, y: scale))
            .offsetBy(dx: square.minX, dy: square.minY)
        let tolerance = 0.5 * scale
        #expect(abs(bounds.minX - expected.minX) < tolerance)
        #expect(abs(bounds.minY - expected.minY) < tolerance)
        #expect(abs(bounds.maxX - expected.maxX) < tolerance)
        #expect(abs(bounds.maxY - expected.maxY) < tolerance)
    }
}

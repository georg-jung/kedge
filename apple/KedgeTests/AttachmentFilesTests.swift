// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
@testable import Kedge
import KedgeCore
import Testing

struct AttachmentFilesTests {
    /// Any attachment name becomes a file in the copy's own folder.
    @Test(arguments: [("scan.pdf", "scan.pdf"), ("a/b.txt", "a-b.txt"), ("", "Attachment"),
                      (".", "Attachment"), ("..", "Attachment")])
    func quickLookCopiesStayInTheirFolder(name: String, file: String) throws {
        let url = try AttachmentFiles.temporaryCopy(SecureBytes("secret"), named: name)
        #expect(url.lastPathComponent == file)
        #expect(try Data(contentsOf: url) == Data("secret".utf8))
        AttachmentFiles.removeTemporaryCopy(url)
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }
}

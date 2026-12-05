import BasilVFS
import Testing
@testable import BasilUI

@MainActor
@Suite struct CountFilesTests {
    @Test func countsAreSpokenInWords() {
        var total = DirectoryTotals()
        total.files = 1240
        let many = 1240.formatted()
        total.folders = 1
        #expect(PaneViewController.describeCount(total, name: "Alpha", folders: 1) == "Alpha, \(many) files, 1 folder")
        total.unreadable = 2
        #expect(PaneViewController.describeCount(total, name: nil, folders: 3)
            == "In 3 folders, \(many) files, 1 folder, 2 folders could not be read")
    }
}

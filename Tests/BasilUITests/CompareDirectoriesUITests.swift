import XCTest

extension PaneUITests {
    /// Mark > Compare Directories (Shift+F2) selects, in both panes, what the other lacks: the
    /// fixture's top folder against the empty Beta selects everything on the left. Compare by
    /// Content with two folders selected opens Synchronize Directories already comparing them.
    func testCompareDirectoriesAndCompareByContentOfFolders() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Mark"].click()
        menuBar.menuItems["Compare Directories"].click()
        let left = app.staticTexts["pane.left.status"], right = app.staticTexts["pane.right.status"]
        XCTAssertTrue(waitFor { (left.value as? String)?.hasPrefix("Selected 4 of 4 files, 2 of 2 folders") == true },
                      "\(left.value ?? "")")
        XCTAssertFalse((right.value as? String ?? "").hasPrefix("Selected"), "\(right.value ?? "")")

        leftTable.typeKey("-", modifierFlags: [.command, .shift])
        leftTable.typeKey(.home, modifierFlags: [])
        leftTable.typeKey(.downArrow, modifierFlags: .shift)
        leftTable.typeKey(.downArrow, modifierFlags: .shift)
        XCTAssertTrue(waitFor { (left.value as? String)?.hasPrefix("Selected 2 of 2 folders") == true },
                      "\(left.value ?? "")")
        menuBar.menuBarItems["Files"].click()
        menuBar.menuItems["Compare by Content"].click()
        let window = app.windows["Synchronize Directories"]
        XCTAssertTrue(window.waitForExistence(timeout: 3))
        let status = window.staticTexts["sync.status"]
        XCTAssertTrue(waitFor({ (status.value as? String)?.hasPrefix("1 to copy to the right") == true }, timeout: 10),
                      "\(status.value ?? "")")
        window.typeKey(.escape, modifierFlags: [])
    }
}

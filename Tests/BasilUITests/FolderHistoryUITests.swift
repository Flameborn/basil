import XCTest

extension PaneUITests {
    /// Back (Option+Left) returns to the folder left with the cursor on the folder entered, Forward
    /// (Option+Right) goes in again, and Folder History (Cmd+Y) lists both folders.
    func testBackForwardAndFolderHistory() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let path = app.groups["pane.left.path"]
        let top = path.value as? String ?? ""
        leftTable.typeKey(.home, modifierFlags: [])
        leftTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(waitFor { (path.value as? String)?.hasSuffix("/Alpha") == true }, "\(path.value ?? "")")
        leftTable.typeKey(.leftArrow, modifierFlags: .option)
        XCTAssertTrue(waitFor { (path.value as? String) == top }, "\(path.value ?? "")")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 0).isSelected })
        leftTable.typeKey(.rightArrow, modifierFlags: .option)
        XCTAssertTrue(waitFor { (path.value as? String)?.hasSuffix("/Alpha") == true }, "\(path.value ?? "")")

        leftTable.typeKey("y", modifierFlags: .command)
        let entries = app.menuItems.matching(NSPredicate(format: "title CONTAINS 'basil-uitest-'"))
        XCTAssertTrue(entries.firstMatch.waitForExistence(timeout: 2), app.debugDescription)
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries.element(boundBy: 0).title.hasPrefix("Alpha, "), entries.element(boundBy: 0).title)
        entries.element(boundBy: 1).click()
        XCTAssertTrue(waitFor { (path.value as? String) == top }, "\(path.value ?? "")")
    }

    /// Option+Down and Option+Up move the cursor to the last and first item, like Mac lists.
    func testOptionArrowsJumpToTheEnds() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let rows = leftTable.tableRows
        leftTable.typeKey(.home, modifierFlags: [])
        XCTAssertTrue(waitFor { rows.element(boundBy: 0).isSelected })
        leftTable.typeKey(.downArrow, modifierFlags: .option)
        XCTAssertTrue(waitFor { rows.element(boundBy: rows.count - 1).isSelected })
        leftTable.typeKey(.upArrow, modifierFlags: .option)
        XCTAssertTrue(waitFor { rows.element(boundBy: 0).isSelected })
    }
}

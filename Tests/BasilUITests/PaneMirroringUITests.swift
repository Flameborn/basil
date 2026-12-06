import XCTest

extension PaneUITests {
    /// Swap Folders (Cmd+U, views stay), Swap Panes with Tabs (menu, views go along), Open in
    /// Right Pane (Cmd+Option+Right) and Same Folder in Other Pane (Option+Return).
    func testSwapAndMirrorPanes() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let leftPath = app.groups["pane.left.path"], rightPath = app.groups["pane.right.path"]
        let top = leftPath.value as? String ?? ""
        XCTAssertTrue(waitFor { (rightPath.value as? String)?.hasSuffix("/Beta") == true })
        // Brief view on the left: Swap Folders keeps it there.
        leftTable.typeKey(XCUIKeyboardKey.F1, modifierFlags: [.control, .shift])
        XCTAssertTrue(waitFor { self.leftTable.tableColumns.count == 1 })
        leftTable.typeKey("u", modifierFlags: .command)
        XCTAssertTrue(waitFor { (leftPath.value as? String)?.hasSuffix("/Beta") == true }, "\(leftPath.value ?? "")")
        XCTAssertTrue(waitFor { (rightPath.value as? String) == top }, "\(rightPath.value ?? "")")
        XCTAssertEqual(leftTable.tableColumns.count, 1)
        XCTAssertGreaterThan(rightTable.tableColumns.count, 1)
        leftTable.typeKey("u", modifierFlags: .command)
        XCTAssertTrue(waitFor { (leftPath.value as? String) == top }, "\(leftPath.value ?? "")")
        XCTAssertEqual(leftTable.tableColumns.count, 1)

        // Swap Panes with Tabs takes the views along.
        let menuBar = app.menuBars.firstMatch, commands = menuBar.menuBarItems["Commands"]
        commands.click()
        menuBar.menuItems["Swap Panes with Tabs"].click()
        XCTAssertTrue(waitFor { (leftPath.value as? String)?.hasSuffix("/Beta") == true }, "\(leftPath.value ?? "")")
        XCTAssertTrue(waitFor { self.leftTable.tableColumns.count > 1 && self.rightTable.tableColumns.count == 1 })
        commands.click()
        menuBar.menuItems["Swap Panes with Tabs"].click()
        XCTAssertTrue(waitFor { (leftPath.value as? String) == top }, "\(leftPath.value ?? "")")
        XCTAssertTrue(waitFor { self.leftTable.tableColumns.count == 1 })
        leftTable.typeKey(XCUIKeyboardKey.F2, modifierFlags: [.control, .shift])
        XCTAssertTrue(waitFor { self.leftTable.tableColumns.count > 1 })

        leftTable.typeKey(.home, modifierFlags: [])
        leftTable.typeKey(.rightArrow, modifierFlags: [.command, .option])
        XCTAssertTrue(waitFor { (rightPath.value as? String)?.hasSuffix("/Alpha") == true }, "\(rightPath.value ?? "")")
        leftTable.typeKey(.enter, modifierFlags: .option)
        XCTAssertTrue(waitFor { (rightPath.value as? String) == top }, "\(rightPath.value ?? "")")
        XCTAssertTrue(waitFor { self.rightTable.tableRows.element(boundBy: 0).isSelected })
    }
}

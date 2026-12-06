import XCTest

extension PaneUITests {
    /// Swap Panes (Cmd+U), Open in Right Pane (Cmd+Option+Right) and Same Folder in Other Pane
    /// (Option+Return).
    func testSwapAndMirrorPanes() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let leftPath = app.groups["pane.left.path"], rightPath = app.groups["pane.right.path"]
        let top = leftPath.value as? String ?? ""
        XCTAssertTrue(waitFor { (rightPath.value as? String)?.hasSuffix("/Beta") == true })
        leftTable.typeKey("u", modifierFlags: .command)
        XCTAssertTrue(waitFor { (leftPath.value as? String)?.hasSuffix("/Beta") == true }, "\(leftPath.value ?? "")")
        XCTAssertTrue(waitFor { (rightPath.value as? String) == top }, "\(rightPath.value ?? "")")
        leftTable.typeKey("u", modifierFlags: .command)
        XCTAssertTrue(waitFor { (leftPath.value as? String) == top }, "\(leftPath.value ?? "")")

        leftTable.typeKey(.home, modifierFlags: [])
        leftTable.typeKey(.rightArrow, modifierFlags: [.command, .option])
        XCTAssertTrue(waitFor { (rightPath.value as? String)?.hasSuffix("/Alpha") == true }, "\(rightPath.value ?? "")")
        leftTable.typeKey(.enter, modifierFlags: .option)
        XCTAssertTrue(waitFor { (rightPath.value as? String) == top }, "\(rightPath.value ?? "")")
        XCTAssertTrue(waitFor { self.rightTable.tableRows.element(boundBy: 0).isSelected })
    }
}

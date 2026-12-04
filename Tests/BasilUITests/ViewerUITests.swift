import XCTest

/// Basil's viewer (F3 on files a previewer claims): rendered Markdown and CSV, N and P,
/// Show Source, Find in Page, Escape.
extension PaneUITests {
    func testViewerRendersMarkdownAndCSV() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_VIEWER"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["data.csv", "guide.md"] }, "\(names(in: rightTable))")
        rightTable.click()
        rightTable.typeText("gu")
        XCTAssertTrue(waitFor { self.rightTable.tableRows.element(boundBy: 1).isSelected })
        rightTable.typeKey(.F3, modifierFlags: [])
        let viewer = app.windows["guide.md - Viewer"]
        XCTAssertTrue(viewer.waitForExistence(timeout: 5), app.debugDescription)
        let status = viewer.staticTexts["Viewer status"]
        func statusText() -> String { status.value as? String ?? "" }
        XCTAssertTrue(waitFor { statusText().hasPrefix("Markdown") }, statusText())
        let page = viewer.webViews.firstMatch
        XCTAssertTrue(waitFor { page.staticTexts["Guide"].exists && page.tables.count == 1 }, page.debugDescription)
        try audit(app) { issue in self.isCoveredElsewhere(issue, by: viewer) }

        // P: the previous viewable file, and the pane's cursor follows.
        viewer.typeKey("p", modifierFlags: [])
        let csv = app.windows["data.csv - Viewer"]
        XCTAssertTrue(csv.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(waitFor { self.rightTable.tableRows.element(boundBy: 0).isSelected })
        let csvStatus = csv.staticTexts["Viewer status"]
        XCTAssertTrue(waitFor { (csvStatus.value as? String ?? "").hasPrefix("CSV") }, "\(csvStatus.value ?? "")")
        XCTAssertTrue(waitFor { csv.webViews.firstMatch.tables.count == 1 }, csv.debugDescription)

        // Cmd+U shows the text itself; Cmd+F finds in it.
        csv.typeKey("u", modifierFlags: .command)
        XCTAssertTrue(waitFor { (csvStatus.value as? String ?? "").hasPrefix("CSV, source") }, "\(csvStatus.value ?? "")")
        XCTAssertTrue(csv.buttons["Show Rendered"].exists)
        csv.typeKey("f", modifierFlags: .command)
        let field = csv.searchFields["Find in page"]
        XCTAssertTrue(waitFor { (field.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeText("alpha\r")
        let matches = csv.staticTexts["Matches"]
        XCTAssertTrue(waitFor { (matches.value as? String) == "Match 1 of 1" }, "\(matches.value ?? "")")
        // Escape closes the find bar, then the viewer.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !field.exists })
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !csv.exists })
        // The pane has the keyboard again (its cursor row, data.csv, is the focused element).
        let cursorRow = rightTable.tableRows.element(boundBy: 0)
        XCTAssertTrue(waitFor { (cursorRow.value(forKey: "hasKeyboardFocus") as? Bool) == true
            || (self.rightTable.value(forKey: "hasKeyboardFocus") as? Bool) == true })
    }
}

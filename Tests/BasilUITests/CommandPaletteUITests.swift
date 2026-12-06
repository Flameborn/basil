import XCTest

extension PaneUITests {
    /// Cmd+Shift+P: typing finds a command, Return runs it (Select All here).
    func testCommandPaletteRunsACommand() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("p", modifierFlags: [.command, .shift])
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3), app.debugDescription)
        let field = sheet.textFields["palette.field"]
        XCTAssertTrue(waitFor { (field.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        field.typeText("select all")
        let list = sheet.tables["palette.commands"]
        XCTAssertTrue(waitFor { (list.staticTexts.firstMatch.value as? String)?.hasPrefix("Select All, Cmd+A") == true },
                      list.debugDescription)
        field.typeKey(.tab, modifierFlags: [])
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            print("AUDIT palette: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        field.click()
        field.typeText("\r")
        XCTAssertTrue(waitFor { !sheet.exists })
        let status = app.staticTexts["pane.left.status"]
        XCTAssertTrue(waitFor { (status.value as? String)?.hasPrefix("Selected 4 of 4 files, 2 of 2 folders") == true },
                      "\(status.value ?? "")")
    }
}

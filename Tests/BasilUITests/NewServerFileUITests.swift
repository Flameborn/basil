import XCTest

/// Shift+F4 on a server: the new file opens in the editor and is uploaded after a save without a
/// question. The stand-in editor of UI tests saves a line at once.
extension PaneUITests {
    func testNewFileOnAServerIsUploadedAfterSaving() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_SSHD"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Net"].click()
        XCTAssertTrue(menuBar.menuItems["Test server"].waitForExistence(timeout: 2))
        menuBar.menuItems["Test server"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(waitFor({ sheet.buttons["Trust Once"].exists }, timeout: 10))
        sheet.buttons["Trust Once"].click()
        let path = app.groups["pane.left.path"]
        XCTAssertTrue(waitFor({ path.buttons.firstMatch.label.contains("@127.0.0.1:") }, timeout: 10), path.debugDescription)
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 && !sheet.exists })

        leftTable.typeKey(.F4, modifierFlags: .shift)
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        waitForFieldFocus(in: sheet)
        sheet.typeKey("a", modifierFlags: .command)
        sheet.typeText("draft.txt\r")
        XCTAssertTrue(waitFor { !sheet.exists })
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertFalse(names(in: leftTable).contains("draft.txt"))

        // Back from the editor: uploaded, and nothing is asked.
        XCUIApplication(bundleIdentifier: "com.apple.finder").activate()
        app.activate()
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable).contains("draft.txt") }, timeout: 10),
                      "\(names(in: leftTable)) \(app.staticTexts["pane.left.status"].value ?? "")")
        XCTAssertFalse(sheet.exists, sheet.debugDescription)
    }
}

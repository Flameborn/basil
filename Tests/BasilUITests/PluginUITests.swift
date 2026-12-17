import XCTest

extension PaneUITests {
    /// Settings > Plugins lists the fixture's plugin turned off; turned on, its command runs by
    /// its key, asks with a sheet, and makes a folder through Basil's queue.
    func testPluginIsTurnedOnInSettingsAndItsCommandRuns() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(",", modifierFlags: .command)
        let settings = app.windows["Basil Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        let tab = settingsSection("Plugins", in: settings)
        XCTAssertTrue(tab.waitForExistence(timeout: 2), settings.debugDescription)
        tab.click()
        let toggle = settings.descendants(matching: .any).matching(NSPredicate(format: "label == 'Hello Test 1.0'")).firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 3), settings.debugDescription)
        XCTAssertEqual(toggle.value as? Int, 0, "new plugins are off")
        let status = settings.descendants(matching: .any)["plugin.status.uitest.hello"]
        func statusText() -> String { (status.value as? String) ?? status.label }
        XCTAssertTrue(status.waitForExistence(timeout: 2) && statusText().hasPrefix("Off."), statusText())
        toggle.clickToggle()
        XCTAssertTrue(waitFor { (toggle.value as? Int) == 1 })
        XCTAssertTrue(waitFor { statusText().hasPrefix("Running.") }, statusText())
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT plugin settings: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        settings.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitFor { !settings.exists })

        leftTable.click()
        leftTable.typeKey("h", modifierFlags: [.control, .shift])
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Who are you?"].exists, sheet.debugDescription)
        waitForFieldFocus(in: sheet)
        // XCUITest sometimes types part of the text twice; type until the field holds it.
        let answer = sheet.textFields.firstMatch
        for _ in 0..<3 where (answer.value as? String) != "From Plugin" {
            answer.typeKey("a", modifierFlags: .command)
            app.typeText("From Plugin")
        }
        XCTAssertEqual(answer.value as? String, "From Plugin")
        app.typeText("\r")
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable).contains("From Plugin") }, timeout: 10), "\(names(in: leftTable))")

        // Its Outbox adds controls to the F5 dialog; what was chosen reaches the plugin.
        rightTable.click()
        rightTable.typeKey("b", modifierFlags: [.control, .shift])
        XCTAssertTrue(waitFor { self.names(in: self.rightTable).isEmpty })
        leftTable.click()
        leftTable.typeText("so")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 5).isSelected })
        leftTable.typeKey(XCUIKeyboardKey.F5, modifierFlags: [])
        let copy = app.sheets.firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        let hours = copy.popUpButtons["Link works for"]
        XCTAssertTrue(hours.waitForExistence(timeout: 3), copy.debugDescription)
        XCTAssertEqual(hours.value as? String, "24 hours")
        XCTAssertTrue(copy.staticTexts["After that the link stops working."].exists, copy.debugDescription)
        hours.click()
        app.menuItems["1 hour"].click()
        XCTAssertTrue(waitFor { (hours.value as? String) == "1 hour" })
        let notify = copy.checkBoxes["Tell me when it is downloaded"]
        XCTAssertEqual(notify.value as? Int, 0)
        notify.click()
        XCTAssertTrue(waitFor { (notify.value as? Int) == 1 }, "\(notify.value ?? "nil")")
        // Out of the target field and Only files matching (an edited field fails the audit).
        let editable = [copy.textFields["Target folder"], copy.comboBoxes["Only files matching"]]
        XCTAssertTrue(editable[1].exists, copy.debugDescription)
        for _ in 0..<4 where editable.contains(where: { ($0.value(forKey: "hasKeyboardFocus") as? Bool) == true }) {
            copy.typeKey(XCUIKeyboardKey.tab, modifierFlags: [])
        }
        try audit(app) { issue in
            if issue.auditType == .action, issue.element?.elementType == .popUpButton { return true }
            if self.isCoveredElsewhere(issue, by: copy) { return true }
            print("AUDIT copy options: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        XCTAssertEqual(notify.value as? Int, 1, "after the audit")
        copy.buttons["Copy"].click()
        XCTAssertTrue(waitFor({ self.names(in: self.rightTable) == ["song.mp3 for 1 hours and notify"] }, timeout: 10),
                      "\(names(in: rightTable))")
    }
}

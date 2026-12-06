import XCTest

extension PaneUITests {
    /// Settings > Menus: renaming an item of the Mark menu, adding a command through Add Command
    /// and a submenu; the menu bar shows the changes, and Reset This Menu brings Basil's back.
    func testMenusAreEditedInSettings() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let settings = openSettingsSection("Menus")
        let picker = settings.popUpButtons["Menu"]
        XCTAssertTrue(picker.waitForExistence(timeout: 2), settings.debugDescription)
        picker.click()
        settings.menuItems["Mark"].click()
        func row(_ prefix: String) -> XCUIElement {
            settings.descendants(matching: .any)
                .matching(NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", prefix, prefix)).firstMatch
        }
        let invert = row("Invert Selection,")
        XCTAssertTrue(invert.waitForExistence(timeout: 2), settings.debugDescription)
        invert.click()
        let title = settings.textFields["Title"]
        XCTAssertTrue(title.waitForExistence(timeout: 2), settings.debugDescription)
        title.click()
        title.typeText("Flip Selection")
        XCTAssertTrue(row("Flip Selection,").waitForExistence(timeout: 2), settings.debugDescription)

        settings.buttons["Add Command..."].click()
        let sheet = settings.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3), settings.debugDescription)
        let filter = sheet.textFields["Filter"]
        XCTAssertTrue(waitFor { (filter.value(forKey: "hasKeyboardFocus") as? Bool) == true }, sheet.debugDescription)
        filter.typeText("Count Files")
        XCTAssertTrue(sheet.buttons["Add"].isEnabled)
        sheet.buttons["Add"].click()
        XCTAssertTrue(row("Count Files,").waitForExistence(timeout: 2), settings.debugDescription)
        settings.buttons["Add Submenu"].click()
        XCTAssertTrue(row("New Submenu, submenu, empty").waitForExistence(timeout: 2), settings.debugDescription)
        settings.typeKey(.tab, modifierFlags: [])
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element, !element.isEnabled { return true }
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || element.elementType == .menuButton { return true }
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT menus settings: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Mark"].click()
        XCTAssertTrue(menuBar.menuItems["Flip Selection"].exists)
        XCTAssertTrue(menuBar.menuItems["Count Files"].exists)
        XCTAssertFalse(menuBar.menuItems["Invert Selection"].exists)
        menuBar.menuItems["Flip Selection"].click()
        XCTAssertTrue(waitFor { (app.staticTexts["pane.left.status"].value as? String)?.hasPrefix("Selected 4 of 4 files") == true })

        settings.buttons["Reset This Menu"].click()
        menuBar.menuBarItems["Mark"].click()
        XCTAssertTrue(menuBar.menuItems["Invert Selection"].waitForExistence(timeout: 2))
        XCTAssertFalse(menuBar.menuItems["Flip Selection"].exists)
        menuBar.typeKey(.escape, modifierFlags: [])
    }
}

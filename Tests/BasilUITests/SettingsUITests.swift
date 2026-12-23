import XCTest

extension PaneUITests {
    /// A section's row in the Settings sidebar (a table labelled "Categories").
    func settingsSection(_ title: String, in settings: XCUIElement) -> XCUIElement {
        settings.tables["settings.sections"].staticTexts[title]
    }

    func openSettingsSection(_ title: String) -> XCUIElement {
        leftTable.typeKey(",", modifierFlags: .command)
        let settings = app.windows["Basil Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        let row = settingsSection(title, in: settings)
        XCTAssertTrue(row.waitForExistence(timeout: 2), settings.debugDescription)
        row.click()
        return settings
    }

    /// The sidebar has General (updates, the administrator helper) and Search and Disk Usage (the
    /// index of the startup disk and other volumes).
    func testSettingsSidebarGeneralAndSearch() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let settings = openSettingsSection("General")
        let updates = settings.descendants(matching: .any).matching(NSPredicate(format: "label == 'Check for updates automatically'")).firstMatch
        XCTAssertTrue(updates.waitForExistence(timeout: 2), settings.debugDescription)
        XCTAssertTrue(settings.buttons["Check for Updates Now"].exists)
        let helper = settings.staticTexts["settings.helperStatus"]
        XCTAssertEqual((helper.value as? String) ?? helper.label, "Administrator helper: Not installed")
        XCTAssertTrue(settings.buttons["Open Login Items Settings"].exists, settings.debugDescription)
        XCTAssertFalse(settings.buttons["Remove Helper"].isEnabled)
        settings.buttons["Install Helper"].click()
        XCTAssertTrue(waitFor { settings.buttons["Remove Helper"].isEnabled }, settings.debugDescription)
        XCTAssertFalse(settings.buttons["Install Helper"].isEnabled)
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element, !element.isEnabled { return true }
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT settings general: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        settingsSection("General", in: settings).click()
        // The sidebar is a list with the keyboard focus: Down and Up change the section.
        let sidebar = settings.tables["settings.sections"]
        XCTAssertTrue(waitFor { (sidebar.value(forKey: "hasKeyboardFocus") as? Bool) == true }, sidebar.debugDescription)
        sidebar.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(waitFor { !settings.buttons["Check for Updates Now"].exists }, settings.debugDescription)
        sidebar.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue(waitFor { settings.buttons["Check for Updates Now"].exists }, settings.debugDescription)
        settingsSection("Search and Disk Usage", in: settings).click()
        let boot = settings.descendants(matching: .any).matching(NSPredicate(format: "label ENDSWITH ', startup disk'")).firstMatch
        XCTAssertTrue(boot.waitForExistence(timeout: 2), settings.debugDescription)
        XCTAssertEqual(boot.value as? Int, 1)
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT settings search: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        settings.typeKey("w", modifierFlags: .command)
    }

    /// Option+Left and Option+Right move by word in a field instead of running Back and Forward in
    /// the pane behind, also right after the menus were opened (which gives their items the keys).
    func testOptionArrowsMoveByWordInFields() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        for menu in ["Commands", "Mark"] {
            app.menuBars.menuBarItems[menu].click()
            app.typeKey(.escape, modifierFlags: [])
            app.typeKey(.escape, modifierFlags: [])
        }
        let settings = openSettingsSection("Keys")
        let field = settings.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 2), settings.debugDescription)
        field.click()
        field.typeText("copy move")
        field.typeKey(.leftArrow, modifierFlags: .option)
        field.typeText("x")
        XCTAssertTrue(waitFor { field.value as? String == "copy xmove" }, "\(field.value ?? "")")
        // Cmd+A stays the field's own Select All (Mark > Select All has the same key).
        field.typeKey("a", modifierFlags: .command)
        field.typeText("y")
        XCTAssertTrue(waitFor { field.value as? String == "y" }, "\(field.value ?? "")")
        settings.typeKey("w", modifierFlags: .command)
    }

    /// Themes: Basil's own is read only; a duplicate can be changed, and a colour that would be
    /// unreadable is refused with the reason.
    func testThemesRefuseUnreadableColours() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let settings = openSettingsSection("Themes")
        settings.buttons["Duplicate Theme"].click()
        let message = settings.staticTexts["themes.message"]
        func messageText() -> String { message.value as? String ?? message.label }
        XCTAssertTrue(waitFor { messageText() == "Made Basil copy" }, messageText())
        let field = settings.textFields["Text, light"]
        XCTAssertTrue(field.waitForExistence(timeout: 2), settings.debugDescription)
        XCTAssertEqual(field.value as? String, "#1A1A1A")
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText("#DDDDDD\r")
        XCTAssertTrue(waitFor { messageText().hasPrefix("Not changed: Text on pane background would be") }, "\(messageText()), field \(field.value ?? "")")
        XCTAssertTrue(waitFor { (field.value as? String) == "#1A1A1A" }, "\(field.value ?? "")")
        field.typeKey("a", modifierFlags: .command)
        field.typeText("#000000\r")
        XCTAssertTrue(waitFor { (field.value as? String) == "#000000" }, "\(field.value ?? "")")
        // Out of the field before auditing (a field being edited confuses the audit).
        settingsSection("Themes", in: settings).click()
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || element.elementType == .colorWell || !element.isEnabled { return true }
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            // A row cut off by the bottom of the scrolling colour list (its screenshot is cropped).
            if issue.auditType == .contrast, let element = issue.element,
               element.frame.maxY > settings.frame.maxY - 24 { return true }
            print("AUDIT themes: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        settings.buttons["Delete Theme"].click()
        XCTAssertTrue(waitFor { messageText().hasPrefix("Deleted Basil copy") }, messageText())
        settings.typeKey("w", modifierFlags: .command)
    }
}

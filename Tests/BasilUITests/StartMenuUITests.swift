import AppKit
import XCTest

/// The Start menu (Settings > Start Menu, the menu bar's Start menu, entry keys) and Go to Path
/// on Clipboard (Cmd+G).
extension PaneUITests {
    func testStartMenuEntryRunsFromTheMenuAndItsKey() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let settings = openSettingsSection("Start Menu")
        let add = settings.buttons["Add Entry"]
        XCTAssertTrue(add.waitForExistence(timeout: 2), settings.debugDescription)

        // An entry that makes a file named by a question, in the background.
        add.click()
        let title = settings.textFields["Title"]
        XCTAssertTrue(waitFor { (title.value(forKey: "hasKeyboardFocus") as? Bool) == true }, settings.debugDescription)
        title.typeKey("a", modifierFlags: .command)
        title.typeText("Make Note")
        let command = settings.textFields["Command"]
        command.click()
        command.typeText("touch %[File name;note.txt]")
        let output = settings.popUpButtons["Output"]
        XCTAssertTrue(output.waitForExistence(timeout: 2), settings.debugDescription)
        output.click()
        settings.menuItems["In the background, result spoken"].click()
        let recorder = settings.buttons["Record key for Make Note"]
        XCTAssertTrue(recorder.waitForExistence(timeout: 2), settings.debugDescription)
        recorder.click()
        settings.typeKey("u", modifierFlags: [.command, .option, .shift])
        let assign = settings.buttons["Assign Option+Shift+Cmd+U"]
        XCTAssertTrue(assign.waitForExistence(timeout: 2), settings.debugDescription)
        assign.click()
        XCTAssertTrue(settings.buttons["Remove Option+Shift+Cmd+U"].waitForExistence(timeout: 2), settings.debugDescription)
        let row = settings.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR value == %@", "Make Note, shell command, Option+Shift+Cmd+U", "Make Note, shell command, Option+Shift+Cmd+U")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 2), settings.debugDescription)
        settings.buttons["Add Submenu"].click()
        XCTAssertTrue(settings.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR value == %@", "New Submenu, submenu, empty", "New Submenu, submenu, empty")).firstMatch.waitForExistence(timeout: 2))
        settings.typeKey(.tab, modifierFlags: [])
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element, !element.isEnabled { return true }
            // SwiftUI pop-ups and menus (Does, Output, Add Example, Insert Placeholder).
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || element.elementType == .menuButton { return true }
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT start menu settings: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        settings.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitFor { !settings.exists })

        // From the menu bar: the question's sheet, then the file appears.
        app.menuBars.menuBarItems["Start"].click()
        XCTAssertTrue(app.menuBars.menuItems["Change Start Menu..."].exists)
        app.menuBars.menuItems["Make Note"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3), app.debugDescription)
        waitForFieldFocus(in: sheet)
        XCTAssertEqual(sheet.textFields.firstMatch.value as? String, "note.txt")
        sheet.typeKey("a", modifierFlags: .command)
        sheet.typeText("from menu.txt\r")
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("from menu.txt") }, "\(names(in: leftTable))")

        // With its key.
        leftTable.typeKey("u", modifierFlags: [.command, .option, .shift])
        XCTAssertTrue(sheet.waitForExistence(timeout: 3), app.debugDescription)
        waitForFieldFocus(in: sheet)
        sheet.typeText("\r")
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("note.txt") }, "\(names(in: leftTable))")
    }

    /// What Mint's Show in Basil does: another app opens a folder or a file with Basil. The test
    /// runner's sandbox can only hand them over at launch, before the window is there.
    func testShowsWhatOtherAppsOpen() throws {
        let window = app.windows.element(boundBy: 0)
        app.open(URL(fileURLWithPath: "/System/Library/Fonts/Supplemental", isDirectory: true))
        XCTAssertTrue(waitFor { window.title == "Supplemental - Basil" }, window.title)
        app.open(URL(fileURLWithPath: "/System/Library/Fonts/Menlo.ttc"))
        XCTAssertTrue(waitFor { window.title == "Fonts - Basil" }, window.title)
        let row = leftTable.tableRows.containing(NSPredicate(format: "label BEGINSWITH 'Menlo' OR value BEGINSWITH 'Menlo'")).firstMatch
        XCTAssertTrue(waitFor { row.isSelected }, leftTable.debugDescription)
    }

    func testGoToPathOnClipboard() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let fixture = try XCTUnwrap(app.groups["pane.left.path"].value as? String)
        let window = app.windows.element(boundBy: 0)

        // A folder, written the way Terminal copies it.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(fixture.replacingOccurrences(of: " ", with: "\\ ") + "/Alpha/Inner/", forType: .string)
        leftTable.typeKey("g", modifierFlags: .command)
        XCTAssertTrue(waitFor { window.title == "Inner - Basil" }, window.title)

        // A file: its folder, with the cursor on it.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\"\(fixture)/song.mp3\"", forType: .string)
        leftTable.typeKey("g", modifierFlags: .command)
        XCTAssertTrue(waitFor { window.title.hasPrefix("basil-uitest-") }, window.title)
        XCTAssertTrue(waitFor { (self.leftTable.tableRows.element(boundBy: 4).isSelected) }, "\(names(in: leftTable))")

        // Finder's copied files.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([URL(fileURLWithPath: fixture + "/Beta") as NSURL])
        leftTable.typeKey("g", modifierFlags: .command)
        XCTAssertTrue(waitFor { window.title == "Beta - Basil" }, window.title)

        // Text that is not a path changes nothing.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("not a path", forType: .string)
        leftTable.typeKey("g", modifierFlags: .command)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(window.title, "Beta - Basil")
    }
}

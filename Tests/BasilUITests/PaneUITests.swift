import AppKit
import XCTest

/// Drives the real app against a fixture directory with the keyboard only.
@MainActor
final class PaneUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        // The app builds the fixture itself (Debug only), see App/Sources/UITestFixture.swift:
        // Alpha/Inner/pack.zip (docs/readme.txt, top.txt), Beta/, "apple pie.txt", song.mp3,
        // track.flac, notes.md, .secret
        app = XCUIApplication()
        app.launchEnvironment["BASIL_UITEST_FIXTURE"] = "1"
        app.launch()
    }

    override func tearDown() async throws {
        app?.terminate()
    }

    var leftTable: XCUIElement { app.tables["pane.left.table"] }
    var rightTable: XCUIElement { app.tables["pane.right.table"] }

    /// The first cell of each row is the name ("track, selected" when selected; fixture names have no commas).
    /// Read from one snapshot: rows change while file operations run, so querying them one by one races.
    func names(in table: XCUIElement) -> [String] {
        guard let root = try? table.snapshot() else { return [] }
        var rows: [any XCUIElementSnapshot] = []
        func walk(_ s: any XCUIElementSnapshot) {
            if s.elementType == .tableRow { rows.append(s); return }
            s.children.forEach(walk)
        }
        walk(root)
        return rows.compactMap { row in
            row.children.first { $0.elementType == .cell }?.label.components(separatedBy: ", ").first
        }
    }

    /// Sheets open animated: typing before their text field has focus loses keys or lands elsewhere.
    func waitForFieldFocus(in sheet: XCUIElement) {
        let field = sheet.textFields.firstMatch
        XCTAssertTrue(waitFor { (field.value(forKey: "hasKeyboardFocus") as? Bool) == true }, sheet.debugDescription)
    }

    /// Tabs out of the sheet's text fields, secure fields and combo boxes: a field being edited
    /// makes the accessibility audit report "Parent/Child mismatch" (the AppKit field editor).
    func leaveTextFields(in sheet: XCUIElement) {
        func editing() -> Bool {
            (sheet.textFields.allElementsBoundByIndex + sheet.secureTextFields.allElementsBoundByIndex
                + sheet.comboBoxes.allElementsBoundByIndex)
                .contains { ($0.value(forKey: "hasKeyboardFocus") as? Bool) == true }
        }
        for _ in 0..<6 where editing() { app.typeKey(.tab, modifierFlags: []) }
    }


    func testWindowTitleFollowsActivePaneFolder() {
        XCTAssertTrue(leftTable.waitForExistence(timeout: 5))
        let window = app.windows.element(boundBy: 0)
        XCTAssertTrue(window.title.hasPrefix("basil-uitest-"), window.title)
        XCTAssertTrue(window.title.hasSuffix(" - Basil"), window.title)
        app.typeKey(.tab, modifierFlags: [])
        XCTAssertTrue(waitFor { window.title == "Beta - Basil" }, window.title)
    }

    func cellLabels(_ row: XCUIElement) -> [String] {
        row.cells.allElementsBoundByIndex.map(\.label)
    }

    func waitFor(_ predicate: () -> Bool, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return predicate()
    }

    func testListsDirectoryTotalCommanderStyle() {
        XCTAssertTrue(leftTable.waitForExistence(timeout: 5))
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 },
                      "rows=\(leftTable.tableRows.count) label=\(leftTable.label) status=\(app.staticTexts["pane.left.status"].value ?? "")")
        // No ".." row; directories first, then files; hidden files not shown; extension in its own column.
        XCTAssertEqual(names(in: leftTable), ["Alpha", "Beta", "apple pie.txt", "notes.md", "song.mp3", "track.flac"])
        XCTAssertEqual(leftTable.label, "Left pane")
        XCTAssertEqual(rightTable.label, "Right pane")
    }

    func testKeyboardNavigationAndPaneSwitch() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(.enter, modifierFlags: [])            // cursor starts on Alpha: enter it
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["Inner"] }, "\(names(in: leftTable))")
        leftTable.typeKey(.delete, modifierFlags: [])           // Backspace: parent
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        XCTAssertTrue(leftTable.tableRows.element(boundBy: 0).isSelected, "cursor returns to the folder we came from")
        // Not just the first row: Beta is the second.
        leftTable.typeKey(.downArrow, modifierFlags: [])
        leftTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count != 6 })
        leftTable.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 1).isSelected }, "cursor returns to Beta")
        Thread.sleep(forTimeInterval: 1)                                 // AppKit would move the focus after the key
        XCTAssertTrue(leftTable.tableRows.element(boundBy: 1).isSelected, "cursor stays on Beta")

        leftTable.typeKey(.tab, modifierFlags: [])
        XCTAssertTrue(waitFor { (self.rightTable.value(forKey: "hasKeyboardFocus") as? Bool) == true })
    }

    func testTypeAheadJumpsToName() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeText("so")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 4).isSelected })
    }

    func testQuickFilterAndHiddenToggle() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("s", modifierFlags: .command)
        let field = app.searchFields["quickFilter.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 2))
        field.typeText("*.mp3;*.flac")
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["song.mp3", "track.flac"] }, "\(names(in: leftTable))")
        field.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })

        leftTable.typeKey(".", modifierFlags: [.command, .shift])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains(".secret") })
    }

    func testMarkingWithSpace() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(.end, modifierFlags: [])
        leftTable.typeKey(" ", modifierFlags: [])
        let status = app.staticTexts["pane.left.status"]
        XCTAssertTrue(waitFor { (status.value as? String)?.hasPrefix("Selected 1 of 4 files,") == true }, "\(status.value ?? "")")
        // The selected file's name is read with ", selected".
        XCTAssertEqual(cellLabels(leftTable.tableRows.element(boundBy: 5)).first, "track.flac, selected")
        leftTable.typeKey("-", modifierFlags: [.command, .shift])   // Deselect All (also Cmd+Numpad Minus)
        XCTAssertTrue(waitFor { (status.value as? String)?.hasPrefix("Nothing selected, 4 files, 2 folders") == true }, "\(status.value ?? "")")
    }

    /// Page Down and Page Up move the cursor by a visible page (the fixture fits on one page, so
    /// to the last and first item); Shift+Page Up selects the rows passed over.
    func testPageKeysMoveTheCursorAndShiftSelects() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(.home, modifierFlags: [])
        leftTable.typeKey(.pageDown, modifierFlags: [])
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 5).isSelected })
        leftTable.typeKey(.pageUp, modifierFlags: [])
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 0).isSelected })
        leftTable.typeKey(.end, modifierFlags: [])
        leftTable.typeKey(.pageUp, modifierFlags: .shift)
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 0).isSelected })
        let status = app.staticTexts["pane.left.status"]
        XCTAssertTrue(waitFor { (status.value as? String)?.hasPrefix("Selected 4 of 4 files, 1 of 2 folders") == true },
                      "\(status.value ?? "")")
    }

    /// The Mac order: Basil, Files, Edit, then the other command menus (the Start menu registers
    /// its menu before the built-in ones and once came first).
    func testMenuBarOrder() {
        let titles = app.menuBars.firstMatch.menuBarItems.allElementsBoundByIndex.map(\.title).filter { !$0.isEmpty }
        let expected = ["Basil", "Files", "Edit", "Mark", "Commands", "Net", "Show", "Start", "Tabs", "Window", "Help"]
        XCTAssertEqual(Array(titles.drop { $0 != "Basil" }.prefix(expected.count)), expected)
    }

    /// XCUITest cannot type keypad keys, so the numpad commands are reached through the Mark menu.
    func testSelectGroupFromMarkMenu() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Mark"].click()
        menuBar.menuItems["Select Group..."].click()
        let mask = app.comboBoxes["Mask"]
        XCTAssertTrue(mask.waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertTrue(waitFor { (mask.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        mask.typeKey("a", modifierFlags: .command)
        mask.typeText("*.mp3;*.flac")
        mask.typeKey(.tab, modifierFlags: [])
        let sheet = app.sheets.firstMatch
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            print("AUDIT select group: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        sheet.buttons["Select"].click()
        let status = app.staticTexts["pane.left.status"]
        XCTAssertTrue(waitFor { (status.value as? String)?.hasPrefix("Selected 2 of 4 files,") == true }, "\(status.value ?? "")")

        menuBar.menuBarItems["Mark"].click()
        menuBar.menuItems["Invert Selection"].click()
        XCTAssertTrue(waitFor { (status.value as? String)?.hasPrefix("Selected 2 of 4 files,") == true }, "\(status.value ?? "")")
        leftTable.typeKey("-", modifierFlags: [.command, .shift])
        XCTAssertTrue(waitFor { (status.value as? String)?.hasPrefix("Nothing selected") == true })
        menuBar.menuBarItems["Mark"].click()
        menuBar.menuItems["Restore Selection"].click()
        XCTAssertTrue(waitFor { (status.value as? String)?.hasPrefix("Selected 2 of 4 files,") == true }, "\(status.value ?? "")")
    }

    func testCreateAndVerifyChecksums() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeText("so")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 4).isSelected })
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Files"].click()
        menuBar.menuItems["Checksums"].click()
        menuBar.menuItems["Create Checksum Files..."].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        let algorithm = sheet.popUpButtons["Algorithm"]
        XCTAssertTrue(algorithm.waitForExistence(timeout: 2), sheet.debugDescription)
        algorithm.click()
        let sha256 = app.menuItems["SHA-256"]
        XCTAssertTrue(sha256.waitForExistence(timeout: 3))
        sha256.click()
        let field = sheet.textFields["Checksum file"]
        XCTAssertTrue(waitFor { (field.value as? String) == "song.mp3.sha256" }, "\(field.value ?? "")")
        try audit(app) { issue in
            if issue.auditType == .action, issue.element?.elementType == .popUpButton { return true }
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            print("AUDIT checksums: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        sheet.buttons["Create"].click()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("song.mp3.sha256") }, "\(names(in: leftTable))")

        // The cursor lands on the new checksum file; Verify Checksums checks it in the queue.
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 5).isSelected })
        menuBar.menuBarItems["Files"].click()
        menuBar.menuItems["Checksums"].click()
        menuBar.menuItems["Verify Checksums"].click()
        leftTable.typeKey("j", modifierFlags: [.command, .shift])
        let rows = app.descendants(matching: .any).matching(identifier: "queue.row")
        XCTAssertTrue(waitFor {
            rows.allElementsBoundByIndex.contains { (($0.value as? String) ?? $0.label).hasPrefix("Verify song.mp3.sha256, finished") }
        }, "\(rows.allElementsBoundByIndex.map { ($0.value as? String) ?? $0.label })")
    }

    /// Option+Shift+F5: a symbolic link to the cursor file in the other pane's folder (Beta),
    /// storing a relative path.
    func testCreateLinkInOtherPane() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeText("so")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 4).isSelected })
        leftTable.typeKey(.F5, modifierFlags: [.option, .shift])
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        let field = sheet.textFields["Link name"]
        XCTAssertTrue(waitFor { (field.value as? String)?.hasSuffix("/Beta/song.mp3") == true }, "\(field.value ?? "")")
        XCTAssertTrue(sheet.popUpButtons["Kind"].exists, sheet.debugDescription)
        let relative = sheet.checkBoxes["Relative path"]
        XCTAssertEqual(relative.value as? Int, 0, "absolute by default")
        relative.click()
        // An edited text field makes the audit report a Parent/Child mismatch.
        field.typeKey(.tab, modifierFlags: [])
        try audit(app) { issue in
            if issue.auditType == .action, issue.element?.elementType == .popUpButton { return true }
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            print("AUDIT create link: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        sheet.buttons["Create"].click()
        XCTAssertTrue(waitFor { self.names(in: self.rightTable).contains("song.mp3") }, "\(names(in: rightTable))")
    }

    /// Files > Change Attributes: permission checkboxes follow the octal digits, and a file made
    /// hidden leaves the pane (hidden files are not shown).
    func testChangeAttributesHidesAFile() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeText("so")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 4).isSelected })
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Files"].click()
        menuBar.menuItems["Change Attributes..."].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        let octal = sheet.textFields["Permissions as octal digits"]
        XCTAssertTrue(octal.waitForExistence(timeout: 3), sheet.debugDescription)
        XCTAssertEqual(octal.value as? String, "644")
        let othersRead = sheet.checkBoxes["Others can read"]
        XCTAssertEqual(othersRead.value as? Int, 1)
        othersRead.click()
        XCTAssertTrue(waitFor { (octal.value as? String) == "640" }, "\(octal.value ?? "")")
        let hidden = sheet.checkBoxes["Hidden"]
        XCTAssertTrue(hidden.exists, sheet.debugDescription)
        hidden.click()
        XCTAssertTrue(waitFor { (hidden.value as? Int) == 1 }, "\(hidden.value ?? "")")
        let setModified = sheet.descendants(matching: .any).matching(NSPredicate(format: "label == 'Set date modified'")).firstMatch
        XCTAssertTrue(setModified.exists, sheet.debugDescription)
        setModified.clickToggle()
        XCTAssertTrue(sheet.datePickers["Date modified"].waitForExistence(timeout: 2), sheet.debugDescription)
        XCTAssertTrue(sheet.popUpButtons["Owner"].exists, sheet.debugDescription)
        try audit(app) { issue in
            if issue.auditType == .action, issue.element?.elementType == .popUpButton { return true }
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            print("AUDIT change attributes: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        sheet.buttons["Change"].click()
        XCTAssertTrue(waitFor { !self.names(in: self.leftTable).contains("song.mp3") }, "\(names(in: leftTable))")
    }

    /// Mark > Select Names on Clipboard, then Show > Show Only Selected and back.
    func testSelectNamesOnClipboardAndShowOnlySelected() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("song.mp3\nnotes.md\nmissing.txt\n", forType: .string)
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Mark"].click()
        menuBar.menuItems["Select Names on Clipboard"].click()
        let status = app.staticTexts["pane.left.status"]
        XCTAssertTrue(waitFor { (status.value as? String)?.hasPrefix("Selected 2 of 4 files,") == true }, "\(status.value ?? "")")
        menuBar.menuBarItems["Show"].click()
        menuBar.menuItems["Show Only Selected"].click()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["notes.md", "song.mp3"] }, "\(names(in: leftTable))")
        XCTAssertTrue(waitFor { (status.value as? String)?.contains("only selected items shown") == true }, "\(status.value ?? "")")
        menuBar.menuBarItems["Show"].click()
        menuBar.menuItems["Show Only Selected"].click()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 }, "\(names(in: leftTable))")
    }

    /// Shift+F3: the text and hex viewer reads rows as sentences; 3 switches to Hex, Cmd+F finds.
    func testTextAndHexViewer() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_VIEWER"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.rightTable).contains("guide.md") })
        leftTable.typeKey(.tab, modifierFlags: [])
        rightTable.typeText("gu")
        XCTAssertTrue(waitFor { self.rightTable.tableRows.allElementsBoundByIndex.contains { $0.isSelected && self.cellLabels($0).first == "guide.md" } })
        rightTable.typeKey(.F3, modifierFlags: .shift)
        let viewer = app.windows["guide.md"]
        XCTAssertTrue(viewer.waitForExistence(timeout: 3))
        let status = viewer.staticTexts["lister.status"]
        XCTAssertTrue(waitFor { (status.value as? String)?.contains("Text, UTF-8, 7 lines") == true }, "\(status.value ?? "")")
        let table = viewer.tables["lister.table"]
        XCTAssertTrue(table.staticTexts["line 1: # Guide"].waitForExistence(timeout: 3), table.debugDescription)
        XCTAssertTrue(table.staticTexts["line 2: empty"].exists, table.debugDescription)
        func auditViewer() throws {
            try audit(app) { issue in
                if issue.auditType == .action, issue.element?.elementType == .popUpButton { return true }
                if self.isCoveredElsewhere(issue, by: viewer) { return true }
                print("AUDIT lister: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
                return false
            }
        }
        // Opened by a key, the audit fails the cursor row's contrast although screenshots before
        // and after a click have the same pixels (white on the cursor colour); after a click it
        // passes every time (see progress.md).
        table.click()
        try auditViewer()
        // Without wrapping too.
        table.typeText("w")
        XCTAssertTrue(waitFor { (viewer.checkBoxes["Wrap lines"].value as? Int) == 0 })
        try auditViewer()
        table.typeText("3")
        XCTAssertTrue(table.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'offset 0: 23 20 47 75'")).firstMatch
            .waitForExistence(timeout: 3), table.debugDescription)
        XCTAssertTrue(waitFor { (status.value as? String)?.contains("Hex") == true }, "\(status.value ?? "")")
        try auditViewer()
        table.typeKey("f", modifierFlags: .command)
        let find = viewer.searchFields["Find text"]
        XCTAssertTrue(waitFor { (find.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        find.typeText("VIEWER\r")
        let result = viewer.staticTexts.matching(NSPredicate(format: "value == 'Found at offset 16'")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 5), "\(viewer.staticTexts["Find result"].value ?? "none")")
        find.typeKey(.escape, modifierFlags: [])
        table.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !viewer.exists })
    }

    /// Cmd+B (Branch View): every file of the folder and its subfolders in one list, nested ones
    /// read with their subfolder; Cmd+B again, or Backspace, goes back to the folder.
    func testBranchView() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let window = app.windows.element(boundBy: 0)
        let folderTitle = window.title
        leftTable.typeKey("b", modifierFlags: .command)
        let files = ["apple pie.txt", "notes.md", "pack.zip", "song.mp3", "track.flac"]
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).sorted() == files }, "\(names(in: leftTable))")
        XCTAssertTrue(waitFor { window.title == "Branch view - Basil" }, window.title)
        let row = leftTable.tableRows.allElementsBoundByIndex.first { $0.cells.firstMatch.label.hasPrefix("pack.zip") }
        XCTAssertEqual(row?.cells.firstMatch.label, "pack.zip, in Alpha/Inner")
        try audit(app) { issue in
            print("AUDIT branch view: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        // The same key goes back.
        leftTable.typeKey("b", modifierFlags: .command)
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 }, "\(names(in: leftTable))")
        XCTAssertTrue(waitFor { window.title == folderTitle }, window.title)
        // So does Backspace.
        leftTable.typeKey("b", modifierFlags: .command)
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).sorted() == files }, "\(names(in: leftTable))")
        leftTable.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 }, "\(names(in: leftTable))")
    }

    func testCalculateFolderSize() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        XCTAssertEqual(cellLabels(leftTable.tableRows.element(boundBy: 0)).prefix(2), ["Alpha", "dir"])
        leftTable.typeKey("s", modifierFlags: [.command, .shift])
        // Once calculated, the Size cell shows the folder's size and reads "dir, <size>".
        XCTAssertTrue(waitFor { self.cellLabels(self.leftTable.tableRows.element(boundBy: 0)).dropFirst().first?.hasPrefix("dir, ") == true },
                      "\(cellLabels(leftTable.tableRows.element(boundBy: 0)))")
    }

    /// With "Space calculates folder sizes" on (Settings, Navigation and Selection), Space on a folder also
    /// calculates its size.
    func testSpaceCalculatesFolderSize() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(",", modifierFlags: .command)
        let settings = app.windows["Basil Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        let tab = settingsSection("Navigation and Selection", in: settings)
        XCTAssertTrue(tab.waitForExistence(timeout: 2), settings.debugDescription)
        tab.click()
        let toggle = settings.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Space calculates folder sizes'")).firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 2), settings.debugDescription)
        XCTAssertEqual(toggle.value as? Int, 0, "off by default")
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT navigation settings: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        toggle.clickToggle()
        XCTAssertTrue(waitFor { (toggle.value as? Int) == 1 })
        settings.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitFor { !settings.exists })

        leftTable.click()
        leftTable.typeKey(.home, modifierFlags: [])
        leftTable.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(waitFor { self.cellLabels(self.leftTable.tableRows.element(boundBy: 0)).dropFirst().first?.hasPrefix("dir, ") == true },
                      "\(cellLabels(leftTable.tableRows.element(boundBy: 0)))")
    }

    /// The Git column: inside a repository (Beta) rows read their status after the name, and the
    /// column is there; outside one (the fixture root) it is left out.
    func testGitColumnInsideRepositoriesOnly() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_GIT"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        XCTAssertFalse(leftTable.buttons["Git"].exists || leftTable.staticTexts["Git"].exists, leftTable.debugDescription)
        let tracked = rightTable.tableRows.matching(NSPredicate(format: "label BEGINSWITH 'tracked.txt'")).firstMatch
        XCTAssertTrue(waitFor { self.cellLabels(tracked).contains("Modified") }, rightTable.debugDescription)
        XCTAssertEqual(cellLabels(tracked).prefix(2), ["tracked.txt", "Modified"])
        let new = rightTable.tableRows.matching(NSPredicate(format: "label BEGINSWITH 'new.txt'")).firstMatch
        XCTAssertTrue(waitFor { self.cellLabels(new).contains("Untracked") }, rightTable.debugDescription)
        // The window title names the branch while the active pane is in the repository.
        let window = app.windows.element(boundBy: 0)
        app.typeKey(.tab, modifierFlags: [])
        XCTAssertTrue(waitFor { window.title == "Beta (main) - Basil" }, window.title)
        app.typeKey(.tab, modifierFlags: [])
        XCTAssertTrue(waitFor { window.title.hasPrefix("basil-uitest-") && !window.title.contains("(") }, window.title)
        try audit(app) { _ in false }

        // Backspace out of the repository: the Git column goes, and the cursor stays on Beta
        // (the reload after the columns changed used to put it on the first item).
        let beta = leftTable.tableRows.element(boundBy: 1)
        leftTable.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(waitFor { beta.isSelected })
        leftTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("tracked.txt") }, "\(names(in: leftTable))")
        XCTAssertTrue(waitFor { self.leftTable.staticTexts["Git"].exists || self.leftTable.buttons["Git"].exists })
        leftTable.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(waitFor { !(self.leftTable.staticTexts["Git"].exists || self.leftTable.buttons["Git"].exists) })
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(beta.isSelected, "cursor stays on Beta after the Git column went")
    }

    /// Commit window: the changes read as sentences, the diff of the cursor file, Space stages,
    /// Cmd+Return commits and the pane's Git column follows.
    func testCommitWindowStagesAndCommits() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_GIT"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.rightTable).count == 2 })
        app.typeKey(.tab, modifierFlags: [])
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Commands"].click()
        menuBar.menuItems["Git"].hover()
        menuBar.menuItems["Commit..."].click()
        let window = app.windows["Commit in Beta"]
        XCTAssertTrue(window.waitForExistence(timeout: 5), app.debugDescription)
        let changes = window.tables["commit.changes"]
        func row(_ label: String) -> XCUIElement {
            changes.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
        }
        XCTAssertTrue(waitFor { row("new.txt, Untracked, not staged").exists }, changes.debugDescription)
        XCTAssertTrue(row("tracked.txt, Modified, not staged").exists, changes.debugDescription)
        let diff = window.tables["commit.diff"]
        let added = diff.descendants(matching: .any).matching(NSPredicate(format: "label == 'Added, line 1: new'")).firstMatch
        XCTAssertTrue(waitFor { added.exists }, diff.debugDescription)
        let summary = window.staticTexts["commit.summary"]
        XCTAssertTrue(waitFor { ((summary.value as? String) ?? "").contains("2 changes, 0 staged") }, "\(summary.value ?? "")")
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: window) { return true }
            print("AUDIT commit: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        // The cursor is on new.txt (first row): Space stages it.
        window.typeKey(.space, modifierFlags: [])
        XCTAssertTrue(waitFor { row("new.txt, Added, staged").exists }, changes.debugDescription)
        let message = window.textViews["commit.message"]
        message.click()
        message.typeText("Add new.txt")
        window.typeKey(.return, modifierFlags: .command)
        XCTAssertTrue(waitFor { !row("new.txt, Added, staged").exists && row("tracked.txt, Modified, not staged").exists },
                      changes.debugDescription)
        XCTAssertTrue(waitFor { ((summary.value as? String) ?? "").contains("1 change, 0 staged") }, "\(summary.value ?? "")")
        // The pane: new.txt is committed, so its Git cell is gone.
        let newRow = rightTable.tableRows.matching(NSPredicate(format: "label BEGINSWITH 'new.txt'")).firstMatch
        XCTAssertTrue(waitFor { !self.cellLabels(newRow).contains("Untracked") && !self.cellLabels(newRow).contains("Added") },
                      rightTable.debugDescription)
        window.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !window.exists })
    }

    /// Branches window: rows read as sentences, Cmd+N makes and switches to a branch, Return on
    /// another branch checks it out (a queue item).
    func testBranchesWindowCreatesAndChecksOut() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_GIT"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.rightTable).count == 2 })
        app.typeKey(.tab, modifierFlags: [])
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Commands"].click()
        menuBar.menuItems["Git"].hover()
        menuBar.menuItems["Branches..."].click()
        let window = app.windows["Branches of Beta"]
        XCTAssertTrue(window.waitForExistence(timeout: 5), app.debugDescription)
        let table = window.tables["branches.table"]
        func row(_ prefix: String) -> XCUIElement {
            table.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
        }
        XCTAssertTrue(waitFor { row("main, current, local only, first").exists }, table.debugDescription)
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: window) { return true }
            print("AUDIT branches: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        window.typeKey("n", modifierFlags: .command)
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        waitForFieldFocus(in: sheet)
        sheet.typeText("topic\r")
        XCTAssertTrue(waitFor { row("topic, current, local only").exists }, table.debugDescription)
        XCTAssertTrue(row("main, local only").exists, table.debugDescription)

        // main is the first row; Return checks it out.
        window.typeKey(.upArrow, modifierFlags: [])
        window.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor { row("main, current").exists }, table.debugDescription)
        window.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !window.exists })
    }

    /// Log: commits and changed files read as sentences, Return on a file opens its diff in that
    /// commit. Blame of the cursor file reads author first; the uncommitted line says so.
    func testLogAndBlameWindows() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_GIT"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.rightTable).count == 2 })
        app.typeKey(.tab, modifierFlags: [])
        rightTable.typeText("tr")
        XCTAssertTrue(waitFor { self.rightTable.tableRows.element(boundBy: 1).isSelected })
        let menuBar = app.menuBars.firstMatch
        func git(_ item: String) {
            menuBar.menuBarItems["Commands"].click()
            menuBar.menuItems["Git"].hover()
            menuBar.menuItems[item].click()
        }
        func element(_ container: XCUIElement, _ format: String, _ value: String) -> XCUIElement {
            container.descendants(matching: .any).matching(NSPredicate(format: format, value)).firstMatch
        }

        git("Log...")
        let log = app.windows["Log of Beta"]
        XCTAssertTrue(log.waitForExistence(timeout: 5), app.debugDescription)
        let commits = log.tables["log.commits"]
        XCTAssertTrue(waitFor { element(commits, "label CONTAINS %@", ", first, Basil Test, ").exists }, commits.debugDescription)
        let files = log.tables["log.files"]
        let added = element(files, "label == %@", "Added, tracked.txt")
        XCTAssertTrue(waitFor { added.exists }, files.debugDescription)
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: log) { return true }
            print("AUDIT log: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        added.click()
        log.typeKey(.return, modifierFlags: [])
        let diff = app.windows.matching(NSPredicate(format: "title BEGINSWITH 'tracked.txt in '")).firstMatch
        XCTAssertTrue(diff.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(waitFor { element(diff, "label == %@", "Added, line 1: one").exists }, diff.debugDescription)
        diff.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !diff.exists })
        log.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !log.exists })

        git("Blame...")
        let blame = app.windows["Blame of tracked.txt"]
        XCTAssertTrue(blame.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(waitFor { element(blame, "label == %@", "Not committed yet, line 1: two").exists }, blame.debugDescription)
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: blame) { return true }
            print("AUDIT blame: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        blame.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !blame.exists })
    }

    /// Push of a branch without an upstream asks to publish it; with no remote yet it takes a name
    /// and a URL, adds the remote and pushes with --set-upstream.
    func testPushPublishesABranchWithoutUpstream() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_GIT"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.rightTable).count == 2 })
        app.typeKey(.tab, modifierFlags: [])
        let menuBar = app.menuBars.firstMatch
        func git(_ item: String) {
            menuBar.menuBarItems["Commands"].click()
            menuBar.menuItems["Git"].hover()
            menuBar.menuItems[item].click()
        }
        git("Push")
        let sheet = app.windows.element(boundBy: 0).sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(sheet.staticTexts["Publish main?"].exists, sheet.debugDescription)
        XCTAssertEqual(sheet.textFields["Name"].value as? String, "origin")
        waitForFieldFocus(in: sheet)
        sheet.typeText("../../basil-uitest-origin.git")
        sheet.typeKey(.tab, modifierFlags: [])
        try auditSheet(sheet, "publish")
        sheet.buttons["Publish"].click()
        XCTAssertTrue(waitFor { !sheet.exists })

        git("Branches...")
        let window = app.windows["Branches of Beta"]
        XCTAssertTrue(window.waitForExistence(timeout: 5), app.debugDescription)
        let upToDate = window.tables["branches.table"].descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH 'main, current, up to date with origin/main'")).firstMatch
        XCTAssertTrue(waitFor({ upToDate.exists }, timeout: 10), window.debugDescription)
        window.typeKey(.escape, modifierFlags: [])
    }

    /// Compare by Content: the cursor file in each pane, a text comparison with one difference,
    /// Binary mode, Show only differences; two identical selected files get a message with OK.
    func testCompareByContent() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_COMPARE"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeText("no")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 3).isSelected })
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Files"].click()
        menuBar.menuItems["Compare by Content"].click()
        let window = app.windows["Compare notes.md and notes.md"]
        XCTAssertTrue(window.waitForExistence(timeout: 5), app.debugDescription)
        let summary = window.staticTexts["compare.summary"]
        XCTAssertTrue(waitFor { (summary.value as? String) == "1 difference, sizes 1 B and 11 B" }, "\(summary.value ?? "")")
        let table = window.tables["compare.table"]
        XCTAssertTrue(waitFor { table.tableRows.count == 2 }, table.debugDescription)
        // The cursor starts on the difference, which reads as one sentence.
        XCTAssertTrue(table.tableRows.element(boundBy: 1).isSelected)
        let row = table.tableRows.element(boundBy: 1).descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Only right, line 2: new line'")).firstMatch
        XCTAssertTrue(row.exists, table.debugDescription)
        try audit(app) { issue in
            if issue.auditType == .action, issue.element?.elementType == .popUpButton { return true }
            if self.isCoveredElsewhere(issue, by: window) { return true }
            print("AUDIT compare: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        // Up to the first line, then F8 jumps to the next difference.
        window.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue(waitFor { table.tableRows.element(boundBy: 0).isSelected })
        window.typeKey(.F8, modifierFlags: [])
        XCTAssertTrue(waitFor { table.tableRows.element(boundBy: 1).isSelected })

        let onlyDifferences = window.checkBoxes["Show only differences"]
        onlyDifferences.click()
        XCTAssertTrue(waitFor { table.tableRows.count == 1 }, table.debugDescription)
        window.popUpButtons["Mode"].click()
        window.menuItems["Binary"].click()
        XCTAssertTrue(waitFor { (summary.value as? String) == "1 difference, first at byte 1, sizes 1 B and 11 B" }, "\(summary.value ?? "")")
        XCTAssertTrue(waitFor { table.tableRows.count == 1 }, table.debugDescription)
        window.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !window.exists })

        // Two selected files with the same content.
        leftTable.click()
        leftTable.typeKey(.home, modifierFlags: [])
        leftTable.typeText("ap")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 2).isSelected })
        leftTable.typeKey(.downArrow, modifierFlags: .shift)
        leftTable.typeKey(.downArrow, modifierFlags: .shift)
        menuBar.menuBarItems["Files"].click()
        menuBar.menuItems["Compare by Content"].click()
        // Same content: a message with OK instead of the window, like TC.
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(sheet.staticTexts["The files are identical"].exists, sheet.debugDescription)
        XCTAssertTrue(sheet.staticTexts["apple pie.txt and notes.md have the same content, 1 B."].exists, sheet.debugDescription)
        XCTAssertFalse(app.windows["Compare apple pie.txt and notes.md"].exists)
        try audit(app) { issue in self.isCoveredElsewhere(issue, by: sheet) }
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor { !sheet.exists })
    }

    /// Cmd+J: View Options change only the active tab; Reset to Global Settings shows only then.
    func testViewOptionsChangeOnlyThisTab() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("j", modifierFlags: .command)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(sheet.buttons["Reset to Global Settings"].exists)
        // The sheet slides in: audited once it is in place (the audit samples screen pixels).
        Thread.sleep(forTimeInterval: 1)                                 // AppKit would move the focus after the key
        try auditSheet(sheet, "view options")
        for name in ["Folders on top", "Show hidden files", "Relative dates in the last week"] {
            let control = toggle(name, in: sheet)
            let before = control.value as? Int
            // The form scrolls: bring the switch above the sheet's buttons first.
            let form = sheet.scrollViews.firstMatch
            for _ in 0..<10 where control.frame.maxY > form.frame.maxY - 4 { form.scroll(byDeltaX: 0, deltaY: -120) }
            control.clickToggle()
            XCTAssertTrue(waitFor { (control.value as? Int) != before }, "\(name): \(control.debugDescription)")
        }
        XCTAssertTrue(waitFor { sheet.buttons["Reset to Global Settings"].exists }, sheet.debugDescription)
        XCTAssertTrue(waitFor { self.names(in: self.leftTable)
            == [".secret", "Alpha", "apple pie.txt", "Beta", "notes.md", "song.mp3", "track.flac"] },
            "\(names(in: leftTable))")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !sheet.exists })
        let row = leftTable.tableRows.element(boundBy: 2)
        XCTAssertTrue(row.label.contains("just now") || row.label.contains("minute ago"), row.label)
        // The other pane keeps the global settings (it starts in Beta; its parent is the fixture).
        leftTable.typeKey(.tab, modifierFlags: [])
        rightTable.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.rightTable)
            == ["Alpha", "Beta", "apple pie.txt", "notes.md", "song.mp3", "track.flac"] }, "\(names(in: rightTable))")
        rightTable.typeKey(.tab, modifierFlags: [])

        leftTable.typeKey("j", modifierFlags: .command)
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        sheet.buttons["Reset to Global Settings"].click()
        XCTAssertTrue(waitFor { !sheet.buttons["Reset to Global Settings"].exists })
        XCTAssertTrue(waitFor { self.names(in: self.leftTable)
            == ["Alpha", "Beta", "apple pie.txt", "notes.md", "song.mp3", "track.flac"] }, "\(names(in: leftTable))")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor { !sheet.exists })
    }

    func testGoToPathWithSuggestions() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("g", modifierFlags: [.command, .shift])
        let field = app.textFields["goto.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertTrue(waitFor { (field.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeText("al")   // relative to the pane's folder; matches without case
        let suggestions = app.tables["goto.suggestions"]
        XCTAssertTrue(waitFor { suggestions.staticTexts["Alpha"].exists }, suggestions.debugDescription)
        app.typeKey(.tab, modifierFlags: [])   // completes to "Alpha/"
        XCTAssertTrue(waitFor { (field.value as? String) == "Alpha/" }, "\(field.value ?? "")")
        XCTAssertTrue(waitFor { suggestions.staticTexts["Inner"].exists }, suggestions.debugDescription)
        try audit(app) { issue in
            // The field being edited makes the audit report a parent/child mismatch (AppKit field editor).
            if issue.auditType == .parentChild { return true }
            if self.isCoveredElsewhere(issue, by: self.app.sheets.firstMatch) { return true }
            print("AUDIT go to: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["Inner"] }, "\(names(in: leftTable))")

        // A file: its folder opens with the cursor on it.
        leftTable.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        XCTAssertTrue(waitFor { (field.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeText("../track.flac\r")
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 5).isSelected })
    }

    func testFinderGoKeys() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("c", modifierFlags: [.command, .shift])
        let path = app.groups["pane.left.path"]
        XCTAssertTrue(waitFor { (path.value as? String) == "/Volumes" }, "\(path.value ?? "")")
    }

    func testPaneTabs() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let path = app.groups["pane.left.path"]
        let fixture = try XCTUnwrap(path.value as? String)
        let tabs = app.tabGroups["pane.left.tabs"]
        XCTAssertFalse(tabs.exists)                                      // one tab: no tab row
        leftTable.typeKey(.tab, modifierFlags: .control)                 // one tab: the focus stays in the list
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true"))
        Thread.sleep(forTimeInterval: 1)                                 // AppKit would move the focus after the key
        XCTAssertTrue(waitFor { focused.count == 1 && focused.firstMatch.elementType == .tableRow }, focused.debugDescription)
        leftTable.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(tabs.waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertEqual(tabs.radioButtons.count, 2)
        leftTable.typeKey(.enter, modifierFlags: [])                     // Alpha, in the new tab
        XCTAssertTrue(waitFor { (path.value as? String) == fixture + "/Alpha" })
        XCTAssertTrue(waitFor { tabs.radioButtons.element(boundBy: 1).label == "Alpha" })
        try audit(app) { issue in
            print("AUDIT tabs: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        leftTable.typeKey(.tab, modifierFlags: .control)                 // next tab wraps to the first
        XCTAssertTrue(waitFor { (path.value as? String) == fixture }, "\(path.value ?? "")")
        XCTAssertTrue(waitFor { (tabs.radioButtons.element(boundBy: 0).value as? Int) == 1 })
        leftTable.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(waitFor { (path.value as? String) == fixture + "/Alpha" })
        leftTable.typeKey("w", modifierFlags: .command)                  // closes Alpha's tab
        XCTAssertTrue(waitFor { (path.value as? String) == fixture }, "\(path.value ?? "")")
        XCTAssertTrue(waitFor { !tabs.exists })

        // A locked tab keeps its folder: Enter on a folder opens it in a new tab.
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Tabs"].click()
        menuBar.menuItems["Lock Tab"].click()
        leftTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(tabs.waitForExistence(timeout: 3))
        XCTAssertTrue(waitFor { (path.value as? String) == fixture + "/Alpha" })
        XCTAssertEqual(tabs.radioButtons.element(boundBy: 0).label, "\(URL(fileURLWithPath: fixture).lastPathComponent) (locked)")
        leftTable.typeKey(.tab, modifierFlags: [.control, .shift])
        XCTAssertTrue(waitFor { (path.value as? String) == fixture })
    }

    /// Cmd+T, back to the first tab, Enter: the folder opens in the first tab (reported with Dropbox).
    func testEnterInTheFirstTabAfterNewTab() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let path = app.groups["pane.left.path"]
        let fixture = try XCTUnwrap(path.value as? String)
        let tabs = app.tabGroups["pane.left.tabs"]
        leftTable.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(tabs.waitForExistence(timeout: 3))
        leftTable.typeKey(.tab, modifierFlags: .control)
        XCTAssertTrue(waitFor { (tabs.radioButtons.element(boundBy: 0).value as? Int) == 1 })
        leftTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(waitFor { (path.value as? String) == fixture + "/Alpha" })
        XCTAssertTrue(waitFor { tabs.radioButtons.element(boundBy: 0).label == "Alpha" }, tabs.debugDescription)
        XCTAssertEqual(tabs.radioButtons.element(boundBy: 0).value as? Int, 1)
        XCTAssertEqual(tabs.radioButtons.element(boundBy: 1).label, URL(fileURLWithPath: fixture).lastPathComponent)
    }

    /// The same on a server: the folder opens in the first tab (reported with Dropbox).
    func testEnterInTheFirstTabAfterNewTabOnServer() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_SSHD"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("k", modifierFlags: .command)
        let sheet = app.sheets.firstMatch
        if !sheet.waitForExistence(timeout: 2) { leftTable.typeKey("k", modifierFlags: .command) }
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        sheet.buttons["Connect"].click()
        let alert = app.sheets.firstMatch
        XCTAssertTrue(waitFor { alert.buttons["Trust Once"].exists })
        alert.buttons["Trust Once"].click()
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable).count == 6 && !alert.exists }, timeout: 10))
        let path = app.groups["pane.left.path"]
        XCTAssertTrue(waitFor { path.buttons.firstMatch.label.contains("@127.0.0.1:") })
        let start = try XCTUnwrap(path.value as? String)
        let tabs = app.tabGroups["pane.left.tabs"]
        leftTable.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(tabs.waitForExistence(timeout: 3))
        leftTable.typeKey(.tab, modifierFlags: .control)
        XCTAssertTrue(waitFor { (tabs.radioButtons.element(boundBy: 0).value as? Int) == 1 })
        leftTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(waitFor { (path.value as? String) == start + "/Alpha" }, "\(path.value ?? "")")
        XCTAssertTrue(waitFor { tabs.radioButtons.element(boundBy: 0).label == "Alpha" }, tabs.debugDescription)
        XCTAssertEqual(tabs.radioButtons.element(boundBy: 0).value as? Int, 1)
    }

    /// Shift+F10 or a right click opens the context menu of the cursor item with what fits it.
    func testContextMenu() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let path = app.groups["pane.left.path"]
        let fixture = try XCTUnwrap(path.value as? String)
        func openMenu() -> XCUIElement {
            leftTable.typeKey(.F10, modifierFlags: .shift)
            let menu = app.menus.containing(.menuItem, identifier: "Copy Name").containing(.menuItem, identifier: "Get Info").firstMatch
            XCTAssertTrue(waitFor { menu.exists }, app.debugDescription)
            return menu
        }
        func titles(_ menu: XCUIElement) -> [String] {
            menu.menuItems.allElementsBoundByIndex.map(\.title).filter { !$0.isEmpty }
        }
        // Alpha (a folder): no View or Edit, no Unpack, no Copy Link on a local disk.
        var menu = openMenu()
        var items = titles(menu)
        XCTAssertTrue(items.contains("Open") && items.contains("Calculate Folder Size") && items.contains("Get Info"), "\(items)")
        XCTAssertFalse(items.contains("View") || items.contains("Edit") || items.contains("Unpack...") || items.contains("Copy Link"), "\(items)")
        menu.menuItems["Copy Path"].click()
        XCTAssertTrue(waitFor { NSPasteboard.general.string(forType: .string) == fixture + "/Alpha" },
                      NSPasteboard.general.string(forType: .string) ?? "")

        // A right click on notes.md moves the cursor there: View and Edit, no folder size.
        leftTable.tableRows.element(boundBy: 3).coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).rightClick()
        menu = app.menus.containing(.menuItem, identifier: "Copy Name").containing(.menuItem, identifier: "Get Info").firstMatch
        XCTAssertTrue(waitFor { menu.exists }, app.debugDescription)
        items = titles(menu)
        XCTAssertTrue(items.contains("View") && items.contains("Edit") && items.contains("Rename"), "\(items)")
        XCTAssertFalse(items.contains("Calculate Folder Size"), "\(items)")
        menu.menuItems["Copy Name"].click()
        XCTAssertTrue(waitFor { NSPasteboard.general.string(forType: .string) == "notes.md" })
        XCTAssertTrue(leftTable.tableRows.element(boundBy: 3).isSelected)

        // The keys work the same from the Commands menu; Escape closes the context menu.
        menu = openMenu()
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !menu.exists })
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Commands"].click()
        XCTAssertTrue(menuBar.menuItems["Copy Link"].exists)
        app.typeKey(.escape, modifierFlags: [])

        // Cmd+C copies the name, Cmd+Option+C the path.
        leftTable.typeKey("c", modifierFlags: .command)
        XCTAssertTrue(waitFor { NSPasteboard.general.string(forType: .string) == "notes.md" })
        leftTable.typeKey("c", modifierFlags: [.command, .option])
        XCTAssertTrue(waitFor { NSPasteboard.general.string(forType: .string) == fixture + "/notes.md" },
                      NSPasteboard.general.string(forType: .string) ?? "")

        // Mac menu order: Files comes before Edit.
        let titles = menuBar.menuBarItems.allElementsBoundByIndex.map(\.title)
        let files = try XCTUnwrap(titles.firstIndex(of: "Files")), edit = try XCTUnwrap(titles.firstIndex(of: "Edit"))
        XCTAssertEqual(edit, files + 1, "\(titles)")
        XCTAssertLessThan(edit, try XCTUnwrap(titles.firstIndex(of: "Mark")), "\(titles)")
    }

    func testPathBarGoesToAnyPartOfThePath() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let path = app.groups["pane.left.path"]
        XCTAssertTrue(path.exists, app.debugDescription)
        let fixture = try XCTUnwrap(path.value as? String)
        leftTable.typeKey(.enter, modifierFlags: [])                     // Alpha
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["Inner"] })
        leftTable.typeKey(.enter, modifierFlags: [])                     // Inner
        XCTAssertTrue(waitFor { (path.value as? String) == fixture + "/Alpha/Inner" }, "\(path.value ?? "")")
        // One button per part, the last is the current folder.
        let parts = path.buttons
        XCTAssertEqual(parts.element(boundBy: parts.count - 1).label, "Inner")
        XCTAssertEqual(parts.element(boundBy: parts.count - 2).label, "Alpha")
        try audit(app) { issue in
            print("AUDIT path bar: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        // Clicking a part goes there, with the cursor on the folder leading back.
        parts.element(boundBy: parts.count - 3).click()
        XCTAssertTrue(waitFor { (path.value as? String) == fixture }, "\(path.value ?? "")")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 0).isSelected })

        // Cmd+L, Left, Return: the parent folder by keyboard; the list has focus again.
        leftTable.typeKey(.enter, modifierFlags: [])                     // Alpha
        XCTAssertTrue(waitFor { (path.value as? String) == fixture + "/Alpha" })
        leftTable.typeKey("l", modifierFlags: .command)
        let last = parts.element(boundBy: parts.count - 1)
        XCTAssertTrue(waitFor { (last.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeKey(.leftArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor { (path.value as? String) == fixture }, "\(path.value ?? "")")
        // The list has focus again (after a cursor move, its cursor row is the focused element).
        func listHasFocus() -> Bool {
            (leftTable.value(forKey: "hasKeyboardFocus") as? Bool) == true
                || (leftTable.tableRows.element(boundBy: 0).value(forKey: "hasKeyboardFocus") as? Bool) == true
        }
        XCTAssertTrue(waitFor { listHasFocus() })
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 0).isSelected })
        // Escape leaves the bar without going anywhere.
        leftTable.typeKey("l", modifierFlags: .command)
        let current = parts.element(boundBy: parts.count - 1)
        XCTAssertTrue(waitFor { (current.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { listHasFocus() })
        XCTAssertEqual(path.value as? String, fixture)
    }

    func testGoToRootGoesToTheTopOfTheVolume() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        let path = app.groups["pane.left.path"]
        XCTAssertNotEqual(path.value as? String, "/")
        // The fixture is on the startup disk, so its root is "/".
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Commands"].click()
        menuBar.menuItems["Go To"].hover()
        let item = menuBar.menuItems["Go to Root"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.click()
        XCTAssertTrue(waitFor { (path.value as? String) == "/" }, "\(path.value ?? "")")
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("Users") })
    }

    func testInfoSheet() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeText("so")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 4).isSelected })
        leftTable.typeKey("i", modifierFlags: .command)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        XCTAssertTrue(sheet.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'song.mp3' OR value CONTAINS 'song.mp3'")).firstMatch.exists,
                      sheet.debugDescription)
        XCTAssertTrue(sheet.popUpButtons["Open with"].exists, sheet.debugDescription)
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || !element.isEnabled {
                return true
            }
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            print("AUDIT info: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !sheet.exists })
    }

    func testHomeAndEndKeys() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(.end, modifierFlags: [])
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 5).isSelected })
        leftTable.typeKey(.home, modifierFlags: [])
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 0).isSelected })
    }

    func testRowsReadLikeTotalCommanderColumns() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        // A folder's empty extension cell is left out (VoiceOver would say "column 2, row 1" for it)
        // and its size reads "dir".
        let folder = cellLabels(leftTable.tableRows.element(boundBy: 0))
        XCTAssertEqual(folder.count, 4, "\(folder)")
        XCTAssertEqual(folder.prefix(2), ["Alpha", "dir"])
        XCTAssertEqual(cellLabels(leftTable.tableRows.element(boundBy: 4)).prefix(2), ["song.mp3", "1 B"])
        // The row itself carries the whole row, read when the cursor row has VoiceOver focus.
        XCTAssertTrue(leftTable.tableRows.element(boundBy: 4).label.hasPrefix("song.mp3, 1 B, "),
                      leftTable.tableRows.element(boundBy: 4).label)
    }

    func testBriefAndFullViews() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(XCUIKeyboardKey.F1, modifierFlags: [.control, .shift])
        XCTAssertTrue(waitFor { self.leftTable.tableColumns.count == 1 })
        // Names always include the extension.
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("song.mp3") }, "\(names(in: leftTable))")
        leftTable.typeKey(XCUIKeyboardKey.F2, modifierFlags: [.control, .shift])
        XCTAssertTrue(waitFor { self.leftTable.tableColumns.count == 4 })
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("song.mp3") })
    }

    func testSortKeysReverse() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(XCUIKeyboardKey.F4, modifierFlags: [.control, .shift])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["Alpha", "Beta", "track.flac", "notes.md", "song.mp3", "apple pie.txt"] },
                      "\(names(in: leftTable))")
        // The same key again reverses the order; folders stay first.
        leftTable.typeKey(XCUIKeyboardKey.F4, modifierFlags: [.control, .shift])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["Beta", "Alpha", "apple pie.txt", "song.mp3", "notes.md", "track.flac"] },
                      "\(names(in: leftTable))")
        leftTable.typeKey(XCUIKeyboardKey.F7, modifierFlags: [.control, .shift])
        XCTAssertTrue(waitFor { Set(self.names(in: self.leftTable).prefix(2)) == ["Alpha", "Beta"] }, "\(names(in: leftTable))")
        leftTable.typeKey(XCUIKeyboardKey.F3, modifierFlags: [.control, .shift])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["Alpha", "Beta", "apple pie.txt", "notes.md", "song.mp3", "track.flac"] })
    }

    func testMenusRunRegistryCommands() {
        XCTAssertTrue(waitFor { self.leftTable.tableColumns.count == 4 })
        let menuBar = app.menuBars.firstMatch
        for title in ["Files", "Mark", "Commands", "Net", "Show", "Start", "Tabs", "Edit", "Window", "Help"] {
            XCTAssertTrue(menuBar.menuBarItems[title].exists, "missing menu \(title)")
        }
        menuBar.menuBarItems["Files"].click()
        XCTAssertTrue(menuBar.menuItems["Copy"].waitForExistence(timeout: 2))
        XCTAssertTrue(menuBar.menuItems["Archives"].exists)
        app.typeKey(.escape, modifierFlags: [])
        menuBar.menuBarItems["Net"].click()
        XCTAssertTrue(menuBar.menuItems["Connect to Server..."].waitForExistence(timeout: 2))
        XCTAssertTrue(menuBar.menuItems["Connect to Server..."].isEnabled)
        XCTAssertFalse(menuBar.menuItems["Disconnect"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])

        menuBar.menuBarItems["Show"].click()
        menuBar.menuItems["View Mode"].click()
        menuBar.menuItems["Brief View"].click()
        XCTAssertTrue(waitFor { self.leftTable.tableColumns.count == 1 })
        // The keys still go to the pane, not to the menu items that show them.
        leftTable.typeKey(XCUIKeyboardKey.F2, modifierFlags: [.control, .shift])
        XCTAssertTrue(waitFor { self.leftTable.tableColumns.count == 4 })
    }

    func testLocationsMenuOpensForCurrentPane() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("d", modifierFlags: .command)
        XCTAssertTrue(app.menuItems["Home"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.menuItems["Add Current Folder to Bookmarks"].exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    func testColumnsAreConfigurableInSettings() throws {
        XCTAssertTrue(waitFor { self.leftTable.tableColumns.count == 4 })
        let settings = openSettingsSection("Views and Columns")
        let created = settings.checkBoxes["Date created"]
        XCTAssertTrue(created.waitForExistence(timeout: 2), settings.debugDescription)
        created.click()
        XCTAssertTrue(waitFor { self.leftTable.tableColumns.count == 5 })
        // Audits the app with the settings window in front.
        try audit(app) { issue in
            // SwiftUI's own Picker pop-up button reports "Action is missing" to the audit although
            // VoiceOver can open it (VO-Space). Verify manually with VoiceOver when changing pickers.
            // Disabled controls (e.g. "Add Column" when every column is already in the view) have no action by design.
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || !element.isEnabled {
                return true
            }
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT settings: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
    }

    /// Settings, Keys: pick a command, record a key (one in use asks to take it), assign it,
    /// and the pane runs it; Reset All Keys brings the defaults back.
    func testKeysSettingsTab() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(",", modifierFlags: .command)
        let settings = app.windows["Basil Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        let tab = settingsSection("Keys", in: settings)
        XCTAssertTrue(tab.waitForExistence(timeout: 2), settings.debugDescription)
        tab.click()
        let filter = settings.textFields["Filter commands"]
        XCTAssertTrue(filter.waitForExistence(timeout: 2), settings.debugDescription)
        filter.click()
        filter.typeText("Copy Path")
        let row = settings.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Copy Path, Option+Cmd+C' OR value == 'Copy Path, Option+Cmd+C'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 2), settings.debugDescription)
        row.click()
        let recorder = settings.buttons["Record new key for Copy Path"]
        XCTAssertTrue(recorder.waitForExistence(timeout: 2), settings.debugDescription)
        XCTAssertTrue(settings.buttons["Remove Option+Cmd+C"].exists)
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element, !element.isEnabled { return true }
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT keys settings: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        // Cmd+K belongs to Connect to Server; Cmd+W while recording is recorded, not closing.
        recorder.click()
        XCTAssertTrue(waitFor { (recorder.value as? String) == "Press the new key" })
        settings.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.buttons["Assign Cmd+W"].waitForExistence(timeout: 2), settings.debugDescription)
        settings.buttons["Cancel"].click()
        recorder.click()
        settings.typeKey("k", modifierFlags: .command)
        let conflict = settings.staticTexts.matching(NSPredicate(
            format: "value BEGINSWITH 'Cmd+K is used by Connect to Server.' OR label BEGINSWITH 'Cmd+K is used by Connect to Server.'")).firstMatch
        XCTAssertTrue(conflict.waitForExistence(timeout: 2), settings.debugDescription)
        settings.buttons["Assign Cmd+K"].click()
        XCTAssertTrue(settings.buttons["Remove Cmd+K"].waitForExistence(timeout: 2), settings.debugDescription)
        XCTAssertTrue(settings.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Copy Path, Cmd+K, Option+Cmd+C' OR value == 'Copy Path, Cmd+K, Option+Cmd+C'")).firstMatch.exists, settings.debugDescription)
        settings.buttons["Remove Option+Cmd+C"].click()
        XCTAssertTrue(waitFor { !settings.buttons["Remove Option+Cmd+C"].exists })
        settings.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitFor { !settings.exists })

        // In the pane Cmd+K now copies the path; Cmd+Option+C does nothing.
        NSPasteboard.general.clearContents()
        leftTable.click()
        leftTable.typeKey(.home, modifierFlags: [])
        leftTable.typeKey("k", modifierFlags: .command)
        let fixture = try XCTUnwrap(app.groups["pane.left.path"].value as? String)
        XCTAssertTrue(waitFor { NSPasteboard.general.string(forType: .string) == fixture + "/Alpha" },
                      NSPasteboard.general.string(forType: .string) ?? "")
        XCTAssertFalse(app.sheets.firstMatch.exists, "Cmd+K no longer opens the connections")

        // Reset All Keys asks first, then Cmd+K connects again.
        leftTable.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        tab.click()
        settings.buttons["Reset All Keys..."].click()
        let confirm = app.sheets.buttons["Reset All Keys"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 2), app.debugDescription)
        confirm.click()
        XCTAssertTrue(waitFor { !settings.buttons["Reset All Keys..."].isEnabled })
        settings.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitFor { !settings.exists })
        leftTable.click()
        leftTable.typeKey("c", modifierFlags: [.command, .option])
        XCTAssertTrue(waitFor { NSPasteboard.general.string(forType: .string) == fixture + "/Alpha" })
    }

    /// Settings > Confirmations: with "Ask before deleting items permanently" off, Shift+F8 deletes
    /// at once. (Permanent rather than Trash, so the test never touches the user's Trash.)
    func testConfirmationsTabTurnsOffTheDeleteQuestion() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(",", modifierFlags: .command)
        let settings = app.windows["Basil Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        let tab = settingsSection("Confirmations", in: settings)
        XCTAssertTrue(tab.waitForExistence(timeout: 2), settings.debugDescription)
        tab.click()
        let trash = settings.switches["Ask before moving items to the Trash"]
        XCTAssertTrue(trash.waitForExistence(timeout: 2), settings.debugDescription)
        XCTAssertEqual(trash.value as? Int, 1, "Trash moves ask by default")
        let permanent = settings.switches["Ask before deleting items permanently"]
        XCTAssertEqual(permanent.value as? Int, 1, "permanent deletes ask by default")
        XCTAssertEqual(settings.switches["Ask before duplicating several items"].value as? Int, 1)
        XCTAssertTrue(settings.staticTexts["None"].exists, settings.debugDescription)
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element, !element.isEnabled { return true }
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT confirmation settings: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        permanent.clickToggle()
        XCTAssertTrue(waitFor { permanent.value as? Int == 0 })
        settings.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitFor { !settings.exists })

        leftTable.click()
        leftTable.typeText("so")
        let songRow = names(in: leftTable).firstIndex(of: "song.mp3") ?? -1
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: songRow).isSelected }, "\(names(in: leftTable))")
        leftTable.typeKey(.F8, modifierFlags: .shift)
        XCTAssertTrue(waitFor { !self.names(in: self.leftTable).contains("song.mp3") }, "\(names(in: leftTable))")
        XCTAssertFalse(app.sheets.firstMatch.exists)
    }

    func testFileOperationsSettings() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(",", modifierFlags: .command)
        let settings = app.windows["Basil Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        let tab = settingsSection("File Operations", in: settings)
        XCTAssertTrue(tab.waitForExistence(timeout: 2), settings.debugDescription)
        tab.click()
        let verify = settings.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Verify copies by reading the destination back'")).firstMatch
        XCTAssertTrue(verify.waitForExistence(timeout: 2), settings.debugDescription)
        XCTAssertEqual(verify.elementType, .switch)
        XCTAssertEqual(verify.value as? Int, 0, "verification is off by default")
        XCTAssertTrue(settings.steppers["Retries when a file changes during copying"].exists, settings.debugDescription)
        let secure = settings.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Secure copy and move'")).firstMatch
        XCTAssertEqual(secure.value as? Int, 0, "secure mode is off by default")
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element, !element.isEnabled { return true }
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT copy settings: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
    }

    func testMultiRenameWithPreviewAndUndo() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeText("so")
        leftTable.typeKey(.space, modifierFlags: [])
        leftTable.typeKey(.downArrow, modifierFlags: [])   // track
        leftTable.typeKey(.space, modifierFlags: [])
        leftTable.typeKey(.F6, modifierFlags: .shift)   // several items selected: Shift+F6 opens Multi-Rename

        // A modal window is a dialog to accessibility.
        let window = app.dialogs["Multi-Rename"]
        XCTAssertTrue(window.waitForExistence(timeout: 3), app.debugDescription)
        let mask = window.textFields["Name mask"]
        XCTAssertTrue(mask.exists, window.debugDescription)
        mask.typeKey("a", modifierFlags: .command)
        mask.typeText("[N] [C]")
        // The preview is a table: Old name, New name, Status, Modified.
        let newName = window.tables["multiRename.preview"].staticTexts.matching(
            NSPredicate(format: "label == %@ OR value == %@", "song 1.mp3", "song 1.mp3")).firstMatch
        XCTAssertTrue(newName.waitForExistence(timeout: 5), window.debugDescription)
        XCTAssertEqual(window.tables["multiRename.preview"].tableColumns.count, 4, window.debugDescription)
        mask.typeKey(.tab, modifierFlags: [])   // ends editing: an active field editor fails the audit's parent check
        try audit(app) { issue in
            // SwiftUI Menu and Picker pop-up buttons report "Action is missing" although VoiceOver opens them;
            // disabled controls have no action by design.
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || element.elementType == .menuButton || !element.isEnabled {
                return true
            }
            if self.isCoveredElsewhere(issue, by: window) { return true }
            print("AUDIT multi-rename: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        mask.click()
        app.typeKey(.return, modifierFlags: [])   // Return in the mask field starts, as in TC
        XCTAssertTrue(waitFor { !window.exists })
        XCTAssertTrue(waitFor { Set(self.names(in: self.leftTable)).isSuperset(of: ["song 1.mp3", "track 2.flac"]) },
                      "\(names(in: leftTable))")

        leftTable.typeKey("m", modifierFlags: .command)
        XCTAssertTrue(window.waitForExistence(timeout: 3))
        window.buttons["Undo Last Rename"].click()
        XCTAssertTrue(waitFor { Set(self.names(in: self.leftTable)).isSuperset(of: ["song.mp3", "track.flac"]) },
                      "\(names(in: leftTable))")
    }

    func testMainWindowPassesAccessibilityAudit() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        XCTAssertTrue(rightTable.exists)
        try audit(app) { issue in
            print("AUDIT: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
    }

    func testCommandWClosesSettings() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(",", modifierFlags: .command)
        let settings = app.windows["Basil Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitFor { !settings.exists })
        XCTAssertTrue(leftTable.exists, "Cmd+W must not close the main window")
    }

    func testSoundsAndSpeechTab() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(",", modifierFlags: .command)
        let settings = app.windows["Basil Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        let tab = settingsSection("Sounds and Speech", in: settings)
        XCTAssertTrue(tab.waitForExistence(timeout: 2), settings.debugDescription)
        tab.click()
        let speak = settings.descendants(matching: .any).matching(NSPredicate(format: "label == 'Finished: speak'")).firstMatch
        XCTAssertTrue(speak.waitForExistence(timeout: 2), settings.debugDescription)
        // Progress sounds: one switch, on at first.
        let progressSounds = settings.switches["Progress sounds"]
        XCTAssertTrue(progressSounds.exists, settings.debugDescription)
        XCTAssertEqual(progressSounds.value as? Int, 1)
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || !element.isEnabled {
                return true
            }
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT sounds: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
    }

    /// F5 with an empty target refuses the pane's own folder and asks again; "Only files matching"
    /// copies only the matching files, and a selected folder without any is not made.
    func testCopyWithOnlyFilesMatching() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("a", modifierFlags: .command)          // everything ...
        leftTable.typeKey(.downArrow, modifierFlags: [])
        leftTable.typeKey(.space, modifierFlags: [])             // ... but Beta, the target
        leftTable.typeKey(.F5, modifierFlags: [])
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        waitForFieldFocus(in: sheet)
        let field = sheet.textFields["Target folder"]
        let beta = field.value as? String ?? ""
        XCTAssertTrue(beta.hasSuffix("/Beta"), beta)
        let mask = sheet.comboBoxes["Only files matching"]
        XCTAssertTrue(mask.exists, sheet.debugDescription)
        XCTAssertEqual(mask.value as? String ?? "", "")

        field.typeKey("a", modifierFlags: .command)
        field.typeKey(.delete, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        // Empty is this pane's folder, where the items already are: asked again.
        let notice = sheet.staticTexts.containing(NSPredicate(format: "value CONTAINS 'already in'")).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 3), sheet.debugDescription)
        waitForFieldFocus(in: sheet)
        app.typeText(beta)
        mask.click()
        mask.typeText("*.mp3;*.flac")
        app.typeKey(.tab, modifierFlags: [])
        try auditSheet(sheet, "copy with mask")
        sheet.buttons["Copy"].click()
        if !waitFor({ self.names(in: self.rightTable) == ["song.mp3", "track.flac"] }) {
            let sheetText = app.sheets.firstMatch.exists ? app.sheets.firstMatch.debugDescription : "no sheet"
            leftTable.typeKey("j", modifierFlags: [.command, .shift])
            let query = app.descendants(matching: .any).matching(identifier: "queue.row")
            _ = waitFor { query.allElementsBoundByIndex.allSatisfy { !$0.label.isEmpty } }
            let rows = query.allElementsBoundByIndex.map { ($0.value as? String) ?? $0.label }
            XCTFail("right=\(names(in: rightTable)) left=\(names(in: leftTable)) queue=\(rows) sheet=\(sheetText)")
        }
    }

    /// F7 new folder, F5 copy, Shift+F6 rename, Shift+F8 delete, each through its dialog and the queue.
    func testFileOperationsWithKeyboard() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })

        leftTable.typeKey(.F7, modifierFlags: [])
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        waitForFieldFocus(in: sheet)
        app.typeText("Gamma\r")
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("Gamma") }, "\(names(in: leftTable))")

        leftTable.typeText("so")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 5).isSelected })
        leftTable.typeKey(.F5, modifierFlags: [])
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        XCTAssertTrue(sheet.textFields["Target folder"].exists, sheet.debugDescription)
        app.typeKey(.return, modifierFlags: [])
        if !waitFor({ self.names(in: self.rightTable) == ["song.mp3"] }) {
            let sheetText = sheet.exists ? sheet.debugDescription : "no sheet"
            leftTable.typeKey("j", modifierFlags: [.command, .shift])
            let query = app.descendants(matching: .any).matching(identifier: "queue.row")
            _ = waitFor { query.allElementsBoundByIndex.allSatisfy { !$0.label.isEmpty } }
            let rows = query.allElementsBoundByIndex.map { ($0.value as? String) ?? $0.label }
            XCTFail("right=\(names(in: rightTable)) queue=\(rows) sheet=\(sheetText)")
        }

        leftTable.typeKey(.F6, modifierFlags: .shift)
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        waitForFieldFocus(in: sheet)
        app.typeText("tune\r")   // the name without its extension is selected, so this keeps ".mp3"
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("tune.mp3") }, "\(names(in: leftTable))")
        XCTAssertFalse(names(in: leftTable).contains("song.mp3"))

        leftTable.typeKey(.F8, modifierFlags: .shift)   // the cursor is on the renamed item
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        XCTAssertTrue(sheet.buttons["Delete"].exists, sheet.debugDescription)
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            // The system NSAlert draws this text on translucent glass over the panes. Measured in the
            // audit's own element screenshot (dark mode): E7E7E7 on 454545, 7.7:1, yet it is reported.
            if issue.auditType == .contrast, (issue.element?.value as? String) == "This cannot be undone." { return true }
            print("AUDIT delete dialog: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        app.typeKey(.return, modifierFlags: [])
        if !waitFor({ !self.names(in: self.leftTable).contains("tune.mp3") }) {
            leftTable.typeKey("j", modifierFlags: [.command, .shift])
            let query = app.descendants(matching: .any).matching(identifier: "queue.row")
            _ = waitFor { query.count > 0 }
            XCTFail("left=\(names(in: leftTable)) queue=\(query.allElementsBoundByIndex.map { ($0.value as? String) ?? $0.label })")
        }
    }

    /// Shift+F5 duplicates in the same folder: one item at once as "name (2).ext", several after a question.
    func testShiftF5Duplicates() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeText("no")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 3).isSelected })
        leftTable.typeKey(.F5, modifierFlags: .shift)
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("notes (2).md") }, "\(names(in: leftTable))")
        XCTAssertFalse(app.sheets.firstMatch.exists)

        leftTable.typeKey(.home, modifierFlags: [])                     // Alpha
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 0).isSelected })
        leftTable.typeKey(.space, modifierFlags: [])
        leftTable.typeKey(.end, modifierFlags: [])                      // track.flac
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 6).isSelected })
        leftTable.typeKey(.space, modifierFlags: [])
        leftTable.typeKey(.F5, modifierFlags: .shift)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        XCTAssertTrue(sheet.buttons["Duplicate"].exists, sheet.debugDescription)
        try audit(app) { issue in self.isCoveredElsewhere(issue, by: sheet) }
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor { Set(self.names(in: self.leftTable)).isSuperset(of: ["Alpha (2)", "track (2).flac"]) },
                      "\(names(in: leftTable))")
    }

    func testF3QuickLookFollowsCursorAndCloses() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        // song.mp3: notes.md would open in Basil's viewer (ViewerUITests).
        leftTable.typeText("so")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 4).isSelected })
        let before = app.windows.count
        leftTable.typeKey(.F3, modifierFlags: [])
        XCTAssertTrue(waitFor { self.app.windows.count > before }, app.debugDescription)
        // Keys in the panel go to the pane: Down moves the cursor to track.flac.
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 5).isSelected })
        app.typeKey(.F3, modifierFlags: [])
        XCTAssertTrue(waitFor { self.app.windows.count == before }, app.debugDescription)
    }

    /// F3 on a file inside an archive previews an extracted copy.
    func testF3QuickLookInsideArchive() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(.enter, modifierFlags: [])                     // Alpha
        if !waitFor({ self.names(in: self.leftTable) == ["Inner"] }, timeout: 2) {
            leftTable.typeKey(.enter, modifierFlags: [])
        }
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["Inner"] })
        leftTable.typeKey(.enter, modifierFlags: [])                     // Inner
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["pack.zip"] })
        leftTable.typeKey(.enter, modifierFlags: [])                     // into the archive
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["docs", "top.txt"] })
        leftTable.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 1).isSelected })
        let before = app.windows.count
        leftTable.typeKey(.F3, modifierFlags: [])
        XCTAssertTrue(waitFor { self.app.windows.count > before }, app.debugDescription)
        // The preview shows the extracted file's text.
        let text = app.windows["Quick Look"].textViews.firstMatch
        XCTAssertTrue(waitFor { (text.value as? String) == "top" }, app.windows["Quick Look"].debugDescription)
        app.typeKey(.F3, modifierFlags: [])
        XCTAssertTrue(waitFor { self.app.windows.count == before }, app.debugDescription)
    }

    /// Shift+F8 on an app offers its leftovers (found in a fake home); Space unchecks one, Return deletes the rest.
    func testAppLeftoversAfterDeletingAnApp() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_LEFTOVERS"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(.tab, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["Leftie.app"] }, "\(names(in: rightTable))")
        rightTable.typeKey(.F8, modifierFlags: .shift)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        XCTAssertTrue(sheet.buttons["Delete"].exists, sheet.debugDescription)
        app.typeKey(.return, modifierFlags: [])

        let table = app.tables["leftovers.table"]
        XCTAssertTrue(table.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(waitFor { table.tableRows.count == 3 }, table.debugDescription)
        let summary = sheet.staticTexts.matching(NSPredicate(format: "value BEGINSWITH '3 of 3 checked'")).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 3), sheet.debugDescription)
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            print("AUDIT leftovers: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        XCTAssertTrue(waitFor { (table.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeKey(" ", modifierFlags: [])
        let two = sheet.staticTexts.matching(NSPredicate(format: "value BEGINSWITH '2 of 3 checked'")).firstMatch
        XCTAssertTrue(two.waitForExistence(timeout: 3), sheet.debugDescription)
        XCTAssertEqual(table.tableRows.element(boundBy: 0).checkBoxes.firstMatch.value as? Int, 0)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor { !table.exists })

        rightTable.typeKey("j", modifierFlags: [.command, .shift])
        let rows = app.descendants(matching: .any).matching(identifier: "queue.row")
        XCTAssertTrue(waitFor {
            rows.allElementsBoundByIndex.contains { (($0.value as? String) ?? $0.label).hasPrefix("Delete 2 leftovers of Leftie, finished") }
        }, "\(rows.allElementsBoundByIndex.map { ($0.value as? String) ?? $0.label })")
    }

    /// An app is a package: the context menu offers Show Package Contents, which (like Cmd+PageDown)
    /// goes inside. Enter would launch it, so the test does not press Enter on it.
    func testShowPackageContents() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_LEFTOVERS"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(.tab, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["Leftie.app"] }, "\(names(in: rightTable))")
        rightTable.typeKey(.pageDown, modifierFlags: .command)
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["Contents"] }, "\(names(in: rightTable))")
        rightTable.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["Leftie.app"] }, "\(names(in: rightTable))")

        rightTable.typeKey(.F10, modifierFlags: .shift)
        let menu = app.menus.containing(.menuItem, identifier: "Copy Name").containing(.menuItem, identifier: "Get Info").firstMatch
        XCTAssertTrue(waitFor { menu.exists }, app.debugDescription)
        menu.menuItems["Show Package Contents"].click()
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["Contents"] }, "\(names(in: rightTable))")

        // A plain folder is not a package: no Show Package Contents.
        rightTable.typeKey(.F10, modifierFlags: .shift)
        let folderMenu = app.menus.containing(.menuItem, identifier: "Copy Name").containing(.menuItem, identifier: "Get Info").firstMatch
        XCTAssertTrue(waitFor { folderMenu.exists }, app.debugDescription)
        XCTAssertFalse(folderMenu.menuItems["Show Package Contents"].exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    func testEditorAndTerminalSettingsTab() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(",", modifierFlags: .command)
        let settings = app.windows["Basil Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        let tab = settingsSection("Editor and Terminal", in: settings)
        XCTAssertTrue(tab.waitForExistence(timeout: 2), settings.debugDescription)
        tab.click()
        let add = settings.buttons["Add Rule"]
        XCTAssertTrue(add.waitForExistence(timeout: 2), settings.debugDescription)
        add.click()
        let patterns = settings.textFields["Patterns"]
        XCTAssertTrue(patterns.waitForExistence(timeout: 2), settings.debugDescription)
        // The examples keep their asterisks (Text would read them as Markdown).
        XCTAssertEqual(patterns.placeholderValue, "*.txt;*.md")
        XCTAssertTrue(settings.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "*.txt;*.md matches", "*.txt;*.md matches")).firstMatch.exists, settings.debugDescription)
        patterns.click()
        patterns.typeText("*.md")
        let row = settings.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH '*.md: no apps' OR value BEGINSWITH '*.md: no apps'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 2), settings.debugDescription)
        // A field being edited fails the audit (AppKit field editor), so move focus to the rule list.
        row.click()
        XCTAssertTrue(waitFor { (patterns.value(forKey: "hasKeyboardFocus") as? Bool) != true })
        XCTAssertTrue(settings.popUpButtons["Terminal"].exists, settings.debugDescription)
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || !element.isEnabled {
                return true
            }
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT editor settings: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
    }

    /// An encrypted 7z asks for its password in a sheet (secure field, "Remember in Keychain"),
    /// says when it was wrong, and opens with the right one. UI tests keep passwords in memory.
    func testEncrypted7zAsksForThePassword() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_ENCRYPTED_7Z"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(.enter, modifierFlags: [])                     // Alpha
        if !waitFor({ self.names(in: self.leftTable) == ["Inner"] }, timeout: 2) {
            leftTable.typeKey(.enter, modifierFlags: [])
        }
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["Inner"] }, "\(names(in: leftTable))")
        leftTable.typeKey(.enter, modifierFlags: [])                     // Inner
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["pack.zip", "secret.7z"] }, "\(names(in: leftTable))")
        leftTable.typeKey(.downArrow, modifierFlags: [])
        leftTable.typeKey(.enter, modifierFlags: [])                     // the archive asks for its password

        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Password for secret.7z:"].exists, sheet.debugDescription)
        let field = sheet.secureTextFields["Password"]
        XCTAssertTrue(field.exists, sheet.debugDescription)
        XCTAssertTrue(sheet.checkBoxes["Remember in Keychain"].exists)
        XCTAssertEqual(sheet.checkBoxes["Remember in Keychain"].value as? Int, 0)
        XCTAssertTrue(waitFor { (field.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeKey(.tab, modifierFlags: [])                             // out of the field for the audit
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            print("AUDIT password: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        field.click()
        XCTAssertTrue(waitFor { (field.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeText("wrong\r")
        XCTAssertTrue(waitFor { sheet.staticTexts["Wrong password for secret.7z. Try again."].exists }, sheet.debugDescription)
        let again = sheet.secureTextFields["Password"]
        XCTAssertTrue(waitFor { (again.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeText("basil\r")
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["note.txt"] }, "\(names(in: leftTable))")
        XCTAssertFalse(app.sheets.firstMatch.exists)
    }

    /// Cmd+K, a saved connection to the app's own test sshd (BASIL_UITEST_SSHD), the host key
    /// question, browsing the fixture over SFTP, F7 there, and Disconnect from the Net menu.
    /// The connection manager's keys: Cmd+D, Delete (asks), Cmd+N, Escape, Cmd+W, Return; Cmd+Shift+K disconnects.
    func testConnectionManagerKeys() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_SSHD"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        func openManager() -> XCUIElement {
            leftTable.typeKey("k", modifierFlags: .command)
            let sheet = app.sheets.firstMatch
            if !sheet.waitForExistence(timeout: 2) { leftTable.typeKey("k", modifierFlags: .command) }
            XCTAssertTrue(sheet.waitForExistence(timeout: 3))
            return sheet
        }
        func rows(_ sheet: XCUIElement) -> Int {
            sheet.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Test server'")).count
        }
        var sheet = openManager()
        XCTAssertTrue(waitFor { rows(sheet) == 1 }, sheet.debugDescription)
        sheet.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Test server, '")).firstMatch.click()
        app.typeKey("d", modifierFlags: .command)
        XCTAssertTrue(waitFor { rows(sheet) == 2 }, sheet.debugDescription)

        // Delete asks first; Cancel keeps it, Delete deletes it.
        app.typeKey(.delete, modifierFlags: [])
        var confirm = app.sheets.buttons["Cancel"].firstMatch
        XCTAssertTrue(waitFor { app.staticTexts["Delete Test server copy?"].exists }, app.debugDescription)
        confirm.click()
        XCTAssertTrue(waitFor { !app.staticTexts["Delete Test server copy?"].exists })
        XCTAssertEqual(rows(sheet), 2)
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(waitFor { app.staticTexts["Delete Test server copy?"].exists })
        confirm = app.buttons.matching(NSPredicate(format: "label == 'Delete'")).allElementsBoundByIndex.last!
        confirm.click()
        XCTAssertTrue(waitFor { rows(sheet) == 1 }, sheet.debugDescription)

        // Cmd+N opens the editor, Escape goes back to the list, Cmd+W closes the manager.
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(sheet.textFields["Host"].waitForExistence(timeout: 3))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { rows(sheet) == 1 })
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitFor { !sheet.exists })

        // Return on the list connects; Cmd+Shift+K disconnects.
        sheet = openManager()
        sheet.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Test server, '")).firstMatch.click()
        app.typeKey(.return, modifierFlags: [])
        let alert = app.sheets.firstMatch
        XCTAssertTrue(waitFor { alert.buttons["Trust Once"].exists }, app.debugDescription)
        alert.buttons["Trust Once"].click()
        let path = app.groups["pane.left.path"]
        XCTAssertTrue(waitFor({ path.buttons.firstMatch.label.contains("@127.0.0.1:") }, timeout: 10))
        leftTable.typeKey("k", modifierFlags: [.command, .shift])
        XCTAssertTrue(waitFor { !path.buttons.firstMatch.label.contains("@127.0.0.1:") }, path.debugDescription)
    }

    func testSFTPConnectBrowseAndDisconnect() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_SSHD"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("k", modifierFlags: .command)
        let sheet = app.sheets.firstMatch
        // The first key after a relaunch is sometimes lost: try once more.
        if !sheet.waitForExistence(timeout: 2) { leftTable.typeKey("k", modifierFlags: .command) }
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        let saved = sheet.outlines["Saved connections"].exists ? sheet.outlines["Saved connections"] : sheet.tables["Saved connections"]
        XCTAssertTrue(saved.waitForExistence(timeout: 3), sheet.debugDescription)
        // One element per row: "Test server, erion@127.0.0.1:port/folder".
        XCTAssertTrue(sheet.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Test server, '")).firstMatch.exists,
                      sheet.debugDescription)
        try auditSheet(sheet, "connections")

        // New opens the editor in the same sheet; Escape goes back to the list.
        sheet.buttons["New"].click()
        let host = sheet.textFields["Host"]
        XCTAssertTrue(host.waitForExistence(timeout: 3), sheet.debugDescription)
        XCTAssertFalse(sheet.buttons["Save"].isEnabled)
        // Out of the text fields first: a field being edited fails the audit (field editor).
        func editing() -> Bool {
            sheet.textFields.allElementsBoundByIndex.contains { ($0.value(forKey: "hasKeyboardFocus") as? Bool) == true }
        }
        for _ in 0..<8 where editing() { app.typeKey(.tab, modifierFlags: []) }
        XCTAssertFalse(editing())
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || !element.isEnabled { return true }
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            // Misread: the audit's own crop of the "Host" label is white on dark grey (see progress.md).
            if issue.auditType == .contrast, issue.element?.elementType == .staticText, (issue.element?.value as? String) == "Host" { return true }
            print("AUDIT connection editor: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(saved.waitForExistence(timeout: 3), sheet.debugDescription)

        sheet.buttons["Connect"].click()
        let alert = app.sheets.firstMatch
        XCTAssertTrue(waitFor { alert.buttons["Trust Once"].exists }, "\(app.staticTexts["pane.left.status"].value ?? "")")
        XCTAssertTrue(alert.staticTexts.allElementsBoundByIndex.contains {
            ($0.value as? String ?? $0.label).contains("has not connected to [127.0.0.1]:")
        }, alert.debugDescription)
        try auditSheet(alert, "host key")
        alert.buttons["Trust Once"].click()

        XCTAssertTrue(waitFor({ self.names(in: self.leftTable) == ["Alpha", "Beta", "apple pie.txt", "notes.md", "song.mp3", "track.flac"] },
                              timeout: 10), "\(names(in: leftTable))")
        let path = app.groups["pane.left.path"]
        XCTAssertTrue(waitFor { path.buttons.firstMatch.label.contains("@127.0.0.1:") }, path.debugDescription)
        try audit(app) { issue in
            print("AUDIT sftp: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        // A change on the server shows up after the operation (remote folders are reread).
        leftTable.typeKey(.F7, modifierFlags: [])
        let mkdir = app.sheets.firstMatch
        XCTAssertTrue(mkdir.waitForExistence(timeout: 3))
        waitForFieldFocus(in: mkdir)
        app.typeText("Remote\r")
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("Remote") }, "\(names(in: leftTable))")

        // Bookmark the server folder (Cmd+D), to open it again after disconnecting.
        let folderName = path.buttons.allElementsBoundByIndex.last?.label ?? ""
        leftTable.typeKey("d", modifierFlags: .command)
        XCTAssertTrue(app.menuItems["Add Current Folder to Bookmarks"].waitForExistence(timeout: 2))
        app.menuItems["Add Current Folder to Bookmarks"].click()

        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Net"].click()
        let disconnect = menuBar.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Disconnect '")).firstMatch
        XCTAssertTrue(disconnect.waitForExistence(timeout: 2))
        XCTAssertTrue(disconnect.isEnabled)
        disconnect.click()
        XCTAssertTrue(waitFor { !path.buttons.firstMatch.label.contains("@127.0.0.1:") }, path.debugDescription)
        menuBar.menuBarItems["Net"].click()
        XCTAssertTrue(menuBar.menuItems["Test server"].waitForExistence(timeout: 2))
        XCTAssertFalse(menuBar.menuItems["Disconnect"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])

        // The bookmark connects again (the host key was trusted once only, so it is asked again).
        leftTable.typeKey("d", modifierFlags: .command)
        let bookmark = app.menuItems[folderName]
        XCTAssertTrue(bookmark.waitForExistence(timeout: 2), "\(folderName)")
        bookmark.click()
        let again = app.sheets.firstMatch
        XCTAssertTrue(waitFor { again.buttons["Trust Once"].exists }, "\(app.staticTexts["pane.left.status"].value ?? "")")
        again.buttons["Trust Once"].click()
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable).contains("Remote") }, timeout: 10), "\(names(in: leftTable))")
        XCTAssertTrue(path.buttons.firstMatch.label.contains("@127.0.0.1:"), path.debugDescription)

        // F5 from the local right pane: the field shows the server folder's address
        // (sftp://user@host:port/path); a typed folder below it is used on that server.
        rightTable.click()
        // The right pane shows the empty Beta folder: make something to copy.
        rightTable.typeKey(.F7, modifierFlags: [])
        let made = app.sheets.firstMatch
        XCTAssertTrue(made.waitForExistence(timeout: 3))
        waitForFieldFocus(in: made)
        app.typeText("Uploaded\r")
        XCTAssertTrue(waitFor { self.names(in: self.rightTable).contains("Uploaded") },
                      "\(names(in: rightTable)) \(app.staticTexts["pane.right.status"].value ?? "") \(app.groups["pane.right.path"].value ?? "")")
        rightTable.typeKey(.F5, modifierFlags: [])
        let copy = app.sheets.firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 3))
        waitForFieldFocus(in: copy)
        let field = copy.textFields.firstMatch
        XCTAssertTrue(((field.value as? String) ?? "").hasPrefix("sftp://"), "\(field.value ?? "")")
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeText("/Remote\r")
        rightTable.typeKey(.tab, modifierFlags: [])
        leftTable.typeText("Remote")
        leftTable.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable) == ["Uploaded"] }, timeout: 10), "\(names(in: leftTable))")
    }

    /// FTPS explicit against pure-ftpd (built by scripts/build-test-ftpd.sh): the editor shows
    /// FTP's own options, the untrusted certificate and the password are asked, browsing works.
    /// Dropbox has no server to type: the editor shows the account instead of Host, Port and
    /// User; connecting shows the browser sign-in sheet (UI tests never open the browser).
    func testDropboxConnectionEditorAndSignInSheet() throws {
        try accountServiceEditorAndSignIn("Dropbox", note: "Basil never sees your Dropbox password")
    }

    /// Google Drive works like Dropbox: no server to type, a browser sign-in.
    func testGoogleDriveConnectionEditorAndSignInSheet() throws {
        try accountServiceEditorAndSignIn("Google Drive", note: "Basil never sees your Google password")
    }

    /// OneDrive works like Dropbox: no server to type, a browser sign-in.
    func testOneDriveConnectionEditorAndSignInSheet() throws {
        try accountServiceEditorAndSignIn("OneDrive", note: "Basil never sees your Microsoft password")
    }

    func accountServiceEditorAndSignIn(_ service: String, note: String) throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("k", modifierFlags: .command)
        let sheet = app.sheets.firstMatch
        if !sheet.waitForExistence(timeout: 2) { leftTable.typeKey("k", modifierFlags: .command) }
        XCTAssertTrue(sheet.buttons["New"].waitForExistence(timeout: 3))
        sheet.buttons["New"].click()
        let protocolPicker = sheet.popUpButtons["Protocol"]
        XCTAssertTrue(protocolPicker.waitForExistence(timeout: 3), sheet.debugDescription)
        protocolPicker.click()
        app.menuItems[service].click()
        XCTAssertTrue(waitFor { !sheet.textFields["Host"].exists }, sheet.debugDescription)
        XCTAssertFalse(sheet.textFields["Port"].exists || sheet.textFields["User"].exists)
        XCTAssertTrue(sheet.staticTexts.allElementsBoundByIndex.contains {
            ($0.value as? String ?? $0.label).contains("Account: not signed in yet")
        }, sheet.debugDescription)
        XCTAssertTrue(sheet.staticTexts.allElementsBoundByIndex.contains {
            ($0.value as? String ?? $0.label).contains(note)
        })
        func editing() -> Bool {
            sheet.textFields.allElementsBoundByIndex.contains { ($0.value(forKey: "hasKeyboardFocus") as? Bool) == true }
        }
        for _ in 0..<10 where editing() { app.typeKey(.tab, modifierFlags: []) }
        try auditSheet(sheet, "\(service) editor")
        sheet.buttons["Save"].click()
        XCTAssertTrue(waitFor { sheet.staticTexts.allElementsBoundByIndex.contains {
            ($0.value as? String ?? $0.label).contains("\(service) (not signed in yet)")
        } }, sheet.debugDescription)

        sheet.buttons["Connect"].click()
        let signIn = app.sheets.firstMatch
        XCTAssertTrue(waitFor({ signIn.buttons["Open Browser Again"].exists }, timeout: 5), app.debugDescription.prefix(3000).description)
        XCTAssertTrue(signIn.staticTexts.allElementsBoundByIndex.contains {
            ($0.value as? String ?? $0.label).contains("Sign in to \(service) in your browser")
        }, signIn.debugDescription)
        try auditSheet(signIn, "\(service) sign-in")
        signIn.buttons["Cancel"].click()
        XCTAssertTrue(waitFor { (self.app.staticTexts["pane.left.status"].value as? String ?? "").contains("Connection cancelled") },
                      "\(app.staticTexts["pane.left.status"].value ?? "")")
    }

    func testPlainFTPWarnsBeforeConnecting() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("k", modifierFlags: .command)
        let sheet = app.sheets.firstMatch
        if !sheet.waitForExistence(timeout: 2) { leftTable.typeKey("k", modifierFlags: .command) }
        let address = sheet.textFields["Address"]
        XCTAssertTrue(address.waitForExistence(timeout: 3), sheet.debugDescription)
        address.click()
        XCTAssertTrue(waitFor { (address.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        address.typeText("ftp://alice@127.0.0.1:9\r")
        let alert = app.sheets.firstMatch
        XCTAssertTrue(waitFor({ alert.buttons["Connect Anyway"].exists }, timeout: 5), app.debugDescription)
        XCTAssertTrue(alert.checkBoxes["Do not ask again for this server"].exists, alert.debugDescription)
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: alert) { return true }
            print("AUDIT plain ftp: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        alert.buttons["Cancel"].click()
        let status = app.staticTexts["pane.left.status"]
        XCTAssertTrue(waitFor { (status.value as? String) == "Connection cancelled" }, "\(status.value ?? "")")
    }

    func testFTPSConnectBrowseAndDisconnect() throws {
        let tools = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("build/test-ftpd")
        guard FileManager.default.fileExists(atPath: tools.appendingPathComponent("pure-ftpd").path) else {
            throw XCTSkip("Run scripts/build-test-ftpd.sh first")
        }
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_FTPD"] = tools.path
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("k", modifierFlags: .command)
        let sheet = app.sheets.firstMatch
        if !sheet.waitForExistence(timeout: 2) { leftTable.typeKey("k", modifierFlags: .command) }
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        XCTAssertTrue(sheet.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Test FTP server, '")).firstMatch.waitForExistence(timeout: 3),
                      sheet.debugDescription)

        // The editor: FTP's options, no "Log in with" (only passwords).
        sheet.buttons["Edit"].click()
        XCTAssertTrue(sheet.textFields["Host"].waitForExistence(timeout: 3), sheet.debugDescription)
        XCTAssertTrue(sheet.checkBoxes["Active mode"].exists || sheet.switches["Active mode"].exists, sheet.debugDescription)
        XCTAssertTrue(sheet.popUpButtons["Name encoding"].exists, sheet.debugDescription)
        XCTAssertFalse(sheet.popUpButtons["Log in with"].exists)
        func editing() -> Bool {
            sheet.textFields.allElementsBoundByIndex.contains { ($0.value(forKey: "hasKeyboardFocus") as? Bool) == true }
        }
        for _ in 0..<10 where editing() { app.typeKey(.tab, modifierFlags: []) }
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || !element.isEnabled { return true }
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            // The same misreading of the form's field labels as in the SFTP test (see progress.md).
            if issue.auditType == .contrast, issue.element?.elementType == .staticText,
               ["Host", "Port"].contains(issue.element?.value as? String ?? "") { return true }
            print("AUDIT ftp editor: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.buttons["Connect"].waitForExistence(timeout: 3))

        sheet.buttons["Connect"].click()
        let alert = app.sheets.firstMatch
        XCTAssertTrue(waitFor({ alert.buttons["Trust Once"].exists }, timeout: 10), "\(app.staticTexts["pane.left.status"].value ?? "")")
        XCTAssertTrue(alert.staticTexts.allElementsBoundByIndex.contains {
            ($0.value as? String ?? $0.label).contains("does not trust the certificate of 127.0.0.1:")
        }, alert.debugDescription)
        try auditSheet(alert, "certificate")
        alert.buttons["Trust Once"].click()

        let password = app.sheets.firstMatch.secureTextFields["Password"]
        XCTAssertTrue(password.waitForExistence(timeout: 10), app.debugDescription.prefix(2000).description)
        XCTAssertTrue(waitFor { (password.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeText("ftp secret\r")

        XCTAssertTrue(waitFor({ self.names(in: self.leftTable) == ["Alpha", "Beta", "apple pie.txt", "notes.md", "song.mp3", "track.flac"] },
                              timeout: 15), "\(names(in: leftTable)) \(app.staticTexts["pane.left.status"].value ?? "")")
        let path = app.groups["pane.left.path"]
        XCTAssertTrue(waitFor { path.buttons.firstMatch.label.contains("basil@127.0.0.1:") }, path.debugDescription)

        leftTable.typeKey(.F7, modifierFlags: [])
        let mkdir = app.sheets.firstMatch
        XCTAssertTrue(mkdir.waitForExistence(timeout: 3))
        waitForFieldFocus(in: mkdir)
        app.typeText("Remote\r")
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable).contains("Remote") }, timeout: 10), "\(names(in: leftTable))")

        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Net"].click()
        let disconnect = menuBar.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Disconnect '")).firstMatch
        XCTAssertTrue(disconnect.waitForExistence(timeout: 2))
        disconnect.click()
        XCTAssertTrue(waitFor { !path.buttons.firstMatch.label.contains("@127.0.0.1:") }, path.debugDescription)
    }

    /// WebDAV over HTTPS against macOS's own Apache (the app starts it): the editor shows the
    /// WebDAV hints, the untrusted certificate and the password are asked, browsing and F7 work.
    func testWebDAVConnectBrowseAndDisconnect() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_WEBDAV"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("k", modifierFlags: .command)
        let sheet = app.sheets.firstMatch
        if !sheet.waitForExistence(timeout: 2) { leftTable.typeKey("k", modifierFlags: .command) }
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        XCTAssertTrue(sheet.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Test WebDAV server, '")).firstMatch.waitForExistence(timeout: 3),
                      sheet.debugDescription)

        sheet.buttons["Edit"].click()
        XCTAssertTrue(sheet.textFields["Host"].waitForExistence(timeout: 3), sheet.debugDescription)
        XCTAssertEqual(sheet.popUpButtons["Protocol"].value as? String, "WebDAV (HTTPS)")
        // Browser sign-in on Nextcloud (automatic) or a password.
        XCTAssertTrue(sheet.popUpButtons["Log in with"].exists, sheet.debugDescription)
        func editing() -> Bool {
            sheet.textFields.allElementsBoundByIndex.contains { ($0.value(forKey: "hasKeyboardFocus") as? Bool) == true }
        }
        for _ in 0..<10 where editing() { app.typeKey(.tab, modifierFlags: []) }
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || !element.isEnabled { return true }
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            // The same misreading of the form's field labels as in the SFTP test (see progress.md).
            if issue.auditType == .contrast, issue.element?.elementType == .staticText,
               ["Host", "Port"].contains(issue.element?.value as? String ?? "") { return true }
            print("AUDIT webdav editor: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.buttons["Connect"].waitForExistence(timeout: 3))

        sheet.buttons["Connect"].click()
        let alert = app.sheets.firstMatch
        XCTAssertTrue(waitFor({ alert.buttons["Trust Once"].exists }, timeout: 10), "\(app.staticTexts["pane.left.status"].value ?? "")")
        XCTAssertTrue(alert.staticTexts.allElementsBoundByIndex.contains {
            ($0.value as? String ?? $0.label).contains("does not trust the certificate of 127.0.0.1:")
        }, alert.debugDescription)
        alert.buttons["Trust Once"].click()

        let password = app.sheets.firstMatch.secureTextFields["Password"]
        XCTAssertTrue(password.waitForExistence(timeout: 10), app.debugDescription.prefix(2000).description)
        XCTAssertTrue(waitFor { (password.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeText("dav secret\r")

        XCTAssertTrue(waitFor({ self.names(in: self.leftTable) == ["Alpha", "Beta", "apple pie.txt", "notes.md", "song.mp3", "track.flac"] },
                              timeout: 15), "\(names(in: leftTable)) \(app.staticTexts["pane.left.status"].value ?? "")")
        let path = app.groups["pane.left.path"]
        XCTAssertTrue(waitFor { path.buttons.firstMatch.label.contains("basil@127.0.0.1:") }, path.debugDescription)
        try audit(app) { issue in
            print("AUDIT webdav pane: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        leftTable.typeKey(.F7, modifierFlags: [])
        let mkdir = app.sheets.firstMatch
        XCTAssertTrue(mkdir.waitForExistence(timeout: 3))
        waitForFieldFocus(in: mkdir)
        app.typeText("Remote\r")
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable).contains("Remote") }, timeout: 10), "\(names(in: leftTable))")

        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Net"].click()
        let disconnect = menuBar.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Disconnect '")).firstMatch
        XCTAssertTrue(disconnect.waitForExistence(timeout: 2))
        disconnect.click()
        XCTAssertTrue(waitFor { !path.buttons.firstMatch.label.contains("@127.0.0.1:") }, path.debugDescription)
    }

    /// SMB against the BasilRemote tests' Samba container (skipped without Docker or the
    /// container): the share list, entering a share mounts it, Backspace goes back to the list,
    /// Disconnect unmounts it.
    func testSMBConnectBrowseAndDisconnect() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_SMB"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("k", modifierFlags: .command)
        let sheet = app.sheets.firstMatch
        if !sheet.waitForExistence(timeout: 2) { leftTable.typeKey("k", modifierFlags: .command) }
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        guard sheet.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Test SMB server, '")).firstMatch
            .waitForExistence(timeout: 3) else {
            throw XCTSkip("No Samba container: start OrbStack and run the BasilRemote SMB tests once")
        }
        sheet.buttons["Connect"].click()
        // macOS may still be logged in to the server from an earlier run: then nothing is asked.
        let password = app.sheets.firstMatch.secureTextFields["Password"]
        if password.waitForExistence(timeout: 5) {
            XCTAssertTrue(waitFor { (password.value(forKey: "hasKeyboardFocus") as? Bool) == true })
            app.typeText("Basil-test-pw-1\r")
        }
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable) == ["files", "media", "open"] }, timeout: 15),
                      "\(names(in: leftTable)) \(app.staticTexts["pane.left.status"].value ?? "")")
        let path = app.groups["pane.left.path"]
        XCTAssertTrue(waitFor { path.buttons.firstMatch.label.hasPrefix("alice@") }, path.debugDescription)
        try audit(app) { issue in
            print("AUDIT smb shares: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        // Into the share media (mounted now), a new folder, back to the share list.
        leftTable.typeText("m")
        leftTable.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor({ path.buttons.allElementsBoundByIndex.last?.label == "media" }, timeout: 10), path.debugDescription)
        XCTAssertTrue(FileManager.default.fileExists(atPath: "/Volumes/media"))
        leftTable.typeKey(.F7, modifierFlags: [])
        let mkdir = app.sheets.firstMatch
        XCTAssertTrue(mkdir.waitForExistence(timeout: 3))
        waitForFieldFocus(in: mkdir)
        app.typeText("Remote\r")
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable).contains("Remote") }, timeout: 10), "\(names(in: leftTable))")
        leftTable.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable) == ["files", "media", "open"] }, timeout: 10))

        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Net"].click()
        let disconnect = menuBar.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Disconnect '")).firstMatch
        XCTAssertTrue(disconnect.waitForExistence(timeout: 2))
        disconnect.click()
        XCTAssertTrue(waitFor { !path.buttons.firstMatch.label.hasPrefix("alice@") }, path.debugDescription)
        XCTAssertTrue(waitFor({ !FileManager.default.fileExists(atPath: "/Volumes/media") }, timeout: 10))
    }

    /// S3 against the BasilRemote tests' gateway container (skipped without Docker or the
    /// container): the secret key prompt, the (empty) bucket list, F7 makes a bucket and a folder
    /// in it, Backspace goes back to the buckets, Disconnect.
    func testS3ConnectBrowseAndDisconnect() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_S3"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey("k", modifierFlags: .command)
        let sheet = app.sheets.firstMatch
        if !sheet.waitForExistence(timeout: 2) { leftTable.typeKey("k", modifierFlags: .command) }
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        guard sheet.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Test S3 server, '")).firstMatch
            .waitForExistence(timeout: 3) else {
            throw XCTSkip("No S3 container: start OrbStack and run the BasilRemote S3 tests once")
        }
        sheet.buttons["Connect"].click()
        let secret = app.sheets.firstMatch.secureTextFields["Secret access key"]
        XCTAssertTrue(secret.waitForExistence(timeout: 30), app.staticTexts["pane.left.status"].value as? String ?? "")
        XCTAssertTrue(waitFor { (secret.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeText("Basil-test-secret-1\r")
        let path = app.groups["pane.left.path"]
        XCTAssertTrue(waitFor({ path.buttons.firstMatch.label.hasPrefix("basil-test-key@") }, timeout: 10), path.debugDescription)
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).isEmpty }, "\(names(in: leftTable))")

        // A bucket, a folder in it, back to the buckets.
        leftTable.typeKey(.F7, modifierFlags: [])
        var mkdir = app.sheets.firstMatch
        XCTAssertTrue(mkdir.waitForExistence(timeout: 3))
        waitForFieldFocus(in: mkdir)
        app.typeText("uibucket\r")
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable) == ["uibucket"] }, timeout: 10), "\(names(in: leftTable))")
        try audit(app) { issue in
            print("AUDIT s3 buckets: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        leftTable.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor({ path.buttons.allElementsBoundByIndex.last?.label == "uibucket" }, timeout: 10), path.debugDescription)
        leftTable.typeKey(.F7, modifierFlags: [])
        mkdir = app.sheets.firstMatch
        XCTAssertTrue(mkdir.waitForExistence(timeout: 3))
        waitForFieldFocus(in: mkdir)
        app.typeText("Remote\r")
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable) == ["Remote"] }, timeout: 10), "\(names(in: leftTable))")
        // Copy Link asks how long an S3 link works (folders get none, which is said in the pane).
        leftTable.typeKey("c", modifierFlags: [.command, .option, .shift])
        let lifetime = app.sheets.firstMatch
        XCTAssertTrue(lifetime.waitForExistence(timeout: 3))
        XCTAssertTrue(lifetime.staticTexts["How long should the link work?"].exists, lifetime.debugDescription)
        XCTAssertTrue(lifetime.popUpButtons["Link works for"].exists, lifetime.debugDescription)
        try auditSheet(lifetime, "s3 link lifetime")
        lifetime.buttons["Copy Link"].click()
        XCTAssertTrue(waitFor { !lifetime.exists })
        XCTAssertTrue(waitFor { self.app.staticTexts.matching(NSPredicate(format: "value CONTAINS 'files only'")).firstMatch.exists },
                      app.debugDescription)
        leftTable.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.names(in: self.leftTable) == ["uibucket"] }, timeout: 10))

        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Net"].click()
        let disconnect = menuBar.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Disconnect '")).firstMatch
        XCTAssertTrue(disconnect.waitForExistence(timeout: 2))
        disconnect.click()
        XCTAssertTrue(waitFor { !path.buttons.firstMatch.label.hasPrefix("basil-test-key@") }, path.debugDescription)
    }

    func testRarArchiveBrowsesAndIsReadOnly() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_RAR"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(.enter, modifierFlags: [])                     // Alpha
        if !waitFor({ self.names(in: self.leftTable) == ["Inner"] }, timeout: 2) {
            leftTable.typeKey(.enter, modifierFlags: [])
        }
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["Inner"] }, "\(names(in: leftTable))")
        leftTable.typeKey(.enter, modifierFlags: [])                     // Inner
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["old.rar", "pack.zip"] }, "\(names(in: leftTable))")
        leftTable.typeKey(.enter, modifierFlags: [])                     // Enter enters the RAR archive
        XCTAssertTrue(waitFor { Set(self.names(in: self.leftTable)) == ["test.txt", "testdir", "testemptydir", "testlink"] },
                      "\(names(in: leftTable))")
        let window = app.windows.element(boundBy: 0)
        XCTAssertTrue(waitFor { window.title == "old.rar - Basil" }, window.title)
        try audit(app) { issue in
            print("AUDIT rar: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        // Audited before this: the audit fails the status bar while it shows an error (see progress.md).
        leftTable.typeKey(.F7, modifierFlags: [])                        // refused: RAR archives are read-only
        XCTAssertFalse(app.sheets.firstMatch.waitForExistence(timeout: 1))
        let status = app.staticTexts["pane.left.status"]
        XCTAssertTrue(waitFor { (status.value as? String) == "old.rar is a RAR archive, which Basil can only read." },
                      "\(status.value ?? "")")
    }

    func testArchiveBrowseChangeAndExtract() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(.enter, modifierFlags: [])                     // Alpha
        // The first test after a build sometimes types before the app takes keys: try once more.
        if !waitFor({ self.names(in: self.leftTable) == ["Inner"] }, timeout: 2) {
            leftTable.typeKey(.enter, modifierFlags: [])
        }
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["Inner"] }, "\(names(in: leftTable))")
        leftTable.typeKey(.enter, modifierFlags: [])                     // Inner
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["pack.zip"] }, "\(names(in: leftTable))")
        leftTable.typeKey(.enter, modifierFlags: [])                     // Enter enters the archive
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["docs", "top.txt"] }, "\(names(in: leftTable))")
        let window = app.windows.element(boundBy: 0)
        XCTAssertTrue(waitFor { window.title == "pack.zip - Basil" }, window.title)
        XCTAssertEqual(cellLabels(leftTable.tableRows.element(boundBy: 1)).prefix(2), ["top.txt", "3 B"])

        leftTable.typeKey(.enter, modifierFlags: [])                     // docs
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["readme.txt"] })
        leftTable.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["docs", "top.txt"] })
        leftTable.typeKey(.delete, modifierFlags: [])                    // leaves the archive, cursor on it
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["pack.zip"] })
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 0).isSelected })

        leftTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["docs", "top.txt"] })
        try audit(app) { issue in
            print("AUDIT archive: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        // Shift+F4 does not work inside archives yet and says so.
        leftTable.typeKey(.F4, modifierFlags: .shift)
        let status = app.staticTexts["pane.left.status"]
        XCTAssertTrue(waitFor { (status.value as? String)?.contains("does not work inside archives") == true }, "\(status.value ?? "")")
        XCTAssertFalse(app.sheets.firstMatch.exists)

        // F7 makes a folder inside the archive (the archive is rewritten).
        let sheet = app.sheets.firstMatch
        leftTable.typeKey(.F7, modifierFlags: [])
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        waitForFieldFocus(in: sheet)
        app.typeText("Made\r")
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["docs", "Made", "top.txt"] }, "\(names(in: leftTable))")

        // F5 extracts the cursor item into the other pane (Beta).
        leftTable.typeKey(.end, modifierFlags: [])
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 2).isSelected })
        leftTable.typeKey(.F5, modifierFlags: [])
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        waitForFieldFocus(in: sheet)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["top.txt"] }, "\(names(in: rightTable))")

        // F8 deletes from the archive after asking.
        leftTable.typeKey(.F8, modifierFlags: [])
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        let question = sheet.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@",
                                                               "Delete top.txt from pack.zip?", "Delete top.txt from pack.zip?"))
        XCTAssertTrue(waitFor { question.firstMatch.exists }, sheet.staticTexts.allElementsBoundByIndex.map { "\($0.label)|\($0.value ?? "")" }.joined(separator: " / "))
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["docs", "Made"] }, "\(names(in: leftTable))")
    }

    func testPackDialog() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeText("so")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 4).isSelected })
        leftTable.typeKey(.F5, modifierFlags: .option)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        let field = sheet.textFields["Archive"]
        XCTAssertTrue(waitFor { (field.value as? String)?.hasSuffix("/Beta/song.zip") == true }, "\(field.value ?? "")")
        XCTAssertTrue(sheet.popUpButtons["Format"].exists, sheet.debugDescription)
        XCTAssertTrue(sheet.checkBoxes["Move to archive"].exists || sheet.switches["Move to archive"].exists, sheet.debugDescription)
        let mask = sheet.comboBoxes["Only files matching"]
        XCTAssertTrue(mask.exists, sheet.debugDescription)
        leaveTextFields(in: sheet)   // out of Archive and Only files matching before auditing
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || !element.isEnabled {
                return true
            }
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            print("AUDIT pack: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        let testAfter = sheet.checkBoxes["Test archive after packing"].exists ? sheet.checkBoxes["Test archive after packing"]
            : sheet.switches["Test archive after packing"]
        XCTAssertTrue(testAfter.exists, sheet.debugDescription)
        testAfter.clickToggle()
        sheet.buttons["Pack"].click()
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["song.zip"] }, "\(names(in: rightTable))")
        // The test runs as its own queue item once packing is done.
        leftTable.typeKey("j", modifierFlags: [.command, .shift])
        let rows = app.descendants(matching: .any).matching(identifier: "queue.row")
        XCTAssertTrue(waitFor {
            rows.allElementsBoundByIndex.contains { (($0.value as? String) ?? $0.label).hasPrefix("Test song.zip, finished") }
        }, "\(rows.allElementsBoundByIndex.map { ($0.value as? String) ?? $0.label })")
        leftTable.typeKey("j", modifierFlags: [.command, .shift])
        // Enter opens the new archive.
        app.typeKey(.tab, modifierFlags: [])
        rightTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["song.mp3"] },
                      "\(names(in: rightTable))")
    }

    /// 7z in the pack dialog: Solid archive, a password with Show password, and Encrypt file names
    /// and Remember in Keychain once a password is typed. The packed archive opens without asking.
    func testPackEncrypted7z() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeText("so")
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 4).isSelected })
        leftTable.typeKey(.F5, modifierFlags: .option)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        waitForFieldFocus(in: sheet)
        sheet.popUpButtons["Format"].click()
        app.menuItems["7z"].click()
        let field = sheet.textFields["Archive"]
        XCTAssertTrue(waitFor { (field.value as? String)?.hasSuffix("/Beta/song.7z") == true }, "\(field.value ?? "")")
        func toggle(_ name: String) -> XCUIElement {
            sheet.checkBoxes[name].exists ? sheet.checkBoxes[name] : sheet.switches[name]
        }
        XCTAssertTrue(toggle("Solid archive").exists, sheet.debugDescription)
        XCTAssertTrue(toggle("Show password").exists, sheet.debugDescription)
        XCTAssertFalse(toggle("Encrypt file names").exists)
        let password = sheet.secureTextFields["Password"]
        XCTAssertTrue(password.exists, sheet.debugDescription)
        password.click()
        XCTAssertTrue(waitFor { (password.value(forKey: "hasKeyboardFocus") as? Bool) == true })
        app.typeText("basil")
        XCTAssertTrue(waitFor { toggle("Encrypt file names").exists }, sheet.debugDescription)
        XCTAssertTrue(toggle("Remember in Keychain").exists)
        toggle("Show password").clickToggle()
        XCTAssertTrue(waitFor { sheet.textFields["Password"].exists && (sheet.textFields["Password"].value as? String) == "basil" },
                      sheet.debugDescription)
        toggle("Encrypt file names").clickToggle()
        // Out of every text field before auditing (an edited field reports Parent/Child mismatch).
        func editing() -> Bool {
            (sheet.textFields.allElementsBoundByIndex + sheet.secureTextFields.allElementsBoundByIndex
                + sheet.comboBoxes.allElementsBoundByIndex)
                .contains { ($0.value(forKey: "hasKeyboardFocus") as? Bool) == true }
        }
        for _ in 0..<8 where editing() { app.typeKey(.tab, modifierFlags: []) }
        XCTAssertFalse(editing())
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || !element.isEnabled {
                return true
            }
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            print("AUDIT pack 7z: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        sheet.buttons["Pack"].click()
        XCTAssertTrue(waitFor({ self.names(in: self.rightTable) == ["song.7z"] }, timeout: 10), "\(names(in: rightTable))")
        // The password just typed is known: Enter opens the archive without asking.
        app.typeKey(.tab, modifierFlags: [])
        rightTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["song.mp3"] }, "\(names(in: rightTable))")
        XCTAssertFalse(app.sheets.firstMatch.exists)
    }

    /// Audits a sheet, skipping the documented false positives (pop-ups, disabled controls,
    /// contrast of the dimmed window behind it).
    func auditSheet(_ sheet: XCUIElement, _ label: String) throws {
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element,
               element.elementType == .popUpButton || !element.isEnabled {
                return true
            }
            if self.isCoveredElsewhere(issue, by: sheet) { return true }
            print("AUDIT \(label): \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
    }

    func toggle(_ name: String, in sheet: XCUIElement) -> XCUIElement {
        sheet.checkBoxes[name].exists ? sheet.checkBoxes[name] : sheet.switches[name]
    }

    /// Enters Alpha/Inner in the left pane, cursor on pack.zip.
    func openInner() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(.enter, modifierFlags: [])
        if !waitFor({ self.names(in: self.leftTable) == ["Inner"] }, timeout: 2) { leftTable.typeKey(.enter, modifierFlags: []) }
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["Inner"] }, "\(names(in: leftTable))")
        leftTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable) == ["pack.zip"] }, "\(names(in: leftTable))")
    }

    /// Option+F5 with a file list format writes Alpha.lst; it opens like a folder, and copying
    /// or deleting inside it says why it cannot.
    func testFileListPackBrowseAndRefusals() throws {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        XCTAssertTrue(waitFor { self.leftTable.tableRows.element(boundBy: 0).isSelected }) // Alpha
        leftTable.typeKey(.F5, modifierFlags: .option)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        waitForFieldFocus(in: sheet)
        sheet.popUpButtons["Format"].click()
        app.menuItems["Optimised file list (lst)"].click()
        let field = sheet.textFields["Archive"]
        XCTAssertTrue(waitFor { (field.value as? String)?.hasSuffix("/Beta/Alpha.lst") == true }, "\(field.value ?? "")")
        XCTAssertFalse(toggle("Move to archive", in: sheet).exists)
        leaveTextFields(in: sheet)
        try auditSheet(sheet, "pack lst")
        sheet.buttons["Pack"].click()
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["Alpha.lst"] }, "\(names(in: rightTable))")
        app.typeKey(.tab, modifierFlags: [])
        rightTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["Alpha"] }, "\(names(in: rightTable))")
        rightTable.typeKey(.enter, modifierFlags: [])
        rightTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["pack.zip"] }, "\(names(in: rightTable))")
        XCTAssertTrue(waitFor { self.cellLabels(self.rightTable.tableRows.element(boundBy: 0)).dropFirst().first?.hasSuffix("B") == true })
        // Audited before the refusals: a status line showing an error trips the audit (see progress.md).
        try audit(app) { issue in
            print("AUDIT lst pane: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        let status = app.staticTexts["pane.right.status"]
        rightTable.typeKey(.F5, modifierFlags: [])
        XCTAssertTrue(waitFor { (status.value as? String)?.contains("is a file list") == true }, "\(status.value ?? "")")
        XCTAssertFalse(app.sheets.firstMatch.exists)
        rightTable.typeKey(.F8, modifierFlags: [])
        XCTAssertTrue(waitFor { (status.value as? String)?.contains("cannot be changed") == true }, "\(status.value ?? "")")
        XCTAssertFalse(app.sheets.firstMatch.exists)
    }

    /// Option+F9: pack.zip has two items at the top, so it is unpacked into Beta/pack.
    func testUnpackDialog() throws {
        openInner()
        leftTable.typeKey(.F9, modifierFlags: .option)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        waitForFieldFocus(in: sheet)
        let field = sheet.textFields["Unpack to"]
        XCTAssertTrue(waitFor { (field.value as? String)?.hasSuffix("/Beta") == true }, "\(field.value ?? "")")
        let own = toggle("Extract into its own folder when the archive has several items at the top", in: sheet)
        XCTAssertTrue(own.exists, sheet.debugDescription)
        XCTAssertTrue(toggle("Unpack folder paths", in: sheet).exists)
        XCTAssertTrue(toggle("Delete archive after unpacking", in: sheet).exists)
        XCTAssertTrue(sheet.popUpButtons["How to delete"].exists)
        XCTAssertTrue(sheet.comboBoxes["Only files matching"].exists, sheet.debugDescription)
        // Not read as Markdown, which would swallow the asterisks.
        XCTAssertTrue(sheet.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "*.jpg;*.png", "*.jpg;*.png")).firstMatch.exists, sheet.debugDescription)
        app.typeKey(.tab, modifierFlags: [])
        try auditSheet(sheet, "unpack")
        sheet.buttons["Unpack"].click()
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["pack"] }, "\(names(in: rightTable))")
        app.typeKey(.tab, modifierFlags: [])
        rightTable.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.rightTable) == ["docs", "top.txt"] }, "\(names(in: rightTable))")
    }

    /// Files > Split: pack.zip into 100-byte parts with an SFV file, then Combine Files joins them.
    func testSplitAndCombine() throws {
        openInner()
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Files"].click()
        menuBar.menuItems["Split"].click()
        menuBar.menuItems["Split File..."].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        waitForFieldFocus(in: sheet)
        sheet.popUpButtons["Part size"].click()
        app.menuItems["Custom size"].click()
        let custom = sheet.textFields["Custom size"]
        XCTAssertTrue(custom.waitForExistence(timeout: 2), sheet.debugDescription)
        XCTAssertTrue(sheet.popUpButtons["Units"].exists)
        custom.doubleClick()
        custom.typeKey("a", modifierFlags: .command)
        custom.typeText("100 bytes")
        XCTAssertTrue(toggle("Create SFV file", in: sheet).exists)
        for _ in 0..<6 where (custom.value(forKey: "hasKeyboardFocus") as? Bool) == true { app.typeKey(.tab, modifierFlags: []) }
        try auditSheet(sheet, "split")
        sheet.buttons["Split"].click()
        XCTAssertTrue(waitFor { self.names(in: self.rightTable).contains("pack.zip.sfv") }, "\(names(in: rightTable))")
        let parts = names(in: rightTable).filter { $0.hasPrefix("pack.zip.0") }
        XCTAssertGreaterThan(parts.count, 1, "\(names(in: rightTable))")

        app.typeKey(.tab, modifierFlags: [])                         // right pane, cursor on pack.zip.001
        XCTAssertTrue(waitFor { self.rightTable.tableRows.element(boundBy: 0).isSelected })
        menuBar.menuBarItems["Files"].click()
        menuBar.menuItems["Split"].click()
        menuBar.menuItems["Combine Files..."].click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        waitForFieldFocus(in: sheet)
        let target = sheet.textFields["Combined file"]
        XCTAssertTrue((target.value as? String)?.hasSuffix("/Alpha/Inner/pack.zip") == true, "\(target.value ?? "")")
        target.typeKey("a", modifierFlags: .command)
        target.typeText("joined.zip\r")                               // relative to the right pane
        XCTAssertTrue(waitFor({ self.names(in: self.rightTable).contains("joined.zip") }, timeout: 10), "\(names(in: rightTable))")
        rightTable.typeKey("j", modifierFlags: [.command, .shift])
        let rows = app.descendants(matching: .any).matching(identifier: "queue.row")
        XCTAssertTrue(waitFor {
            rows.allElementsBoundByIndex.contains { (($0.value as? String) ?? $0.label).contains("into joined.zip, finished") }
        }, "\(rows.allElementsBoundByIndex.map { ($0.value as? String) ?? $0.label })")
    }

    func testF2Rereads() {
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
        leftTable.typeKey(.F2, modifierFlags: [])
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).count == 6 })
    }
}

extension XCTestCase {
    /// `performAccessibilityAudit` with Basil's one app-wide exception: list cells that show a file
    /// name with an extension ("notes.md", "song.mp3, selected"). The audit's heuristic calls such
    /// labels "not human-readable", but in a file manager the file name is exactly what VoiceOver
    /// should read (it says "notes dot md").
    @MainActor func audit(_ app: XCUIApplication, _ handler: @escaping (XCUIAccessibilityAuditIssue) -> Bool) throws {
        try app.performAccessibilityAudit { issue in
            if issue.compactDescription == "Label not human-readable", let element = issue.element,
               element.elementType == .cell,
               element.label.range(of: #"^[^/]*\.[^. /]+(, selected)?$"#, options: .regularExpression) != nil {
                return true
            }
            return handler(issue)
        }
    }

    /// Contrast issues outside `window` belong to windows it covers, dims or makes inactive. The audit
    /// samples pixels on screen, so a covered main-window status line "fails", and so do the main window
    /// that macOS dims behind a sheet and the greyed title of an inactive window. The main window is
    /// checked in its normal state by `testMainWindowPassesAccessibilityAudit`. Elements of `window` that
    /// are scrolled partly out of it count too: the audit samples whatever is beside the window (the Dock).
    @MainActor func isCoveredElsewhere(_ issue: XCUIAccessibilityAuditIssue, by window: XCUIElement) -> Bool {
        guard issue.auditType == .contrast, let element = issue.element, let root = try? window.snapshot() else { return false }
        let frame = element.frame, type = element.elementType, identifier = element.identifier
        if !root.frame.contains(frame) { return true }
        // Partly scrolled out of a scroll view (a long form): the audit samples the clipped pixels.
        func holds(_ s: any XCUIElementSnapshot) -> Bool {
            if s.elementType == type, s.frame == frame, s.identifier == identifier { return true }
            return s.children.contains(where: holds)
        }
        func clipped(_ s: any XCUIElementSnapshot) -> Bool {
            if s.elementType == .scrollView, s.frame.intersects(frame), !s.frame.contains(frame) { return true }
            // Scrolled out of its list altogether (rows below the visible ones).
            if s.elementType == .scrollView, !s.frame.intersects(frame), s.children.contains(where: holds) { return true }
            return s.children.contains(where: clipped)
        }
        if clipped(root) { return true }
        return !holds(root)
    }
}

extension XCUIElement {
    /// Clicks a switch on the switch itself: a switch in a grouped form spans its row, because its
    /// label is part of it for VoiceOver, and the middle of the row is the label text.
    func clickToggle() {
        guard elementType == .switch else { return click() }
        coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -12, dy: 0)).click()
    }
}

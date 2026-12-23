import XCTest

/// Disk Usage (Option+Shift+F7): scan, the tabs, the treemap, duplicates and deleting one copy.
extension PaneUITests {
    func testDiskUsageScansFindsDuplicatesAndDeletes() throws {
        app.terminate()
        app.launchEnvironment["BASIL_UITEST_DISKUSAGE"] = "1"
        app.launch()
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("Alpha") })
        leftTable.click()
        leftTable.typeKey(.F7, modifierFlags: [.option, .shift])
        let window = app.windows["Disk Usage"]
        XCTAssertTrue(window.waitForExistence(timeout: 5), app.debugDescription)
        let status = window.staticTexts["diskUsage.status"]
        func statusText() -> String { status.value as? String ?? "" }
        XCTAssertTrue(waitFor { statusText().contains("files,") && statusText().contains("folder") }, statusText())
        XCTAssertTrue((window.textFields["diskUsage.folder"].value as? String ?? "").contains("basil-uitest-"))

        // Largest Files: the two copies come first, one sentence per row.
        window.typeKey("3", modifierFlags: .command)
        let largest = window.outlines["diskUsage.largest"]
        XCTAssertTrue(waitFor { largest.outlineRows.count >= 2 }, largest.debugDescription)
        // The list fills the tab (tabs not shown first once laid their lists out at zero height).
        XCTAssertGreaterThan(largest.frame.height, 200, largest.debugDescription)
        let first = largest.outlineRows.element(boundBy: 0).staticTexts.firstMatch.label
        XCTAssertTrue((first.hasPrefix("big.bin, ") || first.hasPrefix("copy.bin, ")) && first.contains("50 percent"), first)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element, element.elementType == .popUpButton || !element.isEnabled {
                return true
            }
            if self.isCoveredElsewhere(issue, by: window) { return true }
            print("AUDIT disk usage: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        // Folders: the tree and the treemap, whose items are buttons VoiceOver reads.
        window.typeKey("2", modifierFlags: .command)
        let folders = window.outlines["diskUsage.folders"]
        XCTAssertTrue(waitFor { folders.outlineRows.count >= 3 }, folders.debugDescription)
        let treemap = window.groups["diskUsage.treemap"]
        XCTAssertTrue(waitFor { treemap.buttons.count >= 2 }, window.debugDescription)
        XCTAssertTrue(treemap.buttons.allElementsBoundByIndex.contains { $0.label.hasPrefix("Alpha, ") }, treemap.debugDescription)
        try audit(app) { issue in
            if issue.auditType == .action, let element = issue.element, element.elementType == .popUpButton || !element.isEnabled {
                return true
            }
            if self.isCoveredElsewhere(issue, by: window) { return true }
            print("AUDIT disk usage folders: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }

        // Duplicates: one group; keep the oldest, delete the other permanently.
        window.typeKey("6", modifierFlags: .command)
        window.buttons["Find Duplicates"].click()
        let duplicateStatus = window.staticTexts["diskUsage.duplicateStatus"]
        XCTAssertTrue(waitFor { (duplicateStatus.value as? String ?? "").hasPrefix("Found 1 group") },
                      "\(duplicateStatus.value ?? "")")
        window.buttons["Select All but Oldest"].click()
        XCTAssertTrue(waitFor { statusText().hasPrefix("Selected 1 item") }, statusText())
        window.outlines["diskUsage.duplicates"].typeKey(.F8, modifierFlags: .shift)
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        sheet.buttons["Delete"].click()
        XCTAssertTrue(waitFor { window.outlines["diskUsage.duplicates"].outlineRows.count == 0 }, window.debugDescription)
        XCTAssertTrue(waitFor { self.names(in: self.leftTable).contains("Alpha") })

        window.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor { !window.exists })

        // Settings, Search and Disk Usage: the saved scan is counted and Delete All Saved Scans removes it after asking.
        let settings = openSettingsSection("Search and Disk Usage")
        let scans = settings.staticTexts["settings.savedScans"]
        func scansText() -> String { scans.value as? String ?? "" }
        XCTAssertTrue(waitFor { scansText().contains("saved scan,") || scansText().contains("saved scans,") }, scansText())
        try audit(app) { issue in
            if self.isCoveredElsewhere(issue, by: settings) { return true }
            print("AUDIT settings saved scans: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        settings.buttons["Delete All Saved Scans..."].click()
        let confirm = app.sheets.buttons["Delete All Saved Scans"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 3), app.debugDescription)
        confirm.click()
        XCTAssertTrue(waitFor { scansText() == "No saved scans" }, scansText())
        XCTAssertFalse(settings.buttons["Delete All Saved Scans..."].isEnabled)
        settings.typeKey("w", modifierFlags: .command)
    }
}

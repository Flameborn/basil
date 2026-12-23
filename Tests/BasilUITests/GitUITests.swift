import XCTest

/// The Git commands beyond commit, branches and log: Create and Clone Repository, .gitignore,
/// stashes, tags, remotes, and getting out of a conflict. Beta (the right pane) is the repository.
@MainActor
final class GitUITests: XCTestCase {
    private var app: XCUIApplication!
    private var right: XCUIElement { app.tables["pane.right.table"] }

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["BASIL_UITEST_FIXTURE"] = "1"
    }

    override func tearDown() async throws { app?.terminate() }

    private func launch(_ environment: [String: String] = [:]) {
        for (key, value) in environment { app.launchEnvironment[key] = value }
        app.launch()
        XCTAssertTrue(right.waitForExistence(timeout: 10), app.debugDescription)
        // Beta is empty without the repository.
        if !environment.isEmpty { XCTAssertTrue(wait { self.right.tableRows.count > 0 }) }
        app.typeKey(.tab, modifierFlags: [])
    }

    @discardableResult
    private func wait(_ timeout: TimeInterval = 8, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return predicate()
    }

    private func git(_ item: String) {
        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Commands"].click()
        menuBar.menuItems["Git"].hover()
        menuBar.menuItems[item].click()
    }

    private func element(_ container: XCUIElement, _ format: String, _ value: String) -> XCUIElement {
        container.descendants(matching: .any).matching(NSPredicate(format: format, value)).firstMatch
    }

    private func sheet(of window: XCUIElement) -> XCUIElement {
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5), app.debugDescription)
        return sheet
    }

    private var mainWindow: XCUIElement { app.windows.containing(.table, identifier: "pane.right.table").firstMatch }

    private func waitForFocus(_ field: XCUIElement) {
        XCTAssertTrue(wait { (field.value(forKey: "hasKeyboardFocus") as? Bool) == true }, field.debugDescription)
    }

    private func auditWindow(_ window: XCUIElement, _ label: String) throws {
        try audit(app) { issue in
            // Disabled buttons have no action, pop-ups are a false positive.
            if issue.auditType == .action, let element = issue.element, element.elementType == .popUpButton || !element.isEnabled { return true }
            if self.isCoveredElsewhere(issue, by: window) { return true }
            // The diff row that is only git's separator line: the audit misreads the thin equals
            // signs; the other added rows have the same colours and pass.
            if issue.auditType == .contrast, issue.element?.label.hasSuffix(": =======") == true { return true }
            print("AUDIT \(label): \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
    }

    func testCreateRepositoryOpensTheCommitWindow() throws {
        launch()
        git("Create Repository...")
        let sheet = self.sheet(of: mainWindow)
        XCTAssertTrue(sheet.staticTexts["Create a Git repository in Beta"].exists, sheet.debugDescription)
        let field = sheet.textFields["First branch"]
        waitForFocus(field)
        field.typeKey("a", modifierFlags: .command)
        field.typeText("bad name\r")
        XCTAssertTrue(wait { self.element(sheet, "value == %@", "bad name is not a valid branch name.").exists }, sheet.debugDescription)
        waitForFocus(field)
        field.typeKey("a", modifierFlags: .command)
        field.typeText("trunk")
        field.typeKey(.tab, modifierFlags: [])
        try auditWindow(sheet, "init")
        sheet.buttons["Create"].click()
        let window = app.windows["Commit in Beta"]
        XCTAssertTrue(window.waitForExistence(timeout: 5), app.debugDescription)
        let summary = window.staticTexts["commit.summary"]
        XCTAssertTrue(wait { ((summary.value as? String) ?? "").contains("branch trunk, no commits yet") }, "\(summary.value ?? "")")
        window.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(wait { !window.exists })
        // A second time it is refused: no sheet.
        git("Create Repository...")
        XCTAssertFalse(app.sheets.firstMatch.waitForExistence(timeout: 1.5))
    }

    func testCloneAndIgnore() throws {
        launch(["BASIL_UITEST_GIT": "1"])
        git("Clone Repository...")
        var sheet = self.sheet(of: mainWindow)
        let url = sheet.textFields["URL"]
        waitForFocus(url)
        url.typeKey("a", modifierFlags: .command)
        url.typeText("../../basil-uitest-origin.git\t\t")
        try auditWindow(sheet, "clone")
        sheet.buttons["Clone"].click()
        let clone = right.tableRows.matching(NSPredicate(format: "label BEGINSWITH 'basil-uitest-origin'")).firstMatch
        XCTAssertTrue(wait { clone.exists && clone.isSelected }, right.debugDescription)

        // A new file is ignored without a question, a tracked one with one.
        right.typeText("new")
        git("Add to .gitignore")
        let new = right.tableRows.matching(NSPredicate(format: "label BEGINSWITH 'new.txt' AND label CONTAINS 'Ignored'")).firstMatch
        XCTAssertTrue(wait { new.exists }, right.debugDescription)
        RunLoop.current.run(until: Date().addingTimeInterval(1.2)) // type-ahead starts over
        right.typeText("tracked")
        git("Add to .gitignore")
        sheet = self.sheet(of: mainWindow)
        XCTAssertTrue(sheet.staticTexts["Git tracks tracked.txt already"].exists, sheet.debugDescription)
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(wait { !sheet.exists })
    }

    func testAddPatternToGitIgnore() throws {
        launch(["BASIL_UITEST_GIT": "1"])
        right.typeText("new")
        git("Add Pattern to .gitignore...")
        var sheet = self.sheet(of: mainWindow)
        let field = sheet.textFields["Pattern"]
        waitForFocus(field)
        XCTAssertEqual(field.value as? String, "*.txt")
        XCTAssertTrue(element(sheet, "value BEGINSWITH %@", "*.log ignores every name").exists, sheet.debugDescription)
        field.typeKey(.tab, modifierFlags: [])
        try auditWindow(sheet, "pattern")
        sheet.buttons["Add"].click()
        // tracked.txt matches too, which git tracks.
        XCTAssertTrue(wait { self.mainWindow.sheets.staticTexts["Git tracks tracked.txt already"].exists }, app.debugDescription)
        sheet = self.sheet(of: mainWindow)
        sheet.buttons["Add Anyway"].click()
        let new = right.tableRows.matching(NSPredicate(format: "label BEGINSWITH 'new.txt' AND label CONTAINS 'Ignored'")).firstMatch
        XCTAssertTrue(wait { new.exists }, right.debugDescription)
    }

    func testStashTagsAndRemotes() throws {
        launch(["BASIL_UITEST_GIT": "1"])
        git("Stash Changes...")
        var sheet = self.sheet(of: mainWindow)
        waitForFocus(sheet.textFields["Message"])
        sheet.typeText("half done\t")
        try auditWindow(sheet, "stash")
        sheet.buttons["Stash"].click()
        XCTAssertTrue(wait { !sheet.exists })
        git("Stashes...")
        let stashes = app.windows["Stashes of Beta"]
        XCTAssertTrue(stashes.waitForExistence(timeout: 5))
        let table = stashes.tables["stashes.table"]
        XCTAssertTrue(wait { self.element(table, "label BEGINSWITH %@", "half done, on main").exists }, table.debugDescription)
        try auditWindow(stashes, "stashes")
        stashes.typeKey(.return, modifierFlags: [])
        let diff = app.windows["Stash half done"]
        XCTAssertTrue(diff.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(element(diff, "label == %@", "File tracked.txt, Modified").exists, diff.debugDescription)
        XCTAssertTrue(element(diff, "label == %@", "Added, line 1: two").exists, diff.debugDescription)
        diff.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(wait { !diff.exists })
        stashes.buttons["Pop"].click()
        XCTAssertTrue(wait { table.tableRows.count == 0 }, table.debugDescription)
        stashes.typeKey(.escape, modifierFlags: [])

        git("Tags...")
        let tags = app.windows["Tags of Beta"]
        XCTAssertTrue(tags.waitForExistence(timeout: 5))
        tags.typeKey("n", modifierFlags: .command)
        sheet = self.sheet(of: tags)
        waitForFocus(sheet.textFields["Tag name"])
        sheet.typeText("v1.0")
        sheet.typeKey(.return, modifierFlags: [])
        let tag = element(tags.tables["tags.table"], "label BEGINSWITH %@", "v1.0, first, at ")
        XCTAssertTrue(wait { tag.exists }, tags.debugDescription)
        try auditWindow(tags, "tags")
        tags.typeKey(.delete, modifierFlags: [])
        sheet = self.sheet(of: tags)
        sheet.buttons["Delete"].click()
        XCTAssertTrue(wait { !tag.exists })
        tags.typeKey(.escape, modifierFlags: [])

        git("Remotes...")
        let remotes = app.windows["Remotes of Beta"]
        XCTAssertTrue(remotes.waitForExistence(timeout: 5))
        remotes.typeKey("n", modifierFlags: .command)
        sheet = self.sheet(of: remotes)
        waitForFocus(sheet.textFields["URL"])
        sheet.textFields["URL"].typeKey("a", modifierFlags: .command)
        sheet.typeText("../../basil-uitest-origin.git\r")
        let remote = element(remotes.tables["remotes.table"], "label == %@", "origin, ../../basil-uitest-origin.git")
        XCTAssertTrue(wait { remote.exists }, remotes.debugDescription)
        try auditWindow(remotes, "remotes")
        remotes.typeKey(.escape, modifierFlags: [])
    }

    /// A stopped merge: the Commit window takes theirs and continues; then the Log window
    /// reverts, and the other branch's log offers its commits.
    func testConflictIsResolvedAndTheMergeContinued() throws {
        launch(["BASIL_UITEST_GIT": "1", "BASIL_UITEST_GIT_CONFLICT": "1"])
        git("Commit...")
        let window = app.windows["Commit in Beta"]
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        let summary = window.staticTexts["commit.summary"]
        XCTAssertTrue(wait { ((summary.value as? String) ?? "").contains("merge in progress, 1 conflict") }, "\(summary.value ?? "")")
        XCTAssertTrue(window.buttons["Abort Merge..."].exists, window.debugDescription)
        XCTAssertFalse(window.buttons["Continue Merge"].isEnabled)
        try auditWindow(window, "conflict")
        // Space would mark it resolved: the markers are still in the file.
        window.typeKey(.space, modifierFlags: [])
        var sheet = self.sheet(of: window)
        XCTAssertTrue(sheet.staticTexts["tracked.txt still has conflict markers"].exists, sheet.debugDescription)
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(wait { !sheet.exists })
        window.buttons["Use Theirs..."].click()
        sheet = self.sheet(of: window)
        sheet.buttons["Use Theirs"].click()
        XCTAssertTrue(wait { window.buttons["Continue Merge"].isEnabled }, window.debugDescription)
        window.buttons["Continue Merge"].click()
        XCTAssertTrue(wait { !window.buttons["Continue Merge"].exists }, window.debugDescription)
        XCTAssertTrue(wait { ((summary.value as? String) ?? "").contains("no changes") }, "\(summary.value ?? "")")
        window.typeKey(.escape, modifierFlags: [])

        git("Log...")
        let log = app.windows["Log of Beta"]
        XCTAssertTrue(log.waitForExistence(timeout: 5))
        let commits = log.tables["log.commits"]
        XCTAssertTrue(wait { commits.tableRows.count == 4 }, commits.debugDescription)
        try auditWindow(log, "log")
        log.buttons["Revert Commit..."].click()
        sheet = self.sheet(of: log)
        sheet.buttons["Revert"].click()
        XCTAssertTrue(wait { commits.tableRows.count == 5 }, commits.debugDescription)
        log.typeKey(.escape, modifierFlags: [])

        git("Branches...")
        let branches = app.windows["Branches of Beta"]
        XCTAssertTrue(branches.waitForExistence(timeout: 5))
        let topic = element(branches.tables["branches.table"], "label BEGINSWITH %@", "topic, ")
        XCTAssertTrue(wait { topic.exists })
        topic.click()
        branches.buttons["Show Log"].click()
        let other = app.windows["Log of topic"]
        XCTAssertTrue(other.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(wait { other.tables["log.commits"].tableRows.count == 2 }, other.debugDescription)
        // In main already: said, no sheet.
        other.buttons["Cherry-Pick Commit..."].click()
        XCTAssertFalse(other.sheets.firstMatch.waitForExistence(timeout: 1.5))
        other.typeKey(.escape, modifierFlags: [])
    }
}

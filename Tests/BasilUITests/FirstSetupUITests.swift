import XCTest

/// The First Setup window at launch. BASIL_UITEST_FDA=1 makes access count as granted three seconds
/// after the window opened; the administrator helper is only pretended to be installed.
@MainActor
final class FirstSetupUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["BASIL_UITEST_FIXTURE"] = "1"
        app.launchEnvironment["BASIL_UITEST_FDA"] = "1"
        app.launch()
    }

    override func tearDown() async throws {
        app?.terminate()
    }

    func waitFor(_ predicate: () -> Bool, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return predicate()
    }

    func testContinueOnlyOnceAccessIsGranted() throws {
        let window = app.windows["First Setup"]
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        let status = window.staticTexts["fullDiskAccess.status"]
        let continueButton = window.buttons["Continue"]
        XCTAssertEqual(status.value as? String, "Status: not granted")
        XCTAssertFalse(continueButton.isEnabled)
        XCTAssertTrue(window.buttons["Quit Basil"].exists)
        XCTAssertTrue(window.buttons["Open System Settings"].exists)
        XCTAssertFalse(app.tables["pane.left.table"].exists)

        XCTAssertTrue(waitFor({ (status.value as? String) == "Status: granted" }, timeout: 6), "\(status.value ?? "")")
        XCTAssertTrue(continueButton.isEnabled)
        try audit(app) { issue in
            // Disabled controls are a documented exception; nothing is disabled any more here.
            print("AUDIT first setup: \(issue.auditType) \(issue.compactDescription) element=\(issue.element?.debugDescription.prefix(300) ?? "nil")")
            return false
        }
        // The administrator helper is optional: Continue works without it, and Install Helper installs it.
        let helper = window.staticTexts["firstSetup.helperStatus"]
        XCTAssertEqual(helper.value as? String, "Status: not installed")
        let install = window.buttons["Install Helper"]
        XCTAssertTrue(install.isEnabled)
        install.click()
        XCTAssertTrue(waitFor { (helper.value as? String) == "Status: installed" }, "\(helper.value ?? "")")
        XCTAssertFalse(install.isEnabled)
        XCTAssertTrue(continueButton.isEnabled)
        continueButton.click()
        XCTAssertTrue(app.tables["pane.left.table"].waitForExistence(timeout: 5))
        XCTAssertFalse(window.exists)
    }
}

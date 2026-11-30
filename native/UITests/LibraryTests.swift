import XCTest

/// Taps what a finger would: every place in the library's sidebar opens.
final class LibraryTests: XCTestCase {
    func testEverySidebarRowOpensItsPlace() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launch()

        func tap(_ place: String, _ shows: XCUIElement) {
            let row = app.cells.staticTexts[place].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 20), "no row \(place)")
            row.tap()
            if !shows.waitForExistence(timeout: 10) {
                print("SCREEN after tapping \(place):\n\(app.debugDescription)")
                let shot = XCTAttachment(screenshot: app.screenshot())
                shot.lifetime = .keepAlways
                add(shot)
                XCTFail("tapping \(place) did not open it")
            }
        }

        tap("Recordings", app.staticTexts["No recordings yet"])
        tap("Recently Deleted", app.staticTexts["Nothing here"])
        tap("All notebooks", app.buttons["New notebook"])
        // and back again, and a folder of one's own
        tap("Recordings", app.staticTexts["No recordings yet"])
        app.buttons["New folder"].firstMatch.tap()
        let name = app.alerts.textFields.firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeText("Physics")
        app.alerts.buttons["Create"].tap()
        XCTAssertTrue(app.navigationBars["Physics"].waitForExistence(timeout: 10), "the new folder opens")
        tap("All notebooks", app.navigationBars["All notebooks"])
        tap("Physics", app.navigationBars["Physics"])
    }
}

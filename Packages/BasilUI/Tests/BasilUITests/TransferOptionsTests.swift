import AppKit
import BasilVFS
import Testing
@testable import BasilUI

@MainActor
struct TransferOptionsTests {
    @Test func controlsGiveTheirValuesByKey() throws {
        let options = [
            RemoteOption(key: "hours", title: "Link works for",
                         kind: .choice([.init(value: "1", title: "1 hour"), .init(value: "24", title: "24 hours")], default: "24"),
                         help: "After that the link stops working."),
            RemoteOption(key: "notify", title: "Tell me", kind: .toggle(default: false)),
        ]
        let controls = TransferOptionControls(options: options, field: NSTextField(string: "/"))
        #expect(controls.choices == ["hours": "24", "notify": "false"])
        let popup = try #require(controls.view.subviews.compactMap { $0 as? NSPopUpButton }.first)
        let box = try #require(controls.view.subviews.first { type(of: $0) == NSButton.self } as? NSButton)
        popup.selectItem(at: 0)
        box.state = .on
        #expect(controls.choices == ["hours": "1", "notify": "true"])
    }
}

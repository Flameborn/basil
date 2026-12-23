import AppKit
import BasilIntegrations
import Foundation
import Testing
@testable import BasilUI

@Suite struct CommandLineTests {
    /// The result of a command is spoken, not only that it finished.
    @Test func shortOutputIsSpokenWholeAndLongOutputByItsLastLine() {
        var output = SpokenOutput()
        #expect(output.result(orIfEmpty: "Finished") == "Finished")
        #expect(output.failure("Failed, exit code 2") == "Failed, exit code 2")
        output.append("hello\n\n")
        output.append("  world\n")
        #expect(output.lineCount == 3)
        #expect(output.result(orIfEmpty: "Finished") == "hello\nworld")
        #expect(output.failure("Failed, exit code 2") == "Failed, exit code 2: hello\nworld")
        for n in 1...20 { output.append("line \(n)\n") }
        #expect(output.result(orIfEmpty: "Finished") == "23 lines, the last: line 20")
        var long = SpokenOutput()
        long.append(String(repeating: "x", count: 700))
        #expect(long.result(orIfEmpty: "Finished") == "1 line: " + String(repeating: "x", count: 600) + "...")
    }

    /// The result is the focused element, so it cuts VoiceOver off; a key gives the text back.
    @MainActor
    @Test func outputTextSpeaksTheResultThroughFocus() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: .titled, backing: .buffered, defer: true)
        let text = OutputTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        window.contentView?.addSubview(text)
        #expect(!text.speakImmediately("not focused"))
        window.makeFirstResponder(text)
        #expect(text.speakImmediately("3 files changed"))
        #expect((text.accessibilityFocusedUIElement as? SpokenMessageElement)?.message == "3 files changed")
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                context: nil, characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}",
                                                isARepeat: false, keyCode: 125))
        text.keyDown(with: key)
        #expect(text.accessibilityFocusedUIElement as? OutputTextView === text)
    }

    @Test func cdChangesThePaneFolder() {
        #expect(CommandLineAction("cd") == .changeDirectory(nil))
        #expect(CommandLineAction("cd ~") == .changeDirectory(nil))
        #expect(CommandLineAction("  cd ..  ") == .changeDirectory(".."))
        #expect(CommandLineAction("cd /Volumes/Data") == .changeDirectory("/Volumes/Data"))
        #expect(CommandLineAction("cd 'My Folder'") == .changeDirectory("My Folder"))
        #expect(CommandLineAction("cd \"My Folder\"") == .changeDirectory("My Folder"))
        #expect(CommandLineAction("cd My\\ Folder") == .changeDirectory("My Folder"))
    }

    @Test func everythingElseGoesToTheShell() {
        #expect(CommandLineAction("ls -la") == .run("ls -la"))
        #expect(CommandLineAction("cd src && make") == .run("cd src && make"))
        #expect(CommandLineAction("cd $HOME/x") == .run("cd $HOME/x"))
        #expect(CommandLineAction("cdrecord") == .run("cdrecord"))
    }

    @Test func namesAreQuotedForTheShell() {
        #expect(CommandLineBar.shellQuoted("notes.md") == "notes.md")
        #expect(CommandLineBar.shellQuoted("/a/b-c_d") == "/a/b-c_d")
        #expect(CommandLineBar.shellQuoted("My File.txt") == "'My File.txt'")
        #expect(CommandLineBar.shellQuoted("it's") == "'it'\\''s'")
    }

    @Test func historyKeepsTheNewestFiftyWithoutRepeats() throws {
        // A suite named by a path keeps its domain in that file (nothing in ~/Library/Preferences).
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("basil-defaults-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = try #require(UserDefaults(suiteName: folder.appendingPathComponent("settings").path))
        let history = CommandHistory(defaults: defaults)
        for i in 0..<60 { history.add("echo \(i)") }
        history.add("echo 20")
        #expect(history.items.count == 50)
        #expect(history.items.last == "echo 20")
        #expect(history.items.filter { $0 == "echo 20" }.count == 1)
    }
}

import Foundation
import Testing
@testable import BasilCore

struct StartMenuPlaceholderTests {
    let values = StartMenuPlaceholders.Values(
        sourceFolder: "/Users/me/My Files/", targetFolder: "/Volumes/Backup/",
        cursorName: "Tom's song.mp3", targetCursorName: "other.txt",
        selectedNames: ["a b.txt", "plain.txt"], targetSelectedNames: ["x"],
        selectedPaths: ["/Users/me/My Files/a b.txt", "/Users/me/My Files/plain.txt"],
        date: Date(timeIntervalSince1970: 1_796_000_000))

    func expand(_ text: String, shell: Bool = true, answers: [StartMenuPlaceholders.Question: String] = [:]) -> String {
        StartMenuPlaceholders.expand(text, values: values, forShell: shell, answers: answers)
    }

    @Test func valuesAreQuotedForWhereTheyStand() {
        #expect(expand("du -sh %S") == "du -sh 'a b.txt' plain.txt")
        #expect(expand("cat %P%N") == "cat '/Users/me/My Files/''Tom'\\''s song.mp3'")
        #expect(expand("cat \"%P%N\"") == "cat \"/Users/me/My Files/Tom's song.mp3\"")
        #expect(expand("echo '%N'") == "echo 'Tom'\\''s song.mp3'")
        #expect(expand("echo \"%S\"") == "echo \"a b.txt plain.txt\"")
        #expect(expand("echo \\\"%E") == "echo \\\"mp3")
    }

    @Test func doubleQuotedValuesEscapeShellCharacters() {
        var v = values
        v.cursorName = "a$b`c\"d\\e"
        #expect(StartMenuPlaceholders.expand("x \"%N\"", values: v, forShell: true) == "x \"a\\$b\\`c\\\"d\\\\e\"")
    }

    @Test func outsideTheShellValuesGoInAsTheyAre() {
        #expect(expand("%P%N", shell: false) == "/Users/me/My Files/Tom's song.mp3")
        #expect(expand("%T", shell: false) == "/Volumes/Backup/")
        #expect(expand("%O and %E, 100%%, %Z", shell: false) == "Tom's song and mp3, 100%, %Z")
        #expect(expand("%M %R", shell: false) == "other.txt x")
        #expect(expand("%D", shell: false).count == 10)
        #expect(expand("%A", shell: false) == "/Users/me/My Files/a b.txt /Users/me/My Files/plain.txt")
    }

    @Test func questionsAreAskedOnceAndAnswered() {
        let text = "touch %[Name;untitled.txt] && open %[Name;untitled.txt] %[Other]"
        let questions = StartMenuPlaceholders.questions(in: text)
        #expect(questions == [.init(prompt: "Name", defaultAnswer: "untitled.txt"), .init(prompt: "Other", defaultAnswer: "")])
        let answered = expand(text, answers: [questions[0]: "my notes.txt", questions[1]: "x"])
        #expect(answered == "touch 'my notes.txt' && open 'my notes.txt' x")
        #expect(expand("touch %[Name;untitled.txt]") == "touch untitled.txt")
    }

    @Test func listFilesHoldPathsOrNames() throws {
        #expect(StartMenuPlaceholders.usesListFile("wc -l %L"))
        #expect(!StartMenuPlaceholders.usesListFile("wc -l %%L"))
        var written: [[String]] = []
        let text = try StartMenuPlaceholders.expand("x %L %F", values: values, forShell: true) { lines in
            written.append(lines)
            return "/tmp/list \(written.count).txt"
        }
        #expect(text == "x '/tmp/list 1.txt' '/tmp/list 2.txt'")
        #expect(written == [values.selectedPaths, values.selectedNames])
    }
}

struct StartMenuTreeTests {
    func sample() -> [StartMenuEntry] {
        [
            StartMenuEntry(title: "One"),
            .submenu("Tools", [StartMenuEntry(title: "Two"), StartMenuEntry(title: "Three")]),
            .separator(),
            StartMenuEntry(title: "Four"),
        ]
    }

    func titles(_ entries: [StartMenuEntry]) -> [String] {
        StartMenu.flattened(entries).map { String(repeating: "-", count: $0.depth) + $0.entry.title }
    }

    @Test func editingStepsKeepTheTree() {
        var menu = sample()
        let two = menu[1].children[0].id
        let four = menu[3].id
        #expect(StartMenu.move(two, by: 1, in: &menu))
        #expect(!StartMenu.move(two, by: 1, in: &menu))
        #expect(titles(menu) == ["One", "Tools", "-Three", "-Two", "", "Four"])
        #expect(StartMenu.moveOutOfSubmenu(two, in: &menu) == "")
        #expect(titles(menu) == ["One", "Tools", "-Three", "Two", "", "Four"])
        #expect(StartMenu.moveOutOfSubmenu(two, in: &menu) == nil)
        #expect(StartMenu.moveIntoSubmenuAbove(two, in: &menu) == "Tools")
        #expect(StartMenu.moveIntoSubmenuAbove(four, in: &menu) == nil)
        StartMenu.insert(StartMenuEntry(title: "Five"), after: two, in: &menu)
        #expect(titles(menu) == ["One", "Tools", "-Three", "-Two", "-Five", "", "Four"])
        #expect(StartMenu.path(to: two, in: menu) == ["Tools"])
        StartMenu.update(two, in: &menu) { $0.title = "Deux" }
        #expect(StartMenu.entry(two, in: menu)?.title == "Deux")
        #expect(StartMenu.remove(menu[1].id, from: &menu)?.children.count == 3)
        #expect(titles(menu) == ["One", "", "Four"])
        #expect(StartMenu.commands(in: sample()).map(\.title) == ["One", "Two", "Three", "Four"])
    }

    @Test func menuNodesPutChangeStartMenuFirst() {
        let menu = sample()
        #expect(StartMenu.menuNodes([]) == [.command("start.change")])
        #expect(StartMenu.menuNodes(menu) == [
            .command("start.change"), .separator, .command(menu[0].commandID),
            .submenu("Tools", [.command(menu[1].children[0].commandID), .command(menu[1].children[1].commandID)]),
            .separator, .command(menu[3].commandID),
        ])
    }

    @Test func entriesDecodeTolerantly() throws {
        let json = #"[{"title":"Old","command":"ls","kind":"command","output":"future"}]"#
        let decoded = try JSONDecoder().decode([StartMenuEntry].self, from: Data(json.utf8))
        #expect(decoded[0].title == "Old")
        #expect(decoded[0].output == .window)
        #expect(decoded[0].action == .shell)
        let settings = try JSONDecoder().decode(BasilSettings.self, from: Data("{}".utf8))
        #expect(settings.startMenu.isEmpty)
    }
}

struct ClipboardPathTests {
    @Test func readsPathsInTheirCommonForms() {
        #expect(ClipboardPath.parse("/Users/me/Downloads/") == "/Users/me/Downloads")
        #expect(ClipboardPath.parse("  \n/tmp/a b\nsecond line") == "/tmp/a b")
        #expect(ClipboardPath.parse("\"/tmp/a b\"") == "/tmp/a b")
        #expect(ClipboardPath.parse("'/tmp/x'") == "/tmp/x")
        #expect(ClipboardPath.parse("/tmp/no\\ such\\ folder\\(1\\)") == "/tmp/no such folder(1)")
        #expect(ClipboardPath.parse("~/Music", home: "/Users/me") == "/Users/me/Music")
        #expect(ClipboardPath.parse("~", home: "/Users/me") == "/Users/me")
        #expect(ClipboardPath.parse("file:///Users/me/My%20Files/") == "/Users/me/My Files")
        #expect(ClipboardPath.parse("/a/./b/../c") == "/a/c")
        #expect(ClipboardPath.parse("/") == "/")
    }

    @Test func otherTextIsNoPath() {
        #expect(ClipboardPath.parse("") == nil)
        #expect(ClipboardPath.parse("hello world") == nil)
        #expect(ClipboardPath.parse("relative/path") == nil)
        #expect(ClipboardPath.parse("~other/x") == nil)
        #expect(ClipboardPath.parse("https://example.com/a") == nil)
    }
}

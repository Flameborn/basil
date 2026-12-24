import Foundation
import Testing
@testable import BasilIntegrations

@Suite struct TerminalLauncherTests {
    @Test func quotesFolderForTheShell() {
        #expect(TerminalLauncher.expand("open -a Foo {dir}", folder: "/tmp/it's here") == #"open -a Foo '/tmp/it'\''s here'"#)
    }

    @Test @MainActor func customCommandRunsInFolder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("basil-term-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await TerminalLauncher.open(dir, terminalID: "custom", command: "pwd -P > {dir}/out.txt")
        let out = dir.appendingPathComponent("out.txt")
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: out.path) { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(50))
        let text = try String(contentsOf: out, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(text.hasSuffix(dir.path))
    }

    @Test func scriptRunsTheCommandAndDeletesItself() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("basil it's \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("run.command")
        try Data(TerminalLauncher.script("echo 'a b' > out.txt; exit 3", folder: dir.path, shell: "/bin/sh", scripts: .openInShell).utf8).write(to: file)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [file.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        // Mint says the status, so it must come through.
        #expect(process.terminationStatus == 3)
        #expect(try String(contentsOf: dir.appendingPathComponent("out.txt"), encoding: .utf8) == "a b\n")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(TerminalLauncher.script("ls", folder: "/", shell: "/bin/zsh", scripts: .open).hasSuffix("exec '/bin/zsh' -l"))
    }

    @Test @MainActor func commandsRunInTerminalsThatCan() {
        let able = TerminalCatalog.all.filter { $0.scripts != .unsupported }.map(\.id)
        #expect(able == ["terminal", "mint", "iterm2", "wezterm"])
        for id in ["ghostty", "custom", "nonsense"] { #expect(TerminalCatalog.scriptRunner(id: id).id == "terminal") }
        #expect(!TerminalCatalog.opensScripts([:]))
        #expect(!TerminalCatalog.opensScripts(["CFBundleDocumentTypes": [["LSItemContentTypes": ["public.folder"]]]]))
        #expect(TerminalCatalog.opensScripts(["CFBundleDocumentTypes": [["LSItemContentTypes": ["com.apple.terminal.shell-script"]]]]))
    }

    @Test @MainActor func emptyCustomCommandFails() async {
        await #expect(throws: TerminalLaunchError.self) {
            try await TerminalLauncher.open(URL(fileURLWithPath: "/tmp"), terminalID: "custom", command: " ")
        }
    }
}

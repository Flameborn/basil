import BasilCore
import BasilVFS
import Darwin
import Foundation
import Testing
@testable import BasilOperations

/// A local folder reached through another location that refuses Finder's metadata names the
/// way a Samba share with "veto files" does (seen on a real NAS through smbfs): creating
/// ".DS_Store" or "._name" gives "Permission denied", renaming onto one "No such file or folder".
/// Optionally it refuses one more name the same way, to check that other files still fail.
struct VetoingProvider: WritableProvider {
    static let id = ProviderID("veto")
    let location = ProviderLocation(provider: VetoingProvider.id)
    let alsoRefused: String?
    var capabilities: ProviderCapabilities { local.capabilities }

    init(alsoRefused: String? = nil) { self.alsoRefused = alsoRefused }

    static func path(_ p: VFSPath) -> VFSPath { VFSPath(location: ProviderLocation(provider: id), path: p.path) }
    private func real(_ p: VFSPath) -> VFSPath { .local(p.path) }
    private func vetoed(_ p: VFSPath) -> Bool {
        p.name == ".DS_Store" || p.name.hasPrefix("._") || p.name == alsoRefused
    }

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[FileItem], Error> { local.list(real(directory)) }
    func item(at path: VFSPath) async throws -> FileItem { try await local.item(at: real(path)) }
    func watch(_ directory: VFSPath) -> AsyncStream<VFSChange>? { nil }
    func fingerprint(of path: VFSPath) async throws -> FileFingerprint { try await local.fingerprint(of: real(path)) }
    func metadata(of path: VFSPath) async throws -> FileMetadata { try await local.metadata(of: real(path)) }
    func applyMetadata(_ metadata: FileMetadata, to path: VFSPath) async throws -> [String] {
        try await local.applyMetadata(metadata, to: real(path))
    }
    func volumeIdentifier(of path: VFSPath) async throws -> String? { "veto" }
    func openForReading(_ path: VFSPath, bypassCache: Bool) async throws -> any ReadableFile {
        try await local.openForReading(real(path), bypassCache: bypassCache)
    }
    func createFile(_ path: VFSPath) async throws -> any WritableFile {
        if vetoed(path) { throw VFSError.permissionDenied(path) }
        return try await local.createFile(real(path))
    }
    func rename(_ from: VFSPath, to: VFSPath, replacing: Bool) async throws {
        if vetoed(to) { throw VFSError.notFound(from) }
        try await local.rename(real(from), to: real(to), replacing: replacing)
    }
    func clone(_ from: VFSPath, to: VFSPath) async throws { throw VFSError.unsupported("clone") }
    func remove(_ path: VFSPath) async throws { try await local.remove(real(path)) }
    func makeDirectory(_ path: VFSPath) async throws { try await local.makeDirectory(real(path)) }
    func synchronize(_ path: VFSPath) async throws { try await local.synchronize(real(path)) }
    func readSymlink(_ path: VFSPath) async throws -> String { try await local.readSymlink(real(path)) }
    func createSymlink(_ path: VFSPath, target: String) async throws {
        try await local.createSymlink(real(path), target: target)
    }
}

@Suite struct FinderMetadataTests {
    func engine(_ monitor: TestMonitor, secure: Bool, alsoRefused: String? = nil) -> SecureCopyEngine {
        let registry = ProviderRegistry()
        registry.register(local)
        registry.register(VetoingProvider(alsoRefused: alsoRefused))
        return SecureCopyEngine(registry: registry,
                                options: SecureCopyOptions(retryDelay: .milliseconds(1), secure: secure),
                                monitor: monitor)
    }

    func makeTree(_ box: Sandbox) throws -> VFSPath {
        try box.mkdir("src/sub")
        try box.write("src/.DS_Store", randomData(100))
        try box.write("src/one.txt", randomData(10))
        try box.write("src/._one.txt", randomData(20))
        try box.write("src/sub/.DS_Store", randomData(100))
        try box.write("src/sub/two.bin", randomData(mb + 1))
        try box.mkdir("dst")
        return box.path("src")
    }

    @Test(arguments: [true, false])
    func moveLeavesOutRefusedMetadataFilesAndRemovesTheFolder(secure: Bool) async throws {
        let box = try Sandbox()
        let src = try makeTree(box)
        let monitor = TestMonitor()
        let summary = try await engine(monitor, secure: secure)
            .transfer(src, to: VetoingProvider.path(box.path("dst/src")), mode: .move)
        #expect(summary.failed.isEmpty && summary.sourcesKept.isEmpty)
        #expect(summary.files == 2 && summary.directories == 2)
        #expect(Set(summary.metadataLeftOut.map(\.name)) == [".DS_Store", "._one.txt"])
        #expect(summary.metadataLeftOut.count == 3)
        #expect(try box.names("dst/src") == ["one.txt", "sub"])
        #expect(!exists(box.path("dst/src/._one.txt")))
        #expect(try box.names("dst/src/sub") == ["two.bin"])
        #expect(!exists(src))
        #expect(monitor.log.contains { $0.hasPrefix("Left out ") && $0.contains("does not accept Finder's .DS_Store files") })
    }

    @Test func copyLeavesOutRefusedMetadataFilesAndKeepsThem() async throws {
        let box = try Sandbox()
        let src = try makeTree(box)
        let summary = try await engine(TestMonitor(), secure: true)
            .transfer(src, to: VetoingProvider.path(box.path("dst/src")), mode: .copy)
        #expect(summary.failed.isEmpty && summary.metadataLeftOut.count == 3)
        #expect(try box.names("dst/src") == ["one.txt", "sub"])
        // FileManager hides "._one.txt" next to "one.txt", so it is checked by itself.
        #expect(try box.names("src") == [".DS_Store", "one.txt", "sub"])
        #expect(exists(box.path("src/._one.txt")))
        #expect(!exists(box.path("dst/src/._one.txt")))
    }

    @Test func otherRefusedFilesStillFail() async throws {
        let box = try Sandbox()
        let src = try makeTree(box)
        await #expect(throws: VFSError.self) {
            try await engine(TestMonitor(), secure: true, alsoRefused: "one.txt")
                .transfer(src, to: VetoingProvider.path(box.path("dst/src")), mode: .move)
        }
        #expect(exists(box.path("src/one.txt")))
    }

    @Test func namesThatAreFinderMetadata() {
        #expect(SecureCopyEngine.isFinderMetadata(".DS_Store"))
        #expect(SecureCopyEngine.isFinderMetadata("._song.mp3"))
        #expect(!SecureCopyEngine.isFinderMetadata("._"))
        #expect(!SecureCopyEngine.isFinderMetadata(".DS_Store.bak"))
        #expect(!SecureCopyEngine.isFinderMetadata("a.DS_Store"))
    }
}

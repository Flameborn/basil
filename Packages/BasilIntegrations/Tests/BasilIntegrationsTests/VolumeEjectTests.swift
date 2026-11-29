import Foundation
import Testing
@testable import BasilIntegrations

@Suite struct VolumeEjectTests {
    @Test func startupDiskIsNotEjectable() throws {
        let home = try #require(MountedVolumeInfo.containing(FileManager.default.homeDirectoryForCurrentUser.path))
        #expect(home.isStartupDisk)
        #expect(home.isLocal)
        let root = try #require(MountedVolumeInfo.containing("/"))
        #expect(root.isStartupDisk)
        // A path that does not exist is answered by the nearest folder above it.
        #expect(MountedVolumeInfo.containing("/no/such/folder/at/all")?.mountPoint == "/")
    }

    /// A disk image on its own is found from a folder inside it, ejected whole, and gone after.
    @Test func diskImageIsEjected() async throws {
        var scratch = FileManager.default.temporaryDirectory.appendingPathComponent("basil-eject-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        // statfs names /var as /private/var (Foundation's resolvingSymlinksInPath drops /private).
        if let real = realpath(scratch.path, nil) {
            scratch = URL(fileURLWithPath: String(cString: real), isDirectory: true)
            free(real)
        }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let image = scratch.appendingPathComponent("eject.dmg")
        let name = "BasilEject\(UInt32.random(in: 1000...9999))"
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "10m", "-fs", "APFS", "-volname", name, image.path])
        let mountPoint = scratch.appendingPathComponent("mount").path
        try run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mountPoint, image.path])
        defer { try? run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mountPoint]) }
        try FileManager.default.createDirectory(atPath: mountPoint + "/inner", withIntermediateDirectories: true)

        let volume = try #require(MountedVolumeInfo.containing(mountPoint + "/inner"))
        #expect(volume.mountPoint == mountPoint, "\(volume.mountPoint)")
        #expect(volume.name == name)
        #expect(volume.isLocal)
        #expect(!volume.isStartupDisk)
        #expect(volume.contains(mountPoint + "/inner/file"))
        #expect(!volume.contains(mountPoint + "x/file"))
        #expect(VolumeEject.isOnlyMountedVolumeOfItsDisk(mountPoint))

        try await VolumeEject.eject(volume)
        #expect(MountedVolumeInfo.containing(mountPoint)?.mountPoint != mountPoint)
    }

    private func run(_ tool: String, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw VolumeEject.Failure(description: "\(tool) \(args) failed") }
    }
}

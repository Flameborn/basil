import BasilCore
@testable import BasilUsage
import BasilVFS
import Foundation
import Testing

/// Scans a real folder (BASIL_USAGE_LIVE=/ for the startup disk) and prints the numbers.
@Suite struct LiveScanBenchmark {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BASIL_USAGE_LIVE"] != nil))
    func scanRealFolder() async throws {
        let path = ProcessInfo.processInfo.environment["BASIL_USAGE_LIVE"] ?? "/"
        let registry = ProviderRegistry()
        registry.register(LocalProvider())
        let start = ContinuousClock.now
        let tree = try await UsageScanner.scan(.local(path), registry: registry)
        let scanned = ContinuousClock.now - start
        let root = tree.rootNode
        print("Scanned \(path) in \(scanned): \(tree.count) nodes, \(root.files) files, \(root.folders) folders, "
              + "on disk \(root.allocated / 1_000_000) MB, logical \(root.logical / 1_000_000) MB, "
              + "unreadable \(tree.unreadable.count), volumes \(tree.volumeUsed.count)")
        if let capacity = VolumeCapacity.of(path) {
            print("Volume \(capacity.name): used \(capacity.used / 1_000_000) MB, free \(capacity.free / 1_000_000) MB, "
                  + "purgeable \(capacity.purgeable / 1_000_000) MB")
        }
        var t = ContinuousClock.now
        let largest = tree.largestFiles(limit: 1000, by: .onDisk)
        print("Largest 1000 in \(ContinuousClock.now - t): \(tree.relativePath(largest[0]))")
        t = .now
        let kinds = tree.kindTotals(by: .onDisk)
        print("Kinds in \(ContinuousClock.now - t): " + kinds.prefix(4).map { "\($0.kind.title) \($0.bytes / 1_000_000) MB" }.joined(separator: ", "))
        t = .now
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let hogs = SpaceHogs.find(in: tree, mode: .onDisk, home: home) { $0.path }
        print("Hogs in \(ContinuousClock.now - t): " + hogs.map { "\($0.title) \($0.bytes(in: tree, by: .onDisk) / 1_000_000) MB" }.joined(separator: ", "))
        t = .now
        let categories = StorageCategories.find(in: tree, mode: .onDisk, home: home) { $0.path }
        print("Categories in \(ContinuousClock.now - t): " + categories.map { "\($0.title) \($0.bytes / 1_000_000) MB" }.joined(separator: ", "))
        t = .now
        let snapshot = UsageSnapshot(tree: tree)
        let data = try (snapshot.encoded() as NSData).compressed(using: .lzfse) as Data
        print("Snapshot in \(ContinuousClock.now - t): \(snapshot.records.count) records, \(data.count / 1000) KB")
        t = .now
        let old = AgedItems.files(in: tree, mode: .onDisk, minimumSize: 100_000_000, cutoff: Date(timeIntervalSinceNow: -180 * 86_400), home: home) { $0.path }
        print("Old files in \(ContinuousClock.now - t): \(old.count)")
        t = .now
        let apps = AgedItems.apps(in: tree, mode: .onDisk, cutoff: Date(timeIntervalSinceNow: -180 * 86_400)) { $0.path }
        print("Unused apps in \(ContinuousClock.now - t): " + apps.prefix(5).map { tree.name($0.index) }.joined(separator: ", "))
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("Peak memory \(usage.ru_maxrss / 1_000_000) MB")
    }
}

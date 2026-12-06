import BasilCore
import Foundation
import Testing
@testable import BasilSync

struct CompareDirectoriesTests {
    static let base = Date(timeIntervalSince1970: 1_700_000_000)

    func file(_ folder: String, _ name: String, size: Int64 = 10, at offset: TimeInterval = 0) -> FileItem {
        FileItem(path: .local("/\(folder)/\(name)"), kind: .file, size: size, modified: Self.base.addingTimeInterval(offset))
    }
    func folder(_ folder: String, _ name: String) -> FileItem {
        FileItem(path: .local("/\(folder)/\(name)"), kind: .directory, modified: Self.base)
    }

    @Test func selectsWhatTheOtherSideLacksOrHasOlder() {
        let left = [file("L", "same.txt"), file("L", "newer.txt", at: 60), file("L", "only-left.txt"),
                    file("L", "Size.txt", size: 5), folder("L", "Both"), folder("L", "OnlyLeft"), file("L", "clash")]
        let right = [file("R", "same.txt"), file("R", "newer.txt"), file("R", "only-right.txt", at: 90),
                     file("R", "size.txt", size: 6), folder("R", "both"), folder("R", "clash")]
        let result = CompareDirectories.compare(left: left, right: right)
        #expect(result.left == Set(["/L/newer.txt", "/L/only-left.txt", "/L/Size.txt", "/L/OnlyLeft", "/L/clash"].map(VFSPath.local)))
        #expect(result.right == Set(["/R/only-right.txt", "/R/size.txt", "/R/clash"].map(VFSPath.local)))
    }

    @Test func toleranceAndOneHourRule() {
        var options = SyncOptions()
        options.toleranceSeconds = 2
        options.ignoreHour = true
        let result = CompareDirectories.compare(left: [file("L", "a", at: 2), file("L", "b", at: 3600)],
                                                right: [file("R", "a"), file("R", "b")], options: options)
        #expect(result.isEmpty)
        #expect(!CompareDirectories.compare(left: [file("L", "a", at: 3)], right: [file("R", "a")], options: options).isEmpty)
    }
}

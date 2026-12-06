import BasilCore
import Foundation

/// Total Commander's Compare Directories (Shift+F2): which items of two folder listings to
/// select, so each pane shows what the other lacks or has older. No content is read.
///
/// - An item on one side only (file or folder) is selected on that side.
/// - Two files: the newer one is selected (dates in whole seconds with the sync options'
///   tolerance and 1-hour rule); same date but a different size selects both.
/// - A file and a folder of the same name are both selected; two folders are left alone.
public enum CompareDirectories {
    public struct Result: Sendable, Equatable {
        /// The items to select in each listing.
        public var left: Set<VFSPath>
        public var right: Set<VFSPath>

        public var isEmpty: Bool { left.isEmpty && right.isEmpty }
    }

    public static func compare(left: [FileItem], right: [FileItem], options: SyncOptions = SyncOptions()) -> Result {
        var result = Result(left: [], right: [])
        let rightByKey = Dictionary(right.map { (SyncComparer.key($0.name), $0) }, uniquingKeysWith: { first, _ in first })
        var matched = Set<String>()
        for l in left {
            let key = SyncComparer.key(l.name)
            guard let r = rightByKey[key] else {
                result.left.insert(l.path)
                continue
            }
            matched.insert(key)
            switch (l.isDirectoryLike, r.isDirectoryLike) {
            case (true, true): continue
            case (false, false):
                switch SyncComparer.dateOrder(l.modified, r.modified, options: options) {
                case .leftNewer?: result.left.insert(l.path)
                case .rightNewer?: result.right.insert(r.path)
                default:
                    if l.size != r.size {
                        result.left.insert(l.path)
                        result.right.insert(r.path)
                    }
                }
            default:
                result.left.insert(l.path)
                result.right.insert(r.path)
            }
        }
        for r in right where !matched.contains(SyncComparer.key(r.name)) { result.right.insert(r.path) }
        return result
    }
}

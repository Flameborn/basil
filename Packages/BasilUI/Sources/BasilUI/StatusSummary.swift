import BasilCore
import Darwin
import Foundation

/// The pane's status line, also what Option+I reads. Counts that are zero are left out:
/// "Nothing selected, 10 files, 3 folders, 45 MB, 120 GB free of 500 GB" or
/// "Selected 2 of 10 files, 1.2 MB, 120 GB free of 500 GB".
struct StatusSummary: Equatable {
    var files = 0, folders = 0, selectedFiles = 0, selectedFolders = 0
    var bytes: Int64 = 0, selectedBytes: Int64 = 0

    init(rows: [FileItem], selected: Set<VFSPath>) {
        for item in rows {
            let isSelected = selected.contains(item.path)
            // Folder sizes count once calculated (Cmd+Shift+S), as in Total Commander.
            let size = item.size ?? 0
            bytes += size
            if item.isDirectoryLike {
                folders += 1
                if isSelected { selectedFolders += 1; selectedBytes += size }
            } else {
                files += 1
                if isSelected { selectedFiles += 1; selectedBytes += size }
            }
        }
    }

    func text(size: SizeFormat, freeSpace: FreeSpace?, filter: String?, hiddenShown: Bool, onlySelected: Bool = false) -> String {
        var parts: [String] = []
        if files == 0 && folders == 0 {
            parts.append(filter == nil ? "Empty folder" : "No matching items")
        } else if selectedFiles == 0 && selectedFolders == 0 {
            parts.append("Nothing selected")
            if files > 0 { parts.append(Self.count(files, "file")) }
            if folders > 0 { parts.append(Self.count(folders, "folder")) }
            if bytes > 0 { parts.append(size.string(bytes)) }
        } else {
            var selection: [String] = []
            if selectedFiles > 0 { selection.append("\(selectedFiles) of \(Self.count(files, "file"))") }
            if selectedFolders > 0 { selection.append("\(selectedFolders) of \(Self.count(folders, "folder"))") }
            parts.append("Selected " + selection.joined(separator: ", "))
            if selectedBytes > 0 { parts.append(size.string(selectedBytes)) }
        }
        if let filter { parts.append("filter \(filter)") }
        if onlySelected { parts.append("only selected items shown") }
        if hiddenShown { parts.append("hidden files shown") }
        if let freeSpace {
            // Always in the largest fitting unit, also when the columns show bytes or KB.
            let volume = SizeFormat(unit: .dynamic, base: size.base)
            parts.append("\(volume.string(freeSpace.available)) free of \(volume.string(freeSpace.total))")
        }
        return parts.joined(separator: ", ")
    }

    private static func count(_ n: Int, _ word: String) -> String { n == 1 ? "1 \(word)" : "\(n) \(word)s" }
}

/// Free and total space of the volume holding a local folder (local disks and mounted shares).
struct FreeSpace: Equatable, Sendable {
    let available: Int64
    let total: Int64

    /// Blocking (statfs can wait on a network volume): call it off the main thread. Local disks
    /// count purgeable space as free, like Finder; network volumes report what statfs says.
    static func of(localFolder path: String) -> FreeSpace? {
        var fs = statfs()
        guard statfs(path, &fs) == 0, fs.f_blocks > 0 else { return nil }
        let blockSize = Int64(fs.f_bsize)
        let total = Int64(fs.f_blocks) * blockSize
        var available = Int64(fs.f_bavail) * blockSize
        if fs.f_flags & UInt32(MNT_LOCAL) != 0,
           let important = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, important > 0 {
            available = min(important, total)
        }
        return FreeSpace(available: available, total: total)
    }
}

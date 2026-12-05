import Foundation
import Synchronization
import UniformTypeIdentifiers

/// What a file is, broadly: the File Types breakdown and the treemap's colours.
public enum FileKind: Int, Sendable, CaseIterable, Codable {
    case video, audio, images, documents, archives, apps, code, system, other

    public var title: String {
        switch self {
        case .video: "Video"
        case .audio: "Audio"
        case .images: "Images"
        case .documents: "Documents"
        case .archives: "Archives and disk images"
        case .apps: "Apps"
        case .code: "Code and developer files"
        case .system: "System and libraries"
        case .other: "Other"
        }
    }

    /// Lowercase, for sentences ("120 GB of video").
    public var word: String {
        switch self {
        case .video: "video"
        case .audio: "audio"
        case .images: "image"
        case .documents: "document"
        case .archives: "archive"
        case .apps: "app"
        case .code: "code"
        case .system: "system"
        case .other: "other"
        }
    }

    private static let cache = Mutex<[String: FileKind]>([:])

    /// The kind of a lowercased extension ("" for none).
    public static func of(extension ext: String) -> FileKind {
        if ext.isEmpty { return .other }
        if let known = cache.withLock({ $0[ext] }) { return known }
        let kind = classify(ext)
        cache.withLock { $0[ext] = kind }
        return kind
    }

    private static let codeExtensions: Set<String> = [
        "o", "a", "swiftmodule", "swiftdoc", "swiftinterface", "pcm", "dsym", "pch", "class", "jar", "pyc", "whl", "gem",
        "map", "lock", "xcarchive", "ipa", "node", "wasm", "obj", "lib", "pdb", "ninja", "d", "dia", "swiftdeps",
        "swiftsourceinfo", "xcactivitylog", "xcresult",
    ]
    private static let systemExtensions: Set<String> = [
        "dylib", "framework", "bundle", "plugin", "kext", "car", "db", "sqlite", "sqlite3", "db-wal", "db-shm", "wal", "shm",
        "plist", "nib", "storyboardc", "strings", "stringsdict", "lproj", "mobileconfig", "systemextension", "appex", "xpc",
        "log", "tracev3", "cache", "dat", "bin", "img4", "im4p", "dmgpart", "asset", "tmp", "vmem", "sleepimage",
    ]
    private static let archiveExtensions: Set<String> = [
        "zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz", "zst", "lz4", "dmg", "iso", "pkg", "mpkg", "xip", "cpio",
        "sparsebundle", "sparseimage", "img", "vhd", "vmdk", "qcow2", "raw", "lzma", "cab", "lst",
    ]

    private static func classify(_ ext: String) -> FileKind {
        if ext == "app" { return .apps }
        if archiveExtensions.contains(ext) { return .archives }
        if codeExtensions.contains(ext) { return .code }
        if systemExtensions.contains(ext) { return .system }
        guard let type = UTType(filenameExtension: ext) else { return .other }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .image) { return .images }
        if type.conforms(to: .application) || type.conforms(to: .applicationBundle) { return .apps }
        if type.conforms(to: .archive) || type.conforms(to: .diskImage) { return .archives }
        if type.conforms(to: .sourceCode) || type.conforms(to: .script) || type.conforms(to: .json)
            || type.conforms(to: .xml) || type.conforms(to: .yaml) { return .code }
        if type.conforms(to: .pdf) || type.conforms(to: .presentation) || type.conforms(to: .spreadsheet)
            || type.conforms(to: .text) || type.conforms(to: .compositeContent) || type.conforms(to: .font)
            || type.conforms(to: .epub) { return .documents }
        if type.conforms(to: .database) || type.conforms(to: .bundle) || type.conforms(to: .systemPreferencesPane)
            || type.conforms(to: .executable) || type.conforms(to: .log) { return .system }
        return .other
    }
}

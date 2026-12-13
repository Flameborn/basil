import BasilCore
import BasilVFS
import Foundation

/// State of one file pane: directory, sorted listing, visible rows (after hidden/filter),
/// selection and the cursor. Heavy work (listing, sorting, filtering) runs off the main actor.
@MainActor
final class PaneModel {
    enum Event {
        /// Rows were replaced. `cursor` is the path the cursor should land on, if any.
        case reloaded(cursor: VFSPath?)
        case selectionChanged
        case loadingChanged
        case failed(Error)
        /// Sent before loading another folder, while the rows still show this one.
        case leaving
    }

    let registry: ProviderRegistry
    var onEvent: ((Event) -> Void)?

    private(set) var directory: VFSPath
    private(set) var allItems: [FileItem] = []
    /// The visible items (after hidden/filter). There is no ".." row: Backspace goes up.
    private(set) var rows: [FileItem] = []
    private(set) var selected: Set<VFSPath> = []
    private(set) var isLoading = false
    /// The folder a load in progress is going to (it may be in an archive that was just opened).
    private(set) var loadingTarget: VFSPath?
    private(set) var sortOrder = ListSortOrder.default
    private(set) var showHidden = false
    private(set) var filter: NameFilter?
    /// Show > Only Selected: the items selected when it was turned on, the only ones listed until
    /// it is turned off or the pane shows another folder.
    private(set) var onlySelected: Set<VFSPath>?
    /// Calculated folder sizes (Cmd+Shift+S), kept until the pane shows another folder.
    private(set) var folderSizes: [VFSPath: Int64] = [:]

    private var generation = 0
    /// Incremented per rows rebuild; only the newest rebuild is applied (filter keystrokes race otherwise).
    private var rowsGeneration = 0
    /// The cursor a load asked for, until its rows are shown. A rebuild that starts meanwhile (a watcher
    /// refresh, a sort) only knows the cursor in the old rows, so it lands on this one instead.
    private var pendingLoadCursor: VFSPath??
    private var loadTask: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?
    private var pendingChanges: Set<VFSPath> = []
    private var pendingReloadAll = false
    private var flushScheduled = false

    /// Above this many changes in one burst, re-list instead of patching item by item.
    private let incrementalLimit = 500

    init(registry: ProviderRegistry, directory: VFSPath) {
        self.registry = registry
        self.directory = directory
    }

    var selectedItems: [FileItem] { allItems.filter { selected.contains($0.path) } }

    // MARK: Loading

    /// Loads `target`. On failure the pane stays where it was and `.failed` is emitted.
    /// With `followCursor` the cursor stays on the item it is on when the listing arrives (not when
    /// the load started): a refresh of a slow folder (an SMB share) must not pull the cursor back
    /// to where it was before the keys pressed meanwhile.
    func load(_ target: VFSPath, cursor: VFSPath? = nil, keepState: Bool = false, followCursor: Bool = false) {
        let provider: any FileSystemProvider
        do { provider = try registry.provider(for: target.location) } catch {
            onEvent?(.failed(error))
            return
        }
        if target != directory { onEvent?(.leaving) }
        generation += 1
        let gen = generation
        loadTask?.cancel()
        isLoading = true
        loadingTarget = target
        onEvent?(.loadingChanged)

        let order = sortOrder
        loadTask = Task { [weak self] in
            do {
                var items: [FileItem] = []
                for try await batch in provider.list(target) {
                    try Task.checkCancellation()
                    items += batch
                }
                if let self, target == self.directory { items = self.withFolderSizes(items) }
                let sorted = await Task.detached(priority: .userInitiated) { ItemSorter.sorted(items, by: order) }.value
                guard let self, gen == self.generation else { return }
                let changedDirectory = target != self.directory
                self.directory = target
                // Sizes calculated while this listing was read (Cmd+Shift+S during a refresh)
                // are applied again here, or the refresh would show the folders without them.
                self.allItems = changedDirectory ? sorted : self.withFolderSizes(sorted)
                if changedDirectory {
                    self.selected = []
                    self.folderSizes = [:]
                    self.filter = nil // Quick filter is cleared on directory change.
                    self.onlySelected = nil
                } else if !keepState {
                    self.selected = self.selected.intersection(sorted.map(\.path))
                }
                // The start folder is never a "change", so it is also watched when nothing is yet.
                if changedDirectory || self.watchTask == nil { self.startWatching(provider) }
                self.pendingLoadCursor = followCursor ? nil : .some(cursor)
                await self.rebuildRows(cursor: cursor, followCursor: followCursor)
                self.isLoading = false
                if gen == self.generation { self.loadingTarget = nil }
                self.onEvent?(.loadingChanged)
            } catch is CancellationError {
            } catch {
                guard let self, gen == self.generation else { return }
                self.isLoading = false
                self.loadingTarget = nil
                self.onEvent?(.loadingChanged)
                self.onEvent?(.failed(error))
            }
        }
    }

    func reload(cursor: VFSPath?) { load(directory, cursor: cursor, keepState: true) }

    /// Lists the folder again; the cursor stays on whatever item it is on once the listing arrives.
    func refresh() { load(directory, keepState: true, followCursor: true) }

    // MARK: Sorting / filtering / hidden

    /// The order the next load sorts by, without sorting what is shown now (switching tabs).
    func prepareSortOrder(_ order: ListSortOrder) {
        sortOrder = order
    }

    /// Hidden files for the next load, without rebuilding what is shown now (switching tabs).
    func prepareShowHidden(_ show: Bool) {
        showHidden = show
    }

    func setSortOrder(_ order: ListSortOrder, cursor: VFSPath?) {
        sortOrder = order
        // The listing order is gone once sorted, so unsorted lists the folder again.
        if order.key == .unsorted { return reload(cursor: cursor) }
        let items = allItems
        let gen = generation
        Task {
            let sorted = await Task.detached(priority: .userInitiated) { ItemSorter.sorted(items, by: order) }.value
            // Drop stale results: a newer sort or a reload happened meanwhile.
            guard gen == generation, order == sortOrder else { return }
            allItems = sorted
            await rebuildRows(cursor: cursor)
        }
    }

    func setShowHidden(_ show: Bool, cursor: VFSPath?) {
        guard show != showHidden else { return }
        showHidden = show
        Task { await rebuildRows(cursor: cursor) }
    }

    func setFilter(_ newFilter: NameFilter?, cursor: VFSPath?) {
        filter = newFilter?.isEmpty == true ? nil : newFilter
        Task { await rebuildRows(cursor: cursor) }
    }

    /// Show > Only Selected on (the current selection) or off.
    func setOnlySelected(_ on: Bool, cursor: VFSPath?) {
        onlySelected = on ? selected : nil
        Task { await rebuildRows(cursor: cursor) }
    }

    /// `followCursor`: the rows keep the cursor the view has when they are ready (`cursor` is ignored),
    /// unless a load's own cursor is still pending.
    private func rebuildRows(cursor: VFSPath?, followCursor: Bool = false) async {
        let items = allItems
        let showHidden = showHidden
        let filter = filter
        let only = onlySelected
        let gen = generation
        rowsGeneration += 1
        let rowsGen = rowsGeneration
        let pending = pendingLoadCursor
        let rows = await Task.detached(priority: .userInitiated) { () -> [FileItem] in
            items.filter {
                (showHidden || !$0.isHidden) && (filter?.matches($0.name) ?? true) && (only?.contains($0.path) ?? true)
            }
        }.value
        guard gen == generation, rowsGen == rowsGeneration else { return }
        pendingLoadCursor = nil
        // Read before the rows change: the view finds its cursor item in the rows shown now.
        let cursor = pending ?? (followCursor ? currentCursorProvider?() : cursor)
        self.rows = rows
        onEvent?(.reloaded(cursor: cursor))
    }

    // MARK: Folder sizes

    private func withFolderSizes(_ items: [FileItem]) -> [FileItem] {
        guard !folderSizes.isEmpty else { return items }
        return items.map { item in folderSizes[item.path].map(item.withSize) ?? item }
    }

    /// Count Files: everything inside the folders, hidden items only when the pane shows them.
    /// Changes nothing in the pane.
    func countFiles(in folders: [VFSPath]) async throws -> DirectoryTotals {
        let includeHidden = showHidden
        var total = DirectoryTotals()
        for folder in folders {
            let provider = try registry.provider(for: folder.location)
            // Detached so the walk never runs on the main actor; cancellation is passed on by hand.
            let walk = Task.detached(priority: .userInitiated) { try await provider.totals(of: folder, includeHidden: includeHidden) }
            total = total + (try await withTaskCancellationHandler { try await walk.value } onCancel: { walk.cancel() })
        }
        return total
    }

    /// Calculates the recursive size of each folder (one after another), then shows the sizes in
    /// the Size column. Cancelling the calling task stops the walk. Results for a folder the pane
    /// has left meanwhile are dropped (the returned totals are still correct).
    func calculateSizes(of folders: [VFSPath]) async throws -> [VFSPath: DirectoryTotals] {
        let provider = try registry.provider(for: directory.location)
        let start = directory
        var results: [VFSPath: DirectoryTotals] = [:]
        for folder in folders {
            // Detached so the walk never runs on the main actor; cancellation is passed on by hand.
            let walk = Task.detached(priority: .userInitiated) { try await provider.totals(of: folder) }
            results[folder] = try await withTaskCancellationHandler { try await walk.value } onCancel: { walk.cancel() }
        }
        guard start == directory else { return results }
        for (path, totals) in results { folderSizes[path] = totals.bytes }
        // Applied to the listing shown now, whatever reloaded meanwhile: a refresh during the
        // walk (file system events, a queue item) must not drop the sizes from the rows.
        allItems = withFolderSizes(allItems)
        if sortOrder.key == .size {
            let order = sortOrder
            let items = allItems
            let gen = generation
            let sorted = await Task.detached(priority: .userInitiated) { ItemSorter.sorted(items, by: order) }.value
            if gen == generation, order == sortOrder, start == directory { allItems = withFolderSizes(sorted) }
        }
        await rebuildRows(cursor: nil, followCursor: true)
        return results
    }

    // MARK: Marks

    func toggleSelection(_ path: VFSPath) {
        if selected.remove(path) == nil { selected.insert(path) }
        onEvent?(.selectionChanged)
    }

    func selectAll() {
        setSelection(true) { _ in true }
    }

    func selectAllFiles() {
        setSelection(true) { !$0.isDirectoryLike }
    }

    func selectAllFolders() {
        setSelection(true) { $0.isDirectoryLike }
    }

    /// Selects the inclusive range in the visible sort order, keeping other selections.
    func selectRange(from start: Int, to end: Int) {
        guard rows.indices.contains(start), rows.indices.contains(end) else { return }
        rememberSelection()
        for item in rows[min(start, end)...max(start, end)] { selected.insert(item.path) }
        onEvent?(.selectionChanged)
    }

    func deselectAll() {
        rememberSelection()
        selected.removeAll()
        onEvent?(.selectionChanged)
    }

    /// The names selected before the last change of many items at once (select or deselect all,
    /// a group, invert, the clearing after a file operation). Num/ selects them again, like TC,
    /// also in another folder that has items with the same names.
    private(set) var previousSelection: Set<String> = []

    private func rememberSelection() {
        guard !selected.isEmpty else { return }
        previousSelection = Set(selected.map(\.name))
    }

    /// Compare Directories: the selection becomes exactly these visible items (the earlier one
    /// can be restored with Num/). Returns how many are selected.
    @discardableResult
    func replaceSelection(with paths: Set<VFSPath>) -> Int {
        rememberSelection()
        selected = Set(rows.map(\.path)).intersection(paths)
        onEvent?(.selectionChanged)
        return selected.count
    }

    /// Num+ / Num-: selects or deselects the visible items whose names match `filter`
    /// (files only unless `includeFolders`). Returns how many items changed.
    @discardableResult
    func setSelection(_ select: Bool, matching filter: NameFilter, includeFolders: Bool) -> Int {
        setSelection(select) { item in
            (includeFolders || !item.isDirectoryLike) && filter.matches(item.name)
        }
    }

    /// Option+Num+ / Option+Num-: every file with this extension (no case; "" means files without one).
    @discardableResult
    func setSelection(_ select: Bool, extension ext: String) -> Int {
        setSelection(select) { item in
            !item.isDirectoryLike && item.nameAndExtension.ext.caseInsensitiveCompare(ext) == .orderedSame
        }
    }

    private func setSelection(_ select: Bool, where matches: (FileItem) -> Bool) -> Int {
        rememberSelection()
        var changed = 0
        for item in rows where matches(item) {
            if select ? selected.insert(item.path).inserted : selected.remove(item.path) != nil { changed += 1 }
        }
        onEvent?(.selectionChanged)
        return changed
    }

    /// Num*: inverts the selection of the visible files (TC); selected folders stay selected,
    /// unless `includeFolders` (the setting "Invert Selection also inverts folders").
    /// Returns how many items changed.
    @discardableResult
    func invertSelection(includeFolders: Bool = false) -> Int {
        rememberSelection()
        var changed = 0
        for item in rows where includeFolders || !item.isDirectoryLike {
            if selected.remove(item.path) == nil { selected.insert(item.path) }
            changed += 1
        }
        onEvent?(.selectionChanged)
        return changed
    }

    /// Mark > Save Selection: Num/ then restores this selection (by name).
    func saveSelection() {
        previousSelection = Set(selected.map(\.name))
    }

    /// Load Selection from File and Select Names on Clipboard: the selection becomes the visible
    /// items named in `lines` (a name, or a full path of an item here). Returns how many.
    @discardableResult
    func selectNamed(_ lines: [String]) -> Int {
        var names: Set<String> = []
        var paths: Set<String> = []
        for raw in lines {
            var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.count > 1, line.hasSuffix("/") { line.removeLast() }
            if line.contains("/") { paths.insert(line) } else { names.insert(line) }
        }
        let matching = rows.filter { names.contains($0.name) || paths.contains($0.path.path) }.map(\.path)
        return replaceSelection(with: Set(matching))
    }

    /// Num/: selects the visible items whose names were selected before the last bulk change.
    func restoreSelection() {
        let names = previousSelection
        rememberSelection()
        selected = Set(rows.filter { names.contains($0.name) }.map(\.path))
        onEvent?(.selectionChanged)
    }

    // MARK: Watching

    private func startWatching(_ provider: any FileSystemProvider) {
        watchTask?.cancel()
        pendingChanges.removeAll()
        pendingReloadAll = false
        guard let stream = provider.watch(directory) else { return }
        let watched = directory
        watchTask = Task { [weak self] in
            for await change in stream {
                guard let self, self.directory == watched else { return }
                switch change {
                case .reloadAll: self.pendingReloadAll = true
                case .item(let path): self.pendingChanges.insert(path)
                }
                self.scheduleFlush()
            }
        }
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            flushScheduled = false
            await flushChanges()
        }
    }

    /// Applies watcher changes as a diff against the current listing; the cursor stays on the item
    /// it is on when the changes are applied (the user may move it while a slow server answers).
    private func flushChanges() async {
        if pendingReloadAll || pendingChanges.count > incrementalLimit {
            pendingReloadAll = false
            pendingChanges.removeAll()
            refresh()
            return
        }
        let changes = pendingChanges
        pendingChanges.removeAll()
        guard !changes.isEmpty, let provider = try? registry.provider(for: directory.location) else { return }

        var updated: [VFSPath: FileItem?] = [:]
        for path in changes {
            // updateValue, not subscript assignment: assigning nil would drop the key, and a
            // removed item must stay in the map as "gone" (.some(nil)).
            let item = try? await provider.item(at: path)
            updated.updateValue(item, forKey: path)
        }
        for (path, item) in updated {
            if let item { updated[path] = withFolderSizes([item]).first } else { folderSizes[path] = nil }
        }
        let order = sortOrder
        let items = allItems
        let changed = updated
        let patched = await Task.detached(priority: .userInitiated) { () -> [FileItem] in
            var result = items.filter { changed[$0.path] == nil }
            for case .some(let item) in changed.values {
                result.insert(item, at: ItemSorter.insertionIndex(of: item, in: result, by: order))
            }
            return result
        }.value
        allItems = patched
        selected = selected.filter { path in updated[path] == nil || updated[path]! != nil }
        await rebuildRows(cursor: nil, followCursor: true)
    }

    /// Set by the view so watcher-driven refreshes keep the cursor on the same item.
    var currentCursorProvider: (() -> VFSPath?)?

    func stop() {
        loadTask?.cancel()
        watchTask?.cancel()
    }
}

import AppKit
import BasilCore
import BasilSearch
import BasilVFS

/// Branch view (TC's Ctrl+B, Cmd+B here, Show menu): every file of the folder and its subfolders
/// in one flat listing (a `SearchResultsProvider`, names read with their subfolder). The same
/// key, or Backspace, goes back to the folder.
extension MainWindowController {
    static let branchViewTitle = "Branch view"

    func isBranchView(_ pane: PaneViewController) -> Bool {
        Listings.info(pane.model.directory.location)?.title == Self.branchViewTitle
    }

    func toggleBranchView() {
        let pane = activePane
        if let info = Listings.info(pane.model.directory.location) {
            guard info.title == Self.branchViewTitle else { return announceImmediately("Not in search results") }
            return pane.navigate(to: info.origin)
        }
        let folder = pane.model.directory
        let query = SearchQuery(name: "", subfolders: true, kinds: .files, includeHidden: pane.effectiveShowHidden)
        let registry = providers
        let slow = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { self?.announceImmediately("Building branch view") }
        }
        Task { [weak self] in
            var items: [FileItem] = []
            do {
                for try await event in LiveSearchEngine().search(query, in: folder, registry: registry) {
                    if case .found(let found) = event { items += found }
                }
            } catch {
                slow.cancel()
                self?.announceImmediately("Branch view failed: \(error.localizedDescription)")
                return
            }
            slow.cancel()
            guard let self, pane.model.directory == folder else { return }
            let listing = SearchResultsProvider(items: items, origin: folder, title: Self.branchViewTitle, registry: registry)
            registry.register(listing: listing)
            pane.navigate(to: listing.root)
            announce("Branch view, \(items.count == 1 ? "1 file" : "\(items.count) files")")
        }
    }
}

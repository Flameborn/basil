import AppKit
import BasilIntegrations
import BasilCore
import BasilVFS

extension MainWindowController {
    /// Cmd+Shift+E: ejects the volume the active pane shows (a USB disk, a disk image, a mounted
    /// share), like Finder. Panes and tabs on it go to the home folder first, so Basil does not
    /// keep it busy; the result is spoken.
    func ejectActiveVolume() {
        let directory = activePane.model.directory
        let shown = Listings.info(directory.location)?.origin ?? directory
        guard let local = providers.localPath(of: shown.outermostContainer)?.path else {
            return announceImmediately("This pane is not on a volume that can be ejected")
        }
        Task {
            // statfs can wait on a network volume that stopped answering.
            guard let volume = await Task.detached(operation: { MountedVolumeInfo.containing(local) }).value else {
                return announceImmediately("This pane is not on a volume that can be ejected")
            }
            if volume.isStartupDisk {
                return announceImmediately("\(volume.name) is the startup disk and can't be ejected")
            }
            await eject(volume)
        }
    }

    private func eject(_ volume: MountedVolumeInfo) async {
        let home = VFSPath.local(FileManager.default.homeDirectoryForCurrentUser.path)
        let providers = providers
        for pane in [left, right] {
            pane.leave(where: { path in
                let shown = Listings.info(path.location)?.origin ?? path
                guard let local = providers.localPath(of: shown.outermostContainer)?.path else { return false }
                return volume.contains(local)
            }, for: home)
        }
        searchIndexes?.volumeWillUnmount(at: volume.mountPoint)
        // The panes list their new folders first, so no listing holds the volume open, and the
        // archives open on it are closed.
        for _ in 0..<40 where [left, right].contains(where: { $0.model.isLoading }) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        closeUnusedContainers()
        let notice = Task {
            try await Task.sleep(for: .seconds(1))
            announce("Ejecting \(volume.name)")
        }
        defer { notice.cancel() }
        do {
            try await VolumeEject.eject(volume)
            notice.cancel()
            announce("Ejected \(volume.name)")
        } catch {
            notice.cancel()
            NSSound.beep()
            announce("Could not eject \(volume.name): \(error)")
        }
    }
}

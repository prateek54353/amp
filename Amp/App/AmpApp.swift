import CoreSpotlight
import SwiftUI

@main
struct AmpApp: App {
    @UIApplicationDelegateAdaptor(AppLifecycleDiagnostics.self) private var lifecycleDiagnostics
    @State private var services = AppServices.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var playerLaunch = PlayerLaunchGate()
    @State private var spotlightLaunch = SpotlightLaunchGate()

    var body: some Scene {
        WindowGroup {
            ThemedRoot { appContent }
                .environment(services.library)
                .environment(services.player)
                .environment(services.actions)
                .environment(services.mixes)
                .environment(services.search)
                .environment(services.router)
                .environment(services.settings)
                .environment(services.sound)
                .environment(services.lyrics)
                .environment(services.transfer)
                .environment(services.fixTags)
                .environment(services.artwork)
                .environment(services.transitions)
                .environment(services.animatedArtwork)
                .environment(services.lastFM)
                .modifier(AppStatusBarAppearance(settings: services.settings, router: services.router))
                .onOpenURL { url in
                    if let request = PlayerLaunchRequest(url: url) {
                        logLifecycle("onOpenURL scheme=\(url.scheme ?? "nil") accepted=true")
                        playerLaunch.request(request)
                        openRequestedPlayer()
                    } else if url.isFileURL {
                        logLifecycle("onOpenURL file=\(url.lastPathComponent)")
                        spotlightLaunch.request(.openFile(url))
                        performPendingSpotlightAction()
                    } else {
                        logLifecycle("onOpenURL scheme=\(url.scheme ?? "nil") accepted=false")
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: PlayerLaunchSignal.notification)) { _ in
                    if PlayerLaunchSignal.consume() {
                        playerLaunch.request()
                        openRequestedPlayer()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: HomeScreenQuickActionManager.didRequestNotification)) { _ in
                    performPendingQuickAction()
                }
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    guard let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                          let target = SpotlightTarget(identifier: identifier) else { return }
                    logLifecycle("onContinueUserActivity type=spotlight id=\(identifier)")
                    spotlightLaunch.request(.target(target))
                    performPendingSpotlightAction()
                }
                .onContinueUserActivity("com.amp.nowplaying") { _ in
                    logLifecycle("onContinueUserActivity type=com.amp.nowplaying")
                    playerLaunch.request()
                    openRequestedPlayer()
                }
                .onContinueUserActivity("com.erhu.nowplaying") { _ in
                    playerLaunch.request()
                    openRequestedPlayer()
                }
                .userActivity("com.amp.nowplaying", isActive: services.player.state.currentSong != nil) { activity in
                    activity.title = services.player.state.currentSong?.title
                    activity.userInfo = services.player.state.currentSong.map { ["songID": $0.id] }
                    activity.targetContentIdentifier = services.player.state.currentSong.map { "amp.track.\($0.id)" }
                }
                .onChange(of: services.settings.language) { _, _ in
                    HomeScreenQuickActionManager.shared.refreshShortcutItems()
                }
                .onChange(of: services.player.restoreFinished, initial: true) { _, ready in
                    if ready {
                        openRequestedPlayer()
                        performPendingQuickAction()
                        performPendingSpotlightAction()
                        services.player.refreshSystemPlayback()
                    }
                }
                .onChange(of: scenePhase, initial: true) { previous, phase in
                    logLifecycle(previous == phase ? "scenePhase initial=\(phase)" : "scenePhase \(previous) -> \(phase)")
                    if phase == .active {
                        HomeScreenQuickActionManager.shared.refreshShortcutItems()
                        Task { await services.lastFM.flushPendingScrobbles() }
                        if PlayerLaunchSignal.consume() { playerLaunch.request() }
                        openRequestedPlayer()
                        performPendingQuickAction()
                        performPendingSpotlightAction()
                        services.player.refreshSystemPlayback()
                    } else if phase == .background {
                        HomeScreenQuickActionManager.shared.refreshShortcutItems()
                    }
                }
        }
    }

    private func performPendingQuickAction() {
        guard services.databaseOpenError == nil else { return }
        guard let action = HomeScreenQuickActionManager.shared.consumePending(restored: services.player.restoreFinished) else { return }
        logLifecycle("performPendingQuickAction action=\(action.rawValue)")
        switch action {
        case .shuffleAll:
            let songs = services.library.songs
            if !songs.isEmpty {
                services.player.setShuffleModeEnabled(true)
                services.player.playSongs(songs.shuffled(), startIndex: 0)
                services.router.openPlayer()
            } else {
                services.router.activate(.library)
            }
        case .search:
            services.router.activate(.search)
        case .favorites:
            services.router.activate(.library)
            services.router.open(.category(.favorites))
        case .wifiTransfer:
            services.router.open(.wifiTransfer)
        }
    }

    private func performPendingSpotlightAction() {
        guard services.databaseOpenError == nil else { return }
        guard let action = spotlightLaunch.take(restored: services.player.restoreFinished) else { return }
        switch action {
        case .target(let target):
            switch target {
            case .song(let id):
                if let song = services.library.songs.first(where: { $0.id == id })
                    ?? (try? services.database.allSongs())?.first(where: { $0.id == id }) {
                    playSpotlightSong(song)
                }
            case .album(let id):
                guard services.library.album(id) != nil else { return }
                services.router.activate(.library)
                services.router.open(.album(id))
            case .artist(let id):
                guard services.library.artist(id) != nil else { return }
                services.router.activate(.library)
                services.router.open(.artist(id))
            }
        case .openFile(let url):
            if let relPath = LibraryPaths.relativePath(of: url),
               let existing = services.library.songs.first(where: { $0.path == relPath }) {
                playSpotlightSong(existing)
                return
            }
            let database = services.database
            let library = services.library
            Task {
                let resolvedPath: String? = await Task.detached(priority: .userInitiated) {
                    let accessing = url.startAccessingSecurityScopedResource()
                    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                    let targetRelPath: String
                    if let existingRel = LibraryPaths.relativePath(of: url) {
                        targetRelPath = existingRel
                    } else {
                        let folder = LibraryPaths.musicFolder
                        let destination = uniqueDestination(for: url.lastPathComponent, in: folder)
                        let staging = folder.appendingPathComponent(".amp-import-\(UUID().uuidString)")
                        defer { try? FileManager.default.removeItem(at: staging) }
                        do {
                            try FileManager.default.copyItem(at: url, to: staging)
                            try FileManager.default.moveItem(at: staging, to: destination)
                        } catch {
                            return nil
                        }
                        targetRelPath = LibraryPaths.relativePath(of: destination) ?? destination.lastPathComponent
                    }
                    _ = try? LibraryScanner(database: database).scan()
                    return targetRelPath
                }.value
                guard let resolvedPath else { return }
                library.reload()
                if let song = library.songs.first(where: { $0.path == resolvedPath })
                    ?? (try? database.allSongs())?.first(where: { $0.path == resolvedPath }) {
                    playSpotlightSong(song)
                }
            }
        }
    }

    private func playSpotlightSong(_ song: Song) {
        if services.player.currentSongID != song.id {
            if services.settings.continuousPlayback {
                let resolved = ContinuousPlayback.queue(startingAt: song, allSongs: services.library.songs, facts: services.library.browseFacts)
                services.actions.play(resolved.songs, startIndex: resolved.startIndex, origin: nil, source: .library)
            } else {
                services.actions.play([song], startIndex: 0)
            }
        } else if !services.player.state.isPlaying {
            services.player.play()
        }
        services.router.openPlayer()
    }

    private func openRequestedPlayer() {
        guard services.databaseOpenError == nil else { return }
        guard let request = playerLaunch.take(restored: services.player.restoreFinished) else { return }
        logLifecycle("openRequestedPlayer consumed command=\(request.command?.rawValue ?? "none")")
        switch request.command {
        case .toggle: services.player.togglePlayPause()
        case .play: services.player.play()
        case .pause: services.player.pause()
        case .next: services.player.skipNext()
        case .previous: services.player.skipPrevious()
        case nil: break
        }
        if services.player.state.currentSong != nil { services.router.openPlayer() }
        logLifecycle("openRequestedPlayer completed")
    }

    private func logLifecycle(_ event: String) {
        LifecycleLog.record("\(event) restored=\(services.player.restoreFinished) songLoaded=\(services.player.state.currentSong != nil) playing=\(services.player.state.isPlaying) nowPlayingVisible=\(services.router.showsNowPlaying)")
    }

    @ViewBuilder private var appContent: some View {
        if let error = services.databaseOpenError {
            LibraryRecoveryView(error: error) {
                services = try AppServices.retryDatabase()
            }
        } else {
        #if DEBUG
        if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--amp-interaction-probe=") }),
           let page = argument.split(separator: "=").last {
            InteractionProbeView(page: String(page))
        } else { RootView() }
        #else
        RootView()
        #endif
        }
    }

}

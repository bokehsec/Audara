import Foundation

enum WatchRoute: Hashable {
    case watchMenu
    case continueListening
    case localOnDeck
    case watchAudiobooks
    case manageDownloads
    case iPhoneLibrary
    case phoneMenu
    case phoneContinueListening
    case phoneOnDeck
    case phonePlaylists
    case phonePlaylistDetail(id: UUID)
    case localPlaylists
    case localPlaylistDetail(id: UUID)
    case syncQueue
    case diagnostics
    case player
}

@MainActor
final class WatchRouter: ObservableObject {
    @Published var path: [WatchRoute] = []
    private var playerReturnPath: [WatchRoute]?

    var isShowingPlayer: Bool {
        path.last == .player
    }

    func push(_ route: WatchRoute) {
        path.append(route)
    }

    func pop() {
        guard !path.isEmpty else { return }
        path.removeLast()
        if path.last != .player {
            playerReturnPath = nil
        }
    }

    func popToRoot() {
        guard !path.isEmpty else { return }
        path.removeAll()
        playerReturnPath = nil
    }

    func replacePath(with path: [WatchRoute]) {
        self.path = path
        playerReturnPath = nil
    }

    func showLocalLibrary() {
        replacePath(with: [.watchMenu])
    }

    func showPlayer() {
        if isShowingPlayer {
            return
        }
        playerReturnPath = path
        path.append(.player)
    }

    func dismissPlayerAfterCompletion() {
        guard isShowingPlayer else { return }
        path = playerReturnPath ?? Array(path.dropLast())
        playerReturnPath = nil
    }

    func showDiagnostics() {
        if path.last == .diagnostics {
            return
        }
        path.append(.diagnostics)
    }
}

import SwiftUI
import CoreData

struct PodcastPreviewView: View {
    private let source: PodcastDetailSource
    @ObservedObject private var podcastViewModel: PodcastViewModel
    private let playerViewModel: PlayerViewModel
    private var presentationViewModel: PlayerPresentationViewModel
    private var playlistTarget: Playlist?

    init(
        podcast: DiscoveredPodcast,
        podcastViewModel: PodcastViewModel,
        playerViewModel: PlayerViewModel,
        presentationViewModel: PlayerPresentationViewModel,
        playlistTarget: Playlist? = nil
    ) {
        self.source = .discovered(podcast)
        self.podcastViewModel = podcastViewModel
        self.playerViewModel = playerViewModel
        self.presentationViewModel = presentationViewModel
        self.playlistTarget = playlistTarget
    }

    init(
        podcast: Podcast,
        podcastViewModel: PodcastViewModel,
        playerViewModel: PlayerViewModel,
        presentationViewModel: PlayerPresentationViewModel,
        playlistTarget: Playlist? = nil
    ) {
        self.source = .subscribed(podcast)
        self.podcastViewModel = podcastViewModel
        self.playerViewModel = playerViewModel
        self.presentationViewModel = presentationViewModel
        self.playlistTarget = playlistTarget
    }

    var body: some View {
        PodcastDetailView(
            source: source,
            podcastViewModel: podcastViewModel,
            playerViewModel: playerViewModel,
            presentationViewModel: presentationViewModel,
            playlistTarget: playlistTarget
        )
    }
}

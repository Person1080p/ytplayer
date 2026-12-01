#if os(iOS)
import CarPlay
import UIKit
import YTPCore

/// `CPNowPlayingTemplate.shared` with shuffle-upcoming, repeat (off → all → one), like (heart) and "Start radio"
/// buttons; Up Next opens the queue. Transport (play/pause/next/previous/scrub) comes from MPRemoteCommandCenter.
@MainActor
final class CarPlayNowPlaying: NSObject, CPNowPlayingTemplateObserver {
    let player: PlayerEngine
    var onUpNext: (() -> Void)?
    private var lastLiked: Bool?
    private var lastRepeat: RepeatMode?

    init(player: PlayerEngine) {
        self.player = player
        super.init()
    }

    var template: CPNowPlayingTemplate { CPNowPlayingTemplate.shared }

    func attach() {
        let t = template
        t.add(self)
        t.isUpNextButtonEnabled = true
        t.upNextTitle = "Queue"
        t.isAlbumArtistButtonEnabled = false
        refresh(force: true)
    }

    func detach() { template.remove(self) }

    /// Rebuilds the buttons when the like or repeat state changed.
    func refresh(force: Bool = false) {
        let liked = player.currentLiked
        let mode = player.queue.repeatMode
        guard force || liked != lastLiked || mode != lastRepeat else { return }
        lastLiked = liked
        lastRepeat = mode
        let shuffle = CPNowPlayingShuffleButton { [weak self] _ in
            MainActor.assumeIsolated { self?.player.shuffleUpcoming() }
        }
        let repeatButton = CPNowPlayingRepeatButton { [weak self] _ in
            MainActor.assumeIsolated { self?.player.cycleRepeat() }
        }
        let heartImage = UIImage(systemName: liked ? "heart.fill" : "heart") ?? UIImage()
        let heart = CPNowPlayingImageButton(image: heartImage) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.player.setLiked(!self.player.currentLiked)
            }
        }
        let radioImage = UIImage(systemName: "dot.radiowaves.left.and.right") ?? UIImage()
        let radio = CPNowPlayingImageButton(image: radioImage) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let track = self.player.queue.current?.track else { return }
                Task { await self.player.playRadio(from: track) }
            }
        }
        template.updateNowPlayingButtons([shuffle, repeatButton, heart, radio])
    }

    nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        MainActor.assumeIsolated { onUpNext?() }
    }

    nonisolated func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {}
}
#endif

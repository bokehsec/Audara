//
//  AdSkipBadge.swift
//  Audara
//
//  The small ad-skip mark in the corner of an episode's artwork (and of a show's artwork when
//  its Skip Ads switch is on). State comes from `PinePodsAdSkipCoordinator.badgeState`.
//

import SwiftUI

/// What the badge shows.
enum AdSkipBadgeState: Equatable {
    /// No badge: not eligible, not downloaded, publisher copy, or no account.
    case none
    /// Eligible and waiting for the server's copy or its marks.
    case checking
    /// Ads were found and will be skipped.
    case ready
    /// The server's copy was analysed and has no ads.
    case noAds

    var symbolName: String? {
        switch self {
        case .none: return nil
        case .checking: return "forward.end.circle"
        case .ready: return "forward.end.circle.fill"
        case .noAds: return "checkmark.circle"
        }
    }

    var accessibilityLabel: String? {
        switch self {
        case .none: return nil
        case .checking: return "Checking for ads"
        case .ready: return "Ads will be skipped"
        case .noAds: return "No ads found"
        }
    }
}

/// The mark itself: a symbol on a small dark circle, readable on any artwork.
struct AdSkipBadgeMark: View {
    let state: AdSkipBadgeState
    var size: CGFloat = 18
    @Environment(\.appAccent) private var appAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        if let symbol = state.symbolName {
            Image(systemName: symbol)
                .font(.system(size: size * 0.78, weight: .semibold))
                .foregroundStyle(state == .checking ? Color.white.opacity(0.85) : appAccent)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.black.opacity(0.62)))
                .overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: 0.5))
                .opacity(state == .checking && pulsing ? 0.45 : 1)
                .animation(
                    state == .checking && !reduceMotion
                        ? .easeInOut(duration: 1.0).repeatForever(autoreverses: true) : .default,
                    value: pulsing
                )
                .onAppear { pulsing = state == .checking && !reduceMotion }
                .onChange(of: state) { _, new in pulsing = new == .checking && !reduceMotion }
                .accessibilityElement()
                .accessibilityLabel(state.accessibilityLabel ?? "")
        }
    }
}

private struct AdSkipBadgeModifier: ViewModifier {
    let episodeID: UUID?
    let size: CGFloat
    let padding: CGFloat
    @ObservedObject private var coordinator = PinePodsAdSkipCoordinator.shared

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottomTrailing) {
            if let episodeID {
                let state = coordinator.badgeState(forEpisodeID: episodeID)
                if state != .none {
                    AdSkipBadgeMark(state: state, size: size).padding(padding)
                }
            }
        }
    }
}

private struct AdSkipShowBadgeModifier: ViewModifier {
    let podcast: Podcast?
    let size: CGFloat
    @ObservedObject private var coordinator = PinePodsAdSkipCoordinator.shared

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottomTrailing) {
            if let podcast, coordinator.isEnabled(for: podcast) {
                AdSkipBadgeMark(state: .ready, size: size).padding(2)
                    .accessibilityLabel("Skips ads")
            }
        }
    }
}

extension View {
    /// Ad-skip state mark in the artwork's corner. Pass nil for items that are not episodes.
    func adSkipBadge(episodeID: UUID?, size: CGFloat = 17, padding: CGFloat = 2) -> some View {
        modifier(AdSkipBadgeModifier(episodeID: episodeID, size: size, padding: padding))
    }

    /// A single mark on a show's artwork when its Skip Ads switch is on.
    func adSkipShowBadge(for podcast: Podcast?, size: CGFloat = 16) -> some View {
        modifier(AdSkipShowBadgeModifier(podcast: podcast, size: size))
    }
}

/// The badge on the full-screen player's artwork (larger than on rows).
struct AdSkipPlayerBadge: View {
    let episodeID: UUID?
    var size: CGFloat = 28
    @ObservedObject private var coordinator = PinePodsAdSkipCoordinator.shared

    var body: some View {
        if let episodeID {
            let state = coordinator.badgeState(forEpisodeID: episodeID)
            if state != .none { AdSkipBadgeMark(state: state, size: size) }
        }
    }
}

//
//  PodcastEmptyStateView.swift
//  Audara
//
//  Created on 2025-12-30.
//  TASK-305: Podcast Empty State View
//
//  Empty state view for podcast list
//

import SwiftUI

struct PodcastEmptyStateView: View {
    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass
    let onAddPodcast: () -> Void
    let onImportOPML: (() -> Void)?

    var body: some View {
        VStack(spacing: MartianTheme.Layout.sectionGap(for: screenClass)) {
            EmptyStateHeading(
                title: "No podcasts yet",
                subtitle: "Subscribe via RSS to get new episodes."
            )

            VStack(spacing: MartianTheme.Layout.sectionInnerGap(for: screenClass)) {
                EmptyStateChoiceCard(
                    icon: "antenna.radiowaves.left.and.right",
                    title: "Add Feed",
                    subtitle: "Subscribe with an RSS URL",
                    accent: appAccent,
                    action: onAddPodcast
                )
                .accessibilityLabel("Add podcast feed")
                .accessibilityHint("Opens sheet to add a podcast via RSS URL")

                if let onImportOPML {
                    EmptyStateChoiceCard(
                        icon: "doc.text.fill",
                        title: "Import OPML",
                        subtitle: "Bring over your existing subscriptions",
                        accent: appAccent,
                        action: onImportOPML
                    )
                    .accessibilityLabel("Import OPML file")
                    .accessibilityHint("Opens the OPML file picker to import subscriptions")
                }
            }
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
    }
}

// MARK: - Preview

#Preview {
    ZStack {
        MartianTheme.backgroundGradient
            .ignoresSafeArea()

        PodcastEmptyStateView(onAddPodcast: {
            #if DEBUG
            print("Add Feed tapped")
            #endif
        }, onImportOPML: {
            #if DEBUG
            print("Import OPML tapped")
            #endif
        })
    }
}

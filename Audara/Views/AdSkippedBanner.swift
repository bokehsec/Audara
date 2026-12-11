//
//  AdSkippedBanner.swift
//  Audara
//
//  "Ad skipped · Undo" shown briefly in the full-screen player after PinePods ad skipping
//  jumps over an ad (PP-2).
//

import SwiftUI

/// Reads only the skip event, so the player body does not re-render for it.
struct AdSkippedBannerHost: View {
    var playerViewModel: PlayerViewModel

    var body: some View {
        Group {
            if playerViewModel.adSkipEvent != nil {
                AdSkippedBanner(onUndo: { playerViewModel.undoAdSkip() })
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: playerViewModel.adSkipEvent?.id)
    }
}

struct AdSkippedBanner: View {
    var onUndo: () -> Void

    @Environment(\.appAccent) private var appAccent

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "forward.end.fill")
                .foregroundColor(MartianTheme.textSecondary)
                .accessibilityHidden(true)
            Text("Ad skipped")
                .font(MartianTheme.Typography.rowSubtitle)
                .foregroundColor(MartianTheme.textPrimary)
            Spacer(minLength: 8)
            Button("Undo", action: onUndo)
                .font(MartianTheme.Typography.rowSubtitle.weight(.semibold))
                .foregroundColor(appAccent)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityHint("Goes back to the start of the ad and plays it")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .background(Capsule().fill(MartianTheme.surface).shadow(color: .black.opacity(0.18), radius: 8, y: 3))
        .padding(.horizontal, 24)
        // The system announces the skip itself; the banner is announced only if focused.
        .accessibilityElement(children: .contain)
    }
}

//
//  ImportProgressOverlay.swift
//  Audara
//

import SwiftUI

struct ImportProgressOverlay: View {
    @ObservedObject var viewModel: LibraryViewModel
    @Environment(\.appAccent) private var appAccent

    var body: some View {
        VStack(spacing: 0) {
            // Progress content with enhanced overlay styling
            VStack(spacing: 15) {
                if viewModel.importState.batchTotal > 1 {
                    // Batch import: Show file-level progress
                    VStack(spacing: 8) {
                        Text("Importing Audiobooks")
                            .font(.headline)
                            .foregroundColor(MartianTheme.textPrimary)

                        Text("\(viewModel.importState.batchCurrent) of \(viewModel.importState.batchTotal)")
                            .font(.caption)
                            .foregroundColor(MartianTheme.textSecondary)

                        ProgressView(value: viewModel.importState.overallProgress)
                            .progressViewStyle(LinearProgressViewStyle())
                    }
                } else {
                    // Single import: Show step-level progress
                    VStack(spacing: 8) {
                        Text("Importing Audiobook")
                            .font(.headline)
                            .foregroundColor(MartianTheme.textPrimary)

                        ProgressView(value: viewModel.importState.stepProgress)
                            .progressViewStyle(LinearProgressViewStyle())
                    }
                }

                // Enhanced step-by-step information
                VStack(spacing: 6) {
                    if !viewModel.importState.currentStep.isEmpty {
                        HStack {
                            Image(systemName: "gear")
                                .foregroundColor(appAccent)
                                .font(.caption)
                            Text(viewModel.importState.currentStep)
                                .font(.caption2)
                                .foregroundColor(MartianTheme.textPrimary)
                            Spacer()
                            if viewModel.importState.totalSteps > 0 {
                                Text("Step \(viewModel.importState.currentStepIndex)/\(viewModel.importState.totalSteps)")
                                    .font(.caption2)
                                    .foregroundColor(MartianTheme.textSecondary)
                                    .monospacedDigit()
                            }
                        }
                    }

                    // Legacy status message fallback
                    if !viewModel.importState.statusMessage.isEmpty && viewModel.importState.currentStep.isEmpty {
                        Text(viewModel.importState.statusMessage)
                            .font(.caption2)
                            .foregroundColor(MartianTheme.textSecondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                }
            }
            .padding(16)
            .background(
                // Dynamic background with blur effect
                MartianTheme.surface.opacity(0.95)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(appAccent.opacity(0.35), lineWidth: 1)
                    )
            )
            .shadow(color: Color.black.opacity(0.25), radius: 10, x: 0, y: 6)
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
    }
}

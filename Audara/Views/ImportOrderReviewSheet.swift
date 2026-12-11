//
//  ImportOrderReviewSheet.swift
//  Audara
//
//  Shown before importing when part-order detection is uncertain. Lets the user
//  see the detected order for each multi-part audiobook and confirm or cancel.
//

import SwiftUI

struct ImportOrderReviewSheet: View {

    @Environment(\.appAccent) private var appAccent
    @Environment(\.dismiss) private var dismiss

    let review: ImportReviewPlan
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                MartianTheme.backgroundGradient
                    .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: MartianTheme.Layout.sectionGap) {
                        header

                        ForEach(Array(review.reviewableSummaries.enumerated()), id: \.offset) { _, summary in
                            bookCard(for: summary)
                        }

                        if review.confidentCount > 0 {
                            Text("\(review.confidentCount) other audiobook\(review.confidentCount == 1 ? "" : "s") will import automatically.")
                                .font(.footnote)
                                .foregroundColor(MartianTheme.textSecondary)
                        }
                    }
                    .padding(.horizontal, MartianTheme.Layout.containerHorizontal)
                    .padding(.top, MartianTheme.Layout.topInset)
                    .padding(.bottom, 24)
                }
            }
            .navigationTitle("Review Order")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        onCancel()
                        dismiss()
                    }
                    .foregroundColor(appAccent)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Import") {
                        onConfirm()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .foregroundColor(appAccent)
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Check the part order")
                .font(.title3.weight(.bold))
                .foregroundColor(MartianTheme.textPrimary)
            Text("We detected some multi-part audiobooks but couldn't be sure about the order. Confirm they look right before importing.")
                .font(.subheadline)
                .foregroundColor(MartianTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func bookCard(for summary: AudiobookImportService.ImportJobSummary) -> some View {
        VStack(alignment: .leading, spacing: MartianTheme.Layout.sectionInnerGap) {
            // Title + part count
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.title.isEmpty ? "Untitled" : summary.title)
                    .font(.headline)
                    .foregroundColor(MartianTheme.textPrimary)
                Text("\(summary.fileCount) part\(summary.fileCount == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundColor(MartianTheme.textSecondary)
            }

            warningBanner(for: summary.confidence)

            // Ordered part list
            VStack(spacing: MartianTheme.Layout.listCardGap) {
                ForEach(Array(summary.filenames.enumerated()), id: \.offset) { index, filename in
                    partRow(index: index, filename: filename, summary: summary)
                }
            }
        }
        .padding(MartianTheme.Layout.rowContentPadding)
        .background(
            RoundedRectangle(cornerRadius: MartianTheme.Layout.rowCornerRadius, style: .continuous)
                .fill(MartianTheme.Fill.card)
        )
    }

    @ViewBuilder
    private func warningBanner(for confidence: AudiobookImportService.ImportConfidence) -> some View {
        if let message = warningMessage(for: confidence) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(MartianTheme.statusWarning)
                    .font(.caption)
                Text(message)
                    .font(.caption)
                    .foregroundColor(MartianTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(MartianTheme.statusWarning.opacity(0.12))
            )
        }
    }

    private func partRow(
        index: Int,
        filename: String,
        summary: AudiobookImportService.ImportJobSummary
    ) -> some View {
        let issue = summary.partIssues.first { $0.filename == filename }
        return HStack(spacing: MartianTheme.Layout.listRowHStackSpacing) {
            Text("\(index + 1)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundColor(MartianTheme.textSecondary)
                .frame(minWidth: 22, alignment: .trailing)

            Text(filename)
                .font(.subheadline)
                .foregroundColor(MartianTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 0)

            if let issue {
                Image(systemName: iconName(for: issue.kind))
                    .font(.caption)
                    .foregroundColor(MartianTheme.statusWarning)
                    .accessibilityLabel(accessibilityLabel(for: issue.kind))
            }
        }
        .padding(.vertical, 6)
    }

    // MARK: - Copy helpers

    private func warningMessage(for confidence: AudiobookImportService.ImportConfidence) -> String? {
        switch confidence {
        case .confident:
            return nil
        case .gapInNumbering(let missing):
            let list = missing.map(String.init).joined(separator: ", ")
            if missing.count == 1 {
                return "Part \(list) appears to be missing. The book will still import without it."
            }
            return "Parts \(list) appear to be missing. The book will still import without them."
        case .wouldSplitIntoSingles:
            return "Two or more files share the same number, so the order is unclear. Import as one audiobook, or Cancel to rename the files first."
        case .mixedNumberPattern:
            return "These files use different numbering styles, so the order is a best guess. Please check it looks right."
        }
    }

    private func iconName(for kind: AudiobookImportService.PartIssue.Kind) -> String {
        switch kind {
        case .missingBefore: return "arrow.up.to.line.compact"
        case .duplicateNumber: return "exclamationmark.2"
        }
    }

    private func accessibilityLabel(for kind: AudiobookImportService.PartIssue.Kind) -> String {
        switch kind {
        case .missingBefore: return "A part appears to be missing before this file"
        case .duplicateNumber: return "This file shares its number with another"
        }
    }
}

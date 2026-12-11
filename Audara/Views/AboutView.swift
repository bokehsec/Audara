//
//  AboutView.swift
//  Audara
//
//  App information, legal links, and license attribution
//

import SwiftUI

struct AboutView: View {
    @Environment(\.appAccent) private var appAccent

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "Version \(version) (\(build))"
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: 8) {
                    Text("Audara")
                        .font(MartianTheme.Typography.pageTitle)
                        .foregroundColor(MartianTheme.textPrimary)

                    Text(appVersion)
                        .font(MartianTheme.Typography.rowMeta)
                        .foregroundColor(MartianTheme.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .martianListRow()
            }

            Section(header: Text("Links").foregroundColor(MartianTheme.textSecondary)) {
                Link(destination: URL(string: "https://audara.app/privacy")!) {
                    aboutLinkRow(title: "Privacy Policy", systemImage: "hand.raised")
                }
                .martianListRow()

                Link(destination: URL(string: "https://audara.app/terms")!) {
                    aboutLinkRow(title: "Terms of Service", systemImage: "doc.text")
                }
                .martianListRow()

                Link(destination: URL(string: "https://audara.app/support")!) {
                    aboutLinkRow(title: "Support", systemImage: "questionmark.circle")
                }
                .martianListRow()
            }

            Section(header: Text("Licenses").foregroundColor(MartianTheme.textSecondary)) {
                NavigationLink(destination: FeedKitLicenseView()) {
                    aboutLinkRow(title: "FeedKit", systemImage: "chevron.left.slash.chevron.right")
                }
                .martianListRow()
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
    }

    private func aboutLinkRow(title: String, systemImage: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundColor(appAccent)
                .frame(width: 24)

            Text(title)
                .foregroundColor(MartianTheme.textPrimary)

            Spacer()

            Image(systemName: "arrow.up.right.square")
                .font(.caption)
                .foregroundColor(MartianTheme.textSecondary)
        }
    }
}

private struct FeedKitLicenseView: View {
    private let licenseText = """
    Copyright (c) 2016 Kevin Yuan

    Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
    """

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MartianTheme.Layout.listCardGap) {
                Text("FeedKit")
                    .font(MartianTheme.Typography.sectionTitle)
                    .foregroundColor(MartianTheme.textPrimary)

                Text("MIT License")
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)

                Text(licenseText)
                    .font(.footnote)
                    .foregroundColor(MartianTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, MartianTheme.Layout.listRowInsetHorizontal)
            .padding(.vertical, MartianTheme.Layout.listRowContentPadding)
        }
        .navigationTitle("FeedKit")
        .navigationBarTitleDisplayMode(.inline)
    }
}

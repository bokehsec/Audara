//
//  StorytellerSettingsView.swift
//  Audara
//
//  ST-06: connect to (or sign out of) a Storyteller server.
//

import SwiftUI

struct StorytellerSettingsView: View {
    @StateObject private var viewModel = StorytellerSettingsViewModel()
    @Environment(\.appAccent) private var appAccent
    @FocusState private var focusedField: Field?
    @State private var confirmingSignOut = false

    private enum Field { case server, username, password }

    var body: some View {
        List {
            if let account = viewModel.account {
                connectedSection(account)
                syncSection
            } else {
                formSection
            }
            if let message = viewModel.errorMessage {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(MartianTheme.Typography.rowSubtitle)
                        .foregroundColor(MartianTheme.statusWarning)
                        .martianListRow()
                }
            }
        }
        .navigationTitle("Storyteller")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
        .confirmationDialog("Sign out of Storyteller?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { viewModel.signOut() }
        } message: {
            Text("Books you've already downloaded stay in your library. Listening progress stops syncing until you sign in again.")
        }
    }

    private var formSection: some View {
        Section(
            header: Text("Server").foregroundColor(MartianTheme.textSecondary),
            footer: Text("Audara keeps your password on this device only, so it can sign you back in when your Storyteller session expires.")
                .foregroundColor(MartianTheme.textSecondary)
        ) {
            TextField("Server address", text: $viewModel.serverAddress, prompt: Text("192.168.1.50:8001"))
                .textContentType(.URL)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .foregroundColor(MartianTheme.textPrimary)
                .focused($focusedField, equals: .server)
                .submitLabel(.next)
                .onSubmit { focusedField = .username }
                .martianListRow()

            TextField("Username or email", text: $viewModel.username)
                .textContentType(.username)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .foregroundColor(MartianTheme.textPrimary)
                .focused($focusedField, equals: .username)
                .submitLabel(.next)
                .onSubmit { focusedField = .password }
                .martianListRow()

            SecureField("Password", text: $viewModel.password)
                .textContentType(.password)
                .foregroundColor(MartianTheme.textPrimary)
                .focused($focusedField, equals: .password)
                .submitLabel(.go)
                .onSubmit { Task { await viewModel.connect() } }
                .martianListRow()

            Button {
                focusedField = nil
                Task { await viewModel.connect() }
            } label: {
                HStack {
                    if viewModel.isBusy {
                        ProgressView().controlSize(.small)
                        Text("Connecting…")
                    } else {
                        Text("Connect")
                    }
                    Spacer()
                }
                .foregroundColor(viewModel.canConnect ? appAccent : MartianTheme.textSecondary)
            }
            .disabled(!viewModel.canConnect)
            .martianListRow()
        }
    }

    private var syncSection: some View {
        Section(header: Text("Listening Progress").foregroundColor(MartianTheme.textSecondary),
                footer: Text("Progress from your iPhone and Apple Watch is sent when your phone can reach the server.")
                    .foregroundColor(MartianTheme.textSecondary)) {
            LabeledContent("Status", value: viewModel.syncStatusText)
                .foregroundColor(MartianTheme.textPrimary)
                .martianListRow()
            Button {
                Task { await viewModel.syncNow() }
            } label: {
                HStack {
                    if viewModel.isSyncing { ProgressView().controlSize(.small) }
                    Text(viewModel.isSyncing ? "Syncing…" : "Sync Now")
                    Spacer()
                }
                .foregroundColor(appAccent)
            }
            .disabled(viewModel.isSyncing)
            .martianListRow()
        }
        .task { viewModel.refreshSyncStatus() }
    }

    private func connectedSection(_ account: StorytellerAccount) -> some View {
        Section(
            header: Text("Connected").foregroundColor(MartianTheme.textSecondary),
            footer: Text("Add books from the + button on the Audiobooks page. Audara marks each added book as Reading in Storyteller.")
                .foregroundColor(MartianTheme.textSecondary)
        ) {
            LabeledContent("Server", value: account.serverURL)
                .foregroundColor(MartianTheme.textPrimary)
                .martianListRow()
            LabeledContent("Account", value: account.username)
                .foregroundColor(MartianTheme.textPrimary)
                .martianListRow()
            if let version = account.serverVersion {
                LabeledContent("Version", value: version)
                    .foregroundColor(MartianTheme.textPrimary)
                    .martianListRow()
            }
            Button("Sign Out", role: .destructive) { confirmingSignOut = true }
                .martianListRow()
        }
    }
}

// MARK: - Continue-from-Storyteller banner

struct StorytellerOfferBanner: View {
    let offer: StorytellerRemoteOffer
    let onContinue: () -> Void
    let onDismiss: () -> Void
    @Environment(\.appAccent) private var appAccent

    private var timeText: String {
        let total = Int(offer.localSeconds)
        let text = String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        return offer.isApproximate ? "about \(text)" : text
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "books.vertical.fill")
                .foregroundColor(appAccent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Newer spot in Storyteller")
                    .font(MartianTheme.Typography.rowTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                Text("\(offer.bookTitle) · \(timeText)")
                    .font(MartianTheme.Typography.rowSubtitle)
                    .foregroundColor(MartianTheme.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("Continue", action: onContinue)
                .buttonStyle(.martianPrimary)
                .tint(appAccent)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .foregroundColor(MartianTheme.textSecondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Keep Audara's position")
        }
        .padding(14)
        .background(MartianTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
        .accessibilityElement(children: .contain)
    }
}

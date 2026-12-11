import SwiftUI

/// Opt-in upload of the iPhone's and Apple Watch's diagnostic logs to a log collector the person
/// runs. See `RemoteLogs`.
struct RemoteLogSettingsSection: View {
    @State private var enabled = false
    @State private var address = ""
    @State private var phoneStatus = RemoteLogStatus()
    @State private var watchStatus = RemoteLogStatus()
    @State private var loaded = false
    @State private var sending = false
    @State private var confirmDiscard = false

    private var candidate: RemoteLogConfiguration {
        RemoteLogConfiguration(enabled: enabled, serverAddress: address)
    }

    private var addressIsValid: Bool { candidate.endpoint != nil }

    var body: some View {
        Section {
            Toggle("Send Logs to My Server", isOn: $enabled)
                .disabled(!addressIsValid && !enabled)
                .onChange(of: enabled) { _, _ in apply() }
                .martianListRow()

            TextField("Server address (e.g. 192.168.1.50:8765)", text: $address)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit { apply() }
                .foregroundColor(MartianTheme.textPrimary)
                .martianListRow()

            if !address.isEmpty && !addressIsValid {
                Label("Enter a host and port, like 192.168.1.50:8765", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .martianListRow()
            }

            if enabled {
                if !DiagnosticLogStore.shared.isCaptureEnabled {
                    Label("Capture Log is off, so there is nothing to send.", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .martianListRow()
                }
                statusRow(label: "iPhone Waiting to Send", value: "\(phoneStatus.pendingLines) lines")
                statusRow(label: "Watch Waiting to Send", value: "\(watchStatus.pendingLines) lines")
                if let sent = lastSuccess {
                    HStack {
                        Text("Last Sent")
                            .foregroundColor(MartianTheme.textPrimary)
                        Spacer()
                        Text(sent, style: .relative)
                            .foregroundColor(MartianTheme.textSecondary)
                    }
                    .martianListRow()
                }
                ForEach(errors, id: \.self) { error in
                    Label(error, systemImage: "wifi.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .martianListRow()
                }
                if droppedLines > 0 {
                    Text("\(droppedLines) lines were dropped (server unreachable for too long, or rejected).")
                        .font(.footnote)
                        .foregroundColor(MartianTheme.textSecondary)
                        .martianListRow()
                }
                Button(sending ? "Sending…" : "Send Now") { sendNow() }
                    .disabled(sending)
                    .martianListRow()
                Button("Discard Unsent Logs", role: .destructive) { confirmDiscard = true }
                    .martianListRow()
            }
        } header: {
            Text("Remote Logging").foregroundColor(MartianTheme.textSecondary)
        } footer: {
            Text(
                "Off by default. When on, this iPhone sends its diagnostic log and the Apple Watch log it receives (podcast, episode and audiobook titles, file names and error messages; passwords, tokens and URL queries are removed) to the server above. Debug lines are not sent. It also sends how long screens, tab switches, starting an episode or book, and artwork take, plus Apple's crash, freeze and launch reports for this app (no titles). Logs wait on this iPhone while the server can't be reached. This setting is never included in backups or exports."
            )
            .foregroundColor(MartianTheme.textSecondary)
        }
        .confirmationDialog("Discard logs that haven't been sent?", isPresented: $confirmDiscard) {
            Button("Discard", role: .destructive) {
                Task {
                    await RemoteLogs.discardPending()
                    await refresh()
                }
            }
        }
        .onDisappear { apply() }
        .task {
            let saved = await RemoteLogs.configuration()
            enabled = saved.enabled
            address = saved.serverAddress
            loaded = true
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(nanoseconds: 5 * 1_000_000_000)
            }
        }
    }

    private var lastSuccess: Date? {
        [phoneStatus.lastSuccess, watchStatus.lastSuccess].compactMap { $0 }.max()
    }

    private var errors: [String] {
        var result: [String] = []
        if let error = phoneStatus.lastError { result.append("iPhone: \(error)") }
        if let error = watchStatus.lastError { result.append("Watch: \(error)") }
        return result
    }

    private var droppedLines: Int { phoneStatus.droppedLines + watchStatus.droppedLines }

    private func statusRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .foregroundColor(MartianTheme.textPrimary)
            Spacer()
            Text(value)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .martianListRow()
    }

    private func apply() {
        guard loaded else { return }
        let configuration = candidate
        Task {
            await RemoteLogs.setConfiguration(configuration)
            await refresh()
        }
    }

    private func sendNow() {
        sending = true
        let configuration = candidate
        Task {
            await RemoteLogs.setConfiguration(configuration)
            let statuses = await RemoteLogs.flushAll(force: true)
            phoneStatus = statuses.phone
            watchStatus = statuses.watch
            sending = false
        }
    }

    private func refresh() async {
        let statuses = await RemoteLogs.status()
        phoneStatus = statuses.phone
        watchStatus = statuses.watch
    }
}

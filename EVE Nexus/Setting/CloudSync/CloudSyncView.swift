import LocalAuthentication
import SwiftUI

func cloudText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "CloudSync", comment: "")
}

struct CloudSyncView: View {
    @ObservedObject private var sync = CloudSyncController.shared
    @AppStorage("CloudSync.account") private var account = ""
    @State private var authenticating = false
    @State private var authenticationFailed = false

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { sync.enabled }, set: sync.setEnabled)) {
                    Label(cloudText("enabled"), systemImage: "icloud")
                }
            } footer: {
                Text(cloudText("scope"))
            }
            Section {
                Toggle(isOn: Binding(get: { sync.tokens }, set: toggleTokens)) {
                    VStack(alignment: .leading) {
                        Text(cloudText("tokens"))
                        Text(cloudText("tokensSubtitle"))
                            .font(.caption)
                            .foregroundColor(.gray)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .disabled(!sync.enabled || authenticating)
                if authenticationFailed {
                    Text(cloudText("authFailed")).foregroundStyle(.red)
                }
            }
            if sync.enabled, !account.isEmpty, sync.issue != "changed" {
                ConflictBackupsSection(account: account)
                    .id(account)
            }
            if sync.enabled {
                Section {
                    LabeledContent(cloudText("status"), value: cloudText(sync.status))
                    Button { sync.schedule(immediate: true) } label: {
                        HStack {
                            Text(cloudText("now"))
                            Spacer()
                            if sync.running {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(sync.running)
                    if let date = sync.lastSync {
                        LabeledContent(cloudText("last")) {
                            Text(date, format: .dateTime.year().month().day().hour().minute())
                        }
                    }
                    if let issue = sync.issue {
                        Text(cloudText(issue)).foregroundStyle(.red)
                    }
                    if let summary = sync.tokenSummary {
                        if summary.restored > 0 || summary.independent > 0 {
                            Text(String(format: cloudText("result"), summary.restored, summary.independent))
                        }
                        if summary.failures > 0 {
                            Text(String(format: cloudText("tokenFailures"), summary.failures)).foregroundStyle(.red)
                        }
                    }
                    ForEach(CloudCollection.allCases) { collection in
                        if case let .failed(message) = sync.results[collection] {
                            Text(message).foregroundStyle(.red)
                        }
                    }
                }
            }
        }
        .navigationTitle(cloudText("title"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func toggleTokens(_ value: Bool) {
        authenticationFailed = false
        guard value else {
            sync.setTokens(false)
            return
        }
        authenticating = true
        Task { @MainActor in
            defer { authenticating = false }
            do {
                let verified = try await LAContext().evaluatePolicy(
                    .deviceOwnerAuthentication, localizedReason: cloudText("verify")
                )
                if verified {
                    sync.setTokens(true)
                }
            } catch {
                authenticationFailed = true
            }
        }
    }
}

private struct ConflictBackupsSection: View {
    let account: String
    @ObservedObject private var sync = CloudSyncController.shared
    @State private var backups = [CloudConflictBackups.Backup]()
    @State private var selection: CloudConflictBackups.Backup?
    @State private var failed = false

    var body: some View {
        Section {
            if !backups.isEmpty {
                NavigationLink(cloudText("backups")) {
                    List {
                        Section {
                            ForEach(backups) { backup in
                                Button {
                                    selection = backup
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: backup.name)
                                        HStack {
                                            Text(cloudText(backup.collection.rawValue))
                                            Text(cloudText(backup.fromCloud ? "cloudVersion" : "localVersion"))
                                            Text(backup.date, format: .dateTime.month().day().hour().minute().second())
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }
                                }
                                .disabled(sync.running)
                            }
                        }
                    }
                    .navigationTitle(cloudText("backups"))
                    .confirmationDialog(
                        cloudText("replace"), isPresented: Binding(
                            get: { selection != nil }, set: {
                                if !$0 {
                                    selection = nil
                                }
                            }
                        ), titleVisibility: .visible, presenting: selection
                    ) { backup in
                        Button(cloudText("restore"), role: .destructive) {
                            guard !sync.running, sync.issue != "changed" else { return }
                            do {
                                try CloudConflictBackups(account: account).restore(backup)
                                if backup.collection == .marketStructures {
                                    MarketStructureManager.shared.loadStructures()
                                }
                                NotificationCenter.default.post(name: backup.collection.didChange, object: nil)
                                reload()
                                sync.schedule(immediate: true)
                            } catch {
                                failed = true
                            }
                        }
                        Button("Common_Cancel", role: .cancel) {}
                    } message: { backup in
                        Text(verbatim: "\(backup.name) · \(cloudText(backup.fromCloud ? "cloudVersion" : "localVersion"))")
                    }
                    .alert(cloudText("restoreFailed"), isPresented: $failed) {
                        Button("Common_Done", role: .cancel) {}
                    }
                }
            }
        }
        .onChange(of: sync.running, initial: true) { _, running in
            if !running {
                reload()
            }
        }
    }

    private func reload() {
        backups = (try? CloudConflictBackups(account: account).list()) ?? []
    }
}

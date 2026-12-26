import Library
import SwiftUI

struct ICloudBackupSettingsView: View {
    @State private var showBackupConfirm = false
    @State private var backupConfirmation: ICloudBackupStore.BackupConfirmation?
    @State private var showRestoreConfirm = false

    @Environment(\.scenePhase) private var scenePhase
    @Environment(ICloudBackupStore.self) private var iCloudBackupStore

    var body: some View {
        @Bindable var iCloudBackup = iCloudBackupStore
        return Form {
            Section {
                Toggle("iCloud Sync", isOn: $iCloudBackup.isEnabled)

                LabeledContent("Status") {
                    let status = iCloudBackup.phase.presentation
                    HStack(spacing: 6) {
                        if iCloudBackup.isSyncing {
                            ProgressView()
                        } else {
                            Image(systemName: status.image)
                        }
                        Text(status.title)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(status.tint)
                }

                if let lastBackup = iCloudBackup.lastBackup {
                    LabeledContent("Last Backup") {
                        Text(lastBackup.createdAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent {
                        Text(lastBackup.profileCount.formatted())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } label: {
                        if iCloudBackup.phase == .conflict {
                            Text("iCloud Profiles")
                        } else {
                            Text("Profiles")
                        }
                    }
                }

                if iCloudBackup.phase == .conflict {
                    LabeledContent("Local Profiles") {
                        Text(iCloudBackup.localProfileCount.formatted())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let lastSyncedAt = iCloudBackup.lastSyncedAt {
                    LabeledContent("Last Sync") {
                        Text(lastSyncedAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let lastError = iCloudBackup.lastError {
                    Text(lastError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Button {
                    Task { await iCloudBackupStore.syncNow() }
                } label: {
                    Label("Sync Now", systemImage: "arrow.triangle.2.circlepath.icloud")
                }
                .disabled(!iCloudBackup.isEnabled || iCloudBackup.isSyncing)

                Button {
                    Task { await backUp() }
                } label: {
                    Label("Back Up Now", systemImage: "icloud.and.arrow.up")
                }
                .disabled(!iCloudBackup.isEnabled || iCloudBackup.isSyncing)

                Button(role: .destructive) {
                    showRestoreConfirm = true
                } label: {
                    Label("Restore from iCloud", systemImage: "icloud.and.arrow.down")
                }
                .disabled(!iCloudBackup.isEnabled || !iCloudBackup.hasCloudBackup || iCloudBackup.isSyncing)
            } footer: {
                Text("Backs up profiles, the active profile, runtime preferences, Auto Connect, and log-retention settings to iCloud Drive. Logs, cache files, usage history, and MITM keys are not included.")
            }
        }
        .proxyCatForm()
        .navigationTitle("iCloud Backup")
        .task {
            await iCloudBackupStore.refreshStatus()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await iCloudBackupStore.refreshStatus() }
        }
        .alert("Back Up Now", isPresented: $showBackupConfirm, presenting: backupConfirmation) { confirmation in
            Button("Back Up Now", role: .destructive) {
                Task { await backUp(replacing: confirmation) }
            }
            Button("Cancel", role: .cancel) { backupConfirmation = nil }
        } message: { confirmation in
            let date = confirmation.backup.createdAt.formatted(date: .abbreviated, time: .shortened)
            Text("Replace the iCloud backup from \(date) with the profiles and settings on this device?")
        }
        .alert(
            "Restore from iCloud?",
            isPresented: $showRestoreConfirm
        ) {
            Button("Restore", role: .destructive) {
                Task { await iCloudBackupStore.restoreNow() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces local profiles and settings with the latest iCloud backup.")
        }
    }

    private func backUp(replacing confirmation: ICloudBackupStore.BackupConfirmation? = nil) async {
        backupConfirmation = await iCloudBackupStore.backUpNow(replacing: confirmation)
        showBackupConfirm = backupConfirmation != nil
    }
}

private extension ICloudBackupPhase {
    var presentation: (title: LocalizedStringKey, image: String, tint: Color) {
        switch self {
        case .disabled: ("Off", "icloud.slash", .secondary)
        case .unavailable: ("Unavailable", "exclamationmark.icloud", .orange)
        case .ready: ("Ready", "checkmark.icloud", .green)
        case .syncing: ("Syncing", "arrow.triangle.2.circlepath.icloud", .secondary)
        case .conflict: ("Conflict", "exclamationmark.triangle", .orange)
        case .error: ("Error", "xmark.icloud", .red)
        }
    }
}

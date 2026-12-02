#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// Settings → "Backup & restore": a backup folder outside the app (iCloud Drive or Files), "Back up now", the daily
/// automatic backup, optional password-protected sign-ins, and "Restore from backup…".
struct BackupSection: View {
    @State private var manager = BackupManager.shared
    @State private var password = ""
    @State private var confirmRemovePassword = false

    var body: some View {
        @Bindable var m = manager
        List {
            SettingsGroup("Backup", footer: lastText,
                          info: "Deleting YTP Music (an update sometimes needs it) erases its data. A backup saved outside the app, in iCloud Drive for example, lets you get everything back. Downloaded songs aren't included; server sync restores those. Without a folder, “Back up now” opens the share sheet.") {
                LabeledContent("Folder", value: manager.folderName ?? "None")
                Button(manager.busy ? "Backing up…" : "Back up now") { Task { await manager.backUpNow() } }.disabled(manager.busy)
                Button(manager.hasFolder ? "Change backup folder" : "Choose backup folder") { manager.chooseFolder() }
                if manager.hasFolder { Button("Forget folder") { manager.forgetFolder() } }
                if let e = manager.errorMessage {
                    SettingsNote(e, .danger)
                    if manager.hasFolder, e.contains("Choose the folder again") {
                        Button("Choose the folder again") { manager.chooseFolder() }
                    }
                }
            }
            SettingsGroup("Automatic", footer: "Once a day, in the background. The newest 7 are kept.") {
                Toggle("Automatic backups", isOn: $m.autoEnabled).disabled(!manager.hasFolder).tint(Theme.accent)
            }
            SettingsGroup("Sign-ins",
                          footer: m.includeSecrets && !manager.hasPassword ? "Set a password, or backups fail with “Set a backup password”." : nil,
                          info: "Plex, Jellyfin, Last.fm, YouTube and server sign-ins are encrypted with the password (PBKDF2 + AES-GCM). If you forget it, the sign-ins can't be recovered, but the rest of the backup restores fine. The password is saved in the Keychain so automatic backups can use it; it is never written to the backup.") {
                Toggle("Include sign-ins", isOn: $m.includeSecrets).tint(Theme.accent)
                if manager.includeSecrets {
                    SecureField(manager.hasPassword ? "New backup password" : "Backup password", text: $password)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().onSubmit { savePassword() }
                    Button("Save password") { savePassword() }.disabled(password.isEmpty)
                }
            }
            SettingsGroup(footer: "You can also tap a .ytpbackup file in Files and choose YTP Music.") {
                Button("Restore from backup…") { BackupRestoreCoordinator.shared.pickAndRestore() }
            }
            if m.includeSecrets && manager.hasPassword {
                Section {
                    Button("Remove backup password", role: .destructive) { confirmRemovePassword = true }
                }
                .listRowBackground(Theme.bg2)
            }
        }
        .settingsPage("Backup & restore")
        .confirmationDialog("Remove the saved backup password?", isPresented: $confirmRemovePassword, titleVisibility: .visible) {
            Button("Remove password", role: .destructive) { manager.setPassword("") }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var lastText: String {
        if let l = manager.last {
            return "Last backup: \(l.date.formatted(date: .abbreviated, time: .shortened)) · \(Format.bytes(l.size)) · \(l.location)"
        }
        return "No backup yet."
    }

    private func savePassword() {
        guard !password.isEmpty else { return }
        manager.setPassword(password)
        password = ""
    }
}
#endif

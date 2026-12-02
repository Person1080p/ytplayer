#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// Settings → "Backup & restore": a backup folder outside the app (iCloud Drive or Files), "Back up now", the daily
/// automatic backup, optional password-protected sign-ins, and "Restore from backup…".
struct BackupSection: View {
    @State private var manager = BackupManager.shared
    @State private var password = ""

    var body: some View {
        @Bindable var m = manager
        Panel("Backup & restore", dot: dot) {
            MutedText("Deleting YTP Music (an update sometimes needs it) erases its data. A backup saved outside the app, in iCloud Drive for example, lets you get everything back. Downloaded songs aren't included; server sync restores those.")
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(manager.folderName.map { "Folder: \($0)" } ?? "No backup folder").font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
                    if !manager.hasFolder { MutedText("Without one, “Back up now” opens the share sheet.", size: 12) }
                }
                Spacer(minLength: 0)
            }
            FlowRow {
                Button("Choose backup folder") { manager.chooseFolder() }.buttonStyle(.pill(.primary, small: true))
                if manager.hasFolder { Button("Forget folder") { manager.forgetFolder() }.buttonStyle(.pill(small: true)) }
                Button(manager.busy ? "Backing up…" : "Back up now") { Task { await manager.backUpNow() } }
                    .buttonStyle(.pill(small: true)).disabled(manager.busy)
            }
            if let e = manager.errorMessage {
                ErrorLine(e)
                if manager.hasFolder, e.contains("Choose the folder again") {
                    Button("Choose the folder again") { manager.chooseFolder() }.buttonStyle(.pill(.danger, small: true))
                }
            }
            lastLine

            Divider().overlay(Theme.line)
            SwitchRow(label: "Automatic backups", isOn: $m.autoEnabled, disabled: !manager.hasFolder)
            MutedText("Once a day, when the app goes to the background, into the chosen folder. The newest 7 are kept; older backups made by this app in that folder are deleted.", size: 12)

            Divider().overlay(Theme.line)
            SwitchRow(label: "Include sign-ins (password protected)", isOn: $m.includeSecrets)
            if manager.includeSecrets {
                SecureField(manager.hasPassword ? "New backup password" : "Backup password", text: $password).ytpField()
                    .textInputAutocapitalization(.never).autocorrectionDisabled().onSubmit { savePassword() }
                FlowRow {
                    Button("Save password") { savePassword() }.buttonStyle(.pill(small: true)).disabled(password.isEmpty)
                    if manager.hasPassword { Button("Remove password") { manager.setPassword("") }.buttonStyle(.pill(.danger, small: true)) }
                }
                if manager.hasPassword {
                    MutedText("A password is saved in the Keychain so automatic backups can use it. It is never written to the backup.", size: 12)
                } else {
                    Text("Set a password, or backups fail with “Set a backup password”.").font(.ytp(12)).foregroundStyle(Theme.warn)
                }
                MutedText("Plex, Jellyfin, Last.fm, YouTube and server sign-ins are encrypted with it (PBKDF2 + AES-GCM). If you forget it, the sign-ins can't be recovered, but the rest of the backup restores fine.", size: 12)
            }

            Divider().overlay(Theme.line)
            Button("Restore from backup…") { BackupRestoreCoordinator.shared.pickAndRestore() }.buttonStyle(.pill(small: true))
            MutedText("You can also tap a .ytpbackup file in Files and choose YTP Music.", size: 12)
        }
    }

    private var dot: StatusDot.Kind {
        if manager.errorMessage != nil { return .warn }
        return manager.last == nil ? .off : .ok
    }

    @ViewBuilder
    private var lastLine: some View {
        if let l = manager.last {
            MutedText("Last backup: \(l.date.formatted(date: .abbreviated, time: .shortened)) · \(Format.bytes(l.size)) · \(l.location)", size: 12)
        } else {
            MutedText("No backup yet.", size: 12)
        }
    }

    private func savePassword() {
        guard !password.isEmpty else { return }
        manager.setPassword(password)
        password = ""
    }
}
#endif

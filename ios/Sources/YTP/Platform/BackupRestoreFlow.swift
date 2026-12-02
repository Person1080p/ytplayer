#if os(iOS)
import Foundation
import Observation
import SwiftUI
import UIKit
import YTPCore
import YTPData

/// Drives restoring a backup from any entry point (Settings, the Home card, a `.ytpbackup` opened from Files). It
/// presents its own sheet from UIKit, so no screen needs to host it.
@MainActor
@Observable
final class BackupRestoreCoordinator {
    static let shared = BackupRestoreCoordinator()

    enum Phase {
        case idle
        case inspecting
        case ready(BackupInspection)
        case working(String)
        case done(BackupRestoreSummary)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    var mode: BackupRestoreOptions.Mode = .replace
    var restoreSecrets = true
    var password = ""
    var passwordError: String?
    var libraryWasEmpty = true

    @ObservationIgnored private var hosting: UIViewController?

    /// "Restore from backup…": pick a `.ytpbackup` in Files, then validate it.
    func pickAndRestore() {
        BackupPickerPresenter.shared.openBackup { [self] result in
            if case .success(let url) = result { begin(url: url) }
        }
    }

    /// Entry for a picked or opened-in-place backup URL.
    func begin(url: URL) {
        reset()
        phase = .inspecting
        presentSheet()
        let service = BackupManager.shared.makeService()
        libraryWasEmpty = service.isLibraryEmpty()
        mode = libraryWasEmpty ? .replace : .merge
        Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> Result<BackupInspection, Error> in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return Result { try service.inspect(archive: url) }
            }.value
            switch outcome {
            case .success(let insp): phase = .ready(insp)
            case .failure(let e): phase = .failed(BackupManager.message(for: e))
            }
        }
    }

    func start(_ insp: BackupInspection) {
        let service = BackupManager.shared.makeService()
        let options = BackupRestoreOptions(mode: mode, restoreSecrets: restoreSecrets && insp.hasSecrets, password: password)
        passwordError = nil
        phase = .working("Restoring")
        Task {
            do {
                let summary = try await service.restore(insp, options: options) { [self] step in
                    Task { @MainActor in phase = .working(step) }
                }
                BackupManager.shared.dismissRestoreCard()
                phase = .done(summary)
            } catch let e as BackupError where e == .wrongPassword || e == .passwordRequired {
                // Nothing was changed and the inspection is still valid: back to the form.
                passwordError = e.userMessage
                phase = .ready(insp)
            } catch {
                phase = .failed(BackupManager.message(for: error))
            }
        }
    }

    func close() {
        if case .ready(let insp) = phase { BackupManager.shared.makeService().discard(insp) }
        hosting?.dismiss(animated: true)
        hosting = nil
        reset()
    }

    private func reset() {
        phase = .idle
        password = ""
        passwordError = nil
        restoreSecrets = true
    }

    private func presentSheet(attempt: Int = 0) {
        guard hosting == nil else { return }
        guard let top = BackupUI.topViewController() else {
            // Opened at cold launch, before the window exists.
            if attempt < 10 { Task { try? await Task.sleep(nanoseconds: 300_000_000); presentSheet(attempt: attempt + 1) } }
            return
        }
        let vc = UIHostingController(rootView: BackupRestoreSheet(coordinator: self).preferredColorScheme(.dark))
        vc.modalPresentationStyle = .pageSheet
        vc.isModalInPresentation = true
        top.present(vc, animated: true)
        hosting = vc
    }
}

struct BackupRestoreSheet: View {
    let coordinator: BackupRestoreCoordinator

    var body: some View {
        @Bindable var c = coordinator
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle("Restore from backup")
                switch c.phase {
                case .idle: EmptyView()
                case .inspecting:
                    Spinner()
                    MutedText("Checking the backup")
                case .ready(let insp): ready(insp, $c)
                case .working(let text):
                    Spinner()
                    MutedText("\(text)… keep YTP Music open.")
                case .done(let s): done(s)
                case .failed(let message):
                    ErrorLine(message)
                    Button("Close") { c.close() }.buttonStyle(.pill(.primary))
                }
            }
            .padding(Metrics.page)
        }
        .background(Theme.bg.ignoresSafeArea())
    }

    @ViewBuilder
    private func ready(_ insp: BackupInspection, _ c: Bindable<BackupRestoreCoordinator>) -> some View {
        let m = insp.manifest
        let date = Date(timeIntervalSince1970: TimeInterval(m.createdAt)).formatted(date: .abbreviated, time: .shortened)
        Panel {
            Text("Backup from \(date)").font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
            MutedText("YTP Music \(m.appVersion) (\(m.appBuild))")
            MutedText(summaryLine(m))
            if !m.cachedVideoIds.isEmpty {
                MutedText("\(m.cachedVideoIds.count) offline song\(m.cachedVideoIds.count == 1 ? "" : "s") were on the other install. The audio isn't in the backup; turn on server sync to get offline songs back.", size: 12)
            }
            if insp.schemaIsOlder { MutedText("This backup is from an older version; it will be updated while restoring.", size: 12) }
        }
        SectionTitle("How to restore")
        modeRow("Replace everything", detail: "This iPhone's library, playlists, history and queue become exactly the backup.", mode: .replace, c)
        modeRow("Merge", detail: "Adds what the backup has and keeps what's here. Nothing is deleted.", mode: .merge, c)
        if c.wrappedValue.mode == .replace && !c.wrappedValue.libraryWasEmpty {
            Text("This iPhone already has a library. Replace deletes it.").font(.ytp(13)).foregroundStyle(Theme.warn)
        }
        if insp.hasSecrets {
            SwitchRow(label: "Restore sign-ins (Plex, Jellyfin, Last.fm, YouTube, server)", isOn: c.restoreSecrets)
            if c.wrappedValue.restoreSecrets {
                SecureField("Backup password", text: c.password).ytpField().textInputAutocapitalization(.never).autocorrectionDisabled()
                if let e = c.wrappedValue.passwordError { ErrorLine(e) }
            }
        }
        MutedText("After a restore the next server sync merges by date: nothing is duplicated and nothing is deleted from the server.", size: 12)
        FlowRow {
            Button("Restore") { c.wrappedValue.start(insp) }.buttonStyle(.pill(.primary))
                .disabled(insp.hasSecrets && c.wrappedValue.restoreSecrets && c.wrappedValue.password.isEmpty)
            Button("Cancel") { c.wrappedValue.close() }.buttonStyle(.pill())
        }
    }

    @ViewBuilder
    private func done(_ s: BackupRestoreSummary) -> some View {
        if s.needsRestart {
            Text("Restore finished").font(.ytp(16, .semibold)).foregroundStyle(Theme.ok)
            Notice("Restart YTP Music to finish. The app is still showing the old library until you reopen it.", style: .warning)
            if s.secretsRestored > 0 { MutedText("\(s.secretsRestored) sign-in\(s.secretsRestored == 1 ? "" : "s") restored.") }
            Button("Close YTP Music") { exit(0) }.buttonStyle(.pill(.primary))
        } else {
            Text("Merged").font(.ytp(16, .semibold)).foregroundStyle(Theme.ok)
            MutedText(s.counts.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", "))
            if s.secretsRestored > 0 { MutedText("\(s.secretsRestored) missing sign-in\(s.secretsRestored == 1 ? "" : "s") restored.") }
            ForEach(s.warnings, id: \.self) { MutedText($0, size: 12) }
            Button("Done") { coordinator.close() }.buttonStyle(.pill(.primary))
        }
    }

    private func summaryLine(_ m: BackupManifest) -> String {
        let c = m.counts
        var parts: [String] = []
        if let n = c["liked"], n > 0 { parts.append("\(n) liked") }
        if let n = c["playlists"], n > 0 { parts.append("\(n) playlist\(n == 1 ? "" : "s")") }
        if let n = c["history"], n > 0 { parts.append("\(n) plays") }
        if let n = c["tracks"], n > 0 { parts.append("\(n) songs") }
        if m.profiles.count > 1 { parts.append("profiles: \(m.profiles.joined(separator: ", "))") }
        if m.hasSecrets { parts.append("includes sign-ins") }
        return parts.isEmpty ? "Empty library" : parts.joined(separator: " · ")
    }

    private func modeRow(_ title: String, detail: String, mode: BackupRestoreOptions.Mode, _ c: Bindable<BackupRestoreCoordinator>) -> some View {
        let on = c.wrappedValue.mode == mode
        return Button { c.wrappedValue.mode = mode } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: on ? "largecircle.fill.circle" : "circle").foregroundStyle(on ? Theme.accent : Theme.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
                    MutedText(detail, size: 12)
                }
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Home: shown once when the library is empty (a fresh install), so reinstalling after a forced delete is one tap.
struct RestoreBackupCard: View {
    @State private var visible = false

    var body: some View {
        Group {
            if visible {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Restore from a backup?").font(.ytp(17, .bold)).foregroundStyle(Theme.text)
                    MutedText("If you backed up YTP Music before reinstalling, you can bring your library, playlists, history and settings back.")
                    FlowRow {
                        Button("Restore") { BackupRestoreCoordinator.shared.pickAndRestore() }.buttonStyle(.pill(.primary, small: true))
                        Button("Not now") { BackupManager.shared.dismissRestoreCard(); withAnimation { visible = false } }.buttonStyle(.pill(small: true))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.bg2))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.accent.opacity(0.35), lineWidth: 1))
                .padding(.bottom, 12)
            }
        }
        .task { visible = BackupManager.shared.shouldOfferRestoreCard }
    }
}
#endif

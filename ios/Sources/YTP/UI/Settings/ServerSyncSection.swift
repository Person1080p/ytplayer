#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import YTPCore
import YTPData

/// Settings → "Server & sync" (docs/SYNC.md 9.5): address(es), access token (Keychain), status, sync now, database
/// import, sign-in and offline-song sync. Streaming never goes through the server.
struct ServerSyncSection: View {
    @Environment(AppModel.self) private var model
    @State private var url1 = ""
    @State private var url2 = ""
    @State private var token = ""
    @State private var status = SyncStatus()
    @State private var enabled = true
    @State private var credentials = true
    @State private var credentialsHTTP = false
    @State private var download = false
    @State private var upload = false
    @State private var capMB = 2000
    @State private var loaded = false
    @State private var showPicker = false
    @State private var inspection: ServerDBInspection?
    @State private var importError: String?
    @State private var confirmForget = false

    private var env: AppEnvironment { AppEnvironment.shared }
    private var kv: any KeyValueStore { env.store.settings }
    private var server: ServerSettings { ServerSettings(settings: kv, secrets: env.secrets) }

    private var dot: StatusDot.Kind {
        switch status.reachability {
        case .reachable: return .ok
        case .notConfigured, .checking: return .off
        default: return .warn
        }
    }

    var body: some View {
        Panel("Server & sync", dot: dot) {
            MutedText("Optional. Connect your YTP server to sync your library, playlists, history and settings both ways. The app works on its own when the server isn't reachable. Streaming never goes through the server.")
            TextField("Server address, e.g. http://192.168.1.10:8080", text: $url1).ytpField().keyboardType(.URL)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("Other address (optional), e.g. your Tailscale https address", text: $url2).ytpField().keyboardType(.URL)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("Access token (optional)", text: $token).ytpField().textInputAutocapitalization(.never).autocorrectionDisabled()
                .onSubmit { save() }
            if !token.isEmpty, hasInsecureAddress {
                Text("Your access token travels unencrypted on this network.").font(.ytp(12)).foregroundStyle(Theme.warn)
            }
            FlowRow {
                Button("Save") { save() }.buttonStyle(.pill(.primary, small: true))
                Button("Sync now") { Task { status = await env.sync.syncNow() } }.buttonStyle(.pill(small: true)).disabled(status.reachability == .notConfigured)
                Button("Forget server") { confirmForget = true }.buttonStyle(.pill(.danger, small: true)).disabled(server.urls.isEmpty)
            }
            statusRow
            SwitchRow(label: "Sync with the server", isOn: Binding(get: { enabled }, set: { v in enabled = v; kv.set(SettingsKey.syncEnabled, bool: v); poke() }))
            if let e = status.lastError, !e.isEmpty { MutedText("Last problem: \(e)", size: 12) }

            Divider().overlay(Theme.line)
            SwitchRow(label: "Use the server's sign-ins (Plex, Last.fm, Jellyfin)", isOn: Binding(get: { credentials }, set: { v in credentials = v; kv.set(SettingsKey.syncCredentials, bool: v); poke() }))
            SwitchRow(label: "Allow sign-ins over plain http", isOn: Binding(get: { credentialsHTTP }, set: { v in credentialsHTTP = v; kv.set(SettingsKey.syncCredentialsHTTP, bool: v); poke() }))
            MutedText("Credential sync needs an access token on the server (YTP_ACCESS_TOKEN). Sign-ins are stored in the Keychain only.", size: 12)
            if let c = credentialNote { Text(c).font(.ytp(12)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true) }

            Divider().overlay(Theme.line)
            SectionTitle("Offline songs")
            SwitchRow(label: "Download the server's cached songs (Wi-Fi only)", isOn: Binding(get: { download }, set: { v in download = v; kv.set(SettingsKey.syncCacheDownload, bool: v); poke() }))
            HStack {
                Text("Size limit").font(.ytp(15)).foregroundStyle(Theme.text)
                Spacer()
                Picker("Size limit", selection: Binding(get: { capMB }, set: { v in capMB = v; kv.set(SettingsKey.syncCacheCapMB, int: v) })) {
                    ForEach(ServerSettings.capChoicesMB, id: \.self) { Text(capLabel($0)).tag($0) }
                }.pickerStyle(.menu).tint(Theme.accent)
            }
            HStack {
                Text("Downloaded: \(status.cache.pinnedFiles) song\(status.cache.pinnedFiles == 1 ? "" : "s"), \(Format.bytes(status.cache.pinnedBytes))")
                    .font(.ytp(13)).foregroundStyle(Theme.muted)
                Spacer()
                if status.cache.pinnedFiles > 0 {
                    Button("Remove downloaded songs") { Task { await env.audioCache.removePinned(nil); status = await env.sync.status() } }
                        .buttonStyle(.pill(.danger, small: true))
                }
            }
            let uploadsBlocked = status.cache.uploadsBlockedReason
            SwitchRow(label: "Upload songs cached on this iPhone (Wi-Fi only)", isOn: Binding(get: { upload }, set: { v in upload = v; kv.set(SettingsKey.syncCacheUpload, bool: v); poke() }),
                      disabled: uploadsBlocked != nil)
            if let r = uploadsBlocked { MutedText("The server doesn't accept uploads (\(r)).", size: 12) }
            if let h = status.cache.serverCacheHours, h != -1 {
                MutedText("The server keeps cached songs for \(h) h. Set Settings → Playback → Keep cached songs to Forever in the web app to build up an offline library.", size: 12)
            }

            Divider().overlay(Theme.line)
            SectionTitle("Import")
            MutedText("Bring in an existing ytp.sqlite3 from your server (pick it in Files, optionally with ytp.sqlite3-wal).", size: 12)
            Button("Import database…") { importError = nil; showPicker = true }.buttonStyle(.pill(small: true))
            if let e = importError { ErrorLine(e) }
            MutedText("Streaming never goes through the server.", size: 12)
        }
        .task { await load() }
        .fileImporter(isPresented: $showPicker, allowedContentTypes: [.data, .item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            inspect(urls)
        }
        .sheet(item: Binding(get: { inspection.map { InspectionBox(value: $0) } }, set: { if $0 == nil { if let i = inspection { importer.discard(i) }; inspection = nil } })) { box in
            ImportDatabaseSheet(inspection: box.value, importer: importer) { inspection = nil; model.showToast("Import finished") }
        }
        .confirmationDialog("Forget this server?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget server", role: .destructive) {
                Task { await env.sync.forgetServer(); url1 = ""; url2 = ""; token = ""; status = await env.sync.status() }
            }
        } message: { Text("Clears the addresses and token. Your library and playlists on this iPhone stay.") }
    }

    // MARK: pieces

    private var importer: ServerDBImporter {
        ServerDBImporter(store: env.store, settings: kv, secrets: env.secrets, changes: env.changes, sync: env.sync)
    }

    private var hasInsecureAddress: Bool {
        [url1, url2].compactMap(ServerAddress.normalize).contains { !SyncTransportSecurity.isProtected($0) }
    }

    private var statusRow: some View {
        HStack(alignment: .top, spacing: 8) {
            StatusDot(kind: dot).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(statusText).font(.ytp(14)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                if status.syncing { Text("Syncing…").font(.ytp(12)).foregroundStyle(Theme.muted) }
                else if let at = status.lastSyncAt { Text("Last sync \(Format.ago(at, now: Int(Date().timeIntervalSince1970)))" + (status.pending > 0 ? " · \(status.pending) waiting" : "")).font(.ytp(12)).foregroundStyle(Theme.muted) }
                if let hint = localNetworkHint { Text(hint).font(.ytp(12)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }

    private var statusText: String {
        switch status.reachability {
        case .notConfigured: return "Not connected. The app works on its own."
        case .checking: return "Checking…"
        case .reachable: return "Connected via \(status.activeURL.flatMap(ServerAddress.host(of:)) ?? "server")"
        case .unauthorized: return server.token == nil ? "This server needs its access token (YTP_ACCESS_TOKEN)." : "The access token is wrong."
        case .outdated: return "Update the server to use sync."
        case .blockedByATS: return "iOS only allows plain http to IP addresses, .local names and short host names. Use https (e.g. your Tailscale https address) or the server's IP."
        case .wrongServer: return "These two addresses are different servers."
        case .unreachable: return "Can't reach the server. Working offline."
        }
    }

    private var localNetworkHint: String? {
        if case .unreachable = status.reachability, server.urls.contains(where: { u in ServerAddress.host(of: u).map { ServerAddress.isIPv4($0) && ($0.hasPrefix("192.168.") || $0.hasPrefix("10.") || $0.hasPrefix("172.")) || $0.hasSuffix(".local") } ?? false }) {
            return "Allow Local Network for YTP Music in iOS Settings → Privacy."
        }
        return nil
    }

    private var credentialNote: String? {
        switch status.credentials {
        case .noServerToken: return "Sign-ins aren't shared: the server has no access token (YTP_ACCESS_TOKEN)."
        case .insecureAddress: return "Sign-ins aren't shared: this address isn't encrypted. Use https or Tailscale, or allow it above."
        case .error(let m): return "Sign-ins couldn't be synced: \(m)"
        default: return nil
        }
    }

    private func capLabel(_ mb: Int) -> String { mb >= 1000 ? "Up to \(mb / 1000) GB" : "Up to \(mb) MB" }

    // MARK: actions

    private func load() async {
        if !loaded {
            let s = server
            url1 = s.urls.first ?? ""
            url2 = s.urls.dropFirst().first ?? ""
            token = s.token ?? ""
            enabled = s.enabled; credentials = s.useCredentials; credentialsHTTP = s.credentialsOverHTTP
            download = s.cacheDownload; upload = s.cacheUpload; capMB = s.cacheCapMB
            loaded = true
        }
        status = await env.sync.status()
        for await c in env.changes.changes() {
            if case .sync(let s) = c { status = s }
        }
    }

    private func save() {
        let s = server
        s.urls = [url1, url2].filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        s.token = token
        if !s.urls.isEmpty { enabled = true; kv.set(SettingsKey.syncEnabled, bool: true) }
        url1 = s.urls.first ?? ""; url2 = s.urls.dropFirst().first ?? ""
        poke()
    }

    private func poke() { Task { await env.sync.configurationChanged() } }

    private func inspect(_ urls: [URL]) {
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        do { inspection = try importer.inspect(files: urls) } catch { importError = (error as? YTPError)?.message ?? "\(error)" }
    }
}

private struct InspectionBox: Identifiable {
    let id = UUID()
    let value: ServerDBInspection
}

/// Inspection → mode and sign-ins → progress → summary.
private struct ImportDatabaseSheet: View {
    let inspection: ServerDBInspection
    let importer: ServerDBImporter
    let done: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var replace = false
    @State private var signIns = false
    @State private var running = false
    @State private var progress = ""
    @State private var summary: ServerDBImportSummary?
    @State private var error: String?
    @State private var confirmReplace = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle("Import server database")
                if let s = summary {
                    Text("Imported").font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
                    ForEach(s.counts.sorted(by: { $0.key < $1.key }), id: \.key) { MutedText("\($0.key): \($0.value)") }
                    ForEach(s.warnings, id: \.self) { Text($0).font(.ytp(13)).foregroundStyle(Theme.warn) }
                    Button("Done") { done(); dismiss() }.buttonStyle(.pill(.primary))
                } else {
                    let c = inspection.counts
                    MutedText("Found \(c["liked"] ?? 0) library songs, \(c["playlists"] ?? 0) playlists, \(c["linked_playlists"] ?? 0) linked and \(c["spotify_playlists"] ?? 0) Spotify playlists, \(c["history"] ?? 0) plays.")
                    if !inspection.hasWAL { MutedText(ServerDBInspection.walNote, size: 12) }
                    MutedText(ServerDBInspection.secretsNote, size: 12)
                    Picker("Mode", selection: $replace) {
                        Text("Merge (recommended)").tag(false)
                        Text("Replace").tag(true)
                    }.pickerStyle(.segmented)
                    if replace { Text("Songs, playlists and plays that are only on this iPhone will be deleted (and from the server too, when sync is on).").font(.ytp(13)).foregroundStyle(Theme.warn) }
                    if !inspection.signInsAvailable.isEmpty {
                        SwitchRow(label: "Import sign-ins (\(inspection.signInsAvailable.joined(separator: ", ")))", isOn: $signIns)
                        MutedText("The YouTube sign-in is never imported.", size: 12)
                    }
                    if running { HStack { Spinner(); Text(progress).font(.ytp(13)).foregroundStyle(Theme.muted) } }
                    if let e = error { ErrorLine(e) }
                    Button(running ? "Importing…" : "Import") { replace ? (confirmReplace = true) : start() }
                        .buttonStyle(.pill(.primary)).disabled(running)
                }
            }
            .padding(20)
        }
        .background(Theme.bg)
        .confirmationDialog("Replace this iPhone's library?", isPresented: $confirmReplace, titleVisibility: .visible) {
            Button("Replace", role: .destructive) { start() }
        } message: { Text("Songs, playlists and plays that are only on this iPhone will be deleted (and from the server too, when sync is on).") }
        .interactiveDismissDisabled(running)
    }

    private func start() {
        running = true; error = nil
        let opts = ServerDBImportOptions(mode: replace ? .replace : .merge, importSignIns: signIns)
        // Keep the app alive for a long import.
        let bg = UIApplication.shared.beginBackgroundTask(withName: "ytp.import")
        Task {
            defer { if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) } }
            do {
                summary = try await importer.run(inspection, options: opts) { msg in Task { @MainActor in progress = msg } }
            } catch { self.error = (error as? YTPError)?.message ?? "\(error)" }
            running = false
        }
    }
}
#endif

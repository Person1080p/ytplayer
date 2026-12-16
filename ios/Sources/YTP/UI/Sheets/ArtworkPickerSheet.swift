#if os(iOS)
import PhotosUI
import SwiftUI
import UIKit
import YTPCore
import YTPData

/// Manual album art picker ("Change artwork…"): search providers, pick a photo from Photos, paste a custom image URL,
/// force the original thumbnail, or reset to automatic lookup.
struct ArtworkPickerSheet: View {
    let track: Track
    @Environment(AppModel.self) private var model

    @State private var query = ""
    @State private var candidates: [ArtworkCandidate] = []
    @State private var searching = false
    @State private var searched = false
    @State private var searchTask: Task<Void, Never>?
    @State private var info: ArtworkCurrentInfo?
    @State private var error: String?
    @State private var busy = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showURLPrompt = false
    @State private var customURLText = ""

    private var artwork: ArtworkResolver { AppEnvironment.shared.data.artwork }

    private let gridColumns = [
        GridItem(.adaptive(minimum: 148, maximum: 220), spacing: 12)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                searchBar
                quickActions
                if let error { ErrorLine(error) }
                resultsSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .task {
            refreshInfo()
            let initial = defaultQuery()
            query = initial
            if !initial.isEmpty { startSearch() }
        }
        .onDisappear { searchTask?.cancel() }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task { await importPhoto(item) }
        }
        .alert("Paste image URL", isPresented: $showURLPrompt) {
            TextField("https://example.com/cover.jpg", text: $customURLText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button("Use image") {
                let raw = customURLText
                Task { await applyCustomURL(raw) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enter a direct http:// or https:// link to an image.")
        }
    }

    // MARK: Subviews

    private var header: some View {
        HStack(spacing: 12) {
            CoverView(src: track.thumbnail, size: 64, videoId: track.videoId, radius: 8, crossfade: true, track: track)
            VStack(alignment: .leading, spacing: 3) {
                Text("Change artwork")
                    .font(.ytp(17, .semibold))
                    .foregroundStyle(Theme.text)
                Text(track.artist.isEmpty ? track.title : "\(track.title) · \(track.artist)")
                    .font(.ytp(13))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(2)
                if let info {
                    HStack(spacing: 5) {
                        if info.isOverridden {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.accent)
                        }
                        Text(info.sourceLabel)
                            .font(.ytp(12, .medium))
                            .foregroundStyle(info.isOverridden ? Theme.accent : Theme.muted)
                            .lineLimit(1)
                    }
                    .padding(.top, 1)
                }
            }
            Spacer(minLength: 0)
            IconButton(symbol: "xmark", label: "Close", size: 15, tint: Theme.muted) {
                model.closeSheet()
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.muted)
                TextField("Artist, album, or song", text: $query)
                    .font(.ytp(15))
                    .foregroundStyle(Theme.text)
                    .tint(Theme.accent)
                    .submitLabel(.search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { startSearch() }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(Theme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.vertical, 9)
            .padding(.horizontal, 11)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.bg3))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.line, lineWidth: 1))

            Button(searching ? "Searching…" : "Search") {
                startSearch()
            }
            .buttonStyle(.pill(.primary, small: true))
            .disabled(searching || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var quickActions: some View {
        FlowRow {
            PhotosPicker(selection: $photoItem, matching: .images, photoLibrary: .shared()) {
                Label("Choose from Photos…", systemImage: "photo.on.rectangle")
                    .font(.ytp(13, .semibold))
                    .foregroundStyle(Theme.text)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 12)
                    .background(Capsule().fill(Theme.bg3))
            }
            .disabled(busy)

            Button {
                error = nil
                if customURLText.isEmpty,
                   let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                   clip.hasPrefix("http://") || clip.hasPrefix("https://") {
                    customURLText = clip
                }
                showURLPrompt = true
            } label: {
                Label("Paste image URL…", systemImage: "link")
            }
            .buttonStyle(.pill(small: true))
            .disabled(busy)

            Button {
                useOriginalThumbnail()
            } label: {
                Label("Use original thumbnail", systemImage: info?.isOriginalOverride == true ? "checkmark" : "photo")
            }
            .buttonStyle(.pill(info?.isOriginalOverride == true ? .on : .ghost, small: true))
            .disabled(busy || info?.isOriginalOverride == true)

            if info?.isOverridden == true {
                Button {
                    resetToAutomatic()
                } label: {
                    Label("Reset to automatic", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.pill(.danger, small: true))
                .disabled(busy)
            }
        }
    }

    @ViewBuilder
    private var resultsSection: some View {
        if searching && candidates.isEmpty {
            VStack(spacing: 8) {
                Spinner()
                MutedText("Searching artwork sources…")
            }
            .frame(maxWidth: .infinity)
        } else if searched && candidates.isEmpty && !searching {
            MutedText("No artwork found for “\(query)”. Try searching just the artist and album name.", size: 14)
                .padding(.top, 8)
        } else if !candidates.isEmpty {
            HStack {
                Caption("Results · \(candidates.count)")
                Spacer()
                if searching {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Theme.accent)
                }
            }
            .padding(.top, 2)

            LazyVGrid(columns: gridColumns, spacing: 14) {
                ForEach(candidates) { candidate in
                    candidateTile(candidate)
                }
            }
        }
    }

    private func candidateTile(_ candidate: ArtworkCandidate) -> some View {
        let selected = info?.url == candidate.url && info?.isOriginalOverride != true
        return Button {
            select(candidate)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    CandidateCoverImage(source: candidate.url)
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(selected ? Theme.accent : Theme.line.opacity(0.6), lineWidth: selected ? 2.5 : 1)
                        )
                        .overlay(alignment: .bottomLeading) {
                            Text(candidate.source.shortTitle)
                                .font(.ytp(11, .semibold))
                                .foregroundStyle(.white)
                                .padding(.vertical, 3)
                                .padding(.horizontal, 7)
                                .background(Capsule().fill(.black.opacity(0.72)))
                                .padding(6)
                        }
                        .overlay(alignment: .topTrailing) {
                            if selected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 20, weight: .semibold))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, Theme.accent)
                                    .shadow(color: .black.opacity(0.45), radius: 3)
                                    .padding(6)
                            }
                        }
                }
                Text(candidate.title.isEmpty ? "Untitled" : candidate.title)
                    .font(.ytp(13, .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                if !candidate.subtitle.isEmpty {
                    Text(candidate.subtitle)
                        .font(.ytp(12))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressScale)
        .disabled(busy)
        .accessibilityLabel("\(candidate.title) by \(candidate.subtitle), from \(candidate.source.title)\(selected ? ", selected" : "")")
    }

    // MARK: Actions

    private func defaultQuery() -> String {
        let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if artist.isEmpty { return title }
        if title.isEmpty { return artist }
        return "\(artist) \(title)"
    }

    private func refreshInfo() {
        info = artwork.currentInfo(for: track)
    }

    private func startSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searchTask?.cancel()
        error = nil
        searching = true
        let track = self.track
        let resolver = self.artwork
        searchTask = Task {
            let found = await resolver.searchCandidates(query: q, track: track)
            guard !Task.isCancelled else { return }
            candidates = found
            searched = true
            searching = false
        }
    }

    private func select(_ candidate: ArtworkCandidate) {
        error = nil
        artwork.setOverride(for: track.videoId, url: candidate.url, source: candidate.source.rawValue)
        refreshInfo()
        Haptics.light()
        model.showToast("Artwork updated (\(candidate.source.shortTitle))")
        model.closeSheet()
    }

    private func useOriginalThumbnail() {
        error = nil
        artwork.setOriginalOverride(for: track.videoId)
        refreshInfo()
        Haptics.light()
        model.showToast("Using original thumbnail")
        model.closeSheet()
    }

    private func resetToAutomatic() {
        error = nil
        artwork.resetOverride(for: track)
        refreshInfo()
        Haptics.light()
        model.showToast("Reset to automatic artwork")
        model.closeSheet()
    }

    private func importPhoto(_ item: PhotosPickerItem) async {
        busy = true
        error = nil
        defer {
            busy = false
            photoItem = nil
        }
        do {
            guard let raw = try await item.loadTransferable(type: Data.self), !raw.isEmpty else {
                error = "Could not load the selected photo."
                return
            }
            let jpeg = await Task.detached(priority: .userInitiated) {
                Self.resizeJPEG(raw, maxDimension: 1200, quality: 0.88)
            }.value
            guard let jpeg else {
                error = "The selected photo could not be processed."
                return
            }
            _ = try artwork.setCustomPhoto(jpeg, for: track.videoId)
            refreshInfo()
            Haptics.light()
            model.showToast("Artwork updated from Photos")
            model.closeSheet()
        } catch {
            self.error = YTPError.wrap(error).message
        }
    }

    private func applyCustomURL(_ raw: String) async {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else {
            error = "Enter a valid http:// or https:// image URL."
            return
        }
        busy = true
        error = nil
        defer { busy = false }
        guard await ImageCache.shared.image(for: url) != nil else {
            error = "Could not load an image from that URL."
            return
        }
        artwork.setOverride(for: track.videoId, url: trimmed, source: ArtworkOverride.customSource)
        refreshInfo()
        Haptics.light()
        model.showToast("Artwork updated")
        model.closeSheet()
    }

    /// Resizes an image so its longest edge is at most `maxDimension` px (1x scale) and compresses to JPEG.
    nonisolated private static func resizeJPEG(_ data: Data, maxDimension: CGFloat = 1200, quality: CGFloat = 0.88) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let width = image.size.width * image.scale
        let height = image.size.height * image.scale
        guard width > 0, height > 0 else { return nil }
        let scale = min(1.0, maxDimension / max(width, height))
        let target = CGSize(width: max(1, (width * scale).rounded()), height: max(1, (height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let rendered = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return rendered.jpegData(compressionQuality: quality)
    }
}

/// Square image loader for artwork candidates (supports both `https://` and `ytp-plex://` pseudo URLs).
private struct CandidateCoverImage: View {
    let source: String
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        GeometryReader { g in
            ZStack {
                Theme.bg3
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: g.size.width, height: g.size.height)
                        .clipped()
                        .transition(.opacity)
                } else if failed {
                    Image(systemName: "photo")
                        .font(.system(size: 24))
                        .foregroundStyle(Theme.muted)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Theme.muted)
                }
            }
            .frame(width: g.size.width, height: g.size.height)
        }
        .task(id: source) {
            image = nil
            failed = false
            let url: URL?
            if source.hasPrefix("http://") || source.hasPrefix("https://") {
                url = URL(string: source)
            } else {
                url = await AppEnvironment.shared.data.artwork.url(for: source)
            }
            guard !Task.isCancelled else { return }
            if let url, let loaded = await ImageCache.shared.image(for: url) {
                guard !Task.isCancelled else { return }
                withAnimation(Motion.crossfade) { image = loaded }
            } else if !Task.isCancelled {
                failed = true
            }
        }
    }
}
#endif

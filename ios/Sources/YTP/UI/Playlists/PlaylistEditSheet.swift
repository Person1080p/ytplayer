#if os(iOS)
import PhotosUI
import SwiftUI
import UIKit
import YTPCore
import YTPData

/// Renders a playlist's custom cover from disk when set, falling back to `CoverView`.
struct PlaylistCoverView: View {
    let customCoverPath: String?
    let fallbackThumbnail: String?
    var size: CGFloat = 56
    var radius: CGFloat?
    var reloadToken: Int = 0

    @State private var customImage: UIImage?

    var body: some View {
        let corner = radius ?? (size >= 100 ? 8 : 6)
        if let customImage {
            Image(uiImage: customImage)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: corner))
                .task(id: "\(customCoverPath ?? "")|\(reloadToken)") { loadCustom() }
        } else {
            CoverView(src: fallbackThumbnail, size: size, radius: corner)
                .task(id: "\(customCoverPath ?? "")|\(reloadToken)") { loadCustom() }
        }
    }

    private func loadCustom() {
        guard let path = customCoverPath, !path.isEmpty else {
            customImage = nil
            return
        }
        if let img = Self.loadImage(from: path) {
            customImage = img
        } else {
            customImage = nil
        }
    }

    static func loadImage(from path: String) -> UIImage? {
        if path.hasPrefix("data:image/"), let range = path.range(of: ";base64,"),
           let data = Data(base64Encoded: String(path[range.upperBound...]), options: .ignoreUnknownCharacters) {
            return UIImage(data: data)
        }
        let url = resolveURL(path)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    static func resolveURL(_ path: String) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        return AppEnvironment.shared.paths.base.appendingPathComponent(path)
    }

    static func coverFileURL(for playlistId: Int) -> URL {
        AppEnvironment.shared.paths.base
            .appendingPathComponent("playlist-covers", isDirectory: true)
            .appendingPathComponent("\(playlistId).jpg")
    }
}

/// Edit a local playlist's name, description, folder assignment, and custom cover photo.
struct PlaylistEditSheet: View {
    let playlistId: Int
    let initialName: String
    let fallbackThumbnail: String?
    var onSaved: (() -> Void)?

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var descriptionText = ""
    @State private var folderId: Int?
    @State private var folders: [PlaylistFolder] = []
    @State private var existingCoverPath: String?
    @State private var previewImage: UIImage?
    @State private var pendingJPEG: Data?
    @State private var resetCover = false
    @State private var photoItem: PhotosPickerItem?
    @State private var newFolderOpen = false
    @State private var newFolderName = ""
    @State private var busy = false
    @State private var error: String?

    init(playlistId: Int, initialName: String, fallbackThumbnail: String?, onSaved: (() -> Void)? = nil) {
        self.playlistId = playlistId
        self.initialName = initialName
        self.fallbackThumbnail = fallbackThumbnail
        self.onSaved = onSaved
        _name = State(initialValue: initialName)
    }

    private var org: PlaylistOrganizationStore {
        PlaylistOrganizationStore(db: AppEnvironment.shared.store.db, clock: SystemClock(), changes: AppEnvironment.shared.changes)
    }

    private var hasCustomCover: Bool {
        if resetCover { return false }
        return previewImage != nil || (existingCoverPath?.isEmpty == false)
    }

    var body: some View {
        NavigationStack {
            Form {
                coverSection
                detailsSection
                folderSection
                if let error {
                    Section {
                        ErrorLine(error)
                    }
                    .listRowBackground(Theme.bg2)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle("Edit playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .fontWeight(.semibold)
                        .disabled(busy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { loadMeta() }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task { await loadPickedPhoto(item) }
            }
            .alert("New folder", isPresented: $newFolderOpen) {
                TextField("Folder name", text: $newFolderName)
                Button("Create") { createFolder() }
                Button("Cancel", role: .cancel) {}
            }
        }
        .preferredColorScheme(.dark)
    }

    private var coverSection: some View {
        Section {
            VStack(spacing: 12) {
                Group {
                    if let previewImage, !resetCover {
                        Image(uiImage: previewImage)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 148, height: 148)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else if !resetCover, let existingCoverPath, !existingCoverPath.isEmpty {
                        PlaylistCoverView(customCoverPath: existingCoverPath, fallbackThumbnail: fallbackThumbnail, size: 148, radius: 12)
                    } else {
                        CoverView(src: fallbackThumbnail, size: 148, radius: 12)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line, lineWidth: 1))

                let customCover = hasCustomCover
                HStack(spacing: 10) {
                    PhotosPicker(selection: $photoItem, matching: .images, photoLibrary: .shared()) {
                        Label(customCover ? "Change photo" : "Choose photo", systemImage: "photo.on.rectangle")
                            .font(.ytp(13, .semibold))
                            .foregroundStyle(Theme.text)
                            .padding(.vertical, 7)
                            .padding(.horizontal, 14)
                            .background(Capsule().fill(Theme.bg3))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)

                    if hasCustomCover {
                        Button {
                            resetCover = true
                            previewImage = nil
                            pendingJPEG = nil
                        } label: {
                            Label("Reset cover", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(.pill(.danger, small: true))
                        .disabled(busy)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .listRowBackground(Color.clear)
        }
    }

    private var detailsSection: some View {
        Section("Details") {
            TextField("Playlist name", text: $name)
                .font(.ytp(16))
                .foregroundStyle(Theme.text)
                .tint(Theme.accent)

            TextField("Description (optional)", text: $descriptionText, axis: .vertical)
                .font(.ytp(15))
                .foregroundStyle(Theme.text)
                .tint(Theme.accent)
                .lineLimit(3...6)
        }
        .listRowBackground(Theme.bg2)
    }

    private var folderSection: some View {
        Section("Folder") {
            Picker("Folder", selection: $folderId) {
                Text("None").tag(Int?.none)
                ForEach(folders) { f in
                    Text(f.name).tag(Int?.some(f.id))
                }
            }
            .foregroundStyle(Theme.text)
            .tint(Theme.accent)

            Button {
                newFolderName = ""
                newFolderOpen = true
            } label: {
                Label("New folder…", systemImage: "folder.badge.plus")
                    .foregroundStyle(Theme.accent)
            }
        }
        .listRowBackground(Theme.bg2)
    }

    private func loadMeta() {
        let meta = org.meta(for: playlistId)
        descriptionText = meta.description ?? ""
        folderId = meta.folderId
        existingCoverPath = meta.customCoverPath
        folders = org.folders()
        if let path = meta.customCoverPath, !path.isEmpty,
           let img = PlaylistCoverView.loadImage(from: path) {
            previewImage = img
        }
    }

    private func createFolder() {
        let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let folder = try org.createFolder(name: trimmed)
            folders = org.folders()
            folderId = folder.id
            Haptics.light()
        } catch {
            self.error = YTPError.wrap(error).message
        }
    }

    private func loadPickedPhoto(_ item: PhotosPickerItem) async {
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
                Self.resizeJPEG(raw, maxDimension: 1000, quality: 0.85)
            }.value
            guard let jpeg, let img = UIImage(data: jpeg) else {
                error = "The selected photo could not be processed."
                return
            }
            pendingJPEG = jpeg
            previewImage = img
            resetCover = false
        } catch {
            self.error = YTPError.wrap(error).message
        }
    }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !busy else { return }
        busy = true
        error = nil
        let playlistId = self.playlistId
        let initialName = self.initialName
        let desc = descriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedFolder = folderId
        let jpeg = pendingJPEG
        let shouldReset = resetCover
        let currentCover = existingCoverPath

        Task {
            do {
                if trimmedName != initialName {
                    _ = try await AppEnvironment.shared.data.playlists.rename(id: playlistId, to: trimmedName)
                }

                var finalCoverPath: String? = currentCover
                let coverURL = PlaylistCoverView.coverFileURL(for: playlistId)
                let fm = FileManager.default
                if shouldReset {
                    try? fm.removeItem(at: coverURL)
                    finalCoverPath = nil
                } else if let jpeg {
                    try fm.createDirectory(at: coverURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try jpeg.write(to: coverURL, options: .atomic)
                    finalCoverPath = coverURL.path
                }

                org.updateMeta(
                    playlistId: playlistId,
                    description: desc.isEmpty ? nil : desc,
                    customCoverPath: finalCoverPath,
                    folderId: selectedFolder
                )
                if org.isPinned(kind: .playlist, itemId: String(playlistId)) {
                    org.refreshPinnedItem(kind: .playlist, itemId: String(playlistId), title: trimmedName)
                }

                Haptics.light()
                model.showToast("Saved playlist changes")
                onSaved?()
                dismiss()
            } catch {
                self.error = YTPError.wrap(error).message
            }
            busy = false
        }
    }

    nonisolated private static func resizeJPEG(_ data: Data, maxDimension: CGFloat = 1000, quality: CGFloat = 0.85) -> Data? {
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
#endif

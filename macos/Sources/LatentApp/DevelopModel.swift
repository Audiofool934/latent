import AppKit
import LatentCore
import LatentDevelop
import Observation

/// One photo's edit while Latent is open: its settings, undo history, and save state.
@MainActor @Observable
final class DevelopSession {
    enum SaveState: Equatable { case saved, waiting, saving, failed(String) }

    let photo: Photo
    let dataID: String
    private(set) var recipe: DevelopRecipe
    private(set) var undoSteps: [DevelopRecipe] = []
    private(set) var redoSteps: [DevelopRecipe] = []
    /// When each step happened, so Undo can order them with ratings and flags.
    private var undoStamps: [Int] = []
    private var redoStamps: [Int] = []
    private(set) var saveState = SaveState.saved
    @ObservationIgnored private(set) var updatedAt: String?
    @ObservationIgnored private var savedRecipe: DevelopRecipe
    @ObservationIgnored private(set) var isAdjusting = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private let client: LibraryClient
    @ObservationIgnored var didSave: ((DevelopSession) -> Void)?

    init(photo: Photo, saved: SavedDevelop<DevelopRecipe>, client: LibraryClient) {
        self.photo = photo
        self.client = client
        dataID = saved.dataId
        updatedAt = saved.updatedAt
        recipe = saved.recipe ?? .neutral
        savedRecipe = saved.recipe ?? .neutral
    }

    var needsSave: Bool { recipe != savedRecipe }
    var undoStamp: Int? { undoStamps.last }
    var redoStamp: Int? { redoStamps.last }

    private func pushUndo() {
        undoSteps.append(recipe)
        undoStamps.append(EditClock.next())
        if undoSteps.count > 200 { undoSteps.removeFirst(); undoStamps.removeFirst() }
    }

    private func clearRedo() { redoSteps = []; redoStamps = [] }

    /// Sets the recipe for an action that keeps its own undo, such as pasting to many photos.
    func replace(_ next: DevelopRecipe) {
        endAdjusting()
        guard next != recipe else { return }
        clearRedo()
        recipe = next
        scheduleSave()
    }

    /// A drag is one undo step, however many values it passes through.
    func beginAdjusting() {
        guard !isAdjusting else { return }
        isAdjusting = true
        pushUndo()
    }

    func endAdjusting() {
        guard isAdjusting else { return }
        isAdjusting = false
        if undoSteps.last == recipe {
            undoSteps.removeLast()
            undoStamps.removeLast()
        } else { clearRedo() }
        scheduleSave()
    }

    func change(_ next: DevelopRecipe) {
        guard next != recipe else { return }
        if !isAdjusting {
            pushUndo()
            clearRedo()
        }
        recipe = next
        scheduleSave()
    }

    func undo() {
        endAdjusting()
        guard let previous = undoSteps.popLast() else { return }
        undoStamps.removeLast()
        redoSteps.append(recipe)
        redoStamps.append(EditClock.next())
        recipe = previous
        scheduleSave()
    }

    func redo() {
        endAdjusting()
        guard let next = redoSteps.popLast() else { return }
        redoStamps.removeLast()
        pushUndo()
        recipe = next
        scheduleSave()
    }

    private func scheduleSave() {
        guard needsSave else {
            if saveState != .saving { saveState = .saved }
            return
        }
        // A running save starts another one when it finds a newer recipe.
        guard saveState != .saving else { return }
        saveState = .waiting
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { await save() }
        }
    }

    /// Saves after a failure. The edit on screen wins, also over a change made somewhere else.
    @discardableResult
    func saveAgain() async -> Bool {
        if let latest = try? await client.develop(photo.id, as: DevelopRecipe.self), latest.dataId == dataID {
            updatedAt = latest.updatedAt
        }
        return await save()
    }

    /// Saves now, and again if the recipe changed meanwhile.
    @discardableResult
    func save() async -> Bool {
        while saveState == .saving {
            try? await Task.sleep(for: .milliseconds(20))
        }
        saveTask = nil
        while needsSave {
            let sent = recipe
            saveState = .saving
            do {
                let saved = try await client.saveDevelop(sent, for: photo, expectedUpdatedAt: updatedAt, dataID: dataID)
                updatedAt = saved.updatedAt
                savedRecipe = sent
            } catch {
                saveState = .failed(error.localizedDescription)
                return false
            }
        }
        saveState = .saved
        didSave?(self)
        return true
    }
}

/// The develop view's state: the open photo, its local original, and its export.
@MainActor @Observable
final class DevelopModel {
    enum Phase: Equatable {
        case idle
        case unsupported
        case waiting
        case downloading(LocalOriginal)
        case opening
        case ready
        case failed(String)
    }

    private(set) var photo: Photo?
    private(set) var phase = Phase.idle
    private(set) var session: DevelopSession?
    private(set) var renderer: DevelopRenderer?
    /// The first drawn frame replaces the camera's preview.
    private(set) var hasDrawn = false
    /// The last photo stays on screen for the moment that a photo developed ahead of time needs to appear.
    private(set) var holdsLastPhoto = false
    var comparing = false
    var zoom: CGFloat = 1
    /// The open crop tool.
    private(set) var cropEditor: CropEditor?
    private(set) var histogram: DevelopHistogram?
    /// Screen pixels for each photo pixel, reported by the canvas.
    var displayScale: CGFloat = 0
    /// The canvas size in device pixels, so the first decode already fits the window.
    @ObservationIgnored var canvasSize = CGSize(width: 2048, height: 2048)

    var showingExport = false
    private(set) var isExporting = false
    private(set) var exportError: String?
    private(set) var exportedFile: URL?
    var exportOptions: DevelopExportOptions {
        didSet { preferences.set(try? JSONEncoder().encode(exportOptions), forKey: "developExportOptions") }
    }
    var exportFolder: URL? {
        didSet { preferences.set(exportFolder?.path, forKey: "developExportFolder") }
    }

    /// Edits not yet saved stay here after the view moves to another photo.
    private var sessions: [Int: DevelopSession] = [:]
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private let shelf = DevelopShelf()
    @ObservationIgnored private var aheadTask: Task<Void, Never>?
    /// Empties the shelf a while after the develop view closes.
    @ObservationIgnored private var clearTask: Task<Void, Never>?
    /// The local originals of photos that were developed.
    @ObservationIgnored private var originals: [Int: URL] = [:]
    @ObservationIgnored private let memoryPressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    @ObservationIgnored private let client: LibraryClient
    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored var didSave: ((Int, Bool) -> Void)?
    /// Reports something about a photo that the view has already left.
    @ObservationIgnored var notify: ((String) -> Void)?
    @ObservationIgnored private var exportTask: Task<Void, Never>?

    init(client: LibraryClient, preferences: UserDefaults) {
        self.client = client
        self.preferences = preferences
        exportOptions = preferences.data(forKey: "developExportOptions")
            .flatMap { try? JSONDecoder().decode(DevelopExportOptions.self, from: $0) } ?? DevelopExportOptions()
        exportFolder = preferences.string(forKey: "developExportFolder").map { URL(fileURLWithPath: $0, isDirectory: true) }
        memoryPressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.aheadTask?.cancel()
                self.shelf.removeAll(except: self.renderer)
            }
        }
        memoryPressure.activate()
    }

    isolated deinit { memoryPressure.cancel() }

    var recipe: DevelopRecipe { session?.recipe ?? .neutral }
    var camera: CameraSettings? { renderer?.info.camera }
    var canEdit: Bool { phase == .ready && session != nil }
    /// The zoom that shows each photo pixel on one screen pixel, or twice the fit for a small photo.
    var fullSizeZoom: CGFloat {
        guard displayScale > 0 else { return 2 }
        let full = zoom / displayScale
        return full > 1.01 ? full : 2
    }
    var hasUnsavedEdits: Bool { sessions.values.contains(where: \.needsSave) }
    /// Failed saves of photos that are no longer open.
    var unsavedElsewhere: [DevelopSession] {
        sessions.values.filter { session in
            guard session.photo.id != photo?.id, case .failed = session.saveState else { return false }
            return true
        }.sorted { $0.photo.name < $1.photo.name }
    }

    /// Opens a photo and asks for the next ones ahead of time.
    func open(_ photo: Photo, next: [Photo], dataID: String?) {
        guard photo.id != self.photo?.id || phase.isFailure else { return }
        let staysUp = hasDrawn && photo.isRAW && dataID != nil && originals[photo.id].map(shelf.isReady) == true
        leavePhoto()
        clearTask?.cancel()
        self.photo = photo
        if staysUp { holdLastPhoto() }
        guard photo.isRAW else { phase = .unsupported; return }
        guard let dataID else { phase = .failed("The library is not connected."); return }
        phase = .waiting
        let ids = [photo.id] + next.filter(\.isRAW).prefix(2).map(\.id)
        openTask = Task {
            do {
                // Reading the settings before a running save ends would bring back the old ones.
                if let kept = sessions[photo.id], kept.needsSave { await kept.save() }
                try Task.checkCancellation()
                async let settings = client.develop(photo.id, as: DevelopRecipe.self)
                let url = try await original(ids, dataID: dataID)
                let saved = try await settings
                guard saved.dataId == dataID else {
                    throw LibraryError.server("The library connection changed. Close the develop view and open it again.")
                }
                // The view may have moved to another photo, whose state must stay.
                try Task.checkCancellation()
                phase = .opening
                let session = resume(photo, saved: saved)
                let renderer = try await shelf.open(url, recipe: session.recipe, canvas: canvasSize)
                originals[photo.id] = url
                self.renderer = renderer
                followHistogram(of: renderer)
                self.session = session
                phase = .ready
                developAhead(next.first(where: \.isRAW), dataID: dataID)
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription) }
            }
        }
    }

    /// Develops the photo that probably comes next while the open one is shown. It only uses an original
    /// that `open` has already asked for, and it never holds back the open photo.
    private func developAhead(_ next: Photo?, dataID: String) {
        aheadTask = Task {
            // Paging quickly through many photos should not decode each of them.
            try? await Task.sleep(for: .milliseconds(150))
            if let next, !Task.isCancelled, let url = await localOriginal(next.id),
               let saved = try? await client.develop(next.id, as: DevelopRecipe.self), saved.dataId == dataID, !Task.isCancelled {
                let unsaved = sessions[next.id].flatMap { $0.needsSave ? $0.recipe : nil }
                await shelf.prepare(url, recipe: unsaved ?? saved.recipe ?? .neutral, canvas: canvasSize)
                originals[next.id] = url
            }
            // Other decodes can push the open photo out of the RAW engine.
            guard !Task.isCancelled, let renderer, session?.isAdjusting == false else { return }
            await renderer.warm()
        }
    }

    /// Waits for a copy that already runs. Nil when there is none.
    private func localOriginal(_ id: Int) async -> URL? {
        while !Task.isCancelled {
            guard let state = try? await client.originals([id]).first, state.assetId == id else { return nil }
            if let url = state.fileURL { return url }
            guard state.status != .failed, state.status != .missing else { return nil }
            try? await Task.sleep(for: .seconds(1))
        }
        return nil
    }

    private func holdLastPhoto() {
        holdsLastPhoto = true
        let id = photo?.id
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            if photo?.id == id { holdsLastPhoto = false }
        }
    }

    func retry(next: [Photo], dataID: String?) {
        guard let photo, phase.isFailure else { return }
        open(photo, next: next, dataID: dataID)
    }

    func close() {
        leavePhoto()
        photo = nil
        phase = .idle
        // Closing and opening the view again to compare is common, and should not decode again.
        clearTask?.cancel()
        clearTask = Task {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { shelf.removeAll() }
        }
    }

    private func leavePhoto() {
        openTask?.cancel()
        openTask = nil
        aheadTask?.cancel()
        aheadTask = nil
        if let renderer { shelf.leave(renderer, recipe: recipe, canvas: canvasSize) }
        renderer = nil
        holdsLastPhoto = false
        if let session {
            session.endAdjusting()
            Task {
                if await !session.save() {
                    notify?("Edits to \(session.photo.name) are not saved yet. Open it in Develop to save them again.")
                }
                prune()
            }
        }
        session = nil
        hasDrawn = false
        comparing = false
        cropEditor = nil
        histogram = nil
        zoom = 1
        showingExport = false
        exportError = nil
        exportedFile = nil
    }

    /// Unsaved work wins over the stored copy; its save then reports a conflict instead of hiding it.
    private func resume(_ photo: Photo, saved: SavedDevelop<DevelopRecipe>) -> DevelopSession {
        if let kept = sessions[photo.id], kept.dataID == saved.dataId,
           kept.needsSave || kept.updatedAt == saved.updatedAt { return kept }
        let session = DevelopSession(photo: photo, saved: saved, client: client)
        session.didSave = { [weak self] session in self?.didSave?(session.photo.id, !session.recipe.isNeutral) }
        sessions[photo.id] = session
        return session
    }

    /// Undo history stays for recent photos only.
    private func prune() {
        guard sessions.count > 20 else { return }
        for (id, session) in sessions where !session.needsSave && id != photo?.id { sessions[id] = nil }
    }

    /// The original's copy on this Mac, downloaded first when it is missing.
    private func original(_ ids: [Int], dataID: String) async throws -> URL {
        var state = try await client.requestOriginals(ids, dataID: dataID).first
        while true {
            try Task.checkCancellation()
            guard let current = state, current.assetId == ids[0] else { throw LibraryError.invalidResponse }
            if let url = current.fileURL { return url }
            if current.status == .failed { throw LibraryError.server(current.error ?? "The original could not be copied.") }
            phase = current.status == .downloading ? .downloading(current) : .waiting
            try await Task.sleep(for: .milliseconds(250))
            // Something else replaced the work list, so this photo asks for its place again.
            state = current.status == .missing
                ? try await client.requestOriginals(ids, dataID: dataID).first
                : try await client.originals([ids[0]]).first
        }
    }

    private func followHistogram(of renderer: DevelopRenderer) {
        renderer.onHistogram { [weak self, weak renderer] histogram in
            Task { @MainActor in
                if let self, let renderer, self.renderer === renderer { self.histogram = histogram }
            }
        }
    }

    func drew(_ result: Result<Bool, any Error>, renderer: DevelopRenderer) {
        guard renderer === self.renderer else { return }
        switch result {
        case .success(true):
            if !hasDrawn { hasDrawn = true }
            if holdsLastPhoto { holdsLastPhoto = false }
        case .success(false): break
        case .failure(let error): phase = .failed(error.localizedDescription)
        }
    }

    // MARK: Editing

    func value(of setting: DevelopSetting) -> Double {
        guard let camera else { return 0 }
        return recipe.value(of: setting, camera: camera)
    }

    func set(_ setting: DevelopSetting, to value: Double) {
        guard canEdit, let session, let camera else { return }
        var next = session.recipe
        next.set(setting, to: value, camera: camera)
        comparing = false
        session.change(next)
    }

    func reset(_ setting: DevelopSetting) {
        guard canEdit, let session, let camera else { return }
        var next = session.recipe
        next.reset(setting, camera: camera)
        session.change(next)
    }

    func resetWhiteBalance() {
        guard canEdit, let session else { return }
        var next = session.recipe
        next.whiteBalance = nil
        session.change(next)
    }

    func resetAll() {
        guard canEdit else { return }
        session?.change(.neutral)
        syncCropEditor()
    }

    func undo() {
        session?.undo()
        syncCropEditor()
    }

    func redo() {
        session?.redo()
        syncCropEditor()
    }

    /// Changes the settings of the open photo as one undo step. The crop stays.
    func paste(_ settings: DevelopRecipe) {
        guard canEdit, let session else { return }
        comparing = false
        session.change(settings.keepingCrop(of: session.recipe))
        syncCropEditor()
    }

    /// Saves new settings for a photo that does not have to be open. Returns what it changed.
    func replaceSettings(of photo: Photo, dataID: String, with next: (DevelopRecipe) -> DevelopRecipe) async throws -> DevelopChange? {
        if let kept = sessions[photo.id], kept.needsSave { await kept.save() }
        let saved = try await client.develop(photo.id, as: DevelopRecipe.self)
        guard saved.dataId == dataID else { throw LibraryError.server("The library connection changed.") }
        let session = resume(photo, saved: saved)
        let before = session.recipe
        let after = next(before)
        guard after != before else { return nil }
        session.replace(after)
        if session === self.session { syncCropEditor() }
        guard await session.save() else {
            var reason = "The settings could not be saved."
            if case .failed(let message) = session.saveState { reason = message }
            // The message says that this photo did not change, so it must not save the paste later.
            session.replace(before)
            throw LibraryError.server(reason)
        }
        prune()
        return DevelopChange(photo: photo, before: before, after: after)
    }

    // MARK: Crop

    func toggleCropping() {
        if cropEditor != nil { finishCropping(); return }
        guard canEdit, let session, let renderer else { return }
        comparing = false
        zoom = 1
        cropEditor = CropEditor(crop: session.recipe.crop, photo: renderer.info.pixelSize)
    }

    func finishCropping() {
        session?.endAdjusting()
        cropEditor = nil
    }

    func chooseCropShape(_ shape: CropShape) { changeCrop { $0.choose(shape) } }
    func turnCropShape() { changeCrop { $0.turnShape() } }
    func straighten(_ angle: Double) { changeCrop { $0.straighten(angle) } }

    func dragCrop(_ handle: CropHandle?, from start: DevelopCrop, by distance: CGSize) {
        changeCrop { $0.drag(handle, from: start, by: distance) }
    }

    func resetCrop() {
        guard canEdit, let session else { return }
        var next = session.recipe
        next.crop = nil
        session.change(next)
        syncCropEditor()
    }

    private func changeCrop(_ change: (inout CropEditor) -> Void) {
        guard canEdit, let session, var editor = cropEditor else { return }
        change(&editor)
        cropEditor = editor
        comparing = false
        var next = session.recipe
        next.crop = editor.crop.isFull ? nil : editor.crop
        session.change(next)
    }

    /// Undo and reset change the crop behind the open tool.
    private func syncCropEditor() {
        guard let editor = cropEditor, editor.crop != recipe.crop ?? .full else { return }
        cropEditor = CropEditor(crop: recipe.crop, photo: editor.photo)
    }

    // MARK: Quitting

    var isBusy: Bool { hasUnsavedEdits || isExporting }

    /// Saves every waiting edit and lets a running export finish.
    func finishWork() async {
        for session in Array(sessions.values) where session.needsSave {
            session.endAdjusting()
            await session.save()
        }
        await exportTask?.value
    }

    // MARK: Export

    func chooseExportFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = exportFolder
        panel.prompt = "Choose"
        panel.message = "Choose where finished photos go"
        if panel.runModal() == .OK { exportFolder = panel.url }
        // The folder panel closes the popover behind it.
        Task { showingExport = canEdit }
    }

    func confirmExport() {
        guard exportFolder != nil, !isExporting else { return }
        showingExport = false
        export()
    }

    func export() {
        guard canEdit, !isExporting, let photo, let renderer, let exportFolder else { return }
        isExporting = true
        exportError = nil
        exportedFile = nil
        let name = (photo.name as NSString).deletingPathExtension
        let (recipe, options, source) = (recipe, exportOptions, renderer.url)
        exportTask = Task {
            defer { isExporting = false }
            do {
                let file = try await DevelopExport.write(source, recipe: recipe, options: options, name: name, to: exportFolder)
                if self.photo?.id == photo.id { exportedFile = file } else { notify?("Exported \(file.lastPathComponent)") }
            } catch {
                if self.photo?.id == photo.id { exportError = error.localizedDescription } else {
                    notify?("\(photo.name) was not exported. \(error.localizedDescription)")
                }
            }
        }
    }
}

extension DevelopModel.Phase {
    var isFailure: Bool { if case .failed = self { true } else { false } }
}

extension LibraryModel {
    /// The develop view works on the previewed photo, so paging and rating keep working in it.
    func startDeveloping() {
        guard service.isConnected else { return }
        if previewPhoto == nil { previewSelection() }
        guard previewPhoto != nil else { return }
        developing = true
    }

    func toggleDeveloping() {
        if developing { developing = false } else { startDeveloping() }
    }

    /// Called when the mode or the previewed photo changes.
    func updateDevelopedPhoto() {
        guard developing, let photo = previewPhoto else {
            develop.close()
            return
        }
        develop.open(photo, next: upcoming(from: photo, after: develop.photo), dataID: service.identity?.dataId)
    }

    func retryDeveloping() {
        guard let photo = develop.photo else { return }
        develop.retry(next: upcoming(from: photo), dataID: service.identity?.dataId)
    }

    /// The next photos in the direction in which the view moves.
    private func upcoming(from photo: Photo, after last: Photo? = nil) -> [Photo] {
        guard let index = position(of: photo.id) else { return [] }
        if let last, photos.indices.contains(index + 1), photos[index + 1].id == last.id {
            return photos[max(0, index - 2)..<index].reversed()
        }
        return Array(photos[(index + 1)...].prefix(2))
    }
}

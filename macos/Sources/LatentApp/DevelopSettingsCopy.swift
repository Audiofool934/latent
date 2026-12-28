import LatentCore
import LatentDevelop

extension DevelopRecipe {
    /// A crop belongs to its own photo, so copied settings never bring one along.
    func keepingCrop(of other: DevelopRecipe) -> DevelopRecipe {
        var result = self
        result.crop = other.crop
        return result
    }
}

extension LibraryModel {
    var canCopySettings: Bool {
        guard service.isConnected, !showingSequences else { return false }
        if developing { return develop.canEdit }
        return previewPhoto?.isRAW ?? (selectedPhoto?.isRAW == true)
    }

    var canPasteSettings: Bool {
        guard copiedSettings != nil, !pastingSettings, workspaceWritable, !showingSequences else { return false }
        return developing ? develop.canEdit : gradingPhotos.contains(where: \.isRAW)
    }

    func copySettings() {
        guard canCopySettings, let photo = previewPhoto ?? selectedPhoto else { return }
        if developing {
            keepCopy(of: develop.recipe, from: photo)
            return
        }
        let dataID = service.identity?.dataId
        Task {
            do {
                let saved = try await client.develop(photo.id, as: DevelopRecipe.self)
                guard saved.dataId == dataID, service.identity?.dataId == dataID else { return }
                keepCopy(of: saved.recipe ?? .neutral, from: photo)
            } catch { showNotice("The settings of \(photo.name) could not be read. \(error.localizedDescription)") }
        }
    }

    private func keepCopy(of recipe: DevelopRecipe, from photo: Photo) {
        copiedSettings = recipe.keepingCrop(of: .neutral)
        showNotice("Copied the settings of \(photo.name), without its crop")
    }

    func pasteSettings() {
        guard canPasteSettings, let copiedSettings, let dataID = service.identity?.dataId else { return }
        if developing {
            develop.paste(copiedSettings)
            return
        }
        let targets = gradingPhotos.filter(\.isRAW)
        let skipped = gradingPhotos.count - targets.count
        pastingSettings = true
        Task {
            let (changes, failure) = await replaceSettings(of: targets, dataID: dataID) { _, recipe in
                copiedSettings.keepingCrop(of: recipe)
            }
            pastingSettings = false
            if !changes.isEmpty {
                edits.record(EditStep(change: .develop(changes), dataID: dataID, stamp: EditClock.next()))
            }
            if let failure { showNotice(failure); return }
            let count = targets.count == 1 ? targets[0].name : "\(targets.count.formatted()) photos"
            showNotice("Pasted settings to \(count)" + (skipped == 0 ? "" : ". Skipped \(skipped.formatted()) that are not RAW."))
        }
    }

    /// Undo and redo for pasted settings. Saving takes time, so the result arrives as a notice.
    func applyDevelopChanges(_ changes: [DevelopChange], forward: Bool) -> Bool {
        guard !pastingSettings, workspaceWritable, let dataID = service.identity?.dataId else { return false }
        let targets = Dictionary(changes.map { ($0.photo.id, forward ? $0.after : $0.before) }, uniquingKeysWith: { $1 })
        pastingSettings = true
        Task {
            let (_, failure) = await replaceSettings(of: changes.map(\.photo), dataID: dataID) { photo, recipe in
                targets[photo.id] ?? recipe
            }
            pastingSettings = false
            if let failure { showNotice(failure) }
        }
        return true
    }

    /// One failure does not stop the others; the message counts them and gives the first reason.
    private func replaceSettings(of photos: [Photo], dataID: String,
                                 with next: (Photo, DevelopRecipe) -> DevelopRecipe) async -> ([DevelopChange], String?) {
        var changes: [DevelopChange] = []
        var failures: [(Photo, any Error)] = []
        for (index, photo) in photos.enumerated() {
            if index > 0, index.isMultiple(of: 25) {
                showNotice("Changing settings: \(index.formatted()) of \(photos.count.formatted()) photos")
            }
            do {
                if let change = try await develop.replaceSettings(of: photo, dataID: dataID, with: { next(photo, $0) }) {
                    changes.append(change)
                }
            } catch { failures.append((photo, error)) }
        }
        guard let first = failures.first else { return (changes, nil) }
        return (changes, failures.count == 1
            ? "The settings of \(first.0.name) were not changed. \(first.1.localizedDescription)"
            : "\(failures.count.formatted()) of \(photos.count.formatted()) photos were not changed. \(first.1.localizedDescription)")
    }
}

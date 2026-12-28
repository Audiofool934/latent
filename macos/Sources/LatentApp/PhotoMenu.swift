import AppKit
import LatentCore

/// The right-click menu of a photo, the same in the gallery and in the preview.
@MainActor enum PhotoMenu {
    static func make(for model: LibraryModel) -> NSMenu? {
        let photos = model.gradingPhotos
        guard model.service.isConnected, let photo = photos.first else { return nil }
        let single = photos.count == 1
        let editable = model.workspaceWritable
        let menu = NSMenu()
        menu.autoenablesItems = false

        if model.previewPhoto == nil {
            menu.add(single ? "Open Preview" : "Preview \(photos.count.formatted()) Photos", key: " ") { model.previewSelection() }
        } else {
            menu.add("Back to Gallery", key: " ") { model.previewPhoto = nil }
        }
        menu.add(model.developing ? "Close Develop" : "Develop", key: "d", enabled: single && photo.isRAW) { model.toggleDeveloping() }
        menu.addItem(.separator())

        let ratings = Set(photos.map { $0.rating ?? 0 })
        menu.addSubmenu("Rating", enabled: editable) { submenu in
            for rating in 0...5 {
                submenu.add(rating == 0 ? "None" : String(repeating: "★", count: rating), key: String(rating),
                            checked: ratings == [rating]) { model.rateSelection(rating) }
            }
        }
        let flags = Set(photos.map { $0.flag ?? .unmarked })
        menu.addSubmenu("Flag", enabled: editable) { submenu in
            submenu.add("Picked", key: "q", checked: flags == [.pick]) { model.annotate(ids: photos.map(\.id), flag: .pick) }
            submenu.add("Rejected", key: "r", checked: flags == [.reject]) { model.annotate(ids: photos.map(\.id), flag: .reject) }
            submenu.add("Unmarked", key: "u", checked: flags == [.unmarked]) { model.annotate(ids: photos.map(\.id), flag: .unmarked) }
        }
        menu.addSubmenu("Add to Sequence", enabled: editable && !model.isSaving) { submenu in
            addSequences(in: nil, to: submenu, model: model)
            if submenu.numberOfItems > 0 { submenu.addItem(.separator()) }
            submenu.add("New Sequence…") { model.openSequenceEditorForSelection() }
        }
        if let sequence = model.activeSequence, sequence.smartFilters == nil {
            menu.add("Remove from Sequence", enabled: single && editable && !model.isSaving) { model.removeSelectedFromSequence() }
        }
        menu.addItem(.separator())

        menu.add("Copy Develop Settings", enabled: single && model.canCopySettings) { model.copySettings() }
        menu.add("Paste Develop Settings", enabled: model.canPasteSettings) { model.pasteSettings() }
        menu.addItem(.separator())

        menu.add("Find Similar Photos", enabled: single) { model.findSimilar() }
        menu.add("Edit in PhotoLab", enabled: editable && !model.editingBusy && !model.batches.contains(where: \.transferring)) {
            model.beginEditing()
        }
        menu.add("Curator Notes…", enabled: single) { model.openCurator() }
        menu.add("Copy Source Path", enabled: single) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(photo.remotePath, forType: .string)
        }
        menu.addItem(.separator())
        menu.add(single ? "Move to Trash…" : "Move \(photos.count.formatted()) Photos to Trash…", enabled: model.canTrashSelection) {
            model.requestTrashSelection()
        }
        return menu
    }

    private static func addSequences(in folderID: String?, to menu: NSMenu, model: LibraryModel) {
        for item in model.sequenceHierarchy.contents(of: folderID) {
            switch item {
            case .folder(let folder):
                menu.addSubmenu(folder.name) { addSequences(in: folder.id, to: $0, model: model) }
            case .sequence(let sequence) where sequence.smartFilters == nil:
                menu.add(sequence.name) { model.addSelected(to: sequence) }
            case .sequence: break
            }
        }
    }
}

/// A menu item that runs a closure. The item owns it, because a menu keeps only a weak target.
@MainActor private final class ActionItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(runAction), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }
    @objc private func runAction() { run() }
}

private extension NSMenu {
    /// The key is shown as a reminder. The window handles it, so the menu does not have to be open.
    @MainActor func add(_ title: String, key: String = "", enabled: Bool = true, checked: Bool = false, run: @escaping () -> Void) {
        let item = ActionItem(title, run: run)
        item.keyEquivalent = key
        item.keyEquivalentModifierMask = []
        item.isEnabled = enabled
        item.state = checked ? .on : .off
        addItem(item)
    }

    @MainActor func addSubmenu(_ title: String, enabled: Bool = true, build: (NSMenu) -> Void) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        build(submenu)
        item.submenu = submenu
        item.isEnabled = enabled && submenu.numberOfItems > 0
        addItem(item)
    }
}

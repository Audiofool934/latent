import AppKit
import LatentCore
import SwiftUI

/// One window-scoped path serves the gallery and inline preview without intercepting text input.
struct GalleryKeyboard: NSViewRepresentable {
    var model: LibraryModel

    func makeNSView(context: Context) -> KeyboardView { KeyboardView(model: model) }
    func updateNSView(_ view: KeyboardView, context: Context) { view.model = model }
    static func dismantleNSView(_ view: KeyboardView, coordinator: ()) { view.stop() }

    @MainActor final class KeyboardView: NSView {
        var model: LibraryModel
        private var monitor: Any?

        init(model: LibraryModel) { self.model = model; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let handled = MainActor.assumeIsolated { self?.handleKey(event) ?? false }
                return handled ? nil : event
            }
        }

        /// The window monitor's decision for one key; a handled key does not continue to the responder chain.
        func handleKey(_ event: NSEvent) -> Bool {
            guard event.window === window else { return false }
            if event.keyCode == 53, model.sequenceDrag.payload != nil {
                model.sequenceDrag.cancel()
                return true
            }
            guard window?.attachedSheet == nil,
                  !(window?.firstResponder is NSTextView),
                  !(window?.firstResponder is NSTextField),
                  !model.showingEditing, !model.showingPhotoCaption, !model.showingImports, !model.showingShortcuts,
                  model.sequenceEditor == nil,
                  !model.showingSequences else { return false }
            if model.develop.showingExport {
                // The export panel has no text field, so its keys arrive at this window.
                switch event.keyCode {
                case 53: model.develop.showingExport = false
                case 36, 76: model.develop.confirmExport()
                default: return false
                }
                return true
            }
            return model.handleGalleryKey(event)
        }

        func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
        isolated deinit { stop() }
    }
}

extension LibraryModel {
    func handleGalleryKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        let shift = event.modifierFlags.contains(.shift)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if modifiers == .command { return handleCommandKey(key, code: event.keyCode, shift: shift) }
        guard service.isConnected else { return false }
        if modifiers == .option {
            switch (key, event.keyCode) {
            case ("w", _), (_, 123): stepPeriod(by: -1)
            case ("e", _), (_, 124): stepPeriod(by: 1)
            default: return false
            }
            return true
        }
        guard modifiers.isEmpty else { return false }
        if let rating = Self.ratingKey(key, code: event.keyCode, shift: shift) {
            // A held key would rate every photo that auto-advance brings up.
            if !event.isARepeat { grade(rating: rating, advancing: shift) }
            return true
        }
        switch key {
        case "q": if !event.isARepeat { grade(flag: .pick, advancing: shift) }
        case "r": if !event.isARepeat { grade(flag: .reject, advancing: shift) }
        case "u": if !event.isARepeat { grade(flag: .unmarked, advancing: shift) }
        case "a": if !event.isARepeat { toggleAutoAdvance() }
        case "d": if !event.isARepeat { toggleDeveloping() }
        case "z" where previewPhoto != nil: if !event.isARepeat { toggleCloseUp() }
        case "?": showingShortcuts = true
        case "\\" where developing: develop.comparing.toggle()
        case "c" where developing: develop.toggleCropping()
        case "w": stepPhoto(by: -1, extending: shift)
        case "e": stepPhoto(by: 1, extending: shift)
        default:
            switch event.keyCode {
            case 49: togglePreview()
            case 36 where developing && develop.cropEditor != nil,
                 53 where developing && develop.cropEditor != nil: develop.finishCropping()
            case 36: previewSelection()
            case 53 where developing: developing = false
            case 53 where previewPhoto != nil: previewPhoto = nil
            case 53:
                guard selectedIDs.count > 1, let selectedID else { return false }
                selectPhoto(selectedID)
            case 123: stepPhoto(by: -1, extending: shift)
            case 124: stepPhoto(by: 1, extending: shift)
            case 126 where previewPhoto == nil: stepRow(up: true, extending: shift)
            case 125 where previewPhoto == nil: stepRow(up: false, extending: shift)
            case 116 where previewPhoto == nil: stepPage(up: true, extending: shift)
            case 121 where previewPhoto == nil: stepPage(up: false, extending: shift)
            case 115 where previewPhoto == nil: stepToEdge(first: true, extending: shift)
            case 119 where previewPhoto == nil: stepToEdge(first: false, extending: shift)
            default: return false
            }
        }
        return true
    }

    private func handleCommandKey(_ key: String, code: UInt16, shift: Bool) -> Bool {
        switch key {
        case "z": if shift { redoLastEdit() } else { undoLastEdit() }
        case "a" where !shift && previewPhoto == nil: selectAllPhotos()
        // The menu shows ⌘+, which needs Shift on most keyboards.
        case "=": zoomIn()
        default:
            guard code == 51, service.isConnected else { return false }
            requestTrashSelection()
        }
        return true
    }

    /// Shift turns a digit into a symbol, so its place on the keyboard decides then.
    private static func ratingKey(_ key: String, code: UInt16, shift: Bool) -> Int? {
        if let rating = Int(key), (0...5).contains(rating) { return rating }
        return shift ? [29: 0, 18: 1, 19: 2, 20: 3, 21: 4, 23: 5][code] : nil
    }

    // MARK: Grading

    /// Rates, then moves on when the person asked for that. Only a new mark on one photo moves on.
    func grade(rating: Int, advancing: Bool = false) {
        let photos = gradingPhotos
        rateSelection(rating)
        if rating > 0 { advance(after: photos, asked: advancing) }
    }

    func grade(flag: PhotoFlag, advancing: Bool = false) {
        let photos = gradingPhotos
        flagSelection(flag)
        guard photos.count == 1, Self.nextFlag(current: photos[0].flag ?? .unmarked, action: flag) != .unmarked else { return }
        advance(after: photos, asked: advancing)
    }

    private func advance(after photos: [Photo], asked: Bool) {
        guard asked || advancesAfterGrading, photos.count == 1, workspaceWritable else { return }
        stepPhoto(by: 1)
    }

    func toggleAutoAdvance() {
        advancesAfterGrading.toggle()
        showNotice(advancesAfterGrading ? "Auto-advance is on: rating or flagging opens the next photo" : "Auto-advance is off")
    }

    // MARK: Zoom

    /// The same keys and menu items change the photo when one is open, and the thumbnails otherwise.
    func zoomIn() { zoom(by: 1.5, thumbnails: 30) }
    func zoomOut() { zoom(by: 1 / 1.5, thumbnails: -30) }

    private func zoom(by factor: CGFloat, thumbnails: Double) {
        if developing {
            guard develop.canEdit, develop.cropEditor == nil else { return }
            develop.zoom = max(1, develop.zoom * factor)
        } else if previewPhoto != nil {
            previewZoom = min(PhotoPreviewGeometry.maximumZoom, max(1, previewZoom * factor))
        } else if !showingSequences { resizeThumbnails(by: thumbnails) }
    }

    func zoomToFit() {
        if developing { develop.zoom = 1 } else { previewZoom = 1 }
    }

    /// Fit, or close enough to judge focus.
    func toggleCloseUp() {
        if developing {
            guard develop.canEdit, develop.cropEditor == nil else { return }
            develop.zoom = develop.zoom > 1 ? 1 : develop.fullSizeZoom
        } else { previewZoom = previewZoom > 1 ? 1 : 2 }
    }
}

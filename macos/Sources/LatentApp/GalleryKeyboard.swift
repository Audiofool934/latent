import AppKit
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
                  !model.showingEditing, !model.showingPhotoCaption, !model.showingImports,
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
        if service.isConnected, event.keyCode == 51,
           event.modifierFlags.intersection([.command, .control, .option]) == .command {
            requestTrashSelection()
            return true
        }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if developing, key == "z", event.modifierFlags.intersection([.command, .control, .option]) == .command {
            if event.modifierFlags.contains(.shift) { develop.redo() } else { develop.undo() }
            return true
        }
        guard service.isConnected,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if let rating = Int(key), (0...5).contains(rating) { rateSelection(rating); return true }
        switch key {
        case "q": flagSelection(.pick)
        case "r": flagSelection(.reject)
        case "d": toggleDeveloping()
        case "\\" where developing: develop.comparing.toggle()
        case "c" where developing: develop.toggleCropping()
        case "w": stepPhoto(by: -1, extending: event.modifierFlags.contains(.shift))
        case "e": stepPhoto(by: 1, extending: event.modifierFlags.contains(.shift))
        default:
            switch event.keyCode {
            case 49: togglePreview()
            case 36 where developing && develop.cropEditor != nil,
                 53 where developing && develop.cropEditor != nil: develop.finishCropping()
            case 36: previewSelection()
            case 53 where developing: developing = false
            case 53: guard previewPhoto != nil else { return false }; previewPhoto = nil
            case 123: stepPhoto(by: -1, extending: event.modifierFlags.contains(.shift))
            case 124: stepPhoto(by: 1, extending: event.modifierFlags.contains(.shift))
            default: return false
            }
        }
        return true
    }
}

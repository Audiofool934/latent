import AppKit
import CryptoKit
import LatentCore
import SwiftUI

@main
struct LatentApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: LibraryModel

    init() {
        let process = ProcessInfo.processInfo
        let endpoint = process.argument(after: "--server-url")
            ?? process.environment["LATENT_SERVER_URL"] ?? "http://127.0.0.1:8766"
        let preferences = process.argument(after: "--settings-suite").flatMap(UserDefaults.init(suiteName:)) ?? .standard
        let client: LibraryClient
        let launchConfiguration: ServiceLaunchConfiguration?
        do {
            guard let url = URL(string: endpoint) else { throw LibraryError.invalidServer }
            client = try LibraryClient(baseURL: url)
            launchConfiguration = try ServiceLaunchConfiguration.from(arguments: process.arguments,
                environment: process.environment,
                bundledConfigurationURL: Bundle.main.url(forResource: "LocalService", withExtension: "json"))
        } catch {
            // A launch configuration error should be visible rather than connecting to a different service.
            FileHandle.standardError.write(Data("Latent: \(error.localizedDescription)\n".utf8))
            exit(2)
        }
        let draftURL: URL
        if let path = process.argument(after: "--annotation-drafts") {
            guard path.hasPrefix("/") else {
                FileHandle.standardError.write(Data("Latent: --annotation-drafts requires an absolute path\n".utf8))
                exit(2)
            }
            draftURL = URL(fileURLWithPath: path)
        } else {
            let namespace = process.argument(after: "--settings-suite") ?? "standard"
            let key = SHA256.hash(data: Data(namespace.utf8)).map { String(format: "%02x", $0) }.joined()
            draftURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Latent/pending-edits/\(key).json")
        }
        _model = State(initialValue: LibraryModel(client: client, preferences: preferences,
            service: ServiceConnection(client: client, configuration: launchConfiguration),
            annotationStore: FileAnnotationDraftStore(url: draftURL)))
    }

    var body: some Scene {
        Window("Latent", id: "library") {
            LibraryView(model: model)
                .frame(minWidth: 960, minHeight: 640)
                .task {
                    delegate.stopService = { model.shutdownService() }
                    delegate.hasUndurableEdits = { model.annotationQueue.hasUndurableEdits || model.develop.hasUnsavedEdits }
                    delegate.isDeveloping = { model.develop.isBusy }
                    delegate.finishDeveloping = { await model.develop.finishWork() }
                    await model.start()
                }
        }
        .defaultSize(width: 1440, height: 1000)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            // Text fields keep their own undo; everything else shares one history.
            CommandGroup(replacing: .undoRedo) {
                Button(model.undoTitle) { delegate.undo(model) }.keyboardShortcut("z", modifiers: .command)
                Button(model.redoTitle) { delegate.redo(model) }.keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandGroup(after: .textEditing) {
                Button("Search Library") { model.focusSearchRequest = UUID() }
                    .keyboardShortcut("f", modifiers: .command)
            }
            CommandGroup(after: .toolbar) {
                Button("Import photos…") { model.openImports() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                Button("AI search embeddings…") { model.openImports(tab: "embeddings") }
                Divider()
                Button("Locations…") { model.showingLocations = true }
                    .keyboardShortcut(",", modifiers: .command)
                Button("Time-lapse organizer…") { model.showingTimelapses = true }
                Button("Visual motifs…") { model.openMotifs() }
                    .disabled(!model.service.isConnected)
                Divider()
                Button("Refresh Library") { model.refresh() }
                    .keyboardShortcut("r", modifiers: .command)
                Divider()
                Button(model.previewPhoto == nil ? "Larger Thumbnails" : "Zoom In") { model.zoomIn() }
                    .keyboardShortcut("+", modifiers: .command)
                Button(model.previewPhoto == nil ? "Smaller Thumbnails" : "Zoom Out") { model.zoomOut() }
                    .keyboardShortcut("-", modifiers: .command)
                Button("Zoom to Fit") { model.zoomToFit() }
                    .keyboardShortcut("0", modifiers: .command)
                    .disabled(model.previewPhoto == nil)
                Divider()
                Menu("Show Only") {
                    Button("All Photos") { model.showOnly() }.keyboardShortcut("1", modifiers: [.command, .option])
                    Button("Unmarked") { model.showOnly(flag: .unmarked) }.keyboardShortcut("2", modifiers: [.command, .option])
                    Button("Picked") { model.showOnly(flag: .pick) }.keyboardShortcut("3", modifiers: [.command, .option])
                    Button("Rejected") { model.showOnly(flag: .reject) }.keyboardShortcut("4", modifiers: [.command, .option])
                    Button("Starred") { model.showOnly(starred: true) }.keyboardShortcut("5", modifiers: [.command, .option])
                }
                .disabled(!model.canShowOnly)
                Divider()
                Button("Open Preview") { model.previewSelection() }
                    .disabled(model.selectedPhoto == nil)
                Button(model.developing ? "Close Develop" : "Develop") { model.toggleDeveloping() }
                    .disabled(!model.developing && (model.selectedPhoto?.isRAW != true || model.showingSequences))
                Button("Export Photo…") { model.develop.showingExport = true }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(!model.developing || !model.develop.canEdit)
                Toggle("Download RAW of Viewed Cloud Photos", isOn: $model.fetchesViewedOriginals)
                Button(model.showingPhotoInfo ? "Hide Photo Info" : "Show Photo Info") { model.showingPhotoInfo.toggle() }
                    .keyboardShortcut("i", modifiers: .command)
                    .disabled(model.selectedPhoto == nil || model.showingSequences || model.showingEditing || model.showingCurator || model.showingMotifs)
                Button("Find Similar Photos") { model.findSimilar() }
                    .disabled(model.selectedPhoto == nil)
                Button("Curator notes…") { model.openCurator() }
                    .disabled(model.selectedPhoto == nil || !model.service.isConnected)
            }
            CommandMenu("Photo") { PhotoCommands(model: model) }
            CommandMenu("Go") { GoCommands(model: model) }
            CommandGroup(replacing: .help) {
                Button("Keyboard Shortcuts") { model.showingShortcuts = true }
                    .keyboardShortcut("/", modifiers: .command)
            }
        }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    var stopService: (() -> Void)?
    var hasUndurableEdits: (() -> Bool)?
    var isDeveloping: (() -> Bool)?
    var finishDeveloping: (() async -> Void)?

    func undo(_ model: LibraryModel) { if !editsText("undo:") { model.undoLastEdit() } }
    func redo(_ model: LibraryModel) { if !editsText("redo:") { model.redoLastEdit() } }

    /// Sends the command to the text that has the focus. A sheet never changes the photos behind it.
    private func editsText(_ command: String) -> Bool {
        guard let window = NSApp.keyWindow else { return true }
        guard window.firstResponder is NSTextView else { return window.sheetParent != nil || window.attachedSheet != nil }
        NSApp.sendAction(Selector(command), to: nil, from: nil)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard hasUndurableEdits?() == true || isDeveloping?() == true else { return .terminateNow }
        // Develop edits save shortly after a change, and an export takes seconds, so quitting waits.
        Task {
            await finishDeveloping?()
            sender.reply(toApplicationShouldTerminate: hasUndurableEdits?() != true || confirmLosingEdits())
        }
        return .terminateLater
    }

    private func confirmLosingEdits() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Some edits could not be kept on this Mac."
        alert.informativeText = "Keep Latent open and retry saving. Quitting now will lose edits that are only in memory."
        alert.addButton(withTitle: "Keep Latent Open")
        alert.addButton(withTitle: "Quit and Lose Unsaved Edits")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func applicationWillTerminate(_ notification: Notification) { stopService?() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Refresh pinned Dock tiles after an in-place development build.
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
            let icon = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = icon
        }
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

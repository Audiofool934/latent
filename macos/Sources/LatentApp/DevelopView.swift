import AppKit
import LatentCore
import LatentDevelop
import SwiftUI

/// The photo with its develop controls beside it. The review bar below keeps working.
struct DevelopView: View {
    static let panelWidth: CGFloat = 272
    @Bindable var model: LibraryModel
    @Bindable var develop: DevelopModel

    var body: some View {
        HStack(spacing: 0) {
            stage
            DevelopPanel(model: model, develop: develop)
                .frame(width: Self.panelWidth)
        }
        .background(Color(nsColor: GalleryAppearance.canvas))
        .accessibilityElement(children: .contain).accessibilityIdentifier("develop-view")
    }

    private var stage: some View {
        GeometryReader { geometry in
            ZStack {
                if !develop.hasDrawn, !develop.holdsLastPhoto, let photo = develop.photo {
                    CameraPreview(client: model.client, photo: photo)
                }
                if develop.renderer != nil || develop.holdsLastPhoto {
                    DevelopCanvasView(develop: develop, renderer: develop.renderer,
                                      recipe: develop.comparing ? develop.recipe.before : develop.recipe,
                                      zoom: develop.zoom, isCropping: develop.cropEditor != nil,
                                      step: { model.stepPhoto(by: $0) }, close: { model.developing = false },
                                      menu: { PhotoMenu.make(for: model) })
                        .opacity(develop.hasDrawn || develop.holdsLastPhoto ? 1 : 0)
                    if develop.hasDrawn, let editor = develop.cropEditor {
                        CropOverlay(develop: develop, editor: editor)
                    }
                }
                if !develop.holdsLastPhoto { DevelopStatus(model: model, develop: develop) }
            }
            .onChange(of: geometry.size, initial: true) { _, size in
                let scale = NSApp.keyWindow?.backingScaleFactor ?? 2
                develop.canvasSize = CGSize(width: size.width * scale, height: size.height * scale)
            }
        }
        .padding(.leading, LatentStyle.margin).padding(.trailing, 12).padding(.top, 4).padding(.bottom, 34)
        .overlay(alignment: .bottom) { stageFooter.padding(.leading, LatentStyle.margin).padding(.trailing, 12).padding(.bottom, 8) }
        .overlay(alignment: .top) {
            if develop.comparing {
                Text("Before").font(.callout.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 6)
                    .glassEffect(.regular).padding(.top, 24)
            }
        }
    }

    private var stageFooter: some View {
        HStack {
            if let error = model.previewPagingError {
                Text(error).foregroundStyle(LatentStyle.warning)
            } else if let info = develop.renderer?.info {
                let size = develop.recipe.pixelSize(of: info.pixelSize)
                Text("\(info.engine) · \(Int(size.width)) × \(Int(size.height))")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if develop.renderer != nil, develop.cropEditor == nil {
                Text(Double(develop.displayScale).formatted(.percent.precision(.fractionLength(0))))
                    .monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityLabel("Zoom")
                Button("Fit") { develop.zoom = 1 }.disabled(develop.zoom == 1)
                    .help("Fit the whole photo in the window")
                Button("1:1") { develop.zoom *= 1 / max(develop.displayScale, 0.001) }
                    .disabled(abs(develop.displayScale - 1) < 0.001)
                    .help("Show one photo pixel on each screen pixel. Double-click the photo for a chosen spot.")
            }
        }
        .font(.caption).buttonStyle(.borderless).foregroundStyle(.secondary).controlSize(.small).frame(height: 18)
    }
}

/// The camera's own picture, until the RAW file is ready.
private struct CameraPreview: View {
    var client: LibraryClient
    var photo: Photo
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.high).scaledToFit()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: photo.id) {
            image = nil
            guard let url = try? client.mediaURL(photo.previewUrl) else { return }
            image = try? await ImagePipeline.shared.image(at: url, maximumPixelSize: 2048).image
        }
        .accessibilityHidden(true)
    }
}

private struct DevelopStatus: View {
    var model: LibraryModel
    var develop: DevelopModel

    var body: some View {
        switch develop.phase {
        case .idle: EmptyView()
        case .unsupported:
            card { Text("Develop opens RAW files. This photo is not a RAW file.") }
        case .waiting:
            card { progress("Getting the original…") }
        case .downloading(let done, let total):
            card {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Copying the original to this Mac")
                    ProgressView(value: Double(done), total: Double(max(total, 1)))
                    Text("\(PhotoFormatting.bytes(done)) of \(PhotoFormatting.bytes(total))")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }.frame(width: 240)
            }
        case .opening:
            card { progress("Opening the RAW file…") }
        case .ready:
            if !develop.hasDrawn { card { progress("Opening the RAW file…") } }
        case .failed(let message):
            card {
                VStack(alignment: .leading, spacing: 10) {
                    Text(message).fixedSize(horizontal: false, vertical: true)
                    Button("Try again") { model.retryDeveloping() }
                }.frame(maxWidth: 320, alignment: .leading)
            }
        }
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text)
        }
    }

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        content().font(.callout).padding(16)
            // Glass is hard to read over a busy photo.
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
            .accessibilityElement(children: .contain).accessibilityIdentifier("develop-status")
    }
}

private struct DevelopPanel: View {
    var model: LibraryModel
    @Bindable var develop: DevelopModel

    var body: some View {
        VStack(spacing: 0) {
            tools.padding(.leading, 9).padding(.trailing, 16).padding(.top, 2).padding(.bottom, 10)
            HistogramView(develop: develop).padding(.horizontal, 16).padding(.bottom, 12)
            ScrollView {
                Group {
                    if let editor = develop.cropEditor { CropPanel(develop: develop, editor: editor) } else { sliders }
                }
                .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)
            .disabled(!develop.canEdit)
            status.padding(.horizontal, 16).padding(.vertical, 8)
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("develop-panel")
    }

    private var sliders: some View {
        VStack(alignment: .leading, spacing: 22) {
            section("Light", [.exposure, .contrast, .highlights, .shadows, .whites, .blacks])
            section("Color", [.temperature, .tint, .vibrance, .saturation]) {
                if develop.recipe.whiteBalance != nil {
                    Button("As shot") { develop.resetWhiteBalance() }
                        .buttonStyle(.borderless).font(.caption)
                        .help("Return temperature and tint to the camera's values")
                }
            }
            section("Detail", [.sharpness, .noise])
        }
    }

    private var tools: some View {
        HStack(spacing: 2) {
            tool("Undo", symbol: "arrow.uturn.backward", help: "Undo (⌘Z)") { develop.undo() }
                .disabled(develop.session?.undoSteps.isEmpty != false)
            tool("Redo", symbol: "arrow.uturn.forward", help: "Redo (⇧⌘Z)") { develop.redo() }
                .disabled(develop.session?.redoSteps.isEmpty != false)
            tool("Show before", symbol: develop.comparing ? "rectangle.lefthalf.filled" : "rectangle.righthalf.filled",
                 help: "Show the photo before your edits (\\)") { develop.comparing.toggle() }
                .foregroundStyle(develop.comparing ? Color.accentColor : .secondary)
                .disabled(develop.recipe == develop.recipe.before)
            tool("Crop", symbol: "crop", help: "Crop and straighten (C)") { develop.toggleCropping() }
                .foregroundStyle(develop.cropEditor != nil ? Color.accentColor : .secondary)
                .accessibilityIdentifier("develop-crop")
            tool("Reset all settings", symbol: "arrow.counterclockwise", help: "Reset all settings") { develop.resetAll() }
                .disabled(develop.recipe.isNeutral)
            Spacer()
            Button("Export…") { develop.showingExport = true }
                .controlSize(.small)
                .popover(isPresented: $develop.showingExport, arrowEdge: .bottom) { DevelopExportForm(develop: develop) }
                .accessibilityIdentifier("develop-export")
        }
        .disabled(!develop.canEdit)
    }

    private func tool(_ label: String, symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 28, height: 26) }
            .buttonStyle(IconButtonStyle()).foregroundStyle(.secondary).help(help).accessibilityLabel(label)
    }

    private func section(_ title: String, _ settings: [DevelopSetting],
                         @ViewBuilder accessory: () -> some View = { EmptyView() }) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(title).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                accessory()
            }.frame(height: 16)
            ForEach(settings, id: \.self) { DevelopSlider(develop: develop, setting: $0) }
        }
    }

    @ViewBuilder private var status: some View {
        VStack(alignment: .leading, spacing: 6) {
            if develop.isExporting {
                HStack(spacing: 8) { ProgressView().controlSize(.mini); Text("Exporting at full size…") }
            } else if let error = develop.exportError {
                Text("The export failed. \(error)").foregroundStyle(LatentStyle.warning)
            } else if let file = develop.exportedFile {
                HStack {
                    Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                        .buttonStyle(.borderless)
                }
            }
            ForEach(develop.unsavedElsewhere, id: \.photo.id) { session in unsaved(session) }
            if let session = develop.session {
                if case .failed = session.saveState { unsaved(session) }
                else {
                    Text(session.saveState == .saved ? (session.recipe.isNeutral ? "No edits" : "Edits saved") : "Saving…")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .font(.caption).frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
        .accessibilityIdentifier("develop-save-state")
    }

    private func unsaved(_ session: DevelopSession) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if case .failed(let reason) = session.saveState {
                Text("Edits to \(session.photo.name) are not saved. \(reason)").foregroundStyle(LatentStyle.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Save again") { Task { await session.saveAgain() } }.buttonStyle(.borderless)
        }
    }
}

private struct DevelopSlider: View {
    var develop: DevelopModel
    var setting: DevelopSetting

    var body: some View {
        SettingRow(title: setting.title, identifier: "develop-\(setting.rawValue)", value: develop.value(of: setting),
                   neutral: develop.camera.map { DevelopRecipe.neutral.value(of: setting, camera: $0) } ?? 0,
                   isReady: develop.camera != nil,
                   position: setting.position, valueAt: setting.value(at:), text: setting.text, number: setting.number, step: setting.step,
                   set: { develop.set(setting, to: $0) }, reset: { develop.reset(setting) },
                   adjusting: { $0 ? develop.session?.beginAdjusting() : develop.session?.endAdjusting() })
    }
}

/// A label, an editable value, and a slider that fills from its neutral point.
struct SettingRow: View {
    var title: String
    var identifier: String
    var value: Double
    var neutral: Double
    var isReady: Bool
    /// Between a value and its place on the slider, 0...1.
    var position: (Double) -> Double
    var valueAt: (Double) -> Double
    var text: (Double) -> String
    var number: (String) -> Double?
    var step: Double
    var set: (Double) -> Void
    var reset: () -> Void
    var adjusting: (Bool) -> Void
    @State private var typed = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 1) {
            HStack {
                Text(title)
                    .foregroundStyle(value == neutral ? .secondary : .primary)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2, perform: reset)
                    .help("Double-click to reset")
                Spacer()
                TextField(title, text: $typed, prompt: Text(verbatim: ""))
                    .textFieldStyle(.plain).multilineTextAlignment(.trailing).monospacedDigit()
                    .foregroundStyle(value == neutral ? .secondary : .primary)
                    .frame(width: 64).focused($editing).labelsHidden()
                    // SwiftUI selects the text again after Return, which would send the next
                    // rating key into this field.
                    .onSubmit { Task { editing = false } }
                    .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                        nudge(press.key == .upArrow ? 1 : -1, large: press.modifiers.contains(.shift))
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        typed = isReady ? text(value) : ""
                        editing = false
                        return .handled
                    }
                    .help("Press ↑ or ↓ to change the value, with Shift for larger steps")
                    .accessibilityLabel("\(title) value")
            }
            .font(.system(size: 12))
            Slider(value: Binding(get: { position(isReady ? value : 0) }, set: { set(valueAt($0)) }),
                   in: 0...1, neutralValue: position(isReady ? neutral : 0)) {
                Text(title)
            } onEditingChanged: { adjusting($0) }
            .labelsHidden().controlSize(.small)
            .accessibilityLabel(title).accessibilityValue(text(value))
            .accessibilityIdentifier(identifier)
        }
        .contextMenu { Button("Reset \(title)", action: reset).disabled(value == neutral) }
        .onChange(of: isReady ? value : nil, initial: true) { _, value in
            if !editing { typed = value.map(text) ?? "" }
        }
        .onChange(of: editing) { _, editing in if !editing { commit() } }
    }

    private func nudge(_ direction: Double, large: Bool) {
        guard isReady else { return }
        // All steps until the field loses focus are one undo step, like a slider drag.
        adjusting(true)
        let next = (number(typed) ?? value) + direction * step * (large ? 10 : 1)
        set(next)
        // The model limits the value, so the field shows the result and not the request.
        Task { typed = text(value) }
    }

    private func commit() {
        if isReady, let number = number(typed) { set(number) }
        adjusting(false)
        typed = isReady ? text(value) : ""
    }
}

extension DevelopSetting {
    var title: String {
        switch self {
        case .noise: "Noise reduction"
        default: rawValue.capitalized
        }
    }

    func text(for value: Double) -> String {
        switch self {
        case .exposure: String(format: value == 0 ? "%.2f" : "%+.2f", value)
        case .temperature: String(format: "%.0f K", value)
        case .sharpness, .noise: String(format: "%.0f", value)
        default: String(format: value == 0 ? "%.0f" : "%+.0f", value)
        }
    }

    /// Reads what `text(for:)` writes, and what a person types instead.
    func number(from text: String) -> Double? {
        let plain = text.lowercased().replacingOccurrences(of: "k", with: "").replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: ",", with: self == .temperature ? "" : ".").trimmingCharacters(in: .whitespaces)
        guard let number = Double(plain), number.isFinite else { return nil }
        return number
    }
}

private struct DevelopExportForm: View {
    @Bindable var develop: DevelopModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export at full size").font(.headline)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    Text("Format").foregroundStyle(.secondary)
                    Picker("Format", selection: $develop.exportOptions.format) {
                        Text("HEIC, 10-bit").tag(DevelopExportOptions.Format.heic)
                        Text("JPEG").tag(DevelopExportOptions.Format.jpeg)
                    }
                }
                GridRow {
                    Text("Color").foregroundStyle(.secondary)
                    Picker("Color", selection: $develop.exportOptions.colorSpace) {
                        Text("Display P3").tag(DevelopExportOptions.ColorSpace.displayP3)
                        Text("sRGB").tag(DevelopExportOptions.ColorSpace.sRGB)
                    }
                }
                GridRow {
                    Text("Quality").foregroundStyle(.secondary)
                    HStack {
                        Slider(value: $develop.exportOptions.quality, in: 0.5...1).accessibilityLabel("Quality")
                        Text(develop.exportOptions.quality.formatted(.percent.precision(.fractionLength(0))))
                            .monospacedDigit().frame(width: 42, alignment: .trailing)
                    }
                }
                GridRow {
                    Text("Folder").foregroundStyle(.secondary)
                    HStack {
                        Text(develop.exportFolder?.lastPathComponent ?? "Not chosen")
                            .lineLimit(1).truncationMode(.middle).help(develop.exportFolder?.path ?? "")
                        Spacer()
                        Button("Choose…") { develop.chooseExportFolder() }.controlSize(.small)
                    }
                }
            }
            .labelsHidden()
            Text("Existing files are kept. The original stays unchanged.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Export") { develop.confirmExport() }
                .keyboardShortcut(.defaultAction).disabled(develop.exportFolder == nil || develop.isExporting)
            }
        }
        .padding(20).frame(width: 330)
        .presentationBackground(Color(nsColor: .windowBackgroundColor))
    }
}

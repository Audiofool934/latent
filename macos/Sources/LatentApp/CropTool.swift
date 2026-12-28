import LatentDevelop
import SwiftUI

/// The shapes that the crop tool offers.
enum CropShape: String, CaseIterable, Identifiable {
    case free, original, square, threeTwo, fourThree, fiveFour, sixteenNine

    var id: Self { self }

    var title: String {
        switch self {
        case .free: "Free"
        case .original: "Original"
        case .square: "1:1"
        case .threeTwo: "3:2"
        case .fourThree: "4:3"
        case .fiveFour: "5:4"
        case .sixteenNine: "16:9"
        }
    }

    /// The long side divided by the short side. A free crop has none.
    func ratio(in photo: CGSize) -> Double? {
        switch self {
        case .free: nil
        case .original: max(photo.width, photo.height) / min(photo.width, photo.height)
        case .square: 1
        case .threeTwo: 3 / 2
        case .fourThree: 4 / 3
        case .fiveFour: 5 / 4
        case .sixteenNine: 16 / 9
        }
    }

    /// The shape that a saved crop has.
    static func matching(_ crop: DevelopCrop, in photo: CGSize) -> CropShape {
        let ratio = crop.ratio(in: photo), long = max(ratio, 1 / ratio)
        return [.original, .square, .threeTwo, .fourThree, .fiveFour, .sixteenNine]
            .first { abs($0.ratio(in: photo)! / long - 1) < 0.0005 } ?? .free
    }
}

/// What the crop tool remembers while it is open.
struct CropEditor: Equatable {
    private(set) var shape: CropShape
    /// The crop as last chosen by hand. Turning the photo can force a smaller one, and turning it
    /// back returns to this size.
    private(set) var wanted: DevelopCrop
    let photo: CGSize

    init(crop: DevelopCrop?, photo: CGSize) {
        self.photo = photo
        wanted = (crop ?? .full).fitted(in: photo)
        shape = .matching(wanted, in: photo)
    }

    var crop: DevelopCrop { wanted.fitted(in: photo) }

    mutating func choose(_ next: CropShape) {
        shape = next
        guard let long = next.ratio(in: photo) else { return }
        let current = wanted.ratio(in: photo)
        let isTall = abs(current - 1) < 0.0005 ? photo.height > photo.width : current < 1
        wanted = wanted.reshaped(to: isTall ? 1 / long : long, in: photo)
    }

    /// Swaps width and height.
    mutating func turnShape() { wanted = wanted.reshaped(to: 1 / wanted.ratio(in: photo), in: photo) }

    mutating func straighten(_ angle: Double) {
        guard angle.isFinite else { return }
        let range = DevelopCrop.angleRange
        wanted.angle = min(range.upperBound, max(range.lowerBound, (angle * 10).rounded() / 10))
    }

    /// Moves one handle, or the whole crop, away from where the drag began.
    mutating func drag(_ handle: CropHandle?, from start: DevelopCrop, by distance: CGSize) {
        if let handle {
            wanted = start.resized(handle, by: distance, ratio: shape == .free ? nil : start.ratio(in: photo), in: photo)
        } else {
            wanted = start.moved(by: distance, in: photo)
        }
    }
}

/// The crop rectangle and its handles over the whole photo.
struct CropOverlay: View {
    var develop: DevelopModel
    var editor: CropEditor
    @State private var drag: Drag?
    @State private var hovered: Target?

    private enum Target: Equatable { case inside, handle(CropHandle) }
    private struct Drag { let target: Target?, start: DevelopCrop, scale: Double }

    var body: some View {
        GeometryReader { geometry in
            let stage = stage(in: geometry.size)
            let frame = stage.frame(of: crop)
            Canvas { context, _ in draw(context, stage: stage, frame: frame) }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if drag == nil {
                            // The crop can be newer than the last drawn one, for example right after an undo.
                            let stage = self.stage(in: geometry.size)
                            let target = target(at: value.startLocation, frame: stage.frame(of: crop))
                            drag = Drag(target: target, start: crop, scale: stage.scale)
                            if target != nil { develop.session?.beginAdjusting() }
                        }
                        guard let drag, let target = drag.target else { return }
                        let distance = CGSize(width: value.translation.width / drag.scale,
                                              height: value.translation.height / drag.scale)
                        guard distance != .zero else { return }
                        if case .handle(let handle) = target { develop.dragCrop(handle, from: drag.start, by: distance) }
                        else { develop.dragCrop(nil, from: drag.start, by: distance) }
                    }
                    .onEnded { _ in endDrag() })
                .onContinuousHover { phase in
                    if case .active(let point) = phase { hovered = target(at: point, frame: frame) } else { hovered = nil }
                }
                .pointerStyle(pointer)
                .accessibilityElement()
                .accessibilityLabel("Crop")
                .accessibilityValue(sizeText)
                .accessibilityIdentifier("develop-crop-overlay")
        }
        .onDisappear(perform: endDrag)
    }

    private var crop: DevelopCrop { develop.recipe.crop ?? .full }

    private func stage(in viewport: CGSize) -> CropStage {
        CropStage(photoSize: editor.photo, angle: crop.angle, viewport: viewport)
    }

    private var sizeText: String {
        let size = develop.recipe.pixelSize(of: editor.photo)
        return "\(Int(size.width)) by \(Int(size.height)) pixels"
    }

    private func endDrag() {
        if drag?.target != nil { develop.session?.endAdjusting() }
        drag = nil
    }

    private func target(at point: CGPoint, frame: CGRect) -> Target? {
        // Handles reach further outward than inward, so a small crop can still be moved.
        let inward = min(12, min(frame.width, frame.height) / 4), outward = 16.0
        func side(_ value: Double, _ low: Double, _ high: Double) -> Int? {
            if value < low - outward || value > high + outward { return nil }
            return value < low + inward ? -1 : value > high - inward ? 1 : 0
        }
        guard let horizontal = side(point.x, frame.minX, frame.maxX),
              let vertical = side(point.y, frame.minY, frame.maxY) else { return nil }
        return horizontal == 0 && vertical == 0 ? .inside : .handle(CropHandle(horizontal, vertical))
    }

    private var pointer: PointerStyle? {
        switch drag?.target ?? hovered {
        case nil: nil
        case .inside: drag == nil ? .grabIdle : .grabActive
        case .handle(let handle):
            switch (handle.horizontal, handle.vertical) {
            case (-1, -1): .frameResize(position: .topLeading)
            case (1, -1): .frameResize(position: .topTrailing)
            case (-1, 1): .frameResize(position: .bottomLeading)
            case (1, 1): .frameResize(position: .bottomTrailing)
            case (0, -1): .frameResize(position: .top)
            case (0, 1): .frameResize(position: .bottom)
            case (-1, 0): .frameResize(position: .leading)
            default: .frameResize(position: .trailing)
            }
        }
    }

    private func draw(_ context: GraphicsContext, stage: CropStage, frame: CGRect) {
        let turn = CGAffineTransform(translationX: -stage.center.x, y: -stage.center.y)
            .concatenating(CGAffineTransform(rotationAngle: stage.angle * .pi / 180))
            .concatenating(CGAffineTransform(translationX: stage.center.x, y: stage.center.y))
        // Only the photo is dimmed, not the window around it.
        var outside = context
        outside.clip(to: Path(frame), options: .inverse)
        outside.fill(Path(stage.photoFrame).applying(turn), with: .color(.black.opacity(0.6)))

        var thirds = Path()
        for share in [1.0 / 3, 2.0 / 3] {
            thirds.move(to: CGPoint(x: frame.minX + frame.width * share, y: frame.minY))
            thirds.addLine(to: CGPoint(x: frame.minX + frame.width * share, y: frame.maxY))
            thirds.move(to: CGPoint(x: frame.minX, y: frame.minY + frame.height * share))
            thirds.addLine(to: CGPoint(x: frame.maxX, y: frame.minY + frame.height * share))
        }
        context.stroke(thirds, with: .color(.black.opacity(0.25)), lineWidth: 1.5)
        context.stroke(thirds, with: .color(.white.opacity(0.45)), lineWidth: 0.5)
        context.stroke(Path(frame), with: .color(.white.opacity(0.9)), lineWidth: 1)

        var handles = Path()
        let edge = frame.insetBy(dx: -1.5, dy: -1.5)
        let arm = min(20, min(frame.width, frame.height) / 3)
        for handle in CropHandle.all {
            let x = handle.horizontal < 0 ? edge.minX : handle.horizontal > 0 ? edge.maxX : edge.midX
            let y = handle.vertical < 0 ? edge.minY : handle.vertical > 0 ? edge.maxY : edge.midY
            if handle.isCorner {
                handles.move(to: CGPoint(x: x, y: y - arm * Double(handle.vertical)))
                handles.addLine(to: CGPoint(x: x, y: y))
                handles.addLine(to: CGPoint(x: x - arm * Double(handle.horizontal), y: y))
            } else {
                let along = CGSize(width: handle.horizontal == 0 ? arm / 2 : 0, height: handle.vertical == 0 ? arm / 2 : 0)
                handles.move(to: CGPoint(x: x - along.width, y: y - along.height))
                handles.addLine(to: CGPoint(x: x + along.width, y: y + along.height))
            }
        }
        var shadowed = context
        shadowed.addFilter(.shadow(color: .black.opacity(0.5), radius: 1.5))
        shadowed.stroke(handles, with: .color(.white), style: StrokeStyle(lineWidth: 3, lineCap: .square, lineJoin: .miter))
    }
}

/// The crop tool's controls. They take the place of the sliders while the tool is open.
struct CropPanel: View {
    var develop: DevelopModel
    var editor: CropEditor

    private var angle: Double { develop.recipe.crop?.angle ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Crop").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Reset crop") { develop.resetCrop() }
                    .buttonStyle(.borderless).font(.caption).disabled(develop.recipe.crop == nil)
                    .accessibilityIdentifier("develop-crop-reset")
            }.frame(height: 16)
            HStack {
                Text("Shape").foregroundStyle(.secondary)
                Spacer()
                Picker("Shape", selection: Binding(get: { editor.shape }, set: { develop.chooseCropShape($0) })) {
                    ForEach(CropShape.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize().accessibilityIdentifier("develop-crop-shape")
                Button { develop.turnCropShape() } label: {
                    Image(systemName: "rotate.right").frame(width: 24, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).disabled(editor.shape == .square)
                .help("Swap width and height").accessibilityLabel("Swap width and height")
                .accessibilityIdentifier("develop-crop-turn")
            }
            .font(.system(size: 12))
            SettingRow(title: "Straighten", identifier: "develop-straighten",
                       value: angle, neutral: 0, isReady: true,
                       position: { ($0 - DevelopCrop.angleRange.lowerBound) / 90 },
                       valueAt: { DevelopCrop.angleRange.lowerBound + $0 * 90 },
                       text: { String(format: $0 == 0 ? "%.1f°" : "%+.1f°", $0) },
                       number: { DevelopSetting.exposure.number(from: $0.replacingOccurrences(of: "°", with: "")) },
                       step: 0.1,
                       set: { develop.straighten($0) }, reset: { develop.straighten(0) },
                       adjusting: { $0 ? develop.session?.beginAdjusting() : develop.session?.endAdjusting() })
            HStack {
                let size = develop.recipe.pixelSize(of: editor.photo)
                Text("\(Int(size.width)) × \(Int(size.height))").monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityIdentifier("develop-crop-size")
                Spacer()
                Button("Done") { develop.finishCropping() }.controlSize(.small)
                    .help("Close the crop tool (Return)").accessibilityIdentifier("develop-crop-done")
            }
            .font(.system(size: 12))
        }
    }
}

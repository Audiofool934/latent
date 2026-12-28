import LatentCore
import LatentDevelop

/// Orders edits across the library and the develop view, so Undo always takes back the latest one.
@MainActor enum EditClock {
    private static var time = 0
    static func next() -> Int { time += 1; return time }
}

/// One undoable action on one or more photos. It keeps whole photos, because the gallery may
/// show other photos by the time the action is undone.
struct EditStep {
    enum Change {
        case rating(before: [Photo], after: [Photo])
        case flag(before: [Photo], after: [Photo])
        case caption(before: [Photo], after: [Photo])
        case develop([DevelopChange])
    }

    let change: Change
    let dataID: String
    var stamp: Int

    var photos: [Photo] {
        switch change {
        case .rating(let before, _), .flag(let before, _), .caption(let before, _): before
        case .develop(let changes): changes.map(\.photo)
        }
    }

    var name: String {
        switch change {
        case .rating: "Rating"
        case .flag: "Flag"
        case .caption: "Caption"
        case .develop: "Paste Settings"
        }
    }
}

struct DevelopChange {
    let photo: Photo
    let before: DevelopRecipe
    let after: DevelopRecipe
}

/// Undo for changes that are saved straight to the library.
@MainActor struct EditHistory {
    private(set) var undoSteps: [EditStep] = []
    private(set) var redoSteps: [EditStep] = []

    mutating func record(_ step: EditStep) {
        undoSteps.append(step)
        redoSteps = []
        if undoSteps.count > 200 { undoSteps.removeFirst(undoSteps.count - 200) }
    }

    /// Call after the library accepted the reversal, so a refused undo can be tried again.
    mutating func didUndo() {
        guard var step = undoSteps.popLast() else { return }
        step.stamp = EditClock.next()
        redoSteps.append(step)
    }

    mutating func didRedo() {
        guard var step = redoSteps.popLast() else { return }
        step.stamp = EditClock.next()
        undoSteps.append(step)
    }

    mutating func clear() { undoSteps = []; redoSteps = [] }
}

extension LibraryModel {
    private var developUndoIsNext: Bool {
        guard developing, let stamp = develop.session?.undoStamp else { return false }
        return stamp > (undoableStep?.stamp ?? 0)
    }
    private var developRedoIsNext: Bool {
        guard developing, let stamp = develop.session?.redoStamp else { return false }
        return stamp > (redoableStep?.stamp ?? 0)
    }
    private var undoableStep: EditStep? { edits.undoSteps.last.flatMap { $0.dataID == service.identity?.dataId ? $0 : nil } }
    private var redoableStep: EditStep? { edits.redoSteps.last.flatMap { $0.dataID == service.identity?.dataId ? $0 : nil } }

    var undoTitle: String { developUndoIsNext ? "Undo Develop" : undoableStep.map { "Undo \($0.name)" } ?? "Undo" }
    var redoTitle: String { developRedoIsNext ? "Redo Develop" : redoableStep.map { "Redo \($0.name)" } ?? "Redo" }

    func undoLastEdit() {
        if developUndoIsNext { develop.undo(); return }
        guard let step = undoableStep else { return }
        if apply(step, forward: false) { edits.didUndo() }
    }

    func redoLastEdit() {
        if developRedoIsNext { develop.redo(); return }
        guard let step = redoableStep else { return }
        if apply(step, forward: true) { edits.didRedo() }
    }

    private func apply(_ step: EditStep, forward: Bool) -> Bool {
        let accepted: Bool
        switch step.change {
        case .rating(let before, let after):
            accepted = restore(forward ? after : before, by: { $0.rating ?? 0 }) { write($0, rating: $1) }
        case .flag(let before, let after):
            accepted = restore(forward ? after : before, by: { $0.flag ?? .unmarked }) { write($0, flag: $1) }
        case .caption(let before, let after):
            accepted = restore(forward ? after : before, by: { $0.caption ?? "" }) { write($0, caption: $1) }
        case .develop(let changes):
            accepted = applyDevelopChanges(changes, forward: forward)
        }
        guard accepted else { return false }
        reveal(step.photos)
        let count = step.photos.count
        showNotice("\(forward ? "Redid" : "Undid") \(step.name.lowercased())\(count == 1 ? " of \(step.photos[0].name)" : " of \(count.formatted()) photos")")
        return true
    }

    /// Photos can go back to different values, so each value is one write.
    private func restore<Value: Hashable>(_ photos: [Photo], by value: (Photo) -> Value,
                                          write: ([Photo], Value) -> Bool) -> Bool {
        // Every write reports; stopping early would leave the rest without a try.
        Dictionary(grouping: photos, by: value).map { write($0.value, $0.key) }.allSatisfy { $0 }
    }
}

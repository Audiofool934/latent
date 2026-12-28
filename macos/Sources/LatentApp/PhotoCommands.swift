import LatentCore
import SwiftUI

/// The menu bar lists every action, with its single-key shortcut in the name. A plain letter as a
/// real key equivalent would also fire while the person types in a text field.
struct PhotoCommands: View {
    @Bindable var model: LibraryModel
    private var unavailable: Bool { model.selectedPhoto == nil || !model.workspaceWritable || model.showingSequences }

    var body: some View {
        Menu("Rating") {
            ForEach(1...5, id: \.self) { value in
                Button("\(String(repeating: "★", count: value))  (\(value))") { model.grade(rating: value) }
            }
            Button("None  (0)") { model.grade(rating: 0) }
        }.disabled(unavailable)
        Menu("Flag") {
            Button("Pick  (Q)") { model.grade(flag: .pick) }
            Button("Reject  (R)") { model.grade(flag: .reject) }
            Button("Unmark  (U)") { model.grade(flag: .unmarked) }
        }.disabled(unavailable)
        Toggle("Auto-advance After Rating or Flagging  (A)", isOn: $model.advancesAfterGrading)
        Divider()
        Button("Copy Develop Settings") { model.copySettings() }
            .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(!model.canCopySettings)
        Button("Paste Develop Settings") { model.pasteSettings() }
            .keyboardShortcut("v", modifiers: [.command, .shift]).disabled(!model.canPasteSettings)
        Divider()
        Button("Move to Trash…") { model.requestTrashSelection() }.disabled(!model.canTrashSelection || model.showingSequences)
    }
}

struct GoCommands: View {
    var model: LibraryModel

    var body: some View {
        Button("Back") { model.goBack() }.keyboardShortcut("[", modifiers: .command).disabled(!model.canGoBack)
        Button("Forward") { model.goForward() }.keyboardShortcut("]", modifiers: .command).disabled(!model.canGoForward)
        Divider()
        Button("Previous Photo  (W or ←)") { model.stepPhoto(by: -1) }.disabled(model.photos.isEmpty || model.showingSequences)
        Button("Next Photo  (E or →)") { model.stepPhoto(by: 1) }.disabled(model.photos.isEmpty || model.showingSequences)
        Divider()
        Button("Previous Date  (⌥←)") { model.stepPeriod(by: -1) }.disabled(model.neighboringPeriod(-1) == nil)
        Button("Next Date  (⌥→)") { model.stepPeriod(by: 1) }.disabled(model.neighboringPeriod(1) == nil)
    }
}

struct ShortcutsView: View {
    @Environment(\.dismiss) private var dismiss

    private static let groups: [(String, [(String, String)])] = [
        ("Rate and flag", [("1 to 5", "Rate"), ("0", "Clear the rating"), ("Q", "Pick, or clear a pick"),
                           ("R", "Reject, or clear a pick"), ("U", "Clear the flag"), ("A", "Turn auto-advance on or off"),
                           ("⇧ with a key above", "Do it and go to the next photo"), ("⌘Z  ⇧⌘Z", "Undo, redo")]),
        ("Move", [("← →  W E", "Previous, next photo"), ("↑ ↓", "Photo above, below"), ("⇧ with an arrow", "Extend the selection"),
                  ("Home  End", "First, last loaded photo"), ("⌥← ⌥→", "Previous, next date"), ("⌘[  ⌘]", "Back, forward"),
                  ("⌘A", "Select all loaded photos"), ("Esc", "Close, or select one photo")]),
        ("Look", [("Space", "Open or close the preview"), ("Z", "Zoom in, or fit"), ("⌘+  ⌘-  ⌘0", "Zoom in, out, fit"),
                  ("⌘I", "Photo info"), ("⌥⌘1 to ⌥⌘5", "Show all, unmarked, picked, rejected, starred")]),
        ("Develop", [("D", "Open or close Develop"), ("\\", "Show the photo before your edits"), ("C", "Crop"),
                     ("⇧⌘C  ⇧⌘V", "Copy, paste settings"), ("↑ ↓ in a value", "Change it, with ⇧ for larger steps"), ("⇧⌘E", "Export")]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Keyboard shortcuts").font(.title2.weight(.semibold))
            HStack(alignment: .top, spacing: 36) {
                column([0, 2])
                column([1, 3])
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(28).frame(width: 760)
        .accessibilityIdentifier("keyboard-shortcuts")
    }

    private func column(_ indexes: [Int]) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(indexes, id: \.self) { index in
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
                    Text(Self.groups[index].0).font(.headline).padding(.bottom, 2)
                    ForEach(Self.groups[index].1, id: \.0) { keys, action in
                        GridRow {
                            Text(keys).monospacedDigit().foregroundStyle(.secondary).frame(width: 128, alignment: .leading)
                            Text(action).fixedSize(horizontal: false, vertical: true)
                        }.font(.callout)
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

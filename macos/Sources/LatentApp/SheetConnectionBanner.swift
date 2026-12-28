import SwiftUI

struct SheetConnectionBanner: View {
    @Bindable var model: LibraryModel

    var body: some View {
        if !model.workspaceWritable {
            MessageBar(text: model.service.isConnected
                           ? "Workspace access is unavailable. Your draft is kept while Latent is open."
                           : model.service.state.message,
                       isBusy: model.service.isConnecting) {
                Button("Retry connection") { Task { await model.reconnectSheets() } }
                    .disabled(model.service.isConnecting)
            }
        }
    }
}

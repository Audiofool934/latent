import LatentCore
import SwiftUI

struct PhotoTrashView: View {
    @Bindable var model: LibraryModel

    var body: some View {
        SheetFrame(model: model, title: "Latent Trash",
                   subtitle: "Photos stay in .Latent Trash inside their original source folder. Restore returns them to their original paths, with ratings and sequence membership intact.",
                   size: CGSize(width: 680, height: 580)) {
            if let error = model.trashError { MessageBar(text: error) { EmptyView() } }
            let entries = model.trashBatches.filter { $0.status != "restored" }
            if entries.isEmpty {
                ContentUnavailableView("Trash is empty", systemImage: "trash",
                    description: Text("Photos you move to Trash wait here until you restore them."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(entries) { batch in
                            VStack(alignment: .leading, spacing: 9) {
                                HStack {
                                    Text("\(batch.items.count) \(batch.items.count == 1 ? "photo" : "photos") · \(batch.label)").font(.headline)
                                    Spacer()
                                    if batch.transferring { ProgressView().controlSize(.small) }
                                    Button("Restore") { model.restoreTrash(batch) }
                                        .disabled(model.trashBusy || model.trashBatches.contains(where: \.transferring) || !model.workspaceWritable)
                                }
                                ForEach(batch.items, id: \.id) { item in
                                    Text(item.name).font(.callout).lineLimit(1).help(item.remotePath)
                                }
                                if let error = batch.error {
                                    Text(error).font(.callout).foregroundStyle(LatentStyle.warning).textSelection(.enabled)
                                    Button("Retry move to Trash") { model.restoreTrash(batch, restore: false) }
                                        .disabled(model.trashBusy || model.trashBatches.contains(where: \.transferring) || !model.workspaceWritable)
                                }
                            }.card()
                        }
                    }
                }
            }
        }
        .task { await model.refreshTrash() }
    }
}

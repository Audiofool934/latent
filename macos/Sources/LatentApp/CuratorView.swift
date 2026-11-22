import LatentCore
import SwiftUI

extension LibraryModel {
    func openCurator(for photo: Photo? = nil, limit: Int = 12) {
        guard let target = photo ?? selectedPhoto else { return }
        curatorPhoto = target
        if curatorReport?.source.id != target.id {
            curatorReport = nil
        }
        curatorError = nil
        showingMotifs = false
        showingCurator = true
        guard service.isConnected else { return }
        curatorTask?.cancel()
        curatorTask = Task { await loadCuratorReport(for: target, limit: limit) }
    }

    func loadCuratorReport(for photo: Photo, limit: Int = 12) async {
        guard service.isConnected, let dataID = service.identity?.dataId else { return }
        curatorGeneration += 1
        let generation = curatorGeneration
        curatorPhoto = photo
        if curatorDataID != dataID || curatorReport?.source.id != photo.id {
            curatorReport = nil
        }
        curatorLoading = true
        curatorError = nil
        defer { if curatorGeneration == generation { curatorLoading = false } }
        do {
            let response = try await client.curatorReport(for: photo.id, limit: limit)
            try Task.checkCancellation()
            guard curatorGeneration == generation, service.isConnected, service.identity?.dataId == dataID else { return }
            curatorReport = response
            curatorDataID = dataID
        } catch {
            guard curatorGeneration == generation, !Task.isCancelled else { return }
            if service.identity?.dataId == dataID {
                curatorError = error.localizedDescription
            }
        }
    }

    func openMotifs(clusters: Int? = nil, limit: Int = 8) {
        if let clusters {
            motifClusterCount = min(50, max(1, clusters))
        }
        motifsError = nil
        showingCurator = false
        showingMotifs = true
        guard service.isConnected else { return }
        motifsTask?.cancel()
        motifsTask = Task { await loadMotifs(clusters: motifClusterCount, limit: limit) }
    }

    func loadMotifs(clusters: Int? = nil, limit: Int = 8) async {
        guard service.isConnected, let dataID = service.identity?.dataId else { return }
        let requestedClusters = min(50, max(1, clusters ?? motifClusterCount))
        motifClusterCount = requestedClusters
        motifsGeneration += 1
        let generation = motifsGeneration
        if motifsDataID != dataID {
            motifClusters = nil
        }
        motifsLoading = true
        motifsError = nil
        defer { if motifsGeneration == generation { motifsLoading = false } }
        do {
            let response = try await client.curatorMotifs(clusters: requestedClusters, limit: limit)
            try Task.checkCancellation()
            guard motifsGeneration == generation, service.isConnected, service.identity?.dataId == dataID else { return }
            motifClusters = response
            motifsDataID = dataID
        } catch {
            guard motifsGeneration == generation, !Task.isCancelled else { return }
            if service.identity?.dataId == dataID {
                motifsError = error.localizedDescription
            }
        }
    }

    func reloadMotifs(clusters: Int? = nil, limit: Int = 8) {
        guard service.isConnected else { return }
        motifsTask?.cancel()
        motifsTask = Task { await loadMotifs(clusters: clusters ?? motifClusterCount, limit: limit) }
    }

    func findSimilar(for photo: Photo) {
        guard service.isConnected else { return }
        showingCurator = false
        showingMotifs = false
        navigate(to: .similar(id: photo.id, name: photo.name))
    }

    func curatorSeedSequenceDraft() -> SequenceDraft? {
        guard let response = curatorReport, let dataID = curatorDataID else { return nil }
        let photos = response.seedPhotos
        guard !photos.isEmpty else { return nil }
        return sequenceDraft(addingPhotos: photos, sourceDataID: dataID)
    }

    @discardableResult
    func createSequenceFromCuratorSeed() -> SequenceDraft? {
        guard let draft = curatorSeedSequenceDraft() else { return nil }
        showingCurator = false
        sequenceEditor = draft
        return draft
    }

    func motifSeedSequenceDraft(_ motif: VisualMotif) -> SequenceDraft? {
        guard let dataID = motifsDataID else { return nil }
        let photos = motif.seedPhotos
        guard !photos.isEmpty else { return nil }
        return sequenceDraft(addingPhotos: photos, sourceDataID: dataID)
    }

    @discardableResult
    func createSequenceFromMotif(_ motif: VisualMotif) -> SequenceDraft? {
        guard let draft = motifSeedSequenceDraft(motif) else { return nil }
        showingMotifs = false
        sequenceEditor = draft
        return draft
    }

    func flushPendingSheetAfterDismiss() {
        if let draft = pendingSequenceEditorAfterSheet {
            pendingSequenceEditorAfterSheet = nil
            sequenceEditor = draft
        } else if let photo = pendingCuratorAfterMotifs {
            pendingCuratorAfterMotifs = nil
            openCurator(for: photo)
        }
    }
}

struct PhotoCuratorView: View {
    @Bindable var model: LibraryModel
    @Environment(\.dismiss) private var dismiss

    private var canCreateSequence: Bool {
        guard let response = model.curatorReport else { return false }
        return model.workspaceWritable
            && !response.seedPhotos.isEmpty
            && model.curatorDataID == model.service.identity?.dataId
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Label("Curator notes", systemImage: "text.magnifyingglass")
                        .font(.title2.bold())
                    if let photo = model.curatorReport?.source ?? model.curatorPhoto {
                        Text("\(photo.name) · \(PhotoFormatting.capture(photo))")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    } else {
                        Text("Grounded observations from local embeddings and recorded EXIF.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.curatorLoading {
                    ProgressView().controlSize(.small)
                }
                Button {
                    if let photo = model.curatorReport?.source ?? model.curatorPhoto {
                        model.curatorTask?.cancel()
                        model.curatorTask = Task { await model.loadCuratorReport(for: photo) }
                    }
                } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh curator notes")
                    .disabled(!model.service.isConnected || model.curatorPhoto == nil || model.curatorLoading)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }

            SheetConnectionBanner(model: model)

            if let error = model.curatorError {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                    Spacer()
                    if let photo = model.curatorPhoto {
                        Button("Retry") {
                            model.curatorTask?.cancel()
                            model.curatorTask = Task { await model.loadCuratorReport(for: photo) }
                        }.disabled(!model.service.isConnected || model.curatorLoading)
                    }
                }
                .padding(12)
                .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            }

            if let response = model.curatorReport {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        sourceCard(response)
                        if !response.report.observations.isEmpty {
                            observationsSection(response.report.observations)
                        }
                        neighborsSection(response)
                        limitationsSection(response.report.limitations, basis: response.basis, cloudAccess: response.cloudAccess)
                    }
                    .padding(.trailing, 6)
                }
            } else if model.curatorLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Inspecting local visual neighborhood…").font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.curatorError == nil {
                ContentUnavailableView(
                    "Curator notes unavailable",
                    systemImage: "text.magnifyingglass",
                    description: Text(model.service.isConnected
                        ? "Select an indexed photo to inspect its visual neighborhood."
                        : "Reconnect to the local library service to load curator notes.")
                )
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(24)
        .frame(width: 820, height: 700)
        .preferredColorScheme(.dark)
        .task(id: model.service.isConnected) {
            if model.service.isConnected, model.curatorReport == nil, !model.curatorLoading,
               let photo = model.curatorPhoto {
                await model.loadCuratorReport(for: photo)
            }
        }
    }

    private func sourceCard(_ response: CuratorReportResponse) -> some View {
        HStack(alignment: .top, spacing: 16) {
            CuratorThumbnailView(client: model.client, photo: response.source, maxPixelSize: 512)
                .frame(width: 156, height: 116)
            VStack(alignment: .leading, spacing: 8) {
                Text(response.report.headline)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Text(photoMetadataLine(response.source))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(response.report.sequenceSeed.description)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("Create sequence from seed", systemImage: "rectangle.stack.badge.plus") {
                        if let draft = model.curatorSeedSequenceDraft() {
                            model.pendingSequenceEditorAfterSheet = draft
                            dismiss()
                        }
                    }
                    .buttonStyle(.glass)
                    .disabled(!canCreateSequence)
                    .accessibilityIdentifier("curator-create-sequence")

                    Button("Find similar", systemImage: "photo.badge.magnifyingglass") {
                        model.findSimilar(for: response.source)
                    }
                    .buttonStyle(.glass)
                    .disabled(!model.service.isConnected)
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
    }

    private func observationsSection(_ observations: [CuratorObservation]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Grounded observations").font(.headline)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(observations) { observation in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: curatorObservationSymbol(for: observation.kind))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, alignment: .center)
                            .padding(.top, 2)
                        Text(observation.statement)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func neighborsSection(_ response: CuratorReportResponse) -> some View {
        let seedPositions = Dictionary(uniqueKeysWithValues: response.report.sequenceSeed.items.map { ($0.assetId, $0.position) })
        let columns = [GridItem(.adaptive(minimum: 170, maximum: 220), spacing: 12)]
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Ranked visual neighbors (\(response.neighbors.count))").font(.headline)
                Spacer()
                Text("Seed includes \(response.seedPhotos.count) frames")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if response.neighbors.isEmpty {
                Text("No visual neighbors were found in the local embedding index.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    ForEach(response.neighbors) { neighbor in
                        neighborCard(neighbor, seedPosition: seedPositions[neighbor.id])
                    }
                }
            }
        }
    }

    private func neighborCard(_ photo: Photo, seedPosition: Int?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                model.openCurator(for: photo)
            } label: {
                CuratorThumbnailView(client: model.client, photo: photo, maxPixelSize: 256)
                    .frame(height: 112)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .help("Open Curator notes for \(photo.name)")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(photo.name)
                        .font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let similarity = photo.similarity {
                        Text(String(format: "%.3f", similarity))
                            .font(.caption2.monospacedDigit())
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.white.opacity(0.08), in: Capsule())
                    }
                }
                HStack(spacing: 6) {
                    Text(PhotoFormatting.day(photo.captureDay))
                        .font(.caption2).foregroundStyle(.secondary)
                    if let seedPosition {
                        Text("Seed #\(seedPosition)")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                    }
                }
            }

            HStack(spacing: 8) {
                Button("Inspect") { model.openCurator(for: photo) }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .disabled(!model.service.isConnected)
                Spacer(minLength: 4)
                Button("Find similar") { model.findSimilar(for: photo) }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .disabled(!model.service.isConnected)
            }
        }
        .padding(10)
        .background(.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
    }

    private func limitationsSection(_ limitations: [String], basis: CuratorBasis, cloudAccess: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Limitations").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(limitations, id: \.self) { limitation in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary).padding(.top, 2)
                    Text(limitation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(basisSummary(basis, cloudAccess: cloudAccess, archiveModified: nil))
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct CuratorMotifsView: View {
    @Bindable var model: LibraryModel
    @Environment(\.dismiss) private var dismiss
    private let clusterOptions = [8, 12, 20]

    private var motifsBelongToCurrentLibrary: Bool {
        model.motifsDataID == model.service.identity?.dataId
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Label("Visual motifs", systemImage: "square.grid.3x3")
                        .font(.title2.bold())
                    if let clusters = model.motifClusters {
                        Text("\(clusters.clusterCount) unlabeled clusters across \(clusters.indexedAssets.formatted()) indexed photos")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text("Unlabeled visual clusters discovered from local contact embeddings.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                HStack(spacing: 8) {
                    Text("Clusters").font(.caption).foregroundStyle(.secondary)
                    Picker("Clusters", selection: Binding(
                        get: { model.motifClusterCount },
                        set: { count in
                            model.motifClusterCount = count
                            model.reloadMotifs(clusters: count)
                        }
                    )) {
                        ForEach(clusterOptions, id: \.self) { count in
                            Text("\(count)").tag(count)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 132)
                    .disabled(!model.service.isConnected)
                    .accessibilityIdentifier("motifs-cluster-picker")
                }
                if model.motifsLoading {
                    ProgressView().controlSize(.small)
                }
                Button { model.reloadMotifs() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh visual motifs")
                    .disabled(!model.service.isConnected || model.motifsLoading)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }

            SheetConnectionBanner(model: model)

            if let error = model.motifsError {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                    Spacer()
                    Button("Retry") { model.reloadMotifs() }
                        .disabled(!model.service.isConnected || model.motifsLoading)
                }
                .padding(12)
                .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            }

            if let clusters = model.motifClusters {
                if clusters.motifs.isEmpty {
                    ContentUnavailableView(
                        "No visual motifs found",
                        systemImage: "square.grid.3x3",
                        description: Text("Index photos with local embeddings in Imports to discover visual motifs.")
                    )
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            ForEach(clusters.motifs) { motif in
                                motifCard(motif)
                            }
                            Text(basisSummary(clusters.basis, cloudAccess: clusters.cloudAccess, archiveModified: clusters.archiveModified))
                                .font(.caption2).foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 4)
                        }
                        .padding(.trailing, 6)
                    }
                }
            } else if model.motifsLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Clustering local embeddings…").font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.motifsError == nil {
                ContentUnavailableView(
                    "Visual motifs unavailable",
                    systemImage: "square.grid.3x3",
                    description: Text(model.service.isConnected
                        ? "Refresh to cluster local embeddings."
                        : "Reconnect to the local library service to explore visual motifs.")
                )
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(24)
        .frame(width: 860, height: 720)
        .preferredColorScheme(.dark)
        .task(id: model.service.isConnected) {
            if model.service.isConnected, model.motifClusters == nil, !model.motifsLoading {
                await model.loadMotifs()
            }
        }
    }

    private func motifCard(_ motif: VisualMotif) -> some View {
        let canCreate = model.workspaceWritable && !motif.seedPhotos.isEmpty && motifsBelongToCurrentLibrary
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("#\(motif.rank)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(motif.report.headline)
                            .font(.headline)
                        if motif.report.crossYear {
                            Text("Cross-year")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.22), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    Text(motifMetadataSummary(motif))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Button("Create sequence", systemImage: "rectangle.stack.badge.plus") {
                        if let draft = model.motifSeedSequenceDraft(motif) {
                            model.pendingSequenceEditorAfterSheet = draft
                            dismiss()
                        }
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(!canCreate)
                    .accessibilityIdentifier("motif-create-sequence-\(motif.id)")

                    if let representative = motif.representativePhoto {
                        Button("Inspect representative", systemImage: "text.magnifyingglass") {
                            model.pendingCuratorAfterMotifs = representative
                            dismiss()
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(!model.service.isConnected)

                        Button {
                            model.findSimilar(for: representative)
                        } label: {
                            Image(systemName: "photo.badge.magnifyingglass")
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .help("Find similar to representative photo")
                        .accessibilityLabel("Find similar to representative photo")
                        .disabled(!model.service.isConnected)
                    }
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(motif.seedPhotos) { asset in
                        Button {
                            model.pendingCuratorAfterMotifs = asset
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                CuratorThumbnailView(client: model.client, photo: asset, maxPixelSize: 256)
                                    .frame(width: 124, height: 90)
                                    .overlay(alignment: .topLeading) {
                                        if asset.id == motif.representativeAssetId {
                                            Text("Rep")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 5).padding(.vertical, 1)
                                                .background(.black.opacity(0.68), in: Capsule())
                                                .padding(5)
                                        }
                                    }
                                HStack(spacing: 4) {
                                    Text(PhotoFormatting.day(asset.captureDay))
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                    Spacer(minLength: 2)
                                    if let similarity = asset.similarity {
                                        Text(String(format: "%.2f", similarity))
                                            .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            .frame(width: 124)
                        }
                        .buttonStyle(.plain)
                        .disabled(!model.service.isConnected)
                        .help("Inspect \(asset.name) in Curator notes")
                    }
                }
            }

            if !motif.report.observations.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(motif.report.observations) { observation in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: curatorObservationSymbol(for: observation.kind))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 16, alignment: .center)
                                .padding(.top, 2)
                            Text(observation.statement)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            if !motif.report.limitations.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(motif.report.limitations, id: \.self) { limitation in
                        Text(limitation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(16)
        .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }

    private func motifMetadataSummary(_ motif: VisualMotif) -> String {
        var parts = ["\(motif.report.memberCount) photos"]
        if !motif.report.years.isEmpty {
            let span = motif.report.years.count == 1
                ? motif.report.years[0]
                : "\(motif.report.years.first!)–\(motif.report.years.last!)"
            parts.append(span)
        }
        if motif.report.captureDateCount > 0 {
            let noun = motif.report.captureDateCount == 1 ? "date" : "dates"
            parts.append("\(motif.report.captureDateCount) \(noun)")
        }
        parts.append(String(format: "Mean cohesion %.3f", motif.cohesion))
        return parts.joined(separator: " · ")
    }
}

private struct CuratorThumbnailView: View {
    let client: LibraryClient
    let photo: Photo
    var maxPixelSize: Int = 512
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(.white.opacity(0.05))
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
            } else if failed {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: "\(photo.id)-\(photo.contactUrl)-\(maxPixelSize)") {
            image = nil
            failed = false
            do {
                let url = try client.mediaURL(photo.contactUrl)
                let decoded = try await ImagePipeline.shared.image(at: url, maximumPixelSize: maxPixelSize)
                try Task.checkCancellation()
                image = decoded.image
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

private func curatorObservationSymbol(for kind: String) -> String {
    switch kind {
    case "visual": "sparkles"
    case "visual_cluster": "square.grid.3x3"
    case "time": "calendar"
    case "camera": "camera"
    case "lens": "camera.aperture"
    default: "doc.text"
    }
}

@MainActor
private func photoMetadataLine(_ photo: Photo) -> String {
    var parts = [photo.name, PhotoFormatting.capture(photo)]
    if let camera = photo.cameraModel, !camera.isEmpty { parts.append(camera) }
    if let lens = photo.lensModel, !lens.isEmpty { parts.append(lens) }
    return parts.joined(separator: " · ")
}

private func basisSummary(_ basis: CuratorBasis, cloudAccess: Bool, archiveModified: Bool?) -> String {
    var parts: [String] = []
    if let modelId = basis.modelId, !modelId.isEmpty { parts.append("Model: \(modelId)") }
    if let algorithm = basis.algorithm, !algorithm.isEmpty { parts.append(algorithm) }
    parts.append(cloudAccess ? "Uses cloud query" : "Local embeddings only")
    if archiveModified == false { parts.append("Archive unmodified") }
    if let interpretation = basis.interpretation, !interpretation.isEmpty { parts.append(interpretation) }
    return parts.joined(separator: " · ")
}

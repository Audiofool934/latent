import Foundation
import LatentCore
import Observation
import SwiftUI

/// RAW files that the user asked to keep at hand on this Mac.
@MainActor @Observable final class OriginalsDownloadModel {
    /// Present while the download runs, or when it needs attention.
    private(set) var progress: OriginalsDownload?
    private(set) var errorMessage: String?
    @ObservationIgnored var notify: ((String) -> Void)?
    @ObservationIgnored private let client: LibraryClient
    @ObservationIgnored private let poll: Duration
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var request: (ids: [Int], dataID: String)?

    /// The service accepts at most this many photos in one request.
    static let maximum = 500

    init(client: LibraryClient, poll: Duration = .milliseconds(700)) {
        self.client = client
        self.poll = poll
    }

    func start(_ ids: [Int], dataID: String) {
        guard !ids.isEmpty, ids.count <= Self.maximum else { return }
        request = (ids, dataID)
        run { [client] in try await client.downloadOriginals(ids, dataID: dataID) }
    }

    func retry() {
        guard let request else { return }
        start(request.ids, dataID: request.dataID)
    }

    /// Stops the download. The finished files and parts stay for later.
    func stop() {
        guard let dataID = request?.dataID else { return }
        task?.cancel()
        progress = nil
        errorMessage = nil
        request = nil
        let client = client
        task = Task { _ = try? await client.downloadOriginals([], dataID: dataID) }
    }

    private func run(_ begin: @escaping @Sendable () async throws -> OriginalsDownload) {
        task?.cancel()
        errorMessage = nil
        task = Task {
            do {
                var state = try await begin()
                while state.active {
                    try Task.checkCancellation()
                    progress = state
                    try await Task.sleep(for: poll)
                    state = try await client.originalsDownload()
                }
                try Task.checkCancellation()
                finish(state)
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func finish(_ state: OriginalsDownload) {
        guard state.failed == 0 else {
            progress = state
            errorMessage = state.error ?? "Some files could not be downloaded."
            return
        }
        progress = nil
        request = nil
        notify?(state.total == 1 ? "The RAW file is on this Mac" : "\(state.total) RAW files are on this Mac")
    }
}

struct OriginalsDownloadBar: View {
    var download: OriginalsDownloadModel

    var body: some View {
        if download.progress != nil || download.errorMessage != nil {
            HStack(spacing: 12) {
                if let state = download.progress {
                    Text(Self.summary(state)).font(.callout).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                    if state.active {
                        ProgressView(value: Double(state.bytesDone), total: Double(max(state.bytesTotal, 1)))
                            .frame(maxWidth: 180)
                    }
                }
                if let error = download.errorMessage {
                    Text(error).font(.callout).foregroundStyle(LatentStyle.warning).lineLimit(1).truncationMode(.middle).help(error)
                }
                Spacer(minLength: 8)
                if download.errorMessage != nil { Button("Try again") { download.retry() } }
                Button(download.progress?.active == true ? "Stop" : "Dismiss") { download.stop() }
            }
            .padding(.horizontal, 24).padding(.vertical, 8)
            .accessibilityIdentifier("originals-download")
        }
    }

    static func summary(_ state: OriginalsDownload) -> String {
        "\(state.ready) of \(state.total) RAW \(state.total == 1 ? "file" : "files") on this Mac · "
            + "\(PhotoFormatting.bytes(state.bytesDone)) of \(PhotoFormatting.bytes(state.bytesTotal))"
    }
}

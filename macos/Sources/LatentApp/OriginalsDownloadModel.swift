import Foundation
import LatentCore
import Observation
import SwiftUI

/// RAW files that the user asked to keep at hand on this Mac.
@MainActor @Observable final class OriginalsDownloadModel {
    /// Present while the download runs, or when it needs attention.
    private(set) var progress: OriginalsDownload?
    private(set) var errorMessage: String?
    /// The result of the last download. It stays until the user closes it or opens other photos, because a download takes minutes.
    private(set) var result: String?
    @ObservationIgnored var arrived: (() -> Void)?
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
        result = nil
        request = nil
        let client = client
        task = Task { _ = try? await client.downloadOriginals([], dataID: dataID) }
    }

    func dismissResult() { result = nil }

    private func run(_ begin: @escaping @Sendable () async throws -> OriginalsDownload) {
        task?.cancel()
        errorMessage = nil
        result = nil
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
        arrived?()
        guard state.failed == 0 else {
            progress = state
            errorMessage = state.error ?? "Some files could not be downloaded."
            return
        }
        progress = nil
        request = nil
        result = state.total == 1 ? "The RAW file is on this Mac" : "\(state.total) RAW files are on this Mac"
    }
}

struct OriginalsDownloadBar: View {
    var download: OriginalsDownloadModel

    var body: some View {
        if let result = download.result {
            HStack(spacing: 12) {
                Label(result, systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Done") { download.dismissResult() }
            }
            .padding(.horizontal, 24).padding(.vertical, 8)
            .accessibilityIdentifier("originals-download-result")
        } else if download.progress != nil || download.errorMessage != nil {
            HStack(spacing: 12) {
                if let state = download.progress {
                    Text(DownloadText.line(state)).font(.callout).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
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
}

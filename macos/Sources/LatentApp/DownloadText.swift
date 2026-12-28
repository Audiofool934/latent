import Foundation
import LatentCore

/// One line about a download: how far it is, how fast it goes, how long it still takes, or why it waits.
@MainActor enum DownloadText {
    /// The full resolution of the photo on screen.
    static func line(_ original: LocalOriginal) -> String {
        let total = PhotoFormatting.bytes(original.bytesTotal)
        if original.retrying == true { return "Connection lost, trying again…" }
        if original.waitingFor == .selection { return "Full resolution waits for the RAW files you chose · \(total)" }
        // A cloud drive needs seconds before the first byte.
        if original.bytesDone == 0 || original.status != .downloading { return "Waiting for full resolution · \(total)" }
        return "Downloading full resolution · "
            + amount(original.bytesDone, of: original.bytesTotal, speed: original.bytesPerSecond)
    }

    /// The RAW files that the user chose to download.
    static func line(_ state: OriginalsDownload) -> String {
        let files = "\(state.ready) of \(state.total) RAW \(state.total == 1 ? "file" : "files") on this Mac"
        guard state.active else { return files }
        let total = PhotoFormatting.bytes(state.bytesTotal)
        if state.waitingFor != nil { return "\(files) · Waiting for the photo on screen · \(total)" }
        if state.retrying == true { return "\(files) · Connection lost, trying again…" }
        if state.bytesDone == 0 { return "\(files) · Waiting for the cloud drive · \(total)" }
        return "\(files) · " + amount(state.bytesDone, of: state.bytesTotal, speed: state.bytesPerSecond)
    }

    private static func amount(_ done: Int64, of total: Int64, speed: Int64?) -> String {
        let amount = "\(PhotoFormatting.bytes(done)) of \(PhotoFormatting.bytes(total))"
        guard let speed, speed > 0 else { return amount }
        return "\(amount) · \(PhotoFormatting.bytes(speed))/s · \(remaining(Double(total - done) / Double(speed)))"
    }

    static func remaining(_ seconds: Double) -> String {
        if seconds < 60 { return "\(max(1, Int(seconds.rounded(.up)))) s left" }
        return "\(Int((seconds / 60).rounded(.up))) min left"
    }
}

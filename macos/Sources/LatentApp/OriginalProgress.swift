import LatentCore
import SwiftUI

/// How far an original's download is, how fast it goes, and how long it still takes.
struct OriginalProgress: View {
    var original: LocalOriginal

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
            ProgressView(value: Double(original.bytesDone), total: Double(max(original.bytesTotal, 1)))
            Text(detail).font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    var title: String {
        if original.retrying == true { return "The connection stopped. Trying again…" }
        // A cloud drive needs seconds before the first byte, and a still bar would look stuck.
        return original.bytesDone == 0 ? "Waiting for the original…" : "Downloading the original"
    }

    var detail: String {
        let amount = "\(PhotoFormatting.bytes(original.bytesDone)) of \(PhotoFormatting.bytes(original.bytesTotal))"
        guard original.retrying != true, let speed = original.bytesPerSecond, speed > 0, original.bytesDone > 0 else { return amount }
        let seconds = Double(original.bytesTotal - original.bytesDone) / Double(speed)
        return "\(amount) · \(PhotoFormatting.bytes(speed))/s · \(Self.remaining(seconds))"
    }

    static func remaining(_ seconds: Double) -> String {
        if seconds < 60 { return "\(max(1, Int(seconds.rounded(.up)))) s left" }
        return "\(Int((seconds / 60).rounded(.up))) min left"
    }
}

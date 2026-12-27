import LatentDevelop
import SwiftUI

/// The brightness of the finished picture, dark on the left. It has its own view, so a new
/// histogram during a drag draws nothing else again.
struct HistogramView: View {
    var develop: DevelopModel

    var body: some View {
        Canvas { context, size in
            guard let histogram = develop.histogram else { return }
            let channels = [(histogram.red, Color.red), (histogram.green, Color.green), (histogram.blue, Color.blue)]
            // Clipped pixels pile up at the ends and would flatten everything else.
            let peak = channels.flatMap { $0.0.dropFirst().dropLast() }.max() ?? 0
            guard let ends = channels.flatMap({ [$0.0.first ?? 0, $0.0.last ?? 0] }).max(), max(peak, ends) > 0 else { return }
            let top = Double(peak > 0 ? peak : ends)
            context.blendMode = .plusLighter
            for (levels, color) in channels {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: size.height))
                for (level, count) in levels.enumerated() {
                    // The square root keeps small groups of pixels visible.
                    let height = min(1, (Double(count) / top).squareRoot())
                    path.addLine(to: CGPoint(x: size.width * Double(level) / Double(levels.count - 1), y: size.height * (1 - height)))
                }
                path.addLine(to: CGPoint(x: size.width, y: size.height))
                path.closeSubpath()
                context.fill(path, with: .color(color.opacity(0.65)))
            }
        }
        .frame(height: 76)
        // The colors add up to white, so they need a dark ground in both appearances.
        .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement()
        .accessibilityLabel("Histogram")
        .accessibilityValue(develop.histogram == nil ? "Not ready" : "Shown")
        .accessibilityIdentifier("develop-histogram")
    }
}

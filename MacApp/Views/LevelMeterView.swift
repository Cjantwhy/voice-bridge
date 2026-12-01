import SwiftUI

struct LevelMeterView: View {
    let level: Float
    let isMuted: Bool

    private let segmentCount = 20

    var body: some View {
        let normalized = isMuted ? 0 : min(1.0, max(0.0, Double(level) * 3.2))
        let activeCount = Int((normalized * Double(segmentCount)).rounded(.up))

        HStack(spacing: 3) {
            ForEach(0..<segmentCount, id: \.self) { index in
                RoundedRectangle(cornerRadius: 2)
                    .fill(colorForSegment(index: index, isActive: index < activeCount))
                    .frame(height: 10)
            }
        }
        .animation(.easeOut(duration: 0.08), value: activeCount)
    }

    private func colorForSegment(index: Int, isActive: Bool) -> Color {
        guard isActive else {
            return Color.secondary.opacity(0.2)
        }
        let ratio = Double(index) / Double(segmentCount)
        if ratio > 0.85 {
            return .red
        } else if ratio > 0.65 {
            return .orange
        }
        return .green
    }
}

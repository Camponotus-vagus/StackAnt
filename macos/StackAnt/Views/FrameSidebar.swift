import StackAntCore
import SwiftUI

struct FrameSidebar: View {
    @Bindable var model: AppModel

    var body: some View {
        Group {
            if model.scores.isEmpty {
                ContentUnavailableView {
                    Label("No Frames", systemImage: "photo.stack")
                } description: {
                    Text(model.stage == .empty
                         ? "Frames appear here once you open a video or a folder."
                         : model.isVideoInput ? "Extract the video to see its frames." : "Load the folder to see its frames.")
                }
            } else {
                List(selection: $model.selectedFrame) {
                    ForEach(model.scores, id: \.index) { score in
                        FrameRow(
                            score: score,
                            kept: model.keptMask.indices.contains(score.index) && model.keptMask[score.index],
                            manual: model.overrides[score.index] != nil,
                            sharpness: score.score.map { model.distribution.position(of: $0) }
                        ) { model.toggleFrame(score.index) }
                        .tag(score.index)
                    }
                }
                .listStyle(.sidebar)
                .accessibilityIdentifier("sidebar.frames")
                .onKeyPress(.space) {
                    guard let index = model.selectedFrame else { return .ignored }
                    model.toggleFrame(index)
                    return .handled
                }
                .safeAreaInset(edge: .bottom) {
                    if !model.overrides.isEmpty {
                        Button("Reset Manual Choices", systemImage: "arrow.uturn.backward") {
                            model.resetOverrides()
                        }
                        // Floats over the scrolling rows: without glass the rows' text shows through.
                        .buttonStyle(.glass)
                        .padding(.bottom, 8)
                        .accessibilityIdentifier("sidebar.resetOverrides")
                    }
                }
            }
        }
        .accessibilityLabel("Frames")
    }
}

/// One frame: thumbnail, number, sharpness as a value and a bar on the same scale as the
/// threshold slider, and the kept/rejected toggle. Rejected rows are dimmed and say so in
/// text, not only by colour.
private struct FrameRow: View {
    let score: FrameScore
    let kept: Bool
    let manual: Bool
    /// Position on the threshold slider's track, nil when unreadable.
    let sharpness: Double?
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            FrameThumbnail(url: URL(fileURLWithPath: score.path))
                .frame(width: 64, height: 42)
                .clipShape(.rect(cornerRadius: 6, style: .continuous))
                .opacity(kept ? 1 : 0.45)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text("Frame \(score.index + 1)")
                        .font(.body)
                        .foregroundStyle(kept ? .primary : .secondary)
                    if manual {
                        Image(systemName: "hand.point.up.left.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .help("Chosen manually")
                    }
                }
                if let value = score.score, let sharpness {
                    HStack(spacing: 6) {
                        SharpnessBar(fraction: sharpness, kept: kept)
                            .frame(width: 44, height: 4)
                        Text(value, format: .number.precision(.significantDigits(3)))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .help("Sharpness (Laplacian variance)")
                } else {
                    Text("Unreadable")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            Spacer(minLength: 0)
            Button(kept ? "Kept" : "Rejected", systemImage: kept ? "checkmark.circle.fill" : "xmark.circle", action: toggle)
                .labelStyle(.iconOnly)
                .foregroundStyle(kept ? Color.accentColor : Color.secondary)
                .imageScale(.large)
                .buttonStyle(.borderless)
                .disabled(score.score == nil)
                .help(kept ? "Kept. Click to exclude this frame from the stack" : "Rejected. Click to include this frame in the stack")
                .accessibilityIdentifier("frame.toggle.\(score.index)")
        }
        .contextMenu {
            Button(kept ? "Exclude Frame" : "Include Frame", action: toggle)
                .disabled(score.score == nil)
        }
        // .contain, not .combine: the toggle must stay reachable on its own for VoiceOver and UI tests.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Frame \(score.index + 1)")
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(kept ? .isSelected : [])
        .accessibilityIdentifier("frame.row.\(score.index)")
    }

    private var accessibilityValue: String {
        let state = kept ? "kept" : "rejected"
        let how = manual ? ", chosen manually" : ""
        guard let value = score.score else { return "unreadable, rejected" }
        return "\(state)\(how), sharpness \(value.formatted(.number.precision(.significantDigits(3))))"
    }
}

private struct SharpnessBar: View {
    let fraction: Double
    let kept: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(kept ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(width: max(3, geo.size.width * min(max(fraction, 0), 1)))
            }
        }
        .accessibilityHidden(true)
    }
}

private struct FrameThumbnail: View {
    let url: URL
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            }
        }
        .task(id: url) { image = await ThumbnailCache.shared.image(for: url) }
    }
}

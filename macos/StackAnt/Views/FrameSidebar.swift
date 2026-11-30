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
                            kept: model.keptMask.indices.contains(score.index) && model.keptMask[score.index]
                        ) { model.toggleFrame(score.index) }
                        .tag(score.index)
                    }
                }
                .listStyle(.sidebar)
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
                        .buttonStyle(.glass)
                        .padding(.bottom, 8)
                    }
                }
            }
        }
        .accessibilityLabel("Frames")
    }
}

private struct FrameRow: View {
    let score: FrameScore
    let kept: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            FrameThumbnail(url: URL(fileURLWithPath: score.path))
                .frame(width: 72, height: 48)
                .clipShape(.rect(cornerRadius: 6, style: .continuous))
                .opacity(kept ? 1 : 0.4)
            VStack(alignment: .leading, spacing: 2) {
                Text("Frame \(score.index + 1)")
                    .font(.body)
                if let value = score.score {
                    Text(value, format: .number.precision(.fractionLength(1)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .help("Sharpness (Laplacian variance)")
                } else {
                    Text("Unreadable")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .opacity(kept ? 1 : 0.55)
            Spacer(minLength: 0)
            Button(action: toggle) {
                Image(systemName: kept ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(kept ? Color.accentColor : Color.secondary)
                    .imageScale(.large)
            }
            .buttonStyle(.borderless)
            .disabled(score.score == nil)
            .help(kept ? "Exclude this frame from the stack" : "Include this frame in the stack")
            .accessibilityLabel(kept ? "Kept" : "Rejected")
        }
        .contextMenu {
            Button(kept ? "Exclude Frame" : "Include Frame", action: toggle)
                .disabled(score.score == nil)
        }
        .accessibilityElement(children: .combine)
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

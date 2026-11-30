import AppKit
import StackAntCore
import SwiftUI

struct LogView: View {
    private let log = LogStore.shared

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(log.lines) { line in
                        Text(line.text)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(color(for: line.level))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: log.lines.last?.id) { _, last in
                guard let last else { return }
                proxy.scrollTo(last, anchor: .bottom)
            }
        }
        .overlay {
            if log.lines.isEmpty {
                ContentUnavailableView("No Log Output", systemImage: "text.alignleft",
                                       description: Text("Messages from extraction and stacking appear here."))
            }
        }
        .navigationTitle("Log")
        .toolbar {
            ToolbarItemGroup {
                Button("Copy All", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(log.asText, forType: .string)
                }
                .disabled(log.lines.isEmpty)
                Button("Clear", systemImage: "trash") { log.clear() }
                    .disabled(log.lines.isEmpty)
            }
        }
    }

    private func color(for level: LogLevel) -> Color {
        switch level {
        case .info: .primary
        case .warning: .orange
        case .error: .red
        }
    }
}

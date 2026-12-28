import SwiftUI
import UIKit

/// Shared by chat, artifacts and the local file browser. Never mutate the file.
struct DelimitedTextPreview: View {
    let url: URL
    var onPrintableText: ((String) -> Void)? = nil
    @State private var document: DelimitedTextDocument?
    @State private var failed = false
    @State private var showText = false
    @State private var codec = DelimitedTextDocument.Codec.automatic
    @ScaledMetric(relativeTo: .footnote) private var columnWidth: CGFloat = 132
    @ScaledMetric(relativeTo: .footnote) private var lineHeight: CGFloat = 44

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Menu {
                    Picker(AppLocalized("Text Encoding"), selection: $codec) {
                        ForEach(DelimitedTextDocument.Codec.allCases, id: \.self) { option in
                            Text(option == .automatic ? AppLocalized("Automatic") : option.rawValue).tag(option)
                        }
                    }
                } label: {
                    Label(codec == .automatic ? AppLocalized("Automatic") : codec.rawValue, systemImage: "globe")
                }
                .accessibilityLabel(Text(AppLocalized("Text Encoding")))
                Spacer()
                Button { showText.toggle() } label: {
                    Label(showText ? AppLocalized("Show as Table") : AppLocalized("Show as Text"),
                          systemImage: showText ? "tablecells" : "doc.plaintext")
                }
                .disabled(document == nil)
            }
            .font(.subheadline)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            Divider()
            if let doc = document {
                warnings(doc)
                if showText || doc.rows.isEmpty {
                    MinisTextView(text: doc.text)
                } else {
                    table(doc)
                }
            } else if failed {
                Text(AppLocalized("Could not read file"))
                    .foregroundColor(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: LoadID(url: url, codec: codec)) {
            let requestedURL = url, requestedCodec = codec
            document = nil
            failed = false
            onPrintableText?("")
            let worker = Task.detached(priority: .userInitiated) {
                try? DelimitedTextDocument.load(requestedURL, codec: requestedCodec)
            }
            let loaded = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            document = loaded
            failed = loaded == nil
            if let loaded, loaded.truncatedSize == nil { onPrintableText?(loaded.text) }
        }
    }

    private struct LoadID: Equatable {
        let url: URL
        let codec: DelimitedTextDocument.Codec
    }

    private func warnings(_ doc: DelimitedTextDocument) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let size = doc.truncatedSize {
                Text(String(format: AppLocalized("Showing the first %@ of %@"),
                            ByteCountFormatter.string(fromByteCount: Int64(DelimitedTextDocument.byteLimit), countStyle: .file),
                            ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))
            }
            if !showText && doc.rowCount > doc.rows.count {
                if doc.truncatedSize == nil {
                    Text(String(format: AppLocalized("Showing the first %lld rows of %@"), Int64(doc.rows.count), String(doc.rowCount)))
                } else {
                    Text(String(format: AppLocalized("Showing the first %lld rows"), Int64(doc.rows.count)))
                }
            }
            if !showText && doc.columnCount > DelimitedTextDocument.columnLimit {
                Text(String(format: AppLocalized("Showing the first %lld columns"), Int64(DelimitedTextDocument.columnLimit)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.caption).foregroundColor(.secondary).padding(.horizontal, 16)
    }

    private func table(_ doc: DelimitedTextDocument) -> some View {
        ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(doc.rows.indices, id: \.self) { row in
                    HStack(spacing: 0) {
                        Text(String(row + 1)).font(.caption.monospacedDigit()).foregroundColor(.secondary)
                            .frame(width: 44, height: lineHeight).background(Color(UIColor.secondarySystemBackground))
                        ForEach(0..<min(doc.columnCount, DelimitedTextDocument.columnLimit), id: \.self) { column in
                            cell(column < doc.rows[row].count ? doc.rows[row][column] : "")
                        }
                    }
                    Divider()
                }
            }
        }
        .background(Color(UIColor.systemBackground))
    }

    private func cell(_ text: String) -> some View {
        Text(verbatim: text.utf8.count > 512 ? String(decoding: text.utf8.prefix(512), as: UTF8.self) + "…" : text)
            .font(.footnote).lineLimit(2).padding(.horizontal, 8)
            .frame(width: columnWidth, height: lineHeight, alignment: .leading)
            .overlay(alignment: .leading) { Rectangle().fill(Color(UIColor.separator)).frame(width: 0.5) }
            .contentShape(Rectangle())
            .contextMenu {
                Button { UIPasteboard.general.string = text } label: {
                    Label(AppLocalized("Copy"), systemImage: "doc.on.doc")
                }
            }
    }
}

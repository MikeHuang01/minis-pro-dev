import SwiftUI
import UIKit

/// Shared by chat, artifacts and the local file browser. Never mutate the file.
struct DelimitedTextPreview: View {
    let url: URL
    var onPrintableText: ((String) -> Void)? = nil
    @State private var document: DelimitedTextDocument?
    @State private var query = ""
    @State private var sortColumn: Int?
    @State private var ascending = true
    @State private var visible: [Int] = []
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
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField(R20UIStrings.text("搜索预览行", "Search preview rows"), text: $query)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .accessibilityLabel(R20UIStrings.text("清除搜索", "Clear search"))
                        }
                    }.padding(8).background(Color(UIColor.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal).padding(.vertical, 6)
                    if !query.isEmpty && visible.count == 1 {
                        Text(R20UIStrings.text("预览范围内无匹配行", "No matching rows in preview")).font(.caption).foregroundStyle(.secondary)
                    }
                    table(doc).task(id: Filter(url: url, codec: codec, query: query, sort: sortColumn, ascending: ascending)) {
                        let key = query, col = sortColumn, asc = ascending
                        if !key.isEmpty { try? await Task.sleep(nanoseconds: 150_000_000) }
                        guard !Task.isCancelled else { return }
                        let indices = await Task.detached(priority: .userInitiated) {
                            doc.previewIndices(search: key, sort: col, ascending: asc)
                        }.value
                        if !Task.isCancelled { visible = indices }
                    }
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
            query = ""; sortColumn = nil; visible = []
            failed = false
            onPrintableText?("")
            let worker = Task.detached(priority: .userInitiated) {
                try? DelimitedTextDocument.load(requestedURL, codec: requestedCodec)
            }
            let loaded = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            visible = loaded.map { Array($0.rows.indices) } ?? []
            document = loaded
            failed = loaded == nil
            if let loaded, loaded.truncatedSize == nil { onPrintableText?(loaded.text) }
        }
    }

    private struct Filter: Equatable {
        let url: URL
        let codec: DelimitedTextDocument.Codec
        let query: String
        let sort: Int?
        let ascending: Bool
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
                ForEach(visible, id: \.self) { row in
                    HStack(spacing: 0) {
                        Text(String(row + 1)).font(.caption.monospacedDigit()).foregroundColor(.secondary)
                            .frame(width: 44, height: lineHeight).background(Color(UIColor.secondarySystemBackground))
                        ForEach(0..<min(doc.columnCount, DelimitedTextDocument.columnLimit), id: \.self) { column in
                            let value = column < doc.rows[row].count ? doc.rows[row][column] : ""
                            if row == 0 {
                                Button {
                                    if sortColumn != column { sortColumn = column; ascending = true }
                                    else if ascending { ascending = false }
                                    else { sortColumn = nil; ascending = true }
                                } label: {
                                    cell(value).overlay(alignment: .trailing) {
                                        Image(systemName: sortColumn == column ? (ascending ? "chevron.up" : "chevron.down") : "chevron.up.chevron.down")
                                            .font(.caption2).foregroundStyle(.secondary).padding(.trailing, 3)
                                    }
                                }.buttonStyle(.plain).accessibilityHint(R20UIStrings.text("按此列排序表格", "Sort by this column"))
                            } else { cell(value) }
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

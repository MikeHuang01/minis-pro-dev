//
//  MinisShareSheet.swift
//  MinisApp
//
//  UIKit UIActivityViewController wrapper used throughout the chat UI
//  to share minis:// files, images, audio, video, links, and previews.
//  Extracted from AIChatView.swift.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers
import QuickLook

/// UIKit share sheet wrapper for sharing a single URL (file or link).
struct MinisShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let safeURL = MinisShareSheet.sanitizedShareURL(url) ?? url
        return MinisSharePolicy.controller(items: [safeURL])
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}

    /// [T-share-sheet-uti] Catalyst ShareKit crash mitigation
    /// (`Minis-2026-05-18-205557.ips`): `SHKItemIsPDF` →
    /// `UTTypeGetForIdentifier` traps on file URLs whose path extension
    /// produces a malformed UTI string (empty / non-ASCII / very long
    /// extensions, or when iOS can't map the extension to a registered
    /// type). Workaround: if the URL is a file URL whose extension
    /// isn't a short ASCII-alphanumeric token that resolves to a known
    /// `UTType`, copy the file to a `.bin` neighbor in `tmp/` so the
    /// share sheet sees a vanilla `public.data` UTI and skips the
    /// PDF-detection assert. http/https URLs pass through unchanged;
    /// other schemes (minis://, file:// with no path, etc.) return
    /// nil so the caller can fall back to the raw URL — those scheme
    /// strings reach ShareKit through a different code path and have
    /// not been observed to crash.
    static func sanitizedShareURL(_ url: URL) -> URL? {
        // Non-file URLs: only sanitize http/https; let everything else
        // through untouched (ShareKit handles raw URLs via the URL
        // branch, not the file-UTI branch).
        guard url.isFileURL else {
            return nil
        }
        let ext = url.pathExtension
        if isSafePathExtension(ext) {
            return nil // original URL is fine — no copy needed
        }
        // Make a sanitized copy in tmp with a `.bin` extension. We
        // keep the basename to retain hint value in the share UI but
        // strip non-ASCII / control chars so the receiving app sees a
        // sane filename.
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("share-sanitized", isDirectory: true)
        try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let baseName = sanitizedBaseName(url.deletingPathExtension().lastPathComponent)
        let stamp = String(Int(Date().timeIntervalSince1970 * 1000))
        let safeURL = tmpDir.appendingPathComponent("\(baseName)-\(stamp).bin")
        // If the source file doesn't exist or copy fails, returning
        // nil makes the caller fall back to the raw URL — better to
        // attempt the share with the original (and risk the assert
        // again) than to silently swallow the user's share request.
        guard fm.fileExists(atPath: url.path) else { return nil }
        try? fm.removeItem(at: safeURL)
        do {
            try fm.copyItem(at: url, to: safeURL)
            return safeURL
        } catch {
            return nil
        }
    }

    /// `true` iff `ext` is a short ASCII-alphanumeric string that maps
    /// to a registered `UTType`. Empty extensions, anything containing
    /// non-ASCII or punctuation, and extensions that don't resolve to
    /// a known type all fail the check — those are the inputs that
    /// can produce the ShareKit assertion.
    private static func isSafePathExtension(_ ext: String) -> Bool {
        guard !ext.isEmpty, ext.count <= 8 else { return false }
        for scalar in ext.unicodeScalars {
            // 0-9 / A-Z / a-z only.
            let v = scalar.value
            let isDigit = v >= 0x30 && v <= 0x39
            let isUpper = v >= 0x41 && v <= 0x5A
            let isLower = v >= 0x61 && v <= 0x7A
            if !(isDigit || isUpper || isLower) { return false }
        }
        return UTType(filenameExtension: ext) != nil
    }

    /// Strip non-ASCII-alnum / non-`-_.` chars from a basename so the
    /// share-sheet's filename hint is benign even if the source name
    /// contained CJK or punctuation that contributed to the original
    /// UTI mishap.
    private static func sanitizedBaseName(_ name: String) -> String {
        let allowed: Set<Character> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let filtered = String(name.filter { allowed.contains($0) })
        return filtered.isEmpty ? "share" : String(filtered.prefix(40))
    }
}

/// Central policy for system share sheets.
///
/// iOS 16.0.x can crash in MobileIcons/CoreImage while ShareSheet asks
/// `UIAirDropActivity` for its icon. The crash happens before the user chooses
/// an activity, so callers must exclude AirDrop when constructing the controller
/// rather than trying to recover from `completionWithItemsHandler`.
enum MinisSharePolicy {
    static func configure(_ controller: UIActivityViewController) {
        // Preserve normal AirDrop behavior on newer iOS releases; exclude it
        // only on the affected OS generations where icon rasterization crashes.
        if #available(iOS 16.4, *) { return }
        controller.excludedActivityTypes = [.airDrop]
    }

    static func controller(items: [Any]) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        configure(controller)
        return controller
    }
}

/// iOS 16.0.x Quick Look's own Share button builds a system share sheet that
/// still includes AirDrop, bypassing `MinisSharePolicy`. Rendering AirDrop's
/// activity icon then crashes in MobileIcons/CoreImage (user ips
/// 2026-12-24 16:24:50, build 1.9.0/13). On affected systems host Quick Look as
/// a child of our own container with a safe toolbar; newer systems keep the
/// native full-screen Quick Look chrome.
struct MinisDocumentPreviewPresenter: ViewModifier {
    @Binding var file: URL?

    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.quickLookPreview($file)
        } else {
            content.fullScreenCover(item: $file) { url in
                SafeDocumentPreviewView(url: url).ignoresSafeArea()
            }
        }
    }
}

struct SafeDocumentPreviewView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SafeDocumentPreviewController {
        SafeDocumentPreviewController(url: url)
    }

    func updateUIViewController(_ controller: SafeDocumentPreviewController, context: Context) {}
}

/// QLPreviewController hosted as a child (so it installs no system toolbar).
/// Done and Share are ours; Share always goes through MinisSharePolicy.
final class SafeDocumentPreviewController: UIViewController, QLPreviewControllerDataSource {
    private let fileURL: URL
    private let preview = QLPreviewController()
    private let navigationBar = UINavigationBar(frame: .zero)

    init(url: URL) {
        self.fileURL = url
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// [R19.4-preview-boundary] This bar is not backed by a scroll view, so it
    /// stays in the "scrolled" state: with no explicit appearance the default
    /// translucent `systemChromeMaterial` backdrop rendered as a flat light
    /// gray strip (#F7F7F7) with a hairline across the bottom, sandwiched
    /// between the white status-bar area and Quick Look's white page. Paint
    /// the bar with the container's dynamic system background instead, with
    /// no blur and no separator, so the top chrome and the at-rest page read
    /// as one continuous surface in light and dark mode. Quick Look stays
    /// pinned below the bar, so scrolled content never runs under the title
    /// or the Done/Share buttons.
    private func configureNavigationBarAppearance() {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = .systemBackground
        appearance.shadowColor = .clear
        navigationBar.standardAppearance = appearance
        navigationBar.compactAppearance = appearance
        navigationBar.scrollEdgeAppearance = appearance
        navigationBar.compactScrollEdgeAppearance = appearance
        navigationBar.isTranslucent = false
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        configureNavigationBarAppearance()

        navigationBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(navigationBar)
        let item = UINavigationItem(title: fileURL.lastPathComponent)
        item.leftBarButtonItem = UIBarButtonItem(title: AppLocalized("Done"), style: .done,
                                                  target: self, action: #selector(doneTapped))
        item.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "square.and.arrow.up"),
                                                   style: .plain, target: self,
                                                   action: #selector(shareTapped))
        navigationBar.items = [item]

        preview.dataSource = self
        addChild(preview)
        preview.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(preview.view)
        preview.didMove(toParent: self)
        NSLayoutConstraint.activate([
            navigationBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            navigationBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            navigationBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            preview.view.topAnchor.constraint(equalTo: navigationBar.bottomAnchor),
            preview.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            preview.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            preview.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        fileURL as NSURL
    }

    @objc private func doneTapped() {
        dismiss(animated: true)
    }

    @objc private func shareTapped() {
        let sheet = MinisSharePolicy.controller(items: [fileURL])
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = navigationBar
            popover.sourceRect = navigationBar.bounds
            popover.permittedArrowDirections = .up
        }
        present(sheet, animated: true)
    }
}

/// PDF preview with the original vertically-continuous page flow, implemented
/// without PDFKit/PDFView.
///
/// The original OpenMinis preview used `PDFView` with
/// `.singlePageContinuous` + `.vertical`. PDFKit's view/layout stack has a
/// repeatable EXC_BREAKPOINT family on the target iOS 16.0.2 device, so this
/// keeps that crash fix while restoring the original scroll behavior. A single
/// `CATiledLayer` covers the document and draws only the tiles Core Animation
/// requests; it does not rasterize all pages of a long chat into memory.
struct MinisPDFPreviewView: UIViewRepresentable {
    let url: URL
    var topClearance: CGFloat = 0

    func makeUIView(context: Context) -> MinisPDFContinuousPreviewView {
        MinisPDFContinuousPreviewView(topClearance: topClearance)
    }

    func updateUIView(_ view: MinisPDFContinuousPreviewView, context: Context) {
        guard view.loadedURL != url else { return }
        view.load(url: url)
    }
}

private struct MinisPDFPageSize: Sendable {
    let pageIndex: Int
    let width: CGFloat
    let height: CGFloat
}

private struct MinisPDFPageFrame: Sendable {
    let pageIndex: Int
    let rect: CGRect
}

final class MinisPDFContinuousPreviewView: UIView, UIScrollViewDelegate {
    private(set) var loadedURL: URL?
    private let topClearance: CGFloat
    private let scrollView = UIScrollView()
    private let pageCanvas = MinisPDFTiledCanvasView()
    private let pageLabel = UILabel()
    private var pageSizes: [MinisPDFPageSize] = []
    private var pageFrames: [MinisPDFPageFrame] = []
    private var totalPageCount = 0
    private var generation = 0
    private var layoutWidth: CGFloat = 0
    private var activePage = 1

    init(topClearance: CGFloat = 0) {
        self.topClearance = max(0, topClearance)
        super.init(frame: .zero)

        backgroundColor = .secondarySystemBackground
        scrollView.delegate = self
        scrollView.backgroundColor = .secondarySystemBackground
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.alwaysBounceVertical = true
        scrollView.showsVerticalScrollIndicator = true
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.decelerationRate = .fast
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 4
        addSubview(scrollView)
        scrollView.addSubview(pageCanvas)

        pageLabel.font = UIFont.preferredFont(forTextStyle: .caption1)
        pageLabel.textColor = .secondaryLabel
        pageLabel.textAlignment = .center
        pageLabel.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.9)
        pageLabel.layer.cornerRadius = 8
        pageLabel.clipsToBounds = true
        pageLabel.isHidden = true
        addSubview(pageLabel)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        pageLabel.frame = CGRect(x: max(16, bounds.width - 92), y: 16, width: 76, height: 28)
        guard bounds.width > 0, !pageSizes.isEmpty,
              abs(layoutWidth - bounds.width) > 0.5 else { return }
        rebuildPageLayout(preserving: activePage)
    }

    func load(url: URL) {
        loadedURL = url
        generation += 1
        let token = generation
        pageSizes = []
        pageFrames = []
        totalPageCount = 0
        activePage = 1
        pageLabel.text = "…"
        pageLabel.isHidden = false
        pageCanvas.configure(url: url, pageFrames: [])
        pageCanvas.frame = .zero
        scrollView.contentSize = .zero

        // Page-count and page-box parsing is file I/O; keep it off the UI thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let document = CGPDFDocument(url as CFURL) else {
                DispatchQueue.main.async {
                    guard let self, self.generation == token, self.loadedURL == url else { return }
                    self.pageLabel.text = AppLocalized("Could not read PDF")
                }
                return
            }
            guard document.numberOfPages > 0 else {
                DispatchQueue.main.async {
                    guard let self, self.generation == token, self.loadedURL == url else { return }
                    self.pageLabel.text = AppLocalized("Could not read PDF")
                }
                return
            }
            let total = document.numberOfPages
            var sizes: [MinisPDFPageSize] = []
            for index in 1...total {
                guard let page = document.page(at: index) else { continue }
                let box = page.getBoxRect(.mediaBox).standardized
                guard box.width > 0, box.height > 0 else { continue }
                let rotation = (abs(page.rotationAngle) % 360)
                let rotated = rotation == 90 || rotation == 270
                sizes.append(MinisPDFPageSize(pageIndex: index,
                                              width: rotated ? box.height : box.width,
                                              height: rotated ? box.width : box.height))
            }
            DispatchQueue.main.async {
                guard let self, self.generation == token, self.loadedURL == url else { return }
                guard !sizes.isEmpty else {
                    self.pageLabel.text = AppLocalized("Could not read PDF")
                    return
                }
                self.pageSizes = sizes
                self.totalPageCount = total
                self.pageLabel.text = "1 / \(total)"
                self.rebuildPageLayout(preserving: 1)
            }
        }
    }

    private func rebuildPageLayout(preserving page: Int) {
        guard bounds.width > 0, !pageSizes.isEmpty else { return }
        let pageWidth = max(1, bounds.width - 32)
        let top = max(16, topClearance)
        var y = top
        var frames: [MinisPDFPageFrame] = []
        frames.reserveCapacity(pageSizes.count)
        for size in pageSizes {
            let height = pageWidth * size.height / max(size.width, 1)
            let rect = CGRect(x: 16, y: y, width: pageWidth, height: height)
            frames.append(MinisPDFPageFrame(pageIndex: size.pageIndex, rect: rect))
            y = rect.maxY + 12
        }
        let contentHeight = max(bounds.height, y - 12 + 16)
        pageFrames = frames
        layoutWidth = bounds.width
        pageCanvas.frame = CGRect(x: 0, y: 0, width: bounds.width, height: contentHeight)
        pageCanvas.configure(url: loadedURL, pageFrames: frames)
        scrollView.contentSize = pageCanvas.bounds.size
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 4
        scrollView.setZoomScale(1, animated: false)

        let index = pageFrames.firstIndex(where: { $0.pageIndex >= page }) ?? (frames.count - 1)
        let targetY = index == 0 ? 0 : max(0, frames[index].rect.midY - bounds.height * 0.42)
        scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
        updatePageIndicator()
        pageCanvas.setNeedsDisplay()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { pageCanvas }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { updatePageIndicator() }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { updatePageIndicator() }

    private func updatePageIndicator() {
        guard !pageFrames.isEmpty, scrollView.bounds.height > 0 else { return }
        let scale = max(scrollView.zoomScale, 0.01)
        let probeY = (scrollView.contentOffset.y + scrollView.bounds.height * 0.42) / scale
        let best = pageFrames.enumerated().min { left, right in
            distance(from: probeY, to: left.element.rect) < distance(from: probeY, to: right.element.rect)
        }
        guard let best else { return }
        activePage = best.element.pageIndex
        pageLabel.text = "\(activePage) / \(totalPageCount)"
    }

    private func distance(from y: CGFloat, to rect: CGRect) -> CGFloat {
        if y < rect.minY { return rect.minY - y }
        if y > rect.maxY { return y - rect.maxY }
        return 0
    }

    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            return
        }
        let zoom = min(2, scrollView.maximumZoomScale)
        let size = CGSize(width: scrollView.bounds.width / zoom,
                          height: scrollView.bounds.height / zoom)
        let point = gesture.location(in: pageCanvas)
        let rect = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                          width: size.width, height: size.height)
        scrollView.zoom(to: rect, animated: true)
    }
}

/// A tiled canvas keeps long PDFs cheap: only visible tile rectangles are drawn,
/// directly from the vector PDF. Every tile gets its own CGPDFDocument instance,
/// because Core Graphics PDF objects are not shared across concurrent tile draws.
private final class MinisPDFTiledCanvasView: UIView {
    private let stateLock = NSLock()
    private var documentURL: URL?
    private var pageFrames: [MinisPDFPageFrame] = []

    override class var layerClass: AnyClass { CATiledLayer.self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        backgroundColor = .secondarySystemBackground
        if let tiled = layer as? CATiledLayer {
            tiled.tileSize = CGSize(width: 512, height: 512)
            tiled.levelsOfDetail = 1
            tiled.levelsOfDetailBias = 4
            tiled.contentsScale = UIScreen.main.scale
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(url: URL?, pageFrames: [MinisPDFPageFrame]) {
        stateLock.lock()
        documentURL = url
        self.pageFrames = pageFrames
        stateLock.unlock()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.setFillColor(UIColor.secondarySystemBackground.cgColor)
        context.fill(rect)

        stateLock.lock()
        let url = documentURL
        let frames = pageFrames
        stateLock.unlock()
        guard let url, !frames.isEmpty, let document = CGPDFDocument(url as CFURL) else { return }

        for pageFrame in frames where pageFrame.rect.intersects(rect) {
            guard let page = document.page(at: pageFrame.pageIndex) else { continue }
            context.saveGState()
            context.setFillColor(UIColor.white.cgColor)
            context.fill(pageFrame.rect)
            context.clip(to: pageFrame.rect)

            // `UIView.draw(_:)`'s graphics context uses UIKit's y-down device
            // coordinates. Build a local y-up page coordinate system first,
            // then ask Core Graphics for the PDF-page transform in that local
            // rect. This keeps the page upright and lets the system page
            // rotation be respected without constructing a PDFKit view.
            context.translateBy(x: pageFrame.rect.minX, y: pageFrame.rect.maxY)
            context.scaleBy(x: 1, y: -1)
            let localPageRect = CGRect(origin: .zero, size: pageFrame.rect.size)
            let transform = page.getDrawingTransform(.mediaBox, rect: localPageRect,
                                                      rotate: 0, preserveAspectRatio: true)
            context.concatenate(transform)
            context.drawPDFPage(page)
            context.restoreGState()
        }
    }
}

struct MinisPDFPreviewSheet: View {
    let url: URL
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        CompatNavigationStack {
            MinisPDFPreviewView(url: url)
                .navigationTitle(url.lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .compatTopBarTrailing) {
                        Button(AppLocalized("Done")) { presentationMode.wrappedValue.dismiss() }
                    }
                }
        }
    }
}

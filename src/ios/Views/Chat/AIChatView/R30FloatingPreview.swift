import SwiftUI
import AVFoundation
import WebKit
import Combine

@MainActor extension R30WindowRules {
    static func owner(_ vm: AIChatViewModel) -> SessionHandle? {
        guard let sid = vm.sessionId, vm.remoteDeviceId == nil, !vm.isLoadingSession else { return nil }
        let restricted = vm.isHelper || vm.r20BurnEnabled || vm.r20WillUsePrivateStorage
            || SessionLockStore.shared.appIsLocked || SessionLockStore.shared.isLocked(sid)
        let handle = vm.r20SessionHandle
        let enabled = UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true
        guard allows(handle, enabled: enabled, restricted: restricted), vm.r20CanCommit(handle) else { return nil }
        return handle
    }

    static func preview<Fallback: View>(_ source: R30WindowSource, vm: AIChatViewModel?,
                                        @ViewBuilder fallback: () -> Fallback) -> AnyView {
        guard let vm, let owner = owner(vm) else { return AnyView(fallback()) }
        if case .web(_, false) = source,
           !(vm.browserTabPool.browserPrivacyMode.isOrdinary && vm.browserTabPool.allowsBrowserAction(.navigate)) {
            return AnyView(fallback())
        }
        return AnyView(R30PreviewSurface(vm: vm, owner: owner, source: source))
    }
}

/// The pull target has its own strip; pan/zoom gestures in galleries, the web
/// content and the video seek bar remain entirely under native control.
private struct R30PullHandle: View {
    let minimize: () -> Void
    @GestureState private var pull: CGFloat = 0

    var body: some View {
        let ready = pull >= R30WindowRules.threshold
        Button(action: minimize) {
            HStack(spacing: 6) {
                Image(systemName: ready ? "arrow.down.right.and.arrow.up.left" : "pip")
                Text(ready ? R20UIStrings.text("松手收为悬浮窗", "Release to minimize") :
                    R20UIStrings.text("下拉收为悬浮窗", "Pull down to minimize"))
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(ready ? Color.accentColor : Color.primary)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(.thinMaterial, in: Capsule())
            .frame(minWidth: 140, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .offset(y: min(44, pull * 0.45))
        .highPriorityGesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($pull) { value, amount, _ in amount = R30WindowRules.pull(value.translation) }
            .onEnded { value in
                if R30WindowRules.pull(value.translation) >= R30WindowRules.threshold { minimize() }
            })
        .accessibilityLabel(R20UIStrings.text("收为悬浮窗", "Minimize to floating window"))
    }
}

@MainActor private struct R30PreviewSurface: View {
    let vm: AIChatViewModel
    @StateObject private var item: R30WindowItem
    @Environment(\.dismiss) private var dismiss
    @State private var immersive = false
    @State private var returnToSheet = false
    @State private var minimizingFullscreen = false

    init(vm: AIChatViewModel, owner: SessionHandle, source: R30WindowSource) {
        self.vm = vm
        _item = StateObject(wrappedValue: R30WindowItem(owner: owner, source: source))
    }

    init(vm: AIChatViewModel, restoring: R30WindowItem) {
        self.vm = vm
        _item = StateObject(wrappedValue: restoring)
    }

    private func minimize() {
        guard !item.closed, !item.minimized, R30WindowRules.owner(vm) == item.owner else { return }
        R30WindowRegistry.shared.park(item)
        dismiss()
    }

    @ViewBuilder private var preview: some View {
        switch item.source {
        case .image(let url): MinisImageFilePreviewView(fileURL: url)
        case .gallery(let gallery):
            MessageImageGallery(items: gallery.items, startIndex: item.page) { index, image in
                item.page = index
                if item.minimized, !item.closed {
                    item.thumbnail = image?.preparingThumbnail(of: CGSize(width: 240, height: 160))
                }
            }
        case .video(let url):
            MinisVideoFullscreenPlayer(fileURL: url, externalPlayer: item.video, isMinimized: { item.minimized })
                .onAppear {
                    guard !item.started, !item.closed else { return }
                    item.started = true
                    item.video?.play()
                }
        case .audio(let url):
            MinisAudioPreviewView(fileURL: url, scopedPlayer: item.audio, minimize: minimize)
        case .web(let url, let local):
            if immersive { Color.clear }
            else if local {
                MinisHTMLPreviewView(fileURL: url, existingHolder: item.web, onExpand: { _ in expand() })
            } else {
                MinisLinkPreviewView(url: url, browserPool: vm.browserTabPool, existingHolder: item.web, onExpand: { _ in expand() })
            }
        }
    }

    private func expand() {
        returnToSheet = false
        minimizingFullscreen = false
        immersive = true
    }

    var body: some View {
        VStack(spacing: 0) {
            R30PullHandle(minimize: minimize).zIndex(1)
            if !item.closed { preview.frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .background(Color(UIColor.systemBackground))
        .onAppear {
            guard !item.closed, R30WindowRules.owner(vm) == item.owner else { item.close(); dismiss(); return }
            R30WindowRegistry.shared.observe(item)
        }
        .onDisappear { if !item.minimized && !immersive { item.close() } }
        .onChange(of: item.closed) { closed in
            if closed { immersive = false; dismiss() }
        }
        .fullScreenCover(isPresented: $immersive, onDismiss: {
            if minimizingFullscreen { minimize() }
            else if !returnToSheet { dismiss() }
        }) {
            if case .web(let url, let local) = item.source, !item.closed {
                MinisSafariView(url: url, localFile: local, existingHolder: item.web, onCollapse: {
                    returnToSheet = true
                    immersive = false
                })
                .overlay(alignment: .top) {
                    R30PullHandle { minimizingFullscreen = true; immersive = false }
                }
            }
        }
    }
}

@MainActor private struct R30AudioControl: View {
    @ObservedObject var player: GlobalAudioPlayer
    var body: some View {
        Button { player.togglePlayPause() } label: {
            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(player.isPlaying ? R20UIStrings.text("暂停", "Pause") : R20UIStrings.text("播放", "Play"))
    }
}

@MainActor private struct R30VideoControl: View {
    let player: AVPlayer
    @State private var playing = false
    var body: some View {
        Button {
            if playing { player.pause() }
            else {
                if let duration = player.currentItem?.duration, duration.isNumeric,
                   player.currentTime().seconds >= duration.seconds - 0.1 { player.seek(to: .zero) }
                player.play()
            }
        } label: {
            Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .onReceive(player.publisher(for: \.rate).receive(on: DispatchQueue.main)) { playing = $0 > 0 }
        .accessibilityLabel(playing ? R20UIStrings.text("暂停", "Pause") : R20UIStrings.text("播放", "Play"))
    }
}

@MainActor private struct R30WindowBubble: View {
    @ObservedObject var item: R30WindowItem
    let top: CGFloat
    let bottom: CGFloat
    let restore: () -> Void
    @GestureState private var translation = CGSize.zero
    @State private var trailing: Bool
    @State private var fraction: CGFloat

    init(item: R30WindowItem, top: CGFloat, bottom: CGFloat, restore: @escaping () -> Void) {
        self.item = item
        self.top = top
        self.bottom = bottom
        self.restore = restore
        _trailing = State(initialValue: item.trailing)
        _fraction = State(initialValue: item.fraction)
    }

    @ViewBuilder private var visual: some View {
        if let player = item.video {
            MinisAVPlayerLayerView(player: player).background(Color.black)
        } else if let thumb = item.thumbnail {
            Image(uiImage: thumb).resizable().scaledToFill()
        } else {
            Image(systemName: item.source.icon).font(.title2)
        }
    }

    private func dock(_ right: Bool) {
        item.trailing = right
        withAnimation(.easeOut(duration: 0.18)) { trailing = right }
    }

    private var card: some View {
        HStack(spacing: 0) {
            Button(action: restore) {
                visual.frame(width: 86, height: 56).clipped().contentShape(Rectangle())
            }
            .accessibilityLabel(R20UIStrings.text("恢复悬浮窗", "Restore preview"))
            if let audio = item.audio { R30AudioControl(player: audio) }
            if let video = item.video { R30VideoControl(player: video) }
            Button { R30WindowRegistry.shared.remove(sessionID: item.owner.id) } label: {
                Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(R20UIStrings.text("关闭悬浮窗", "Close preview"))
        }
        .buttonStyle(.plain)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Color.secondary.opacity(0.2)).allowsHitTesting(false))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
        .overlay(alignment: .topLeading) {
            if item.pending {
                Circle().fill(Color.accentColor).frame(width: 12, height: 12)
                    .overlay(Circle().stroke(Color(UIColor.systemBackground), lineWidth: 2).allowsHitTesting(false))
                    .allowsHitTesting(false)
                    .accessibilityLabel(R20UIStrings.text("有悬浮窗待查看", "Preview waiting"))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text(R20UIStrings.text("浮窗移到左边", "Move left"))) { dock(false) }
        .accessibilityAction(named: Text(R20UIStrings.text("浮窗移到右边", "Move right"))) { dock(true) }
    }

    var body: some View {
        GeometryReader { geo in
            let size = CGSize(width: item.audio == nil && item.video == nil ? 130 : 174, height: 56)
            if let bounds = R30WindowRules.bounds(size: geo.size, bubble: size, top: top + geo.safeAreaInsets.top, bottom: bottom) {
                let anchor = CGPoint(x: trailing ? bounds.maxX : bounds.minX, y: bounds.minY + bounds.height * fraction)
                let point = CGPoint(x: anchor.x + translation.width, y: anchor.y + translation.height)
                card
                    .highPriorityGesture(DragGesture(minimumDistance: 7, coordinateSpace: .global)
                        .updating($translation) { value, offset, _ in offset = value.translation }
                        .onEnded { value in
                            let y = (anchor.y + value.translation.height - bounds.minY) / max(1, bounds.height)
                            fraction = min(1, max(0, y))
                            item.fraction = fraction
                            dock(anchor.x + value.translation.width >= bounds.midX)
                        })
                    .position(R30WindowRules.clamp(point, to: bounds))
            }
        }
        .task(id: item.id) {
            guard item.thumbnail == nil, case .image(let url) = item.source, url.isFileURL else { return }
            let thumbnail = await ThumbnailCache.shared.thumbnail(for: url.path, maxSize: 240)
            if !Task.isCancelled, !item.closed { item.thumbnail = thumbnail }
        }
    }
}

/// Sibling of the composer, below the session lock gate. This overlay alone
/// observes window changes; other chats never receive a preview payload.
@MainActor struct R30WindowOverlay: View {
    let vm: AIChatViewModel
    let remote: Bool
    let top: CGFloat
    let bottom: CGFloat
    @AppStorage(R30WindowRules.preferenceKey) private var enabled = true
    @ObservedObject private var registry = R30WindowRegistry.shared
    @ObservedObject private var lock = SessionLockStore.shared
    @Environment(\.scenePhase) private var phase
    @State private var sheet: R30WindowItem?
    @State private var cover: R30WindowItem?
    @State private var attachedSession: String?

    private func leaveChat() {
        guard let oldID = attachedSession else { return }
        for item in registry.windows where item.owner.id == oldID {
            item.pause()
            item.pending = true
        }
        attachedSession = nil
    }

    private func restore(_ item: R30WindowItem) {
        guard !remote, enabled, !item.closed, R30WindowRules.owner(vm) == item.owner else { return }
        registry.restore(item)
        if item.source.sheet { sheet = item } else { cover = item }
    }

    var body: some View {
        let sid = vm.sessionId
        ZStack {
            if !remote, enabled, !lock.showPrivacyScreen, phase == .active,
               let item = registry.windows.first(where: { $0.owner.id == sid }),
               R30WindowRules.owner(vm) == item.owner {
                R30WindowBubble(item: item, top: top, bottom: bottom) { restore(item) }
                    .id(item.id)
            }
        }
        .onAppear {
            if !remote { registry.visible = vm; attachedSession = sid }
        }
        .onDisappear {
            if registry.visible === vm { registry.visible = nil }
            leaveChat()
        }
        .onChange(of: enabled) { if !$0 { registry.removeAll() } }
        .onChange(of: remote ? nil : sid) { next in
            leaveChat()
            if registry.visible === vm || !remote { registry.visible = remote ? nil : vm }
            attachedSession = next
            if sheet?.owner.id != next { sheet = nil }
            if cover?.owner.id != next { cover = nil }
        }
        .sheet(item: $sheet) { R30PreviewSurface(vm: vm, restoring: $0) }
        .fullScreenCover(item: $cover) { R30PreviewSurface(vm: vm, restoring: $0) }
        .modifier(DismissImmersiveCoversListener(onDismiss: { sheet = nil; cover = nil }))
    }
}

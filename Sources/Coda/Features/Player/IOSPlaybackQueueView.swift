import SwiftUI

/// The iPad queue shares the player's backdrop and replaces its lyric column.
/// There is no navigation container, sheet chrome, or separate background.
struct IOSInlinePlaybackQueueView: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.nowPlayingFlushPanelEdges) private var flushPanelEdges
    @State private var rows: [InlineQueueItem] = []

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            HStack(alignment: .center, spacing: Theme.Spacing.small) {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("待播清单")
                        .font(Theme.Typography.sectionTitle.weight(.bold))
                    Text("\(player.upcomingTracks.count) 首歌曲")
                        .font(Theme.Typography.secondary.weight(.medium))
                        .foregroundStyle(.white.opacity(0.55))
                }
                Spacer(minLength: 8)
            }
            .padding(.horizontal, flushPanelEdges ? 0 : Theme.Spacing.small)

            List {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                    inlineRow(item.track, upcomingIndex: index)
                        .listRowInsets(EdgeInsets(top: 7, leading: flushPanelEdges ? 0 : 8, bottom: 7, trailing: flushPanelEdges ? 0 : 8))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                .onMove { offsets, destination in
                    if player.moveUpcoming(from: offsets, to: destination, matching: rows.map { $0.track.id }) {
                        rows.move(fromOffsets: offsets, toOffset: destination)
                    } else {
                        reconcile(player.upcomingTracks)
                    }
                }
                if rows.isEmpty {
                    Text(player.currentTrack == nil ? "播放队列是空的" : "没有待播歌曲")
                        .font(Theme.Typography.body)
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, minHeight: 140)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                PlaybackHandoffList()
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            #endif
            .mask {
                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.025),
                    .init(color: .black, location: 0.91),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, flushPanelEdges ? 0 : Theme.Layout.trackListInset)
        .padding(.top, flushPanelEdges ? 0 : Theme.Spacing.component)
        .accessibilityIdentifier("inlinePlaybackQueue")
        .onAppear { reconcile(player.upcomingTracks) }
        .onChange(of: player.upcomingTracks) { reconcile($0) }
    }

    /// Keep a distinct identity per occurrence, including duplicate songs,
    /// so native drag reordering moves the same row throughout the gesture.
    private func reconcile(_ tracks: [Track]) {
        var available = Dictionary(grouping: rows, by: { $0.track.id })
        rows = tracks.map { track in
            if var matches = available[track.id], !matches.isEmpty {
                var item = matches.removeFirst()
                available[track.id] = matches
                item.track = track
                return item
            }
            return InlineQueueItem(track: track)
        }
    }

    private func inlineRow(_ track: Track, upcomingIndex: Int) -> some View {
        Button {
            player.jumpToUpcoming(at: upcomingIndex, matching: track.id)
        } label: {
            HStack(spacing: Theme.Spacing.control) {
                CachedAsyncImage(url: CoverFallbackResolver.ownCoverURLString(track)?.resizedImageURL(144), animated: false)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text(track.name)
                        .font(Theme.Typography.body.weight(.medium))
                        .foregroundStyle(.white.opacity(0.95))
                    Text(track.artistNames)
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.white.opacity(0.55))
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) {
                player.removeUpcoming(at: upcomingIndex, matching: track.id)
            } label: {
                Label("从待播清单移除", systemImage: "minus.circle")
            }
        }
        .accessibilityAction(named: Text("上移")) {
            if upcomingIndex > 0 {
                moveRow(at: upcomingIndex, to: upcomingIndex - 1)
            }
        }
        .accessibilityAction(named: Text("下移")) {
            if upcomingIndex + 1 < rows.count {
                moveRow(at: upcomingIndex, to: upcomingIndex + 2)
            }
        }
    }

    private func moveRow(at index: Int, to destination: Int) {
        let offsets = IndexSet(integer: index)
        if player.moveUpcoming(from: offsets, to: destination, matching: rows.map { $0.track.id }) {
            withAnimation(.easeInOut(duration: 0.2)) {
                rows.move(fromOffsets: offsets, toOffset: destination)
            }
        }
    }
}

private struct InlineQueueItem: Identifiable {
    let id = UUID()
    var track: Track
}

#if os(iOS)
/// Phone queue with drag-to-reorder (independent implementation of the
/// Reorderable interaction): long-press lifts a row, crossing a neighbour's
/// centre line swaps the gap, holding near the list edge auto-scrolls,
/// swaps tick with haptics, and releasing persists through
/// `PlayerService.moveUpcoming` (which saves the queue state). A plain tap
/// still jumps to the song.
struct IMusicReorderableQueueList: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Item: Identifiable {
        let id = UUID()
        var track: Track
    }

    private let rowHeight: CGFloat = 46
    private let rowSpacing: CGFloat = 2
    private var stride: CGFloat { rowHeight + rowSpacing }

    @State private var items: [Item] = []
    @State private var draggingID: UUID?
    @State private var startIndex = 0
    @State private var targetIndex = 0
    @State private var dragTranslationY: CGFloat = 0
    @State private var autoScrollCompensation: CGFloat = 0
    @State private var fingerY: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0
    @State private var snapshotTrackIDs: [Int] = []
    @State private var suppressJumpUntil = Date.distantPast
    @State private var autoScrollTask: Task<Void, Never>?
    @StateObject private var scrollFinder = QueueScrollViewFinder()

    var body: some View {
        GeometryReader { viewport in
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: rowSpacing) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        queueRow(item, index: index)
                    }
                    if items.isEmpty {
                        Text("在资料库或搜索中选择歌曲，或使用“下一首播放”添加歌曲。")
                            .font(.body)
                            .foregroundStyle(.white.opacity(0.6))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 16)
                    }
                }
            }
            .scrollDisabled(draggingID != nil)
            .background(QueueScrollProbe(finder: scrollFinder))
            .coordinateSpace(name: "maoyueQueueList")
            .onAppear {
                viewportHeight = viewport.size.height
                reconcile(player.upcomingTracks)
            }
            .onChange(of: viewport.size.height) { viewportHeight = $0 }
        }
        .accessibilityIdentifier("nowPlayingQueueScrollView")
        .onChange(of: player.upcomingTracks) { tracks in
            if draggingID == nil { reconcile(tracks) }
        }
        .onDisappear { endDrag(commit: false) }
    }

    private func queueRow(_ item: Item, index: Int) -> some View {
        let isDragged = draggingID == item.id
        return ZStack(alignment: .trailing) {
            IMusicMinimalQueueRow(track: item.track, upcomingIndex: index,
                                  isCurrent: false, darkBackground: true)
            if !player.isFMMode {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(isDragged ? 0.9 : 0.35))
                    .padding(.trailing, 10)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            // While a row is lifted (and briefly after drop) the tap that
            // ends the gesture must not jump to the song.
            if draggingID != nil || Date() < suppressJumpUntil {
                Color.clear.contentShape(Rectangle())
            }
        }
        .frame(height: rowHeight)
        .background {
            if isDragged {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.white.opacity(0.14))
                    .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
            }
        }
        .scaleEffect(isDragged && !reduceMotion ? 1.03 : 1)
        .offset(y: rowOffset(index: index, isDragged: isDragged))
        .zIndex(isDragged ? 2 : 0)
        .animation(reduceMotion || isDragged ? nil
                   : .spring(response: 0.32, dampingFraction: 0.86),
                   value: targetIndex)
        .simultaneousGesture(reorderGesture(item: item, index: index))
        .accessibilityAction(named: Text("上移")) {
            if index > 0 { moveRow(at: index, to: index - 1) }
        }
        .accessibilityAction(named: Text("下移")) {
            if index + 1 < items.count { moveRow(at: index, to: index + 1) }
        }
    }

    private func rowOffset(index: Int, isDragged: Bool) -> CGFloat {
        guard draggingID != nil else { return 0 }
        if isDragged { return dragTranslationY + autoScrollCompensation }
        return QueueReorderPolicy.displacedOffset(
            rowIndex: index, startIndex: startIndex,
            targetIndex: targetIndex, stride: stride)
    }

    private func reorderGesture(item: Item, index: Int) -> some Gesture {
        LongPressGesture(minimumDuration: 0.35)
            .sequenced(before: DragGesture(minimumDistance: 0,
                                           coordinateSpace: .named("maoyueQueueList")))
            .onChanged { value in
                switch value {
                case .first(true):
                    beginDrag(item: item, index: index)
                case .second(true, let drag):
                    guard draggingID == item.id, let drag else { return }
                    dragTranslationY = drag.translation.height
                    fingerY = drag.location.y
                    updateTarget()
                default:
                    break
                }
            }
            .onEnded { value in
                guard draggingID == item.id else { return }
                if case .second = value {
                    endDrag(commit: true)
                } else {
                    endDrag(commit: false)
                }
            }
    }

    private func beginDrag(item: Item, index: Int) {
        guard !player.isFMMode, items.count > 1, draggingID == nil else { return }
        draggingID = item.id
        startIndex = index
        targetIndex = index
        dragTranslationY = 0
        autoScrollCompensation = 0
        snapshotTrackIDs = items.map { $0.track.id }
        suppressJumpUntil = Date().addingTimeInterval(10)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        startAutoScroll()
    }

    private func updateTarget() {
        let next = QueueReorderPolicy.targetIndex(
            startIndex: startIndex,
            translationY: dragTranslationY + autoScrollCompensation,
            stride: stride, count: items.count)
        if next != targetIndex {
            targetIndex = next
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    private func endDrag(commit: Bool) {
        guard draggingID != nil else { return }
        autoScrollTask?.cancel()
        autoScrollTask = nil
        if commit, targetIndex != startIndex {
            let destination = QueueReorderPolicy.moveDestination(
                startIndex: startIndex, targetIndex: targetIndex)
            if player.moveUpcoming(from: IndexSet(integer: startIndex),
                                   to: destination, matching: snapshotTrackIDs) {
                items.move(fromOffsets: IndexSet(integer: startIndex),
                           toOffset: destination)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } else {
                reconcile(player.upcomingTracks)
            }
        }
        suppressJumpUntil = Date().addingTimeInterval(0.35)
        // Clear the tap shield on a timer; nothing else would re-render
        // the list to remove it once the window passes.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            if draggingID == nil { suppressJumpUntil = .distantPast }
        }
        withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) {
            draggingID = nil
            dragTranslationY = 0
            autoScrollCompensation = 0
            targetIndex = startIndex
        }
    }

    /// Holding the lifted row near the top/bottom edge scrolls the list;
    /// the compensation keeps the row under the finger while it scrolls.
    private func startAutoScroll() {
        autoScrollTask?.cancel()
        autoScrollTask = Task { @MainActor in
            while !Task.isCancelled, draggingID != nil {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, draggingID != nil else { return }
                let velocity = QueueReorderPolicy.autoScrollVelocity(
                    fingerY: fingerY, viewportHeight: viewportHeight)
                guard velocity != 0, let scroll = scrollFinder.scrollView else { continue }
                let insets = scroll.adjustedContentInset
                let minimum = -insets.top
                let maximum = max(minimum, scroll.contentSize.height + insets.bottom
                                  - scroll.bounds.height)
                let next = min(max(scroll.contentOffset.y + velocity * 0.05, minimum), maximum)
                let actual = next - scroll.contentOffset.y
                guard actual != 0 else { continue }
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: next),
                                        animated: false)
                autoScrollCompensation += actual
                updateTarget()
            }
        }
    }

    private func moveRow(at index: Int, to target: Int) {
        let destination = QueueReorderPolicy.moveDestination(
            startIndex: index, targetIndex: target)
        if player.moveUpcoming(from: IndexSet(integer: index), to: destination,
                               matching: items.map { $0.track.id }) {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                items.move(fromOffsets: IndexSet(integer: index), toOffset: destination)
            }
        } else {
            reconcile(player.upcomingTracks)
        }
    }

    /// Distinct identity per occurrence, including duplicate songs.
    private func reconcile(_ tracks: [Track]) {
        var available = Dictionary(grouping: items, by: { $0.track.id })
        items = tracks.map { track in
            if var matches = available[track.id], !matches.isEmpty {
                var item = matches.removeFirst()
                available[track.id] = matches
                item.track = track
                return item
            }
            return Item(track: track)
        }
    }
}

@MainActor
private final class QueueScrollViewFinder: ObservableObject {
    weak var scrollView: UIScrollView?
}

private struct QueueScrollProbe: UIViewRepresentable {
    let finder: QueueScrollViewFinder

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.finder = finder
        return probe
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.finder = finder
        view.connect()
    }

    final class Probe: UIView {
        var finder: QueueScrollViewFinder?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            connect()
        }

        func connect() {
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    finder?.scrollView = scroll
                    return
                }
                ancestor = view.superview
            }
        }
    }
}
#endif

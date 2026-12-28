import AppKit
import SwiftUI

/// 惰性行可能提前创建，分页加载依据 NSScrollView 实际滚动触底位置触发。
struct HistoryScrollObserver: NSViewRepresentable {
    var onBottom: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onBottom: onBottom) }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.onBottom = onBottom
        DispatchQueue.main.async { context.coordinator.connect(view) }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.disconnect()
    }

    @MainActor
    final class Coordinator {
        var onBottom: () -> Void
        private weak var scroll: NSScrollView?
        private var observers: [NSObjectProtocol] = []
        private var requested = false

        init(onBottom: @escaping () -> Void) {
            self.onBottom = onBottom
        }

        func connect(_ view: NSView) {
            guard let current = view.enclosingScrollView, let document = current.documentView else { return }
            if scroll !== current {
                disconnect()
                scroll = current
                current.contentView.postsBoundsChangedNotifications = true
                document.postsFrameChangedNotifications = true
                let targets = [
                    (NSView.boundsDidChangeNotification, current.contentView),
                    (NSView.frameDidChangeNotification, document),
                ]
                for (name, object) in targets {
                    let token = NotificationCenter.default.addObserver(
                        forName: name,
                        object: object,
                        queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated { self?.checkBottom() }
                    }
                    observers.append(token)
                }
            }
            checkBottom()
        }

        func disconnect() {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
            scroll = nil
            requested = false
        }

        private func checkBottom() {
            guard let scroll, let document = scroll.documentView else { return }
            let visible = scroll.contentView.bounds
            if document.bounds.height - visible.maxY > 1 {
                requested = false
                return
            }
            guard visible.minY > 0, !requested else { return }
            requested = true
            DispatchQueue.main.async { self.onBottom() }
        }
    }
}

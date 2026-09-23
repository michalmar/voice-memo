import AppKit
import Testing
@testable import VoicePromptMac

@MainActor
struct MenuWindowRedrawTests {
    private final class TrackedPanel: NSPanel {
        var shadowInvalidations = 0

        override func invalidateShadow() {
            shadowInvalidations += 1
            super.invalidateShadow()
        }
    }

    private final class StaleFittingView: NSView {
        override var fittingSize: NSSize { NSSize(width: 480, height: 400) }
    }

    private func nextMainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func resizeRefreshesTheNativeWindowAndCoalescesRepeatedUpdates() async {
        let window = TrackedPanel(
            contentRect: NSRect(x: 100, y: 100, width: 480, height: 400),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        let view = MenuWindowRedraw.RefreshView()
        window.contentView = StaleFittingView(frame: NSRect(x: 0, y: 0, width: 480, height: 400))
        window.contentView?.addSubview(view)
        await nextMainQueueTurn()
        let initial = window.shadowInvalidations
        let top = window.frame.maxY

        view.setFrameSize(NSSize(width: 480, height: 240))
        view.scheduleRefresh()
        view.scheduleRefresh()
        #expect(window.shadowInvalidations == initial)
        await nextMainQueueTurn()
        #expect(window.shadowInvalidations == initial + 1)
        #expect(window.contentRect(forFrameRect: window.frame).height == 240)
        #expect(window.frame.maxY == top)

        view.setFrameSize(view.frame.size)
        await nextMainQueueTurn()
        #expect(window.shadowInvalidations == initial + 1)
    }

    @Test func pendingRefreshDoesNotRedrawADetachedWindow() async {
        let window = TrackedPanel(
            contentRect: NSRect(x: 100, y: 100, width: 480, height: 400),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        let view = MenuWindowRedraw.RefreshView()
        window.contentView = NSView()
        window.contentView?.addSubview(view)
        await nextMainQueueTurn()
        let initial = window.shadowInvalidations
        view.scheduleRefresh()
        view.removeFromSuperview()
        await nextMainQueueTurn()
        #expect(window.shadowInvalidations == initial)
    }
}

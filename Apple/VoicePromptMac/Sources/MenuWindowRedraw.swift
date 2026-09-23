import AppKit
import SwiftUI

struct MenuWindowRedraw: NSViewRepresentable {
    func makeNSView(context: Context) -> RefreshView {
        RefreshView()
    }

    func updateNSView(_ nsView: RefreshView, context: Context) {
        nsView.scheduleRefresh()
    }

    final class RefreshView: NSView {
        private var refreshPending = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleRefresh()
        }

        override func setFrameSize(_ newSize: NSSize) {
            let changed = frame.size != newSize
            super.setFrameSize(newSize)
            if changed { scheduleRefresh() }
        }

        func scheduleRefresh() {
            guard window != nil, !refreshPending else { return }
            refreshPending = true
            // MenuBarExtra can retain its old chrome while SwiftUI changes the content size.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                refreshPending = false
                guard let window else { return }
                window.layoutIfNeeded()
                let fittingSize = window.contentView?.fittingSize ?? .zero
                let contentSize = bounds.width > 0 && bounds.height > 0
                    ? bounds.size : fittingSize
                guard contentSize.width > 0, contentSize.height > 0 else { return }
                let frameSize = window.frameRect(
                    forContentRect: NSRect(origin: .zero, size: contentSize)
                ).size
                let oldFrame = window.frame
                if abs(oldFrame.width - frameSize.width) > 0.5
                    || abs(oldFrame.height - frameSize.height) > 0.5 {
                    window.setFrame(
                        NSRect(x: oldFrame.minX, y: oldFrame.maxY - frameSize.height,
                               width: frameSize.width, height: frameSize.height),
                        display: true
                    )
                }
                window.contentView?.superview?.needsDisplay = true
                window.displayIfNeeded()
                window.invalidateShadow()
            }
        }
    }
}

import AppKit
import SwiftUI

/// Refresh native fitting size and focus geometry without replacing the focused control.
struct SettingsPaneLayout: NSViewRepresentable {
    let panes: [SettingsEditor.Pane]

    static func fittingWidth(for panes: [SettingsEditor.Pane]) -> CGFloat {
        let sizingControl = NSSegmentedControl(labels: panes.map(\.rawValue),
            trackingMode: .selectOne, target: nil, action: nil)
        sizingControl.segmentDistribution = .fillEqually
        sizingControl.sizeToFit()
        return sizingControl.frame.width
    }

    final class Coordinator {
        var panes: [SettingsEditor.Pane] = []
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let anchor = NSView()
        anchor.setAccessibilityElement(false)
        return anchor
    }

    func updateNSView(_ anchor: NSView, context: Context) {
        guard context.coordinator.panes != panes else { return }
        context.coordinator.panes = panes
        DispatchQueue.main.async { [weak anchor] in
            guard let anchor, let content = anchor.window?.contentView,
                  let picker = Self.picker(in: content) else { return }
            content.layoutSubtreeIfNeeded()
            // Fitting changes the native width but keeps the origin for the old
            // width. Center the fitted strip in its SwiftUI allocation as well.
            for segment in 0..<picker.segmentCount { picker.setWidth(0, forSegment: segment) }
            picker.invalidateIntrinsicContentSize()
            picker.sizeToFit()
            if let parent = picker.superview {
                let center = parent.convert(NSPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), from: anchor)
                picker.setFrameOrigin(NSPoint(x: center.x - picker.frame.width / 2, y: picker.frame.minY))
            }
            picker.noteFocusRingMaskChanged()
        }
    }

    private static func picker(in view: NSView) -> NSSegmentedControl? {
        if let picker = view as? NSSegmentedControl, picker.segmentCount > 0,
           picker.label(forSegment: 0) == SettingsEditor.Pane.general.rawValue { return picker }
        return view.subviews.lazy.compactMap { picker(in: $0) }.first
    }
}

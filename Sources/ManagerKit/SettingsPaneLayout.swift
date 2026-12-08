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
            guard let window = anchor?.window, let content = window.contentView,
                  let picker = Self.picker(in: content) else { return }
            picker.invalidateIntrinsicContentSize()
            picker.sizeToFit()
            window.contentView?.layoutSubtreeIfNeeded()
            picker.noteFocusRingMaskChanged()
        }
    }

    private static func picker(in view: NSView) -> NSSegmentedControl? {
        if let picker = view as? NSSegmentedControl, picker.segmentCount > 0,
           picker.label(forSegment: 0) == SettingsEditor.Pane.general.rawValue { return picker }
        return view.subviews.lazy.compactMap { picker(in: $0) }.first
    }
}

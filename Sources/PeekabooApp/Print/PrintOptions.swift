import AppKit
import PeekabooCore

/// Peekaboo's section of the print panel (#133): how the photos lie on their pages. A change shows in the preview at once.
final class PrintOptions: NSViewController, NSPrintPanelAccessorizing {
    private let pages: PrintPages
    /// The targets of the controls, which reference them weakly.
    private var actions: [ControlAction] = []
    /// The panel draws its preview again, and asks how many pages there are, when this changes.
    @objc dynamic private(set) var revision = 0

    init(_ pages: PrintPages) {
        self.pages = pages
        super.init(nibName: nil, bundle: nil)
        title = "Photos"
    }

    required init?(coder: NSCoder) { nil }

    func redraw() { revision += 1 }

    func keyPathsForValuesAffectingPreview() -> Set<String> { ["revision"] }

    /// Nothing to add to the panel's summary.
    func localizedSummaryItems() -> [[NSPrintPanel.AccessorySummaryKey: String]] { [] }

    override func loadView() {
        // One photo turns its page instead (`FileActions.print`).
        let isOne = pages.photos.count == 1
        let boxes = [box("Crop to fill", \.crops)] + (isOne ? [] : [box("Turn to fit", \.turns)])
        let grid = NSGridView(views: [[NSTextField(labelWithString: isOne ? "Photo:" : "Photos:"), NSStackView(views: boxes)]])
        grid.rowAlignment = .firstBaseline
        grid.translatesAutoresizingMaskIntoConstraints = false
        view = NSView()
        view.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            view.bottomAnchor.constraint(equalTo: grid.bottomAnchor, constant: 10),
            grid.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            view.trailingAnchor.constraint(greaterThanOrEqualTo: grid.trailingAnchor, constant: 20),
        ])
        view.setFrameSize(view.fittingSize)
    }

    private func box(_ title: String, _ option: WritableKeyPath<SheetLayout, Bool>) -> NSButton {
        let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        box.state = pages.layout[keyPath: option] ? .on : .off
        let action = ControlAction { [weak self] control in
            guard let self, let box = control as? NSButton else { return }
            pages.layout[keyPath: option] = box.state == .on
            redraw()
        }
        actions.append(action)
        box.target = action
        box.action = #selector(ControlAction.fire(_:))
        return box
    }
}

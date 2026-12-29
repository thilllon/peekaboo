import AppKit
import PeekabooCore

/// What the export sheet (#127) asks about: the photo on screen, or the first of a batch.
struct ExportQuestion {
    let title: String
    let informative: String
    /// The id that a key is bound to, but for its recipe: `file.export`, `batch.picks:file.export`.
    let id: String
    /// What the controls start with.
    let start: ExportRecipe
    let first: ImageFile
    let count: Int
    /// What is known of `first`'s capture metadata.
    let capture: CaptureMetadata?
}

/// The controls of the export sheet, from which it makes a recipe (`ExportRecipe`): they say what that makes of the first photo,
/// and the action for a key that does the same without asking. An answer that no recipe can have is named there instead, and the
/// sheet's button is off meanwhile. Building it shows nothing.
final class ExportForm: NSObject, NSComboBoxDelegate {
    let view: NSView = EditedView()
    let format = KeyPopUp(["JPEG", "HEIC"], "Format")
    let size = NSComboBox()
    let quality = KeySlider()
    let color = KeyPopUp(["sRGB, for the web", "The photo’s own"], "Color")
    let metadata = KeyPopUp(["Without the location", "With the location", "None"], "Metadata")
    let folder = KeyPopUp([], "Folder")
    let name = NSTextField(string: "")
    /// Where the first photo's export goes, as far as that is known before it is made.
    let file = ExportForm.label("")
    /// The action for a key, or why there is none.
    let key = ExportForm.label("")

    /// What the controls say now; nil while one of them says what no recipe can.
    private(set) var recipe: ExportRecipe?
    /// The recipe came, or went.
    var onChange: (() -> Void)?

    private static let formats: [ExportRecipe.Format] = [.jpeg, .heic]
    private static let metadatas: [ExportRecipe.Metadata] = [.noLocation, .all, .none]
    private static let fullSize = "Full size"
    private static let sizes = [4096, 2560, 2048, 1600, 1080]
    private static let width: CGFloat = 330

    private let question: ExportQuestion
    private let slots: [String: String]
    private let chooseFolder: (NSWindow?, @escaping (String) -> Void) -> Void
    /// The recipe's folder: the pop-up shows it, whether or not it lists it.
    private var target: String
    /// The long side as it is typed or picked: the box has a picked one a moment later.
    private var side: String
    private let percent = NSTextField(labelWithString: "100")

    init(_ question: ExportQuestion, slots: [String: String],
         chooseFolder: @escaping (NSWindow?, @escaping (String) -> Void) -> Void) {
        (self.question, self.slots, self.chooseFolder) = (question, slots, chooseFolder)
        let start = question.start
        target = start.folder
        side = start.size.map { "\($0) px" } ?? Self.fullSize
        super.init()

        format.selectItem(at: Self.formats.firstIndex(of: start.format) ?? 0)
        size.addItems(withObjectValues: [Self.fullSize] + Self.sizes.map { "\($0) px" })
        size.stringValue = side
        size.setAccessibilityLabel("Long side")
        size.delegate = self
        quality.minValue = 1
        quality.maxValue = 100
        quality.integerValue = start.quality
        quality.setAccessibilityLabel("Quality")
        color.selectItem(at: start.keepsColor ? 1 : 0)
        metadata.selectItem(at: Self.metadatas.firstIndex(of: start.metadata) ?? 0)
        listFolders()
        name.stringValue = start.name
        name.usesSingleLineMode = true
        name.cell?.isScrollable = true
        name.setAccessibilityLabel("Name")
        name.setAccessibilityHelp("Placeholders: \(RenameTemplate.placeholderList)")
        name.delegate = self
        for control in [format, quality, color, metadata] {
            control.target = self
            control.action = #selector(controlChanged)
        }
        folder.target = self
        folder.action = #selector(folderChanged)
        layOut()
        changed()
    }

    /// The rows, placed by hand: with Auto Layout every sheet would take 18 ms longer to open.
    private func layOut() {
        percent.alignment = .right
        percent.setAccessibilityElement(false)  // the slider says it
        let placeholders = SettingsForm.noteLabel(RenameTemplate.placeholderList)
        placeholders.preferredMaxLayoutWidth = Self.width
        placeholders.setAccessibilityElement(false)  // the field's help
        file.maximumNumberOfLines = 1
        file.lineBreakMode = .byTruncatingMiddle
        file.setAccessibilityLabel(question.count == 1 ? "New file" : "First file")
        key.maximumNumberOfLines = 3
        key.cell?.truncatesLastVisibleLine = true
        key.setAccessibilityLabel("For a key")
        let rows: [(title: NSTextField, control: NSView)] = [
            ("Format:", format), ("Long side:", size), ("Quality:", quality), ("Color:", color), ("Metadata:", metadata),
            ("Folder:", folder), ("Name:", name), ("", placeholders), (question.count == 1 ? "New file:" : "First file:", file),
            ("For a key:", key),
        ].map { (NSTextField(labelWithString: $0), $1) }
        func place(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ size: CGSize) {
            view.frame = view.frame(forAlignmentRect: CGRect(origin: CGPoint(x: x, y: y), size: size))
            self.view.addSubview(view)
        }
        let gap: CGFloat = 8, left = (rows.map(\.title.intrinsicContentSize.width).max() ?? 0) + gap
        var top: CGFloat = 0
        for (title, control) in rows {
            let words = title.intrinsicContentSize
            var size = CGSize(width: Self.width, height: control.intrinsicContentSize.height)
            // As high for a short action as for a long one: an alert does not grow once it is up. Copied, it is whole.
            if control === key { size.height = Self.label("1\n2\n3").intrinsicContentSize.height }
            if control === quality {
                let number = percent.intrinsicContentSize
                size.width -= number.width + gap
                place(percent, left + size.width + gap, top + (size.height - number.height) / 2, number)
            }
            place(control, left, top, size)
            // On the first line of a text, beside the middle of a control.
            let down = control === file || control === key ? control.firstBaselineOffsetFromTop - title.firstBaselineOffsetFromTop
                : (size.height - words.height) / 2
            place(title, left - gap - words.width, top + down, words)
            top += size.height + gap
        }
        view.setFrameSize(CGSize(width: left + Self.width, height: top - gap))
    }

    /// Small text that can be selected, also with the keyboard.
    private static func label(_ text: String) -> NSTextField {
        let label = KeyLabel(wrappingLabelWithString: text)
        label.isSelectable = true
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.preferredMaxLayoutWidth = width
        return label
    }

    /// The folder next to the photo, every slot, the folder chosen when it is neither, and the folder panel.
    private func listFolders() {
        folder.removeAllItems()
        func add(_ title: String, _ target: String?) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")  // two slots may have one title
            item.representedObject = target
            folder.menu?.addItem(item)
        }
        let next = ExportRecipe().folder, choices = FileActions.slotChoices(slots, for: question.first.url)
        add("Export, next to \(question.count == 1 ? "the photo" : "each photo")", next)
        for slot in choices { add(slot.title, slot.name) }
        if target != next, !choices.contains(where: { $0.name == target }) { add(target, target) }
        folder.menu?.addItem(.separator())
        add("Other Folder…", nil)
        folder.selectItem(at: folder.indexOfItem(withRepresentedObject: target))
    }

    @objc private func folderChanged() {
        if let chosen = folder.selectedItem?.representedObject as? String {
            target = chosen
            return changed()
        }
        listFolders()  // it shows the folder it had until there is another, and when the panel is cancelled
        chooseFolder(view.window) { [weak self] path in
            guard let self else { return }
            target = path
            listFolders()
            changed()
        }
    }

    @objc private func controlChanged() { changed() }

    func controlTextDidChange(_: Notification) {
        side = size.stringValue
        changed()
    }

    func comboBoxSelectionDidChange(_: Notification) {
        guard let picked = size.objectValueOfSelectedItem as? String else { return }
        side = picked
        changed()
    }

    /// Why the controls give no recipe.
    private struct Wrong: Error { let reason: String }

    private func changed() {
        let wasRight = recipe != nil
        percent.integerValue = answered.quality
        do {
            let answers = try answers()
            file.stringValue = try place(answers)
            key.stringValue = "\(question.id):\(answers.text)"
            key.textColor = .labelColor
            recipe = answers
        } catch {
            file.stringValue = ""
            key.stringValue = (error as? Wrong)?.reason ?? "\(error)"
            key.textColor = .systemRed
            recipe = nil
            if wasRight { VoiceOver.post(.announcement(key.stringValue), of: view) }
        }
        // What does not fit.
        (folder.toolTip, file.toolTip, key.toolTip) = (folder.titleOfSelectedItem, file.stringValue, key.stringValue)
        onChange?()
    }

    /// What the controls say, but for the long side.
    private var answered: ExportRecipe {
        var recipe = ExportRecipe()
        recipe.format = Self.formats[format.indexOfSelectedItem]
        recipe.quality = Int(quality.doubleValue.rounded())
        recipe.keepsColor = color.indexOfSelectedItem == 1
        recipe.metadata = Self.metadatas[metadata.indexOfSelectedItem]
        recipe.folder = target
        recipe.name = name.stringValue.trimmingCharacters(in: .whitespaces)
        return recipe
    }

    /// The recipe of the controls, which its own text gives back.
    private func answers() throws -> ExportRecipe {
        var recipe = answered
        let side = side.trimmingCharacters(in: .whitespaces)
        if side.caseInsensitiveCompare(Self.fullSize) != .orderedSame {
            let digits = side.hasSuffix("px") ? side.dropLast(2).trimmingCharacters(in: .whitespaces) : side
            guard let pixels = Int(digits), ExportRecipe.sizes.contains(pixels) else {
                throw Wrong(reason: "The long side is \(Self.fullSize) or a number of pixels from \(ExportRecipe.sizes.lowerBound) to "
                    + "\(ExportRecipe.sizes.upperBound)")
            }
            recipe.size = pixels
        }
        func canBeSaid(_ set: (inout ExportRecipe) -> Void) -> Bool {
            var alone = ExportRecipe()
            set(&alone)
            return (try? ExportRecipe(alone.text)) == alone
        }
        guard slots[target] != nil || FileOperations.isPathLike(target) else {
            throw Wrong(reason: "Slot \(target) is not set: add it under [slots] in config.toml")
        }
        guard target != "ask", target != "last", canBeSaid({ $0.folder = target }) else {
            throw Wrong(reason: slots[target] == nil ? "This folder needs a slot (Settings › Files): a recipe cannot have its path, where a "
                + "word begins like a setting (size=)" : "This slot needs another name: a recipe cannot have it")
        }
        _ = try RenameTemplate(recipe.name)
        guard recipe.name.isEmpty || canBeSaid({ $0.name = recipe.name }) else {
            throw Wrong(reason: "A recipe cannot have this name: it is in quotes, or a word of it begins like a setting (size=)")
        }
        return recipe
    }

    /// Where `recipe` puts the first photo's export, but for the number that a name taken there gets, which only making it tells.
    /// Throws when the photo cannot have that name.
    private func place(_ recipe: ExportRecipe) throws -> String {
        let folder = FileOperations.destination(for: recipe.folder, slots: slots, imageURL: question.first.url)?.path ?? ""
        // Its capture time may still have to be read, which the export does.
        let reads = try RenameTemplate(recipe.name).readsCapture
        guard question.capture != nil || !reads else { return abbreviatedPath(folder) + "/" }
        // By its name alone: where it is may be a slow disk, and the name is asked for at every letter typed.
        let first = question.first
        let named = ImageFile(url: URL(fileURLWithPath: "/" + first.name, isDirectory: false), name: first.name,
                              byteSize: first.byteSize, modified: first.modified, fileID: first.fileID)
        do {
            return abbreviatedPath((folder as NSString).appendingPathComponent(
                try recipe.fileName(for: named, index: 0, count: question.count, capture: question.capture)))
        } catch {
            throw Wrong(reason: "\(first.name): \(error)")
        }
    }
}

/// Holds the fields of a sheet or an alert: the standard editing keys (`EditingKeys`) go to the one being edited.
private final class EditedView: NSView {
    override var isFlipped: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        EditingKeys.perform(event, in: window) || super.performKeyEquivalent(with: event)
    }
}

/// A pop-up button that Tab reaches whatever System Settings › Keyboard › Keyboard navigation says.
final class KeyPopUp: NSPopUpButton {
    convenience init(_ titles: [String], _ label: String) {
        self.init(frame: .zero, pullsDown: false)
        addItems(withTitles: titles)
        setAccessibilityLabel(label)
    }

    override var canBecomeKeyView: Bool { true }
}

/// A slider of whole numbers that Tab reaches, as `KeyPopUp`; an arrow key is one of them, not a twentieth of all.
final class KeySlider: NSSlider {
    override var canBecomeKeyView: Bool { true }
    override func moveLeft(_: Any?) { move(by: -1) }
    override func moveDown(_: Any?) { move(by: -1) }
    override func moveRight(_: Any?) { move(by: 1) }
    override func moveUp(_: Any?) { move(by: 1) }

    private func move(by step: Double) {
        doubleValue = doubleValue.rounded() + step
        sendAction(action, to: target)
    }
}

/// A label that Tab reaches, to copy its text.
private final class KeyLabel: NSTextField {
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
}

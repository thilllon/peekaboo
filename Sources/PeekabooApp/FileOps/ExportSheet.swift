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
    /// Has VoiceOver say why Export is off (tests listen), `quietTime` after the sheet came up at the earliest: VoiceOver reads the
    /// sheet then, which would cut that short.
    lazy var say: (String) -> Void = { [unowned self] in VoiceOver.post(.announcement($0), of: view) }
    var quietTime: TimeInterval = 1

    private static let formats: [ExportRecipe.Format] = [.jpeg, .heic]
    private static let metadatas: [ExportRecipe.Metadata] = [.noLocation, .all, .none]
    private static let fullSize = "Full size"
    private static let sizes = [4096, 2560, 2048, 1600, 1080]
    private static let width: CGFloat = 330

    private let question: ExportQuestion
    private let currentSlots: () -> [String: String]
    /// The slots that the pop-up lists.
    private var slots: [String: String]
    private let chooseFolder: (NSWindow?, @escaping (String) -> Void) -> Void
    /// The recipe's folder: the pop-up shows it, whether or not it lists it.
    private var target: String
    /// The size and the name as they were last read.
    private var texts: [String] = []
    private var isUp = false, speaks = false
    /// What `say` said last, nil when Export has been on since.
    private var said: String?
    private let percent = NSTextField(labelWithString: "100")

    /// `slots`: those of the config, which may change behind the sheet.
    init(_ question: ExportQuestion, slots: @escaping () -> [String: String],
         chooseFolder: @escaping (NSWindow?, @escaping (String) -> Void) -> Void) {
        (self.question, currentSlots, self.slots, self.chooseFolder) = (question, slots, slots(), chooseFolder)
        let start = question.start
        target = start.folder
        super.init()

        format.selectItem(at: Self.formats.firstIndex(of: start.format) ?? 0)
        size.addItems(withObjectValues: [Self.fullSize] + Self.sizes.map { "\($0) px" })
        size.numberOfVisibleItems = size.numberOfItems
        size.stringValue = start.size.map { "\($0) px" } ?? Self.fullSize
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
        NotificationCenter.default.addObserver(self, selector: #selector(configLoaded), name: ConfigStore.didLoadNotification, object: nil)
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

    @objc private func controlChanged() {
        quality.doubleValue = quality.doubleValue.rounded()  // what VoiceOver reads there
        changed()
    }

    func controlTextDidChange(_: Notification) { changed() }

    /// The slots that the config has now, set in Settings or an editor behind the sheet: it shows where the export goes then.
    @objc private func configLoaded() {
        let now = currentSlots()
        guard now != slots else { return }
        slots = now
        listFolders()
        changed()
    }

    /// After every event while the sheet is up (`NSWindow.didUpdateNotification`), and as Export is pressed: reads the two texts
    /// again. Nothing tells of a size picked in the box's list, of a syllable while it is composed, nor of a text that an assistive
    /// app sets; and a row that the arrow keys only pass in that list is told like one that is picked.
    @objc func look() {
        if texts != [size.stringValue, name.stringValue] { changed() }
        guard !isUp else { return }
        isUp = true
        DispatchQueue.main.asyncAfter(deadline: .now() + quietTime) { [weak self] in
            self?.speaks = true
            self?.speak()
        }
    }

    /// Why the controls give no recipe.
    private struct Wrong: Error { let reason: String }

    private func changed() {
        texts = [size.stringValue, name.stringValue]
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
        }
        speak()
        // What does not fit.
        (folder.toolTip, file.toolTip, key.toolTip) = (folder.titleOfSelectedItem, file.stringValue, key.stringValue)
        onChange?()
    }

    /// Each reason once, until there is another or none.
    private func speak() {
        let reason = recipe == nil ? key.stringValue : nil
        guard speaks, reason != said else { return }
        said = reason
        if let reason { say(reason) }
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
        let side = size.stringValue.trimmingCharacters(in: .whitespaces)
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
        guard slots[target] != nil || target.trimmingCharacters(in: .whitespaces) == target else {
            throw Wrong(reason: "Exports cannot go to a folder whose name ends in a space: choose another")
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

    /// Where `recipe` puts the first photo's export, but for the number that it gets when another file there has its name, which
    /// only making it tells. Throws when the photo cannot have that name.
    private func place(_ recipe: ExportRecipe) throws -> String {
        func path(_ target: String, _ slots: [String: String]) -> String {
            FileOperations.destination(for: target, slots: slots, imageURL: question.first.url)?.path ?? ""
        }
        let folder = path(recipe.folder, slots)
        // Its capture time may still have to be read, which the export does.
        let reads = try RenameTemplate(recipe.name).readsCapture
        guard question.capture != nil || !reads else { return abbreviatedPath(folder) + "/" }
        // By its name alone: where it is may be a slow disk, and the name is asked for at every letter typed.
        let first = question.first
        let named = ImageFile(url: URL(fileURLWithPath: "/" + first.name, isDirectory: false), name: first.name,
                              byteSize: first.byteSize, modified: first.modified, fileID: first.fileID)
        do {
            var name = try recipe.fileName(for: named, index: 0, count: question.count, capture: question.capture)
            if folder == path("./", [:]) { name = FileOperations.exportName(name, beside: first) }  // never the photo's own
            return abbreviatedPath((folder as NSString).appendingPathComponent(name))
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

    /// Taken here, not in `moveLeft` and its like: a slider's keys get there through its window, and not in every macOS.
    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) else { return super.keyDown(with: event) }
        switch event.specialKey {
        case .leftArrow?, .downArrow?: move(by: -1)
        case .rightArrow?, .upArrow?: move(by: 1)
        default: super.keyDown(with: event)
        }
    }

    private func move(by step: Double) {
        doubleValue += step
        sendAction(action, to: target)
    }
}

/// A label that Tab reaches, to copy its text.
private final class KeyLabel: NSTextField {
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
}

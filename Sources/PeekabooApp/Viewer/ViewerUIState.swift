import Foundation
import PeekabooCore

/// Window state the viewer keeps across launches, such as whether the image list is open and which sections of the
/// metadata window are collapsed: in the app's defaults (`UserDefaults`), never in config.toml, which holds what the
/// user configured. Read once when the viewer is built (one flag of the defaults AppKit has loaded by then; the
/// metadata window's sections and the thumbnail grid's size when these are first built, a print's layout and an export's
/// answers as they are asked for), written when it changes.
///
/// Tests keep their own in memory (`inMemory`), and so does every headless viewer unless it is given one: a defaults
/// domain written by a test would stay behind as a file in ~/Library/Preferences.
struct ViewerUIState {
    static let imageListKey = "PeekabooImageListOpen"
    static let collapsedSectionsKey = "PeekabooMetadataCollapsedSections"
    static let exportRecipeKey = "PeekabooExportRecipe"
    static let gridCellSideKey = "PeekabooGridCellSide"
    static func printLayoutKey(_ several: Bool) -> String { several ? "PeekabooPrintLayoutSeveral" : "PeekabooPrintLayoutOne" }

    var isImageListOpen: () -> Bool
    var setImageListOpen: (Bool) -> Void
    /// The titles of the metadata window's collapsed sections (#121).
    var collapsedSections: () -> Set<String>
    var setCollapsedSections: (Set<String>) -> Void
    /// The JSON of the layout printed last (#133), of one photo or of `several`.
    var printedLayout: (_ several: Bool) -> Data?
    var setPrintedLayout: (_ several: Bool, Data) -> Void
    /// The recipe that the export sheet (#127) gave last, of one photo or of many.
    var exportedRecipe: () -> String?
    var setExportedRecipe: (String) -> Void
    /// How large the cells of the thumbnail grid (#115) are, in points: the size chosen last; 0: none was.
    var gridCellSide: () -> Double
    var setGridCellSide: (Double) -> Void

    /// What the export sheet starts out with: its last answers, the first ones when there are none that can be read.
    func exportRecipe() -> ExportRecipe { exportedRecipe().flatMap { try? ExportRecipe($0) } ?? ExportRecipe() }

    /// How a print of one photo, or of `several`, starts out: as the last one was.
    func printLayout(_ several: Bool) -> SheetLayout { SheetLayout(remembered: printedLayout(several), several: several) }

    func setPrintLayout(_ several: Bool, _ layout: SheetLayout) {
        if let json = try? JSONEncoder().encode(layout) { setPrintedLayout(several, json) }
    }

    /// The app's defaults (`defaults read com.thilllon.Peekaboo PeekabooImageListOpen`,
    /// `… PeekabooMetadataCollapsedSections`, `… PeekabooPrintLayoutSeveral`, `… PeekabooExportRecipe`, `… PeekabooGridCellSide`).
    static var standard: ViewerUIState {
        ViewerUIState(isImageListOpen: { UserDefaults.standard.bool(forKey: imageListKey) },
                      setImageListOpen: { UserDefaults.standard.set($0, forKey: imageListKey) },
                      collapsedSections: { Set(UserDefaults.standard.stringArray(forKey: collapsedSectionsKey) ?? []) },
                      setCollapsedSections: { UserDefaults.standard.set($0.sorted(), forKey: collapsedSectionsKey) },
                      printedLayout: { UserDefaults.standard.data(forKey: printLayoutKey($0)) },
                      setPrintedLayout: { UserDefaults.standard.set($1, forKey: printLayoutKey($0)) },
                      exportedRecipe: { UserDefaults.standard.string(forKey: exportRecipeKey) },
                      setExportedRecipe: { UserDefaults.standard.set($0, forKey: exportRecipeKey) },
                      gridCellSide: { UserDefaults.standard.double(forKey: gridCellSideKey) },
                      setGridCellSide: { UserDefaults.standard.set($0, forKey: gridCellSideKey) })
    }

    /// State that lives as long as the value (and its copies): one launch of a test.
    static func inMemory(imageListOpen: Bool = false, collapsedSections: Set<String> = []) -> ViewerUIState {
        final class Box {
            var imageListOpen: Bool
            var collapsed: Set<String>
            var printed: [Bool: Data] = [:]
            var exported: String?
            var gridCellSide = 0.0
            init(_ open: Bool, _ collapsed: Set<String>) { imageListOpen = open; self.collapsed = collapsed }
        }
        let box = Box(imageListOpen, collapsedSections)
        return ViewerUIState(isImageListOpen: { box.imageListOpen }, setImageListOpen: { box.imageListOpen = $0 },
                             collapsedSections: { box.collapsed }, setCollapsedSections: { box.collapsed = $0 },
                             printedLayout: { box.printed[$0] }, setPrintedLayout: { box.printed[$0] = $1 },
                             exportedRecipe: { box.exported }, setExportedRecipe: { box.exported = $0 },
                             gridCellSide: { box.gridCellSide }, setGridCellSide: { box.gridCellSide = $0 })
    }
}

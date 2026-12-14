import Foundation

/// Window state the viewer keeps across launches, such as whether the image list is open and which sections of the
/// metadata window are collapsed: in the app's defaults (`UserDefaults`), never in config.toml, which holds what the
/// user configured. Read once when the viewer is built (one flag of the defaults AppKit has loaded by then; the
/// metadata window's sections when it is first built), written when it changes.
///
/// Tests keep their own in memory (`inMemory`), and so does every headless viewer unless it is given one: a defaults
/// domain written by a test would stay behind as a file in ~/Library/Preferences.
struct ViewerUIState {
    static let imageListKey = "PeekabooImageListOpen"
    static let collapsedSectionsKey = "PeekabooMetadataCollapsedSections"

    var isImageListOpen: () -> Bool
    var setImageListOpen: (Bool) -> Void
    /// The titles of the metadata window's collapsed sections (#121).
    var collapsedSections: () -> Set<String>
    var setCollapsedSections: (Set<String>) -> Void

    /// The app's defaults (`defaults read com.thilllon.Peekaboo PeekabooImageListOpen`,
    /// `… PeekabooMetadataCollapsedSections`).
    static var standard: ViewerUIState {
        ViewerUIState(isImageListOpen: { UserDefaults.standard.bool(forKey: imageListKey) },
                      setImageListOpen: { UserDefaults.standard.set($0, forKey: imageListKey) },
                      collapsedSections: { Set(UserDefaults.standard.stringArray(forKey: collapsedSectionsKey) ?? []) },
                      setCollapsedSections: { UserDefaults.standard.set($0.sorted(), forKey: collapsedSectionsKey) })
    }

    /// State that lives as long as the value (and its copies): one launch of a test.
    static func inMemory(imageListOpen: Bool = false, collapsedSections: Set<String> = []) -> ViewerUIState {
        final class Box {
            var imageListOpen: Bool
            var collapsed: Set<String>
            init(_ open: Bool, _ collapsed: Set<String>) { imageListOpen = open; self.collapsed = collapsed }
        }
        let box = Box(imageListOpen, collapsedSections)
        return ViewerUIState(isImageListOpen: { box.imageListOpen }, setImageListOpen: { box.imageListOpen = $0 },
                             collapsedSections: { box.collapsed }, setCollapsedSections: { box.collapsed = $0 })
    }
}

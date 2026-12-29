import XCTest
@testable import PeekabooCore

/// Which cards an import finds, and which files on them (#131).
final class ImportSourceTests: ImportTestCase {
    private func paths(_ source: ImportSource) throws -> [String] {
        try XCTUnwrap(source.list()).files.map { String($0.url.path.dropFirst(source.root.path.count + 1)) }
    }

    func testEveryVisibleFileOfDCIMAndTheClipFoldersIsFound() throws {
        for path in ["DCIM/101CANON/IMG_0002.JPG", "DCIM/100CANON/IMG_0001.CR3", "DCIM/100CANON/IMG_0001.JPG",
                     "DCIM/100CANON/IMG_0001.WAV", "DCIM/100CANON/IMG_0001.xmp", "DCIM/100CANON/unknown.xyz", "DCIM/100CANON/.hidden.JPG",
                     "DCIM/.Trashes/IMG_0009.JPG", "PRIVATE/M4ROOT/CLIP/C0001.MP4", "PRIVATE/M4ROOT/THMBNL/C0001T01.JPG",
                     "PRIVATE/AVCHD/BDMV/STREAM/00001.MTS", "MISC/AUTPRINT.MRK", "top.JPG"] {
            try write("EOS_DIGITAL/" + path)
        }
        let card = try source("EOS_DIGITAL")
        XCTAssertTrue(card.isCard)
        XCTAssertEqual(try paths(card), ["DCIM/100CANON/IMG_0001.CR3", "DCIM/100CANON/IMG_0001.JPG", "DCIM/100CANON/IMG_0001.WAV",
                                         "DCIM/100CANON/IMG_0001.xmp", "DCIM/100CANON/unknown.xyz", "DCIM/101CANON/IMG_0002.JPG",
                                         "PRIVATE/M4ROOT/CLIP/C0001.MP4", "PRIVATE/AVCHD/BDMV/STREAM/00001.MTS"])
        // A folder without a DCIM: all of it, with its subfolders.
        let folder = try source("EOS_DIGITAL/PRIVATE")
        XCTAssertFalse(folder.isCard)
        XCTAssertEqual(try paths(folder), ["AVCHD/BDMV/STREAM/00001.MTS", "M4ROOT/CLIP/C0001.MP4", "M4ROOT/THMBNL/C0001T01.JPG"])
        XCTAssertNil(try card.list(isStopped: { true }))
    }

    func testLinksPackagesAndCameraListsAreLeftOut() throws {
        try write("CARD/DCIM/100NIKON/DSC_0001.NEF")
        try write("CARD/DCIM/100NIKON/NC_FLLST.DAT")
        try write("CARD/DCIM/CANONMSC/M0100.CTG")
        try write("Old/Photos.photoslibrary/originals/IMG_0001.JPG")
        try write("Old/list.ctg")
        try write("Old/IMG_0002.JPG")
        let fm = FileManager.default
        try fm.createSymbolicLink(at: root.appendingPathComponent("CARD/DCIM/100NIKON/DSC_0002.NEF"),
                                  withDestinationURL: root.appendingPathComponent("CARD/DCIM/100NIKON/DSC_0001.NEF"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("Old/more"), withDestinationURL: root.appendingPathComponent("CARD"))
        XCTAssertEqual(try paths(source("CARD")), ["DCIM/100NIKON/DSC_0001.NEF"])
        XCTAssertEqual(try paths(source("Old")), ["IMG_0002.JPG", "list.ctg"], "a list means something off a card only")
        XCTAssertNil(ImportSource(folder: root.appendingPathComponent("Old/more")), "a link is no source")
    }

    /// The volumes of a test, each a folder with a `DCIM` unless it is said to have none.
    private func volume(_ name: String, isLocal: Bool = true, owner: uid_t = 501, hasPhotos: Bool = true) throws -> AppInstall.Volume {
        let url = root.appendingPathComponent("Volumes/" + name, isDirectory: true)
        try FileManager.default.createDirectory(at: hasPhotos ? url.appendingPathComponent("DCIM") : url, withIntermediateDirectories: true)
        return AppInstall.Volume(url: url, isReadOnly: false, isLocal: isLocal, owner: owner)
    }

    private var volumesPath: String { root.path + "/Volumes/" }

    func testOnlyRemovableOrCameraVolumesAreLookedAt() throws {
        let disks = ["EOS_DIGITAL": DiskDescription(isRemovable: true, fileSystem: "exfat", volumeName: "EOS_DIGITAL"),
                     "EOS_DIGITAL 1": DiskDescription(isRemovable: false, fileSystem: "exfat", volumeName: "EOS_DIGITAL"),
                     "LUMIX": DiskDescription(isRemovable: false, fileSystem: "msdos", volumeName: ""),
                     "Formatted": DiskDescription(isRemovable: true, fileSystem: "hfs", volumeName: "Formatted"),
                     "Archive": DiskDescription(isRemovable: false, fileSystem: "apfs", volumeName: "Archive"),
                     "Stick": DiskDescription(isRemovable: true, fileSystem: "exfat", volumeName: "Stick")]
        let volumes = try ["EOS_DIGITAL", "EOS_DIGITAL 1", "LUMIX", "Formatted", "Archive"].map { try volume($0) }
            + [volume("Stick", hasPhotos: false), volume("Unknown")]
        let cards = ImportSource.cards(in: volumes, under: volumesPath, user: 501) { disks[$0.lastPathComponent] }
        XCTAssertEqual(cards.map(\.name), ["EOS_DIGITAL", "EOS_DIGITAL 1", "LUMIX", "Formatted"])
        XCTAssertEqual(cards.map(\.label), ["EOS_DIGITAL", "EOS_DIGITAL", "LUMIX", "Formatted"], "{card} is the volume's own name")
        XCTAssertTrue(cards.allSatisfy(\.isCard))
    }

    func testDiskImagesSharesAndOtherAccountsVolumesAreNeverRead() throws {
        let image = try volume("Image"), share = try volume("Share", isLocal: false), other = try volume("Other", owner: 502)
        let system = try volume("System", owner: 0)
        var asked: [String] = []
        func cards(_ volumes: [AppInstall.Volume], under: String? = nil) -> [String] {
            ImportSource.cards(in: volumes, under: under ?? volumesPath, user: 501) { url in
                asked.append(url.lastPathComponent)
                return DiskDescription(isDiskImage: url.lastPathComponent == "Image", isRemovable: true, fileSystem: "exfat", volumeName: "")
            }.map(\.name)
        }
        XCTAssertEqual(cards([image, share, other, system]), ["System"], "one that no person mounted is this user's too")
        XCTAssertEqual(asked, ["Image", "System"], "a share and another account's volume are not even described")
        XCTAssertEqual(cards([system], under: "/Volumes/"), [])
    }

    func testACardThatMacOSKeepsFromPeekabooIsStillThere() throws {
        try XCTSkipIf(geteuid() == 0, "root may read everything")
        let card = try volume("CARD")
        chmod(card.url.path, 0)
        let cards = ImportSource.cards(in: [card], under: volumesPath, user: 501) { _ in
            DiskDescription(isRemovable: true, fileSystem: "exfat", volumeName: "CARD")
        }
        XCTAssertEqual(cards.map(\.name), ["CARD"])
        XCTAssertThrowsError(try cards.first?.list()) { XCTAssertEqual(FolderScanner.posixCode($0), EACCES) }
    }

    func testAFolderThatCannotBeListedIsNamed() throws {
        try XCTSkipIf(geteuid() == 0, "root may read everything")
        try write("CARD/DCIM/100CANON/IMG_0001.JPG")
        try write("CARD/DCIM/101CANON/IMG_0002.JPG")
        chmod(root.appendingPathComponent("CARD/DCIM/101CANON").path, 0)
        let listing = try XCTUnwrap(source("CARD").list())
        XCTAssertEqual(listing.files.map(\.name), ["IMG_0001.JPG"])
        XCTAssertEqual(listing.unread, ["CARD/DCIM/101CANON: Permission denied"])
    }

    func testASourceKnowsWhatIsInItAndWhenItIsGone() throws {
        try write("CARD/DCIM/100CANON/IMG_0001.JPG")
        let card = try source("CARD")
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: card.root.appendingPathComponent("DCIM"))
        XCTAssertTrue(card.holds(card.root))
        XCTAssertTrue(card.holds(card.root.appendingPathComponent("DCIM/2026/not there yet")))
        XCTAssertTrue(card.holds(link.appendingPathComponent("2026")), "through a link")
        XCTAssertFalse(card.holds(to))
        XCTAssertFalse(card.holds(root))
        XCTAssertTrue(card.isThere)
        try FileManager.default.moveItem(at: card.root, to: root.appendingPathComponent("away"))
        XCTAssertFalse(card.isThere)
    }

    func testADiskIsDescribedWithoutReadingIt() throws {
        // The startup disk: no image, nothing that comes out.
        let disk = try XCTUnwrap(DiskDescription(URL(fileURLWithPath: "/")))
        XCTAssertFalse(disk.isDiskImage)
        XCTAssertFalse(disk.isRemovable)
        XCTAssertEqual(disk.fileSystem, "apfs")
        XCTAssertNil(DiskDescription(root), "a folder is no volume")
    }
}

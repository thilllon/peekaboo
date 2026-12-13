import AppKit
import Darwin
import PeekabooCore

/// The metadata window's map of where a photo was taken (#121): an `MKMapView` with a pin.
///
/// MapKit is not linked: the app never imports it, so neither launch nor browsing loads it (a harness run: not in the
/// process after a folder was browsed, in it once the window shows a photo with GPS). The metadata window loads it with
/// `dlopen` on its utility queue the first time a map is to show (a photo with GPS, the GPS section expanded), then
/// makes the view (`make`) and drives it through the Objective-C runtime; `MetadataWindowTests` checks that nothing of
/// the app links it.
final class MapPane {
    static let frameworkPath = "/System/Library/Frameworks/MapKit.framework/MapKit"

    /// MapKit is loaded in this process (by a map, or anything else).
    static var isFrameworkLoaded: Bool {
        guard let handle = dlopen(frameworkPath, RTLD_NOLOAD | RTLD_LAZY) else { return false }
        dlclose(handle)
        return true
    }

    let view: NSView
    private let annotation: NSObject

    /// Load MapKit (about 1 ms the first time; making the `MKMapView` then costs about 40 ms on the main thread): on a
    /// utility queue, before `make`. False when it cannot be loaded.
    static func loadFramework() -> Bool { dlopen(frameworkPath, RTLD_NOW) != nil }

    /// A map view of `frame` (main thread), MapKit loaded first if it is not yet; nil when it cannot be (a macOS
    /// without it).
    static func make(frame: NSRect) -> MapPane? {
        guard loadFramework(),
              let viewClass = NSClassFromString("MKMapView") as? NSView.Type,
              let annotationClass = NSClassFromString("MKPointAnnotation") as? NSObject.Type else { return nil }
        return MapPane(view: viewClass.init(frame: frame), annotation: annotationClass.init())
    }

    private init(view: NSView, annotation: NSObject) {
        self.view = view
        self.annotation = annotation
        view.perform(NSSelectorFromString("addAnnotation:"), with: annotation)
    }

    /// Centre the map on `location`, about `span` degrees of latitude across, with the pin there.
    func show(_ location: MetadataReport.Location, span: Double = 0.02) {
        // `setCoordinate:` takes a CLLocationCoordinate2D and `setRegion:animated:` an MKCoordinateRegion: structs of
        // two and four doubles, which arm64 (AAPCS64, homogeneous floating-point aggregates) passes in d0–d1 and d0–d3,
        // exactly as it passes as many separate doubles. Apple silicon only, as the app.
        typealias SetCoordinate = @convention(c) (AnyObject, Selector, Double, Double) -> Void
        typealias SetRegion = @convention(c) (AnyObject, Selector, Double, Double, Double, Double, Bool) -> Void
        let coordinate = NSSelectorFromString("setCoordinate:"), region = NSSelectorFromString("setRegion:animated:")
        guard annotation.responds(to: coordinate), view.responds(to: region) else { return }
        unsafeBitCast(annotation.method(for: coordinate), to: SetCoordinate.self)(
            annotation, coordinate, location.latitude, location.longitude)
        unsafeBitCast(view.method(for: region), to: SetRegion.self)(
            view, region, location.latitude, location.longitude, span, span, false)
    }

    /// The map's centre (tests): MapKit's `centerCoordinate`, read back through key-value coding.
    var center: MetadataReport.Location? {
        guard let value = view.value(forKey: "centerCoordinate") as? NSValue else { return nil }
        var pair = (0.0, 0.0)
        withUnsafeMutableBytes(of: &pair) { value.getValue($0.baseAddress!, size: $0.count) }
        return MetadataReport.Location(latitude: pair.0, longitude: pair.1)
    }
}

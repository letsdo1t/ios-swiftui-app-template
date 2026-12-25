import SwiftUI
import CoreLocation

/// Location is requested only after the user taps the Location tool or Use current location.
@MainActor final class NaiseEditorLocation: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var label: String?
    @Published private(set) var error: String?
    @Published private(set) var loading = false
    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    func request() {
        guard !loading else { return }
        error = nil
        label = nil
        loading = true
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse: manager.requestLocation()
        default: fail("Location access is off. Enter a location manually or enable it in Settings.")
        }
    }

    func cancel() {
        loading = false
        manager.stopUpdatingLocation()
        geocoder.cancelGeocode()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard loading else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: manager.requestLocation()
        case .denied, .restricted: fail("Location access is unavailable. You can enter it manually.")
        default: break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard loading else { return }
        guard let location = locations.last else { fail("Location unavailable. Enter a location manually."); return }
        let coordinates = String(format: "%.3f°, %.3f°", location.coordinate.latitude, location.coordinate.longitude)
        Task { @MainActor in
            let marks = try? await geocoder.reverseGeocodeLocation(location)
            guard loading, !Task.isCancelled else { return }
            let mark = marks?.first
            let parts = [mark?.locality, mark?.administrativeArea].compactMap { $0 }
            var seen = Set<String>()
            let unique = parts.filter { seen.insert($0).inserted }
            label = unique.isEmpty ? coordinates : unique.joined(separator: ", ")
            loading = false
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard loading else { return }
        fail("Location unavailable. Enter a location manually.")
    }

    private func fail(_ message: String) {
        error = message
        loading = false
    }
}

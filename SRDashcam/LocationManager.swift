import Foundation
import CoreLocation

final class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var speedKmh: Double?      // nil = 无定位/速度无效，界面显示 --
    @Published var coordinate: CLLocationCoordinate2D?
    @Published var authorized = false

    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 1
    }

    func start() {
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorized = manager.authorizationStatus == .authorizedWhenInUse
            || manager.authorizationStatus == .authorizedAlways
        if authorized { manager.startUpdatingLocation() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        coordinate = loc.coordinate
        // speed 单位 m/s，负数表示无效
        speedKmh = loc.speed >= 0 ? loc.speed * 3.6 : nil
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        speedKmh = nil
    }

    /// 水印文本（时间 + 车速 + 坐标）
    func watermarkText(date: Date = Date()) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var parts = [fmt.string(from: date)]
        if let speedKmh {
            parts.append(String(format: "%.0f km/h", speedKmh))
        } else {
            parts.append("-- km/h")
        }
        if let coordinate {
            parts.append(String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude))
        }
        return parts.joined(separator: "  ")
    }
}

import CoreLocation
import Foundation

/// Entrada 37 — diário de viagem. Grava o trajeto real (um ponto a cada ~15 m ou 10 s) num
/// arquivo GPX em Documents/Viagens enquanto a navegação está ativa. O app já é visível no
/// app Arquivos (`UIFileSharingEnabled`), então os GPX saem do iPhone sem Mac. Sem
/// dependências: o GPX é texto.
@MainActor
public final class TripRecorder: ObservableObject {
    public static let shared = TripRecorder()

    public struct Trip: Identifiable {
        public let id: URL
        public var url: URL { id }
        public let name: String
        public let date: Date
        public let sizeBytes: Int
    }

    @Published public private(set) var isRecording = false
    @Published public private(set) var pointCount = 0
    @Published public private(set) var distanceMeters: Double = 0
    @Published public private(set) var trips: [Trip] = []

    private var points: [CLLocation] = []
    private var fileURL: URL?
    private var startedAt: Date?
    private var destination: String?
    private var lastKept: CLLocation?
    private var lastWriteAt = Date()
    private static let minDistance: CLLocationDistance = 15
    private static let minInterval: TimeInterval = 10
    private static let flushEvery = 40

    private init() { refreshTrips() }

    private static var directory: URL? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let dir = docs.appendingPathComponent("Viagens", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func start(destination: String?) {
        if isRecording { stop() }
        guard let dir = Self.directory else { return }
        let now = Date()
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd_HHmmss"
        fileURL = dir.appendingPathComponent("viagem_\(fmt.string(from: now)).gpx")
        startedAt = now
        self.destination = destination
        points = []
        pointCount = 0
        distanceMeters = 0
        lastKept = nil
        isRecording = true
        FrameLogger.shared.logEvent("TripRecorder: gravando viagem em \(fileURL?.lastPathComponent ?? "?")")
    }

    public func add(_ location: CLLocation) {
        guard isRecording, location.horizontalAccuracy >= 0, location.horizontalAccuracy < 80 else { return }
        if let last = lastKept {
            let moved = location.distance(from: last)
            let dt = location.timestamp.timeIntervalSince(last.timestamp)
            guard moved >= Self.minDistance || dt >= Self.minInterval else { return }
            distanceMeters += moved
        }
        lastKept = location
        points.append(location)
        pointCount = points.count
        if points.count % Self.flushEvery == 0 || Date().timeIntervalSince(lastWriteAt) > 60 { write() }
    }

    public func stop() {
        guard isRecording else { return }
        isRecording = false
        if points.count >= 2 { write() }
        FrameLogger.shared.logEvent(String(format: "TripRecorder: viagem salva — %d pontos, %.1f km", points.count, distanceMeters / 1000))
        points = []
        lastKept = nil
        refreshTrips()
    }

    public func delete(_ trip: Trip) {
        try? FileManager.default.removeItem(at: trip.url)
        refreshTrips()
    }

    public func refreshTrips() {
        guard let dir = Self.directory,
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else {
            trips = []
            return
        }
        trips = files.filter { $0.pathExtension == "gpx" }.compactMap { url in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return Trip(id: url, name: url.deletingPathExtension().lastPathComponent,
                        date: values?.contentModificationDate ?? .distantPast,
                        sizeBytes: values?.fileSize ?? 0)
        }.sorted { $0.date > $1.date }
    }

    // MARK: - GPX

    private func write() {
        guard let fileURL, !points.isEmpty else { return }
        lastWriteAt = Date()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        xml += "<gpx version=\"1.1\" creator=\"MotoBridge\" xmlns=\"http://www.topografix.com/GPX/1/1\">\n"
        xml += "  <metadata><name>Viagem \(Self.escape(destination.map { "para \($0)" } ?? ""))</name>"
        if let startedAt { xml += "<time>\(iso.string(from: startedAt))</time>" }
        xml += "</metadata>\n  <trk><name>\(Self.escape(destination ?? "Viagem"))</name><trkseg>\n"
        for p in points {
            xml += String(format: "    <trkpt lat=\"%.6f\" lon=\"%.6f\">", p.coordinate.latitude, p.coordinate.longitude)
            if p.verticalAccuracy >= 0 { xml += String(format: "<ele>%.1f</ele>", p.altitude) }
            xml += "<time>\(iso.string(from: p.timestamp))</time>"
            if p.speed >= 0 { xml += String(format: "<extensions><speed>%.2f</speed></extensions>", p.speed) }
            xml += "</trkpt>\n"
        }
        xml += "  </trkseg></trk>\n</gpx>\n"
        try? xml.data(using: .utf8)?.write(to: fileURL, options: .atomic)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

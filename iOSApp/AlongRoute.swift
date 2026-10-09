import CoreLocation
import MapKit
import SwiftUI

/// Entrada 39 — paradas no caminho: posto, restaurante, farmácia etc. ao longo da ROTA (ou
/// perto de você, sem rota). Usa `MKLocalSearch` (mesmo motor do app Mapas, precisa de
/// internet) em alguns pontos amostrados à frente na rota e filtra o que fica perto dela.
@MainActor
public final class AlongRoute: ObservableObject {
    public static let shared = AlongRoute()

    public enum Category: String, CaseIterable, Identifiable {
        case fuel, food, coffee, pharmacy, parking, hospital, atm
        public var id: String { rawValue }

        var title: String {
            switch self {
            case .fuel: return "Posto"
            case .food: return "Comer"
            case .coffee: return "Café"
            case .pharmacy: return "Farmácia"
            case .parking: return "Estac."
            case .hospital: return "Hospital"
            case .atm: return "Caixa"
            }
        }

        var query: String {
            switch self {
            case .fuel: return "posto de gasolina"
            case .food: return "restaurante"
            case .coffee: return "cafeteria"
            case .pharmacy: return "farmácia"
            case .parking: return "estacionamento"
            case .hospital: return "hospital pronto socorro"
            case .atm: return "caixa eletrônico"
            }
        }

        var symbol: String {
            switch self {
            case .fuel: return "fuelpump.fill"
            case .food: return "fork.knife"
            case .coffee: return "cup.and.saucer.fill"
            case .pharmacy: return "cross.case.fill"
            case .parking: return "parkingsign"
            case .hospital: return "cross.fill"
            case .atm: return "banknote.fill"
            }
        }
    }

    public struct Place: Identifiable {
        public let id: String
        public let name: String
        public let coordinate: CLLocationCoordinate2D
        public let category: Category
        public let item: MKMapItem
        /// Distância pela rota a partir de você até o ponto mais próximo da parada (nil sem rota).
        public let alongMeters: Double?
        /// Quanto a parada fica fora da rota (linha reta até o ponto da rota mais próximo).
        public let offRouteMeters: Double?
        /// Distância em linha reta até você.
        public let directMeters: Double
    }

    @Published public private(set) var results: [Place] = []
    @Published public private(set) var selected: Category?
    @Published public private(set) var isSearching = false
    @Published public private(set) var message: String?

    private var searchToken = 0

    private init() {}

    public func clear() {
        searchToken += 1
        results = []
        selected = nil
        isSearching = false
        message = nil
    }

    // MARK: - Busca

    /// Pontos à frente na rota a cada `spacing` m (até `maxAhead`), mais o fim da rota.
    private struct RouteGeometry {
        let coords: [CLLocationCoordinate2D]
        let cumulative: [Double]   // distância acumulada (m) desde coords[0]
        let startIndex: Int        // ponto da rota mais próximo de você
    }

    private func geometry(route: MKRoute, from location: CLLocation) -> RouteGeometry? {
        let poly = route.polyline
        let n = poly.pointCount
        guard n >= 2 else { return nil }
        var coords = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(latitude: 0, longitude: 0), count: n)
        poly.getCoordinates(&coords, range: NSRange(location: 0, length: n))
        var cumulative = [Double](repeating: 0, count: n)
        for i in 1..<n {
            let a = CLLocation(latitude: coords[i - 1].latitude, longitude: coords[i - 1].longitude)
            let b = CLLocation(latitude: coords[i].latitude, longitude: coords[i].longitude)
            cumulative[i] = cumulative[i - 1] + b.distance(from: a)
        }
        var best = 0
        var bestD = Double.greatestFiniteMagnitude
        for i in 0..<n {
            let d = Self.flatDistanceSquared(coords[i], location.coordinate)
            if d < bestD { bestD = d; best = i }
        }
        return RouteGeometry(coords: coords, cumulative: cumulative, startIndex: best)
    }

    /// Distância² aproximada (equirretangular, m²) — barata, boa pra comparar pontos próximos.
    private static func flatDistanceSquared(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let mPerDeg = 111_320.0
        let dLat = (a.latitude - b.latitude) * mPerDeg
        let dLon = (a.longitude - b.longitude) * mPerDeg * cos(((a.latitude + b.latitude) / 2) * .pi / 180)
        return dLat * dLat + dLon * dLon
    }

    public func search(_ category: Category, navigation: NavigationManager) async {
        searchToken += 1
        let token = searchToken
        selected = category
        results = []
        message = nil
        guard let here = navigation.lastLocation else {
            message = "Sem localização ainda — aguarde o GPS."
            isSearching = false
            return
        }
        isSearching = true
        defer { if token == searchToken { isSearching = false } }

        let geo = navigation.route.flatMap { geometry(route: $0, from: here) }
        var centers: [CLLocationCoordinate2D] = [here.coordinate]
        if let geo {
            centers = []
            let base = geo.cumulative[geo.startIndex]
            let total = geo.cumulative[geo.coords.count - 1] - base
            let spacing = 8_000.0
            let maxAhead = min(total, 40_000)
            var target = 2_000.0
            var idx = geo.startIndex
            while target <= maxAhead + 1 {
                while idx < geo.coords.count - 1, geo.cumulative[idx] - base < target { idx += 1 }
                centers.append(geo.coords[idx])
                target += spacing
            }
            if centers.isEmpty { centers = [geo.coords[geo.coords.count - 1]] }
            if total <= 40_000, let last = geo.coords.last, centers.count < 6,
               centers.last.map({ $0.latitude != last.latitude || $0.longitude != last.longitude }) ?? true { centers.append(last) }
        }

        var found: [String: Place] = [:]
        for center in centers.prefix(6) {
            guard token == searchToken else { return }
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = category.query
            request.region = MKCoordinateRegion(center: center, latitudinalMeters: 12_000, longitudinalMeters: 12_000)
            request.resultTypes = .pointOfInterest
            guard let response = try? await MKLocalSearch(request: request).start() else { continue }
            for item in response.mapItems {
                let coord = item.placemark.coordinate
                let name = item.name ?? category.title
                let key = "\(name)|\(String(format: "%.4f,%.4f", coord.latitude, coord.longitude))"
                guard found[key] == nil else { continue }
                let direct = CLLocation(latitude: coord.latitude, longitude: coord.longitude).distance(from: here)
                var along: Double?
                var off: Double?
                if let geo {
                    var bestIdx = geo.startIndex
                    var bestD = Double.greatestFiniteMagnitude
                    for i in geo.startIndex..<geo.coords.count {
                        let d = Self.flatDistanceSquared(geo.coords[i], coord)
                        if d < bestD { bestD = d; bestIdx = i }
                    }
                    off = bestD.squareRoot()
                    along = geo.cumulative[bestIdx] - geo.cumulative[geo.startIndex]
                    guard let o = off, o <= 4_000 else { continue }
                } else if direct > 8_000 {
                    continue
                }
                found[key] = Place(id: key, name: name, coordinate: coord, category: category, item: item,
                                   alongMeters: along, offRouteMeters: off, directMeters: direct)
            }
        }
        guard token == searchToken else { return }
        var list = Array(found.values)
        if geo != nil {
            list.sort { ($0.alongMeters ?? 0) < ($1.alongMeters ?? 0) }
        } else {
            list.sort { $0.directMeters < $1.directMeters }
        }
        results = Array(list.prefix(10))
        if results.isEmpty {
            message = geo != nil ? "Nada encontrado perto dos próximos 40 km da rota." : "Nada encontrado por perto."
        }
        FrameLogger.shared.logEvent("AlongRoute: \(category.query) → \(results.count) resultados (\(geo != nil ? "ao longo da rota" : "perto de você"))")
    }
}

// MARK: - Cartão "No caminho"

/// Chips de categoria + lista de resultados. Funciona sem rota ("perto de você") e com rota
/// ("à frente na rota").
@MainActor
struct NearbyCard: View {
    @EnvironmentObject private var navigation: NavigationManager
    @ObservedObject private var along = AlongRoute.shared

    var body: some View {
        Card(title: navigation.route == nil ? "Perto de você" : "No caminho", systemImage: "mappin.and.ellipse") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(AlongRoute.Category.allCases) { cat in
                        Button {
                            Task { await along.search(cat, navigation: navigation) }
                        } label: {
                            Label(cat.title, systemImage: cat.symbol)
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .foregroundStyle(along.selected == cat ? Color.black : Theme.accent)
                                .background(Capsule().fill(along.selected == cat ? Theme.accent : Theme.accent.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if along.isSearching {
                HStack(spacing: 8) {
                    ProgressView().tint(Theme.accent)
                    Text("Procurando…").foregroundStyle(.white.opacity(0.6))
                }
                .font(.system(size: 14, design: .rounded))
            }
            if let message = along.message {
                Text(message)
                    .font(.system(size: 14, design: .rounded))
                    .foregroundStyle(.white.opacity(0.6))
            }
            ForEach(along.results) { place in
                row(place)
            }
            if !along.results.isEmpty {
                Button("Limpar resultados") { along.clear() }
                    .buttonStyle(SecondaryButtonStyle(color: .white.opacity(0.7)))
            }
        }
    }

    private func row(_ place: AlongRoute.Place) -> some View {
        HStack(spacing: 12) {
            Image(systemName: place.category.symbol)
                .foregroundStyle(Theme.sunset)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(place.name)
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text(detail(place))
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer(minLength: 8)
            Button(navigation.state == .navigating ? "Parar" : "Ir") {
                navigation.requestAuthorization()
                let item = place.item
                Task {
                    await navigation.navigateToStop(item)
                    along.clear()
                }
            }
            .font(.system(size: 14, weight: .bold, design: .rounded))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .foregroundStyle(.white)
            .background(Capsule().fill(Theme.blue))
            .buttonStyle(.plain)
        }
    }

    private func detail(_ place: AlongRoute.Place) -> String {
        if let along = place.alongMeters, let off = place.offRouteMeters {
            return "\(Fmt.distance(along)) à frente · \(Fmt.distance(off)) fora da rota"
        }
        return "a \(Fmt.distance(place.directMeters))"
    }
}

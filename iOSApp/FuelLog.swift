import Combine
import CoreLocation
import Foundation
import UIKit

/// Entrada 39 — dados da moto que o app acumula sozinho (hodômetro e viagem pelo GPS) e o
/// diário de abastecimento (consumo, custo por km, autonomia estimada). Tudo local, em
/// UserDefaults (JSON) — sem conta, sem servidor.

// MARK: - Hodômetro / viagem

/// O iPhone não lê o hodômetro da moto (o painel não manda telemetria — ver ESTADO_DO_PROJETO),
/// então o app soma a distância percorrida pelo GPS enquanto está aberto/navegando e o usuário
/// calibra uma vez (`setOdometer`) com o valor real do painel da moto. Depois disso o número
/// segue o da moto com erro pequeno (só deixa de somar com o app fechado e sem navegação).
@MainActor
public final class RideStats: ObservableObject {
    public static let shared = RideStats()

    private static let trackedKey = "motobridge.ride.trackedKm"
    private static let offsetKey = "motobridge.ride.offsetKm"
    private static let tripKey = "motobridge.ride.tripKm"
    private static let maxKey = "motobridge.ride.maxKmh"

    /// Quilômetros somados pelo app desde sempre (nunca zera).
    @Published public private(set) var trackedKm: Double
    /// Diferença entre o hodômetro real da moto e o somado pelo app (calibração).
    @Published public private(set) var offsetKm: Double
    /// Contador de viagem (zerável).
    @Published public private(set) var tripKm: Double
    /// Maior velocidade da viagem atual (km/h).
    @Published public private(set) var maxSpeedKmh: Double

    public var odometerKm: Double { max(0, offsetKm + trackedKm) }

    private var lastFix: CLLocation?
    private var lastSaveAt = Date.distantPast

    private init() {
        let d = UserDefaults.standard
        trackedKm = d.double(forKey: Self.trackedKey)
        offsetKm = d.double(forKey: Self.offsetKey)
        tripKm = d.double(forKey: Self.tripKey)
        maxSpeedKmh = d.double(forKey: Self.maxKey)
    }

    /// Chamado a cada fix de GPS (parado ou navegando).
    public func ingest(_ location: CLLocation) {
        guard location.horizontalAccuracy >= 0, location.horizontalAccuracy < 50 else { return }
        defer { lastFix = location }
        let kmh = location.speed >= 0 ? location.speed * 3.6 : 0
        if kmh > maxSpeedKmh, kmh < 300 {
            maxSpeedKmh = kmh
        }
        guard let last = lastFix else { return }
        let dt = location.timestamp.timeIntervalSince(last.timestamp)
        guard dt > 0, dt < 30 else { return }
        let moved = location.distance(from: last)
        // Descarta saltos impossíveis (> 250 km/h) e o "tremor" do GPS parado.
        guard moved <= dt * 70 else { return }
        let moving = location.speed >= 1.0 || (location.speed < 0 && moved / dt >= 1.5)
        guard moving else { return }
        let km = moved / 1000
        trackedKm += km
        tripKm += km
        saveIfNeeded()
    }

    public func resetTrip() {
        tripKm = 0
        maxSpeedKmh = 0
        saveNow()
    }

    /// Calibra: "o hodômetro da moto marca X agora".
    public func setOdometer(_ value: Double) {
        guard value.isFinite, value >= 0 else { return }
        offsetKm = value - trackedKm
        saveNow()
    }

    private func saveIfNeeded() {
        if Date().timeIntervalSince(lastSaveAt) > 10 { saveNow() }
    }

    private func saveNow() {
        lastSaveAt = Date()
        let d = UserDefaults.standard
        d.set(trackedKm, forKey: Self.trackedKey)
        d.set(offsetKm, forKey: Self.offsetKey)
        d.set(tripKm, forKey: Self.tripKey)
        d.set(maxSpeedKmh, forKey: Self.maxKey)
    }
}

// MARK: - Abastecimento

public struct FuelEntry: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var date: Date
    public var odometerKm: Double
    public var liters: Double
    public var totalPrice: Double?
    public var fullTank: Bool
}

@MainActor
public final class FuelLog: ObservableObject {
    public static let shared = FuelLog()

    private static let entriesKey = "motobridge.fuel.entries"
    private static let tankKey = "motobridge.fuel.tankLiters"

    @Published public private(set) var entries: [FuelEntry] = []
    /// Capacidade do tanque (L). Padrão 15 — ajustável na aba Moto.
    @Published public var tankLiters: Double {
        didSet { UserDefaults.standard.set(tankLiters, forKey: Self.tankKey) }
    }

    private init() {
        let saved = UserDefaults.standard.double(forKey: Self.tankKey)
        tankLiters = saved > 0 ? saved : 15
        if let data = UserDefaults.standard.data(forKey: Self.entriesKey),
           let decoded = try? JSONDecoder().decode([FuelEntry].self, from: data) {
            entries = decoded.sorted { $0.odometerKm > $1.odometerKm }
        }
    }

    public func add(date: Date, odometerKm: Double, liters: Double, totalPrice: Double?, fullTank: Bool) {
        guard liters > 0, odometerKm >= 0 else { return }
        entries.append(FuelEntry(date: date, odometerKm: odometerKm, liters: liters,
                                 totalPrice: totalPrice, fullTank: fullTank))
        entries.sort { $0.odometerKm > $1.odometerKm }
        save()
    }

    public func remove(id: UUID) {
        entries.removeAll { $0.id == id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.entriesKey)
        }
    }

    // MARK: - Estatísticas

    /// Trechos entre dois tanques cheios consecutivos: litros abastecidos DEPOIS do primeiro
    /// cheio até o segundo (inclusive) ÷ km rodados entre os dois. É o método padrão do
    /// "tanque cheio a tanque cheio" — abastecimentos parciais no meio entram na conta.
    private struct Segment {
        let km: Double
        let liters: Double
        let cost: Double?
    }

    private var segments: [Segment] {
        let asc = entries.sorted { $0.odometerKm < $1.odometerKm }
        var result: [Segment] = []
        var lastFullIndex: Int?
        for (i, entry) in asc.enumerated() where entry.fullTank {
            if let a = lastFullIndex {
                let between = asc[(a + 1)...i]
                let liters = between.reduce(0) { $0 + $1.liters }
                let km = entry.odometerKm - asc[a].odometerKm
                if km > 0, liters > 0 {
                    let prices = between.compactMap { $0.totalPrice }
                    let cost = prices.count == between.count ? prices.reduce(0, +) : nil
                    result.append(Segment(km: km, liters: liters, cost: cost))
                }
            }
            lastFullIndex = i
        }
        return result
    }

    /// Consumo médio (km/l) de todos os trechos.
    public var averageKmPerLiter: Double? {
        let s = segments
        let liters = s.reduce(0) { $0 + $1.liters }
        guard liters > 0 else { return nil }
        return s.reduce(0) { $0 + $1.km } / liters
    }

    /// Consumo do último trecho (km/l).
    public var lastKmPerLiter: Double? {
        guard let s = segments.last, s.liters > 0 else { return nil }
        return s.km / s.liters
    }

    /// Custo por km (R$) nos trechos com preço informado em todos os abastecimentos.
    public var costPerKm: Double? {
        let priced = segments.filter { $0.cost != nil }
        let km = priced.reduce(0) { $0 + $1.km }
        guard km > 0 else { return nil }
        return priced.reduce(0) { $0 + ($1.cost ?? 0) } / km
    }

    /// Autonomia com o tanque cheio (km).
    public var fullTankRangeKm: Double? {
        averageKmPerLiter.map { $0 * tankLiters }
    }

    /// Quanto ainda deve ter no tanque (L), estimado: tanque cheio no último "cheio" menos o
    /// consumido desde então, mais o que entrou em abastecimentos parciais depois dele.
    public func estimatedFuelLiters(odometerKm: Double) -> Double? {
        guard let kml = averageKmPerLiter, kml > 0 else { return nil }
        let asc = entries.sorted { $0.odometerKm < $1.odometerKm }
        guard let fullIndex = asc.lastIndex(where: { $0.fullTank }) else { return nil }
        let base = asc[fullIndex]
        let added = asc[(fullIndex + 1)...].reduce(0) { $0 + $1.liters }
        let used = max(0, odometerKm - base.odometerKm) / kml
        return min(tankLiters, max(0, tankLiters + added - used))
    }

    /// Autonomia restante (km) com o combustível estimado.
    public func remainingRangeKm(odometerKm: Double) -> Double? {
        guard let kml = averageKmPerLiter, let liters = estimatedFuelLiters(odometerKm: odometerKm) else { return nil }
        return liters * kml
    }
}

// MARK: - Bateria do iPhone

@MainActor
public final class DeviceStatus: ObservableObject {
    public static let shared = DeviceStatus()

    @Published public private(set) var batteryPercent: Int?
    @Published public private(set) var charging = false

    private init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        refresh()
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        }
    }

    public func refresh() {
        let level = UIDevice.current.batteryLevel
        batteryPercent = level >= 0 ? Int((level * 100).rounded()) : nil
        let state = UIDevice.current.batteryState
        charging = state == .charging || state == .full
    }
}

// MARK: - Formatação (pt-BR)

enum Fmt {
    private static let locale = Locale(identifier: "pt_BR")

    static func number(_ value: Double, decimals: Int = 0) -> String {
        let f = NumberFormatter()
        f.locale = locale
        f.numberStyle = .decimal
        f.minimumFractionDigits = decimals
        f.maximumFractionDigits = decimals
        return f.string(from: NSNumber(value: value)) ?? String(format: "%.\(decimals)f", value)
    }

    static func money(_ value: Double) -> String {
        let f = NumberFormatter()
        f.locale = locale
        f.numberStyle = .currency
        return f.string(from: NSNumber(value: value)) ?? String(format: "R$ %.2f", value)
    }

    /// "12,3 km" ou "850 m".
    static func distance(_ meters: Double) -> String {
        meters >= 1000 ? "\(number(meters / 1000, decimals: 1)) km" : "\(Int(meters.rounded())) m"
    }

    /// Lê "12,5" ou "12.5" digitado pelo usuário.
    static func parse(_ text: String) -> Double? {
        let clean = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !clean.isEmpty, let v = Double(clean), v.isFinite else { return nil }
        return v
    }

    static func cardinal(_ degrees: Double) -> String {
        let names = ["N", "NE", "L", "SE", "S", "SO", "O", "NO"]
        let idx = Int(((degrees.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) + 22.5) / 45) % 8
        return names[idx]
    }
}

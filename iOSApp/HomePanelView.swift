import CoreLocation
import SwiftUI

/// Entrada 39 — PÁGINA INICIAL DA MOTO: o que o painel espelha quando o espelhamento está de pé
/// e não há navegação. Mesmo princípio do `PanelView` (canvas fixo 1024×480 pré-distorcido
/// com `scaleEffect` — o iPhone fica em retrato, o painel recebe paisagem perfeita): a
/// ilustração da entrada (moto neon ao pôr do sol) ocupa o fundo e os mostradores ficam em
/// cartões escuros por cima, em fontes grandes e alto contraste (leitura no sol).
///
/// Mostradores: velocidade (GPS), bússola, altitude, bateria do iPhone, viagem, hodômetro,
/// autonomia e consumo (aba Moto). Sem animação contínua além do relógio de 1 s — um fundo
/// parado comprime melhor em H.264.
@MainActor
struct HomePanelView: View {
    @EnvironmentObject private var navigation: NavigationManager
    @ObservedObject private var health = SessionHealth.shared
    @ObservedObject private var stats = RideStats.shared
    @ObservedObject private var fuel = FuelLog.shared
    @ObservedObject private var device = DeviceStatus.shared

    let onExit: () -> Void

    private static let canvasWidth: CGFloat = 1024
    private static let canvasHeight: CGFloat = 480

    var body: some View {
        GeometryReader { geo in
            canvas
                .frame(width: Self.canvasWidth, height: Self.canvasHeight)
                .scaleEffect(x: geo.size.width / Self.canvasWidth,
                             y: geo.size.height / Self.canvasHeight,
                             anchor: .topLeading)
        }
        .ignoresSafeArea()
        .background(Color.black)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .contentShape(Rectangle())
        .onTapGesture { onExit() }
        .onAppear {
            device.refresh()
            navigation.startPassiveUpdates()
        }
    }

    // MARK: - Canvas 1024×480

    private var canvas: some View {
        ZStack(alignment: .topLeading) {
            MotoHeroArt().equatable()
            TimelineView(.periodic(from: .now, by: 1)) { context in
                overlay(now: context.date)
            }
        }
        .frame(width: Self.canvasWidth, height: Self.canvasHeight)
        .clipped()
    }

    private func overlay(now: Date) -> some View {
        ZStack(alignment: .topLeading) {
            // Cabeçalho: logo + nome + estado da conexão
            HStack(spacing: 14) {
                MotoBridgeLogo(size: 64)
                VStack(alignment: .leading, spacing: 6) {
                    Text("MotoBridge")
                        .font(.system(size: 34, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                    statusPill(now: now)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.black.opacity(0.55)))
            .offset(x: 24, y: 20)

            // Velocidade (grande)
            speedCard
                .frame(width: 404, height: 150)
                .offset(x: 596, y: 20)

            // Bússola / altitude / bateria
            HStack(spacing: 12) {
                compassCard
                tile(label: "ALTITUDE", value: altitudeText, unit: "m", color: .white)
                batteryCard
            }
            .frame(width: 404, height: 130)
            .offset(x: 596, y: 182)

            // Faixa inferior: viagem / hodômetro / autonomia / consumo
            HStack(spacing: 12) {
                tile(label: "VIAGEM", value: Fmt.number(stats.tripKm, decimals: 1), unit: "km", color: Theme.accent)
                tile(label: "HODÔMETRO", value: Fmt.number(stats.odometerKm.rounded()), unit: "km", color: .white)
                tile(label: "AUTONOMIA", value: rangeText, unit: rangeText == "—" ? "" : "km", color: rangeColor)
                tile(label: "CONSUMO", value: consumptionText, unit: consumptionText == "—" ? "" : "km/l", color: .white)
            }
            .frame(width: 976, height: 118)
            .offset(x: 24, y: 340)
        }
        .frame(width: Self.canvasWidth, height: Self.canvasHeight, alignment: .topLeading)
    }

    // MARK: - Peças

    private static var cardFill: Color { Color.black.opacity(0.66) }

    private func statusPill(now: Date) -> some View {
        let (text, color): (String, Color) = {
            if health.apDeaf { return ("Wi-Fi do painel travou", Theme.bad) }
            if navigation.state == .arrived {
                return (navigation.pendingFinalName.map { "Parada · retomar: \($0)" } ?? "Chegou ao destino", Theme.good)
            }
            if let since = health.mirrorUpSince {
                return ("Painel conectado · \(StatusSummary.duration(now.timeIntervalSince(since)))", Theme.good)
            }
            return ("Aguardando o painel", Theme.warn)
        }()
        return HStack(spacing: 8) {
            Circle().fill(color).frame(width: 12, height: 12)
            Text(text)
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
        }
    }

    private var speedKmh: Int? {
        guard let s = navigation.lastLocation?.speed, s >= 0 else { return nil }
        let kmh = Int((s * 3.6).rounded())
        return kmh < 3 ? 0 : kmh
    }

    private var speedCard: some View {
        HStack(alignment: .lastTextBaseline, spacing: 10) {
            Text(speedKmh.map(String.init) ?? "—")
                .font(.system(size: 112, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
            VStack(alignment: .leading, spacing: 4) {
                Text("km/h")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.accent)
                Text("máx \(Int(stats.maxSpeedKmh.rounded()))")
                    .font(.system(size: 18, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Self.cardFill))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Theme.accent.opacity(0.35), lineWidth: 1.5))
    }

    /// Rumo: curso do GPS em movimento (mais confiável), bússola parado.
    private var headingDegrees: Double? {
        if let loc = navigation.lastLocation, loc.speed > 2, loc.course >= 0 { return loc.course }
        return navigation.heading
    }

    private var compassCard: some View {
        let h = headingDegrees
        return VStack(spacing: 2) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.25), lineWidth: 3)
                Text("N")
                    .font(.system(size: 16, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.sunset)
                    .offset(y: -34)
                Rectangle().fill(Color.white.opacity(0.35)).frame(width: 2, height: 10).offset(y: 34)
                Rectangle().fill(Color.white.opacity(0.35)).frame(width: 10, height: 2).offset(x: 34)
                Rectangle().fill(Color.white.opacity(0.35)).frame(width: 10, height: 2).offset(x: -34)
            }
            .rotationEffect(.degrees(-(h ?? 0)))
            .overlay(
                Image(systemName: "arrowtriangle.up.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(Theme.accent)
                    .offset(y: -2)
            )
            .frame(width: 84, height: 84)
            Text(h.map { "\(Fmt.cardinal($0)) \(Int($0.rounded()))°" } ?? "—")
                .font(.system(size: 22, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Self.cardFill))
    }

    private var altitudeText: String {
        guard let loc = navigation.lastLocation, loc.verticalAccuracy >= 0 else { return "—" }
        return Fmt.number(loc.altitude.rounded())
    }

    private var batteryCard: some View {
        let pct = device.batteryPercent
        let color: Color = {
            guard let pct else { return .white }
            if device.charging { return Theme.good }
            return pct <= 20 ? Theme.bad : (pct <= 40 ? Theme.warn : .white)
        }()
        return tile(label: device.charging ? "BATERIA ⚡" : "BATERIA iPHONE",
                    value: pct.map(String.init) ?? "—", unit: pct == nil ? "" : "%", color: color)
    }

    private var rangeText: String {
        guard let km = fuel.remainingRangeKm(odometerKm: stats.odometerKm) else { return "—" }
        return Fmt.number(km.rounded())
    }

    private var rangeColor: Color {
        guard let km = fuel.remainingRangeKm(odometerKm: stats.odometerKm) else { return .white }
        return km < 40 ? Theme.bad : (km < 80 ? Theme.warn : Theme.good)
    }

    private var consumptionText: String {
        guard let v = fuel.averageKmPerLiter else { return "—" }
        return Fmt.number(v, decimals: 1)
    }

    private func tile(label: String, value: String, unit: String, color: Color) -> some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .tracking(1)
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 44, weight: .heavy, design: .rounded))
                    .foregroundStyle(color)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Self.cardFill))
    }
}

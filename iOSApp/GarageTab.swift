import SwiftUI

/// Entrada 39 — aba "Moto": hodômetro/viagem (somados pelo GPS e calibrados por você),
/// diário de abastecimento e as estatísticas que alimentam o painel inicial da moto
/// (consumo, custo por km, autonomia estimada).
@MainActor
struct GarageTab: View {
    @ObservedObject private var stats = RideStats.shared
    @ObservedObject private var fuel = FuelLog.shared
    @ObservedObject private var health = SessionHealth.shared
    let onShowPanel: () -> Void

    @State private var showAddFuel = false
    @State private var showOdometerAlert = false
    @State private var odometerText = ""
    @State private var tankText = ""
    @State private var showTankAlert = false

    var body: some View {
        NavigationView {
            ThemedScroll {
                panelCard
                odometerCard
                fuelStatsCard
                historyCard
            }
            .navigationTitle("Moto")
            .sheet(isPresented: $showAddFuel) {
                AddFuelSheet()
            }
            .alert("Hodômetro da moto", isPresented: $showOdometerAlert) {
                TextField("km", text: $odometerText).keyboardType(.decimalPad)
                Button("Salvar") {
                    if let v = Fmt.parse(odometerText) { stats.setOdometer(v) }
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("Digite o que o painel da moto marca agora. O app segue somando pelo GPS a partir daí.")
            }
            .alert("Capacidade do tanque", isPresented: $showTankAlert) {
                TextField("litros", text: $tankText).keyboardType(.decimalPad)
                Button("Salvar") {
                    if let v = Fmt.parse(tankText), v > 0, v < 100 { fuel.tankLiters = v }
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("Em litros (usada pra estimar a autonomia).")
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: - Cartões

    private var panelCard: some View {
        Card(title: "Painel da moto", systemImage: "rectangle.on.rectangle") {
            Text(health.mirrorUpSince != nil
                 ? "Painel conectado. Ele mostra a página inicial (velocidade, bússola, bateria, viagem, autonomia) quando não há navegação — e continua assim mesmo com você em outro app ou com a tela bloqueada."
                 : "Conecte ao painel na aba Conexão. Quando subir, a página inicial aparece sozinha no painel.")
                .font(.system(size: 14, design: .rounded))
                .foregroundStyle(.white.opacity(0.65))
            Button {
                onShowPanel()
            } label: {
                Label("Prévia do painel no celular", systemImage: "play.rectangle.fill")
            }
            .buttonStyle(PrimaryButtonStyle())
        }
    }

    private var odometerCard: some View {
        Card(title: "Hodômetro e viagem", systemImage: "gauge.with.dots.needle.67percent") {
            HStack(spacing: 12) {
                StatTile(value: Fmt.number(stats.odometerKm.rounded()) + " km", label: "hodômetro", color: .white)
                StatTile(value: Fmt.number(stats.tripKm, decimals: 1) + " km", label: "viagem", color: Theme.accent)
                StatTile(value: "\(Int(stats.maxSpeedKmh.rounded())) km/h", label: "velocidade máx.", color: .white)
            }
            HStack(spacing: 10) {
                Button("Ajustar hodômetro") {
                    odometerText = String(Int(stats.odometerKm.rounded()))
                    showOdometerAlert = true
                }
                .buttonStyle(SecondaryButtonStyle())
                Button("Zerar viagem") { stats.resetTrip() }
                    .buttonStyle(SecondaryButtonStyle(color: Theme.warn))
            }
            Text("O iPhone não lê o hodômetro da moto: o app soma a distância pelo GPS enquanto está aberto ou navegando. Ajuste uma vez com o valor do painel.")
                .font(.system(size: 12, design: .rounded))
                .foregroundStyle(.white.opacity(0.45))
        }
    }

    private var fuelStatsCard: some View {
        let range = fuel.remainingRangeKm(odometerKm: stats.odometerKm)
        let liters = fuel.estimatedFuelLiters(odometerKm: stats.odometerKm)
        return Card(title: "Combustível", systemImage: "fuelpump.fill") {
            HStack(spacing: 12) {
                StatTile(value: fuel.averageKmPerLiter.map { Fmt.number($0, decimals: 1) + " km/l" } ?? "—",
                         label: "consumo médio")
                StatTile(value: fuel.lastKmPerLiter.map { Fmt.number($0, decimals: 1) + " km/l" } ?? "—",
                         label: "último trecho")
            }
            HStack(spacing: 12) {
                StatTile(value: fuel.costPerKm.map { Fmt.money($0) } ?? "—", label: "custo por km")
                StatTile(value: fuel.fullTankRangeKm.map { Fmt.number($0.rounded()) + " km" } ?? "—",
                         label: "autonomia (tanque cheio)")
            }
            HStack(spacing: 12) {
                StatTile(value: range.map { Fmt.number($0.rounded()) + " km" } ?? "—",
                         label: "autonomia agora",
                         color: range.map { $0 < 40 ? Theme.bad : ($0 < 80 ? Theme.warn : Theme.good) } ?? .white)
                StatTile(value: liters.map { Fmt.number($0, decimals: 1) + " L" } ?? "—", label: "no tanque (estim.)")
            }
            if fuel.averageKmPerLiter == nil {
                Text("Registre ao menos dois abastecimentos de tanque cheio (com o hodômetro de cada um) pra calcular consumo e autonomia.")
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(.white.opacity(0.45))
            }
            HStack(spacing: 10) {
                Button {
                    showAddFuel = true
                } label: {
                    Label("Abastecimento", systemImage: "plus.circle.fill")
                }
                .buttonStyle(PrimaryButtonStyle())
                Button("Tanque: \(Fmt.number(fuel.tankLiters, decimals: 1)) L") {
                    tankText = Fmt.number(fuel.tankLiters, decimals: 1)
                    showTankAlert = true
                }
                .buttonStyle(SecondaryButtonStyle())
            }
        }
    }

    private var historyCard: some View {
        Card(title: "Histórico", systemImage: "list.bullet.rectangle") {
            if fuel.entries.isEmpty {
                Text("Nenhum abastecimento registrado.")
                    .font(.system(size: 14, design: .rounded))
                    .foregroundStyle(.white.opacity(0.6))
            }
            ForEach(fuel.entries) { entry in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(Fmt.number(entry.liters, decimals: 2)) L" + (entry.fullTank ? " · cheio" : " · parcial"))
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                        Text("\(Fmt.number(entry.odometerKm.rounded())) km · \(Self.dateFormatter.string(from: entry.date))"
                             + (entry.totalPrice.map { " · \(Fmt.money($0))" } ?? ""))
                            .font(.system(size: 12, design: .rounded))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    Spacer()
                    Button {
                        fuel.remove(id: entry.id)
                    } label: {
                        Image(systemName: "trash").foregroundStyle(Theme.bad.opacity(0.85))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .none
        return f
    }()
}

// MARK: - Novo abastecimento

@MainActor
private struct AddFuelSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var stats = RideStats.shared
    @State private var litersText = ""
    @State private var priceText = ""
    @State private var odometerText = ""
    @State private var fullTank = true
    @State private var date = Date()

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Litros", text: $litersText).keyboardType(.decimalPad)
                    TextField("Valor total (R$) — opcional", text: $priceText).keyboardType(.decimalPad)
                    TextField("Hodômetro (km)", text: $odometerText).keyboardType(.decimalPad)
                    Toggle("Encheu o tanque", isOn: $fullTank)
                    DatePicker("Data", selection: $date, displayedComponents: .date)
                } footer: {
                    Text("Consumo = km entre dois tanques cheios ÷ litros colocados nesse intervalo. Abastecimento parcial entra na conta do próximo cheio.")
                }
            }
            .navigationTitle("Abastecimento")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Salvar") { save() }
                        .disabled(Fmt.parse(litersText) == nil || Fmt.parse(odometerText) == nil)
                }
            }
            .onAppear {
                if odometerText.isEmpty { odometerText = String(Int(stats.odometerKm.rounded())) }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func save() {
        guard let liters = Fmt.parse(litersText), let odo = Fmt.parse(odometerText) else { return }
        FuelLog.shared.add(date: date, odometerKm: odo, liters: liters,
                           totalPrice: Fmt.parse(priceText), fullTank: fullTank)
        dismiss()
    }
}

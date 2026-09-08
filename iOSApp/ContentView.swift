import SwiftUI
import MapKit
import MotoBridgeProtocol

struct ContentView: View {
    @EnvironmentObject private var ble: BLEManager
    @EnvironmentObject private var navigation: NavigationManager
    @EnvironmentObject private var telemetry: TelemetryStore

    var body: some View {
        TabView {
            ConnectionTab()
                .tabItem { Label("Conexão", systemImage: "antenna.radiowaves.left.and.right") }

            NavigationTab()
                .tabItem { Label("Navegação", systemImage: "location.north.line") }

            TelemetryTab()
                .tabItem { Label("Telemetria", systemImage: "speedometer") }
        }
        .onAppear {
            navigation.requestAuthorization()
        }
    }
}

// MARK: - Conexão

private struct ConnectionTab: View {
    @EnvironmentObject private var ble: BLEManager

    var body: some View {
        NavigationView {
            List {
                Section("Status") {
                    LabeledContent("Estado", value: describe(ble.state))
                    if let status = ble.handshakeStatus {
                        LabeledContent("Handshake", value: "\(status)")
                    }
                }
                Section {
                    Button(action: { ble.startScan() }) {
                        Label("Conectar ao painel", systemImage: "bolt.horizontal.circle")
                    }
                    .disabled(isBusy)

                    Button(role: .destructive, action: { ble.disconnect() }) {
                        Label("Desconectar", systemImage: "xmark.circle")
                    }
                }
                Section {
                    Text("Serviço BLE confirmado na captura real da Urban 150 "
                         + "(0000b360…bcbc). Se o painel for de outra variante de chip, "
                         + "essa tela vai ficar em \"scanning\" sem achar nada — nesse "
                         + "caso precisamos escanear todos os serviços do periférico.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("MotoBridge")
        }
    }

    private var isBusy: Bool {
        switch ble.state {
        case .scanning, .connecting, .discoveringServices, .handshaking, .connected:
            return true
        default:
            return false
        }
    }

    private func describe(_ state: BLEManager.ConnectionState) -> String {
        switch state {
        case .idle: return "Ocioso"
        case .scanning: return "Procurando painel…"
        case .connecting: return "Conectando…"
        case .discoveringServices: return "Descobrindo serviços…"
        case .handshaking: return "Autenticando…"
        case .connected: return "Conectado"
        case .disconnected(let reason): return "Desconectado" + (reason.map { " (\($0))" } ?? "")
        }
    }
}

// MARK: - Navegação

private struct NavigationTab: View {
    @EnvironmentObject private var navigation: NavigationManager
    @EnvironmentObject private var ble: BLEManager
    @State private var query: String = ""
    @State private var results: [MKMapItem] = []
    @State private var searchTask: Task<Void, Never>?

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                if navigation.state == .idle {
                    searchSection
                } else {
                    activeNavigationSection
                }
            }
            .navigationTitle("Navegação")
        }
    }

    private var searchSection: some View {
        VStack {
            TextField("Buscar endereço ou lugar", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding()
                .onChange(of: query) { newValue in
                    searchTask?.cancel()
                    guard newValue.count > 2 else { results = []; return }
                    searchTask = Task {
                        let found = await navigation.search(query: newValue)
                        if !Task.isCancelled { results = found }
                    }
                }

            List(results.indices, id: \.self) { index in
                let item = results[index]
                Button {
                    Task { await navigation.startNavigation(to: item) }
                } label: {
                    VStack(alignment: .leading) {
                        Text(item.name ?? "Sem nome")
                        if let address = item.placemark.title {
                            Text(address).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if ble.state != .connected {
                Text("Conecte no painel primeiro pra mandar a navegação por BLE.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .padding()
            }
        }
    }

    private var activeNavigationSection: some View {
        VStack(spacing: 16) {
            switch navigation.state {
            case .searchingRoute:
                ProgressView("Calculando rota…")
            case .navigating:
                if let info = navigation.lastSentInfo {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(navigation.destinationName ?? "Destino").font(.headline)
                        Text(info.roadName).font(.subheadline)
                        LabeledContent("Próxima manobra", value: "\(info.crossDestDis) m")
                        LabeledContent("Restante", value: "\(info.remainDis) m")
                        LabeledContent("Velocidade", value: "\(info.speedKmh) km/h")
                    }
                    .padding()
                } else {
                    ProgressView("Aguardando localização…")
                }
            case .arrived:
                Text("Chegou ao destino 🏁").font(.headline)
            case .error(let message):
                Text("Erro: \(message)").foregroundStyle(.red)
            default:
                EmptyView()
            }

            Button(role: .destructive) {
                navigation.stopNavigation()
            } label: {
                Label("Encerrar navegação", systemImage: "xmark.circle")
            }
            .padding()

            Text("Ícone de manobra (crossCode) enviado ao painel é heurístico — ainda "
                 + "não calibrado visualmente contra o painel real. Ver aviso em "
                 + "NavigationManager.swift.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
        }
        .padding()
    }
}

// MARK: - Telemetria

private struct TelemetryTab: View {
    @EnvironmentObject private var telemetry: TelemetryStore

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text("Layout dos bytes de telemetria ainda não foi validado contra "
                         + "tráfego real (ver ECPTelemetry.swift). Os valores abaixo são "
                         + "brutos — só pra calibração, não confie neles ainda.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                Section("Campos recebidos (\(telemetry.frameCount) frames)") {
                    if telemetry.rawFields.isEmpty {
                        Text("Nenhum frame de telemetria recebido ainda.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(telemetry.rawFields.sorted(by: { $0.key < $1.key }), id: \.key) { fieldID, value in
                            LabeledContent(telemetry.label(for: fieldID), value: "\(value)")
                        }
                    }
                }
            }
            .navigationTitle("Telemetria")
        }
    }
}

#Preview {
    let ble = BLEManager(phoneID: "preview")
    return ContentView()
        .environmentObject(ble)
        .environmentObject(NavigationManager(bleManager: ble))
        .environmentObject(TelemetryStore(bleManager: ble))
}

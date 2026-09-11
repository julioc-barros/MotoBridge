import SwiftUI
import MapKit
import MotoBridgeProtocol
import UIKit

struct ContentView: View {
    @EnvironmentObject private var ble: BLEManager
    @EnvironmentObject private var navigation: NavigationManager
    @EnvironmentObject private var telemetry: TelemetryStore

    /// Modo painel (Fase 1/PanelView): entra SOZINHO quando uma navegação começa (fluxo do
    /// plano: buscar destino → PanelView → ReplayKit captura → painel mostra) e sai com um
    /// toque na própria PanelView (sem encerrar a navegação — dá pra voltar pelo botão da
    /// aba Navegação). `fullScreenCover` em vez de `sheet`: precisa cobrir 100% da tela,
    /// porque a tela INTEIRA é o que o painel espelha.
    @State private var showPanelView = false

    var body: some View {
        TabView {
            ConnectionTab()
                .tabItem { Label("Conexão", systemImage: "antenna.radiowaves.left.and.right") }

            NavigationTab(showPanelView: $showPanelView)
                .tabItem { Label("Navegação", systemImage: "location.north.line") }

            TelemetryTab()
                .tabItem { Label("Telemetria", systemImage: "speedometer") }

            DebugTab()
                .tabItem { Label("Debug", systemImage: "ladybug") }
        }
        .onAppear {
            navigation.requestAuthorization()
        }
        .onChange(of: navigation.state) { newState in
            switch newState {
            case .navigating:
                showPanelView = true
            case .idle, .arrived, .error:
                showPanelView = false
            default:
                break
            }
        }
        .fullScreenCover(isPresented: $showPanelView) {
            PanelView(onExit: { showPanelView = false })
                // Repassado explicitamente: a propagação de environmentObject pra
                // sheets/covers tem histórico de falhas em versões do SwiftUI — e sem
                // ele a PanelView crasharia no primeiro acesso.
                .environmentObject(navigation)
        }
    }
}

// MARK: - Conexão

private struct ConnectionTab: View {
    @EnvironmentObject private var ble: BLEManager
    @EnvironmentObject private var hotspotConfig: HotspotConfig
    @EnvironmentObject private var mirrorBridge: MirrorBridgeClient

    var body: some View {
        NavigationView {
            List {
                Section("Status") {
                    LabeledContent("Estado", value: describe(ble.state))
                    if let status = ble.handshakeStatus {
                        LabeledContent("Handshake", value: "\(status)")
                    }
                }
                Section("Ponte WiFi (mirror)") {
                    TextField("SSID do Hotspot Pessoal", text: $hotspotConfig.ssid)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Senha do Hotspot Pessoal", text: $hotspotConfig.password)
                    LabeledContent("Ponte mirror", value: describe(mirrorBridge.status))
                    Text("Ligue o Hotspot Pessoal em Ajustes primeiro (iOS não deixa um "
                         + "app de terceiro criar hotspot sozinho). Preencha aqui as "
                         + "mesmas credenciais — são mandadas ao painel (cmd 82) assim "
                         + "que a conexão BLE fecha, testando se a ponte WiFi (mirror) "
                         + "é o passo que falta pro painel sair da tela de pareamento. "
                         + "Ver ESTADO_DO_PROJETO.md, seção 7.1.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button(action: { ble.startScan() }) {
                        Label("Conectar ao painel", systemImage: "bolt.horizontal.circle")
                    }
                    .disabled(isBusy)

                    Button(role: .destructive, action: {
                        FrameLogger.shared.logEvent("UI: usuário tocou o botão \"Desconectar\"")
                        ble.disconnect()
                    }) {
                        Label("Desconectar", systemImage: "xmark.circle")
                    }
                }
                Section {
                    Text("Scan filtra pelo UUID de anúncio real do painel (6967) e, se "
                         + "não achar nada em ~6s, cai pra um scan sem filtro casando pelo "
                         + "nome \"WSB_EC_…\". O UUID de serviço GATT (0000b360…bcbc) só é "
                         + "usado depois de conectar — corrigido em 2026-09-08 (a versão "
                         + "anterior filtrava o scan com esse UUID, que nunca aparece no "
                         + "anúncio, e por isso travava em \"scanning\" pra sempre). Se "
                         + "ainda travar, veja a aba Debug: as entradas SCAN mostram tudo "
                         + "que foi encontrado por perto, mesmo sem conectar.")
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

    private func describe(_ status: MirrorBridgeClient.Status) -> String {
        switch status {
        case .idle: return "Ocioso"
        case .connecting: return "Conectando…"
        case .sentIdentity: return "Identidade enviada…"
        case .accepted: return "Aceita ✅"
        case .rejected: return "Rejeitada ❌"
        case .failed(let message): return "Falhou (\(message))"
        }
    }
}

// MARK: - Navegação

private struct NavigationTab: View {
    @EnvironmentObject private var navigation: NavigationManager
    @EnvironmentObject private var ble: BLEManager
    @Binding var showPanelView: Bool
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
                    // Pede o upgrade pra `.authorizedAlways` bem no momento em que a
                    // navegação começa — é o momento natural/recomendado pela Apple pra esse
                    // prompt (usuário acabou de pedir a feature que precisa dele), e cobre o
                    // caso de `.onAppear` (ligado em ContentView) só ter conseguido o
                    // `.whenInUse` inicial. Sem isso, guiar com o celular bloqueado não
                    // funciona (ver ESTADO_DO_PROJETO.md seção 7.7).
                    navigation.requestAuthorization()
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

            if navigation.state == .navigating {
                Button {
                    showPanelView = true
                } label: {
                    Label("Mostrar no painel", systemImage: "map.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .padding(.horizontal)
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

// MARK: - Debug

/// Wrapper só pra dar Identifiable a uma URL exportada, sem estender o tipo URL
/// (evita colidir com uma futura conformidade Identifiable do próprio SDK).
private struct ExportedLog: Identifiable {
    let id = UUID()
    let url: URL
}

private struct DebugTab: View {
    @EnvironmentObject private var ble: BLEManager
    @ObservedObject private var logger = FrameLogger.shared
    @State private var exportedLog: ExportedLog?
    @State private var markerText: String = ""

    /// Marcações rápidas de um toque só — pensadas pra usar em pé do lado da moto, sem
    /// precisar digitar. Cobrem as perguntas que mais importam pro teste de campo atual
    /// (ver ESTADO_DO_PROJETO.md): o que a tela do painel está mostrando, e quando muda.
    private let quickMarkers = ["Tela: QR code", "Tela MUDOU!", "Tela: mapa/nav", "Painel desligou/RST"]

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text("Log bruto (TX = celular→painel, RX = painel→celular já "
                         + "reassemblado, RX-raw = notificação BLE crua, SCAN = periférico "
                         + "achado durante a busca, EVENT = ciclo de vida BLE (conectou/"
                         + "desconectou/erro), MARCA = anotação manual sua). "
                         + "Deixa essa aba aberta durante o teste na moto — conecta, navega, "
                         + "deixa a telemetria rolar — e no fim toca em Exportar. Se \"Conectar "
                         + "ao painel\" ainda travar, as entradas SCAN aqui mostram exatamente "
                         + "o que o app está vendo por perto, mesmo sem conseguir conectar. "
                         + "O log também autosalva sozinho a cada ~15 entradas (arquivo "
                         + "motobridge_autosave.txt), então mesmo se o app fechar sozinho não "
                         + "perde o teste todo.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Testes experimentais (painel) — 2026-09-10") {
                    Text("Manda comandos isolados, sem precisar de rota GPS real — pra testar "
                         + "em segundos, parado do lado da moto, se ALGUMA coisa muda na tela "
                         + "do painel. Ver ESTADO_DO_PROJETO.md seção 7.9. Toque um botão, "
                         + "observe o painel por ~2-3s, e marque acima o que viu.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Guide ON (cmd 5, experimental)") {
                        sendExperimental(try? ECPNavigation.buildGuideFrame(active: true),
                                          marker: "TESTE: guide ON (cmd5) enviado")
                    }
                    Button("Guide OFF (cmd 5, experimental)") {
                        sendExperimental(try? ECPNavigation.buildGuideFrame(active: false),
                                          marker: "TESTE: guide OFF (cmd5) enviado")
                    }
                    Button("NaviInfo de teste (cmd 20, dados fake)") {
                        let info = ECPNavigation.NaviInfo(
                            status: .navigating, crossCode: 1, crossDestDis: 100,
                            roadName: "TESTE MOTOBRIDGE", speedKmh: 42, remainDis: 1234,
                            remainTimeSeconds: 300
                        )
                        sendExperimental(try? ECPNavigation.buildFrame(info),
                                          marker: "TESTE: NaviInfo fake (cmd20) enviado")
                    }
                    Button("Fim de navegação (NAVI_END, isolado)") {
                        sendExperimental(try? ECPNavigation.buildEndNavigationFrame(),
                                          marker: "TESTE: NAVI_END isolado enviado")
                    }
                    if ble.state != .connected {
                        Text("Conecte no painel primeiro (aba Conexão) — os botões acima não "
                             + "fazem nada sem uma conexão BLE ativa.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                Section("Roadmap: clima / altitude / GPS (cmd 2/86, 7, 87) — 2026-09-10") {
                    Text("Payload byte-exato do decompilado (`PacketBuilder_rl_d`), mas NUNCA "
                         + "testado contra o painel real. Valores fixos só pra ver se o painel "
                         + "reage a algo — não representam dado real ainda. Ver "
                         + "ESTADO_DO_PROJETO.md seção 9.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Clima de teste (cmd 2)") {
                        let info = ECPWeather.WeatherInfo(
                            name: "Ensolarado", typeCode: 1, windLevel: 2, windDirection: 3,
                            temperature: 28, humidity: 60
                        )
                        sendExperimental(try? ECPWeather.buildFrame(info),
                                          marker: "TESTE: clima (cmd2) enviado")
                    }
                    Button("Clima de teste — variante update (cmd 86)") {
                        let info = ECPWeather.WeatherInfo(
                            name: "Ensolarado", typeCode: 1, windLevel: 2, windDirection: 3,
                            temperature: 28, humidity: 60
                        )
                        sendExperimental(try? ECPWeather.buildUpdateFrame(info),
                                          marker: "TESTE: clima update (cmd86) enviado")
                    }
                    Button("Altitude de teste (cmd 7, 800m)") {
                        sendExperimental(try? ECPAltitude.buildFrame(meters: 800),
                                          marker: "TESTE: altitude (cmd7) enviado")
                    }
                    Button("GPS de teste (cmd 87)") {
                        let position = ECPGps.Position(
                            longitude: -46.633309, latitude: -23.550520, altitude: 760,
                            locationName: "TESTE MOTOBRIDGE"
                        )
                        sendExperimental(try? ECPGps.buildFrame(position),
                                          marker: "TESTE: GPS (cmd87) enviado")
                    }
                    Button("Mensagem genérica de teste (cmd 85)") {
                        sendExperimental(try? ECPGenericMessage.buildFrame("TESTE MOTOBRIDGE"),
                                          marker: "TESTE: mensagem genérica (cmd85) enviado")
                    }
                    if ble.state != .connected {
                        Text("Conecte no painel primeiro (aba Conexão) — os botões acima não "
                             + "fazem nada sem uma conexão BLE ativa.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                Section("Marcar o que você está vendo agora") {
                    ForEach(quickMarkers, id: \.self) { marker in
                        Button(marker) {
                            logger.logMarker(marker)
                        }
                    }
                    HStack {
                        TextField("Outra observação...", text: $markerText)
                        Button("Marcar") {
                            let text = markerText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty else { return }
                            logger.logMarker(text)
                            markerText = ""
                        }
                        .disabled(markerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                Section("\(logger.entries.count) entradas") {
                    if logger.entries.isEmpty {
                        Text("Nenhum frame registrado ainda.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(logger.entries.reversed()) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(entry.direction.rawValue)  \(entry.commandName)"
                                     + (entry.command.map { " (\($0))" } ?? ""))
                                    .font(.caption.bold())
                                Text(entry.hex)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Debug")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            if let url = logger.writeToDocuments() {
                                exportedLog = ExportedLog(url: url)
                            }
                        } label: {
                            Label("Exportar (compartilhar)", systemImage: "square.and.arrow.up")
                        }
                        Button(role: .destructive) {
                            logger.clear()
                        } label: {
                            Label("Limpar log", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .sheet(item: $exportedLog) { export in
                ActivityView(activityItems: [export.url])
            }
        }
    }

    /// Manda um frame de teste isolado e já deixa uma MARCA no log com o mesmo timestamp —
    /// facilita correlacionar depois "que botão foi apertado" com "o que mudou na tela",
    /// sem depender só do TX cru (que mostra o comando mas não a intenção do teste).
    private func sendExperimental(_ frame: [UInt8]?, marker: String) {
        guard let frame else { return }
        ble.send(frame)
        logger.logMarker(marker)
    }
}

/// Wrapper mínimo do UIActivityViewController (share sheet nativo) — usado pra
/// compartilhar o arquivo de log exportado sem precisar de Mac/Files app.
private struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

#Preview {
    let ble = BLEManager(phoneID: "preview")
    return ContentView()
        .environmentObject(ble)
        .environmentObject(NavigationManager(bleManager: ble))
        .environmentObject(TelemetryStore(bleManager: ble))
        .environmentObject(HotspotConfig())
        .environmentObject(ble.mirrorBridge)
}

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

                    // 25º teste: no campo, a única saída pra uma sessão travada era matar
                    // o app inteiro. Este botão faz o mesmo por dentro (fecha as portas de
                    // mirror → painel derruba a sessão → re-anuncia BLE → scan do zero).
                    Button(action: { ble.userRequestedFullRestart() }) {
                        Label("Reiniciar conexão (reset completo)", systemImage: "arrow.clockwise.circle")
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
        case .scanning, .connecting, .discoveringServices, .handshaking, .connected, .connectedMirrorOnly:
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
        case .connectedMirrorOnly: return "Conectado (só espelhamento — BLE caiu, vídeo segue)"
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
                // Entrada 26 (25º teste): sugestões em TEMPO REAL a cada tecla, via
                // MKLocalSearchCompleter (mesmo motor do app Mapas) — antes cada tecla
                // disparava uma MKLocalSearch completa, lenta e sem ranking de "enquanto
                // digito". OBS: MapKit é ONLINE — sem internet não há sugestão nem rota.
                .onChange(of: query) { newValue in
                    navigation.updateSearchQuery(newValue)
                }
                // Fallback: Enter sem escolher sugestão → busca completa e navega pro
                // primeiro resultado (comportamento antigo, pré-autocomplete).
                .onSubmit {
                    let text = query
                    guard !text.isEmpty else { return }
                    navigation.requestAuthorization()
                    Task {
                        if let item = await navigation.search(query: text).first {
                            await navigation.startNavigation(to: item)
                        }
                    }
                }

            // `enumerated()` congela (índice, elemento) juntos — indexar de volta em
            // `navigation.searchSuggestions[i]` crasharia se o array mudar entre o diff
            // da List e a render (muda a CADA tecla).
            // (Closures em Swift NÃO fazem splat de tupla — o elemento chega como uma
            // tupla (offset, element) única, daí o `pair` + `let` em vez de `_, s in`.)
            List(Array(navigation.searchSuggestions.enumerated()), id: \.offset) { pair in
                let suggestion = pair.element
                Button {
                    // Pede o upgrade pra `.authorizedAlways` bem no momento em que a
                    // navegação começa — é o momento natural/recomendado pela Apple pra esse
                    // prompt (usuário acabou de pedir a feature que precisa dele), e cobre o
                    // caso de `.onAppear` (ligado em ContentView) só ter conseguido o
                    // `.whenInUse` inicial. Sem isso, guiar com o celular bloqueado não
                    // funciona (ver ESTADO_DO_PROJETO.md seção 7.7).
                    navigation.requestAuthorization()
                    Task {
                        // A sugestão é só texto — resolve em MKMapItem (com coordenada)
                        // antes de traçar a rota.
                        if let item = await navigation.resolve(suggestion) {
                            await navigation.startNavigation(to: item)
                        }
                    }
                } label: {
                    VStack(alignment: .leading) {
                        Text(suggestion.title)
                        if !suggestion.subtitle.isEmpty {
                            Text(suggestion.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            // Entrada 27 (pedido do 25º teste): trânsito/rota alternativa atrás de config.
            Toggle(isOn: $navigation.trafficRoutingEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Trânsito em tempo real")
                    Text("ETA com trânsito + troca automática se houver rota ≥2 min mais rápida (checa a cada 5 min, precisa de internet)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal)

            // Entrada 28 (achado dos logs do 26º teste: autorização travada em
            // "Ao Usar o App" em todas as sessões). Com a correção do beginTracking o
            // background já funciona assim mesmo, mas "Sempre" é mais robusto (o iOS
            // trata o app com mais prioridade) — e o prompt de upgrade só aparece 1 vez
            // na vida do app, então depois disso o único caminho é os Ajustes.
            if navigation.locationAuthStatus == .authorizedWhenInUse {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Localização está em \"Ao Usar o App\". Pra navegação mais confiável com a tela bloqueada, mude pra \"Sempre\" nos Ajustes.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Abrir Ajustes do MotoBridge") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .font(.footnote.weight(.semibold))
                }
                .padding(.horizontal)
            } else if navigation.locationAuthStatus == .denied || navigation.locationAuthStatus == .restricted {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Sem permissão de localização — a navegação não funciona. Libere nos Ajustes.")
                        .font(.footnote)
                        .foregroundStyle(.red)
                    Button("Abrir Ajustes do MotoBridge") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .font(.footnote.weight(.semibold))
                }
                .padding(.horizontal)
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
                // Seções de botões experimentais BLE (cmd 5/20/NAVI_END e cmd 2/86/7/87/85)
                // removidas em 2026-09-11 a pedido do usuário (25º teste): nenhum desses
                // comandos jamais produziu reação no painel em nenhum teste de campo. Os
                // builders (ECPWeather/ECPAltitude/ECPGps/ECPGenericMessage) continuam no
                // pacote MotoBridgeProtocol caso um firmware futuro os suporte.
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

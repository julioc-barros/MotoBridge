import SwiftUI
import MapKit
import MotoBridgeProtocol
import UIKit

/// Identificador do build (entrada 30). O CI não carimba número de build visível, então
/// este rótulo é atualizado MANUALMENTE a cada lote de mudanças — é como se confere na
/// rua se o TestFlight realmente entregou o build novo. Formato: entrada do changelog
/// (ESTADO_DO_PROJETO.md) + data. ATUALIZAR SEMPRE que subir um lote novo.
enum AppBuildInfo {
    static let label = "entrada 40 — 09/10/2026"
}

/// Logo vetorial do MotoBridge (entrada 30): arco de ponte + seta de navegação,
/// desenhada em Path puro (o SF Symbol "motorcycle" só existe no iOS 17+; o alvo é 16).
/// Original, sem marca de terceiros. Usada como cabeçalho da aba Conexão — ícone do
/// app (Asset catalog) fica pra depois, porque gerar PNG confiável sem Mac é arriscado.
struct MotoBridgeLogo: View {
    var size: CGFloat = 56

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.05, green: 0.35, blue: 0.9),
                                              Color(red: 0.0, green: 0.15, blue: 0.45)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            // Arco da ponte + tabuleiro
            Path { path in
                let w = size, h = size
                path.move(to: CGPoint(x: w * 0.12, y: h * 0.72))
                path.addQuadCurve(to: CGPoint(x: w * 0.88, y: h * 0.72),
                                  control: CGPoint(x: w * 0.5, y: h * 0.28))
                path.move(to: CGPoint(x: w * 0.08, y: h * 0.78))
                path.addLine(to: CGPoint(x: w * 0.92, y: h * 0.78))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: size * 0.06, lineCap: .round))
            // Seta de navegação sobre o arco
            Path { path in
                let w = size, h = size
                path.move(to: CGPoint(x: w * 0.5, y: h * 0.18))
                path.addLine(to: CGPoint(x: w * 0.62, y: h * 0.5))
                path.addLine(to: CGPoint(x: w * 0.5, y: h * 0.42))
                path.addLine(to: CGPoint(x: w * 0.38, y: h * 0.5))
                path.closeSubpath()
            }
            .fill(Color(red: 0.3, green: 0.85, blue: 1.0))
        }
        .frame(width: size, height: size)
    }
}

@MainActor
struct ContentView: View {
    @EnvironmentObject private var ble: BLEManager
    @EnvironmentObject private var navigation: NavigationManager
    @ObservedObject private var health = SessionHealth.shared

    /// Modo painel: tela cheia que o painel da moto espelha — `PanelView` (mapa) durante a
    /// navegação, `HomePanelView` (página inicial da entrada 39) nas outras horas. Abre SOZINHO
    /// quando uma navegação começa ou quando o espelhamento sobe, e fecha com um toque na
    /// própria tela (sem encerrar nada — volta pelo botão "Mostrar no painel"). `fullScreenCover`
    /// em vez de `sheet`: precisa cobrir 100% da tela, porque a tela INTEIRA é o que o painel
    /// espelha.
    @State private var showPanelView = false
    /// O usuário fechou o modo painel nesta sessão de espelhamento: não reabrir sozinho a cada
    /// mudança de estado (zera quando o espelhamento cai).
    @State private var panelDismissed = false
    @State private var showSplash = true

    var body: some View {
        ZStack {
            tabs
            if showSplash {
                SplashView()
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .tint(Theme.accent)
        .task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            withAnimation(.easeOut(duration: 0.45)) { showSplash = false }
        }
    }

    private var tabs: some View {
        TabView {
            ConnectionTab(onShowPanel: openPanel)
                .tabItem { Label("Conexão", systemImage: "antenna.radiowaves.left.and.right") }

            NavigationTab(showPanelView: $showPanelView)
                .tabItem { Label("Navegação", systemImage: "location.north.line") }

            // Entrada 39: hodômetro, abastecimentos e estatísticas da moto.
            GarageTab(onShowPanel: openPanel)
                .tabItem { Label("Moto", systemImage: "gauge.with.dots.needle.67percent") }

            // Aba Telemetria removida na entrada 31: 27 testes de campo (incluindo o
            // experimento do cmd 49) provaram que o painel jamais envia telemetria via
            // BLE — o fluxo real é o inverso (celular→painel). Detalhe no
            // ESTADO_DO_PROJETO.md.
            // Entrada 37: voz, avisos, saúde da sessão e diário de viagem.
            SettingsTab()
                .tabItem { Label("Ajustes", systemImage: "slider.horizontal.3") }

            DebugTab()
                .tabItem { Label("Debug", systemImage: "ladybug") }
        }
        .onAppear {
            navigation.requestAuthorization()
            navigation.startPassiveUpdates()
            AlertCenter.shared.requestAuthorizationIfNeeded()
        }
        .onChange(of: navigation.state) { newState in
            switch newState {
            case .navigating:
                if !PanelMode.independent { showPanelView = true }
            case .idle, .arrived, .error:
                // Fim da navegação: com o espelhamento de pé, volta pra página inicial da
                // moto (a menos que o usuário a tenha fechado); sem espelhamento, fecha.
                showPanelView = !PanelMode.independent && health.mirrorUpSince != nil && !panelDismissed
            default:
                break
            }
        }
        .onChange(of: health.mirrorUpSince) { since in
            if since != nil {
                navigation.startPassiveUpdates()
                if !panelDismissed, !PanelMode.independent { showPanelView = true }
            } else {
                panelDismissed = false
                if navigation.state != .navigating { showPanelView = false }
            }
        }
        .fullScreenCover(isPresented: $showPanelView) {
            PanelHost(onExit: {
                panelDismissed = true
                showPanelView = false
            })
            // Repassado explicitamente: a propagação de environmentObject pra
            // sheets/covers tem histórico de falhas em versões do SwiftUI — e sem
            // ele a PanelView crasharia no primeiro acesso.
            .environmentObject(navigation)
        }
    }

    private func openPanel() {
        panelDismissed = false
        showPanelView = true
    }
}

/// Escolhe o que o painel mostra: mapa na navegação, página inicial no resto.
private struct PanelHost: View {
    @EnvironmentObject private var navigation: NavigationManager
    let onExit: () -> Void

    var body: some View {
        if navigation.state == .navigating || navigation.state == .searchingRoute {
            PanelView(onExit: onExit)
        } else {
            HomePanelView(onExit: onExit)
        }
    }
}

// MARK: - Conexão

@MainActor
private struct ConnectionTab: View {
    @EnvironmentObject private var ble: BLEManager
    @EnvironmentObject private var hotspotConfig: HotspotConfig
    @EnvironmentObject private var mirrorBridge: MirrorBridgeClient
    @ObservedObject private var health = SessionHealth.shared
    let onShowPanel: () -> Void

    var body: some View {
        NavigationView {
            ThemedScroll {
                heroCard
                statusCard
                bridgeCard
                actionsCard
            }
            .navigationTitle("MotoBridge")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
    }

    // MARK: Cartões

    /// Entrada 39: ilustração + logo + estado — a "porta de entrada" do app.
    private var heroCard: some View {
        ZStack(alignment: .bottomLeading) {
            MotoHeroArt().equatable()
            LinearGradient(colors: [Color.clear, Color.black.opacity(0.7)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    MotoBridgeLogo(size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("MotoBridge")
                            .font(.system(size: 26, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                        Text(AppBuildInfo.label)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                StatusPill(text: heroStatusText, color: heroStatusColor)
            }
            .padding(16)
        }
        .frame(height: 220)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Theme.cardStroke, lineWidth: 1))
    }

    private var heroStatusText: String {
        if health.apDeaf { return "Wi-Fi do painel travou" }
        if let since = health.mirrorUpSince {
            return "Espelhando · \(StatusSummary.duration(Date().timeIntervalSince(since)))"
        }
        switch ble.state {
        case .idle: return "Desconectado"
        case .scanning: return "Procurando o painel…"
        case .connecting, .discoveringServices, .handshaking: return "Conectando…"
        case .connected: return "Painel conectado"
        case .connectedMirrorOnly: return "Só espelhamento"
        case .disconnected: return "Desconectado"
        }
    }

    private var heroStatusColor: Color {
        if health.apDeaf { return Theme.bad }
        if health.mirrorUpSince != nil { return Theme.good }
        switch ble.state {
        case .connected, .connectedMirrorOnly: return Theme.good
        case .scanning, .connecting, .discoveringServices, .handshaking: return Theme.warn
        case .idle, .disconnected: return Theme.bad
        }
    }

    private var statusCard: some View {
        Card(title: "Status", systemImage: "dot.radiowaves.left.and.right") {
            InfoRow(label: "Estado", value: describe(ble.state))
            if let status = ble.handshakeStatus {
                InfoRow(label: "Rede (cmd 80)", value: describeBuildNet(status))
            }
            InfoRow(label: "Ponte mirror", value: describe(mirrorBridge.status))
        }
    }

    private var bridgeCard: some View {
        Card(title: "Ponte Wi-Fi (mirror)", systemImage: "wifi") {
            // Entrada 32: modo padrão agora é "Rede da moto" — o celular entra no AP do
            // painel (não depende de internet, diferente do Hotspot Pessoal, que o iOS
            // derruba sozinho sem rede celular).
            Picker("Modo", selection: $hotspotConfig.bridgeMode) {
                ForEach(WifiBridgeMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            // Entrada 34: o modo muda o phoneType do cmd 48 (iPhone na rede da moto, Android no
            // hotspot), que só vale numa conexão nova — trocar com o painel conectado reinicia
            // a conexão.
            .onChange(of: hotspotConfig.bridgeMode) { newMode in
                guard isBusy else { return }
                FrameLogger.shared.logEvent("UI: modo da ponte trocado pra \(newMode.label) com conexão ativa — reiniciando a conexão")
                ble.userRequestedFullRestart()
            }
            if hotspotConfig.bridgeMode == .motoNet {
                if let hint = ble.motoNetHint {
                    Text(hint)
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.accent)
                }
                if hotspotConfig.hasPanelNetwork {
                    copyableRow("WiFi da moto", hotspotConfig.panelSSID)
                    copyableRow("Senha", hotspotConfig.panelPassword)
                }
                // Entrada 34: passo a passo do fluxo do app oficial de iPhone — a moto oferece
                // a rede dela (só faz isso quando o celular se anuncia como iPhone, o que a
                // 0.34 passou a fazer neste modo).
                Text("1. Hotspot Pessoal DESLIGADO e Wi-Fi do iPhone ligado.\n2. Conectar ao painel: a moto oferece a rede dela. Com app instalado pelo Sideloadly (conta Apple gratuita) o iPhone NÃO mostra o aviso \"Deseja conectar?\" — entre à mão: Ajustes → Wi-Fi → Outra… → nome e senha acima (WPA2/WPA3), só na 1ª vez; depois o iPhone lembra e entra sozinho.\n3. Volte pro app: o espelhamento liga sozinho quando o iPhone estiver na rede da moto (a rede não tem internet, é normal).\nSe não ligar, exporte o log: ele mostra qual caminho de rede foi testado.")
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(.white.opacity(0.55))
            } else {
                TextField("SSID do Hotspot Pessoal", text: $hotspotConfig.ssid)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .cardField()
                SecureField("Senha do Hotspot Pessoal", text: $hotspotConfig.password)
                    .cardField()
                // Entrada 34 (log de 29/09): iPhone no WiFi do trabalho + Hotspot ligado → ao
                // sair do alcance desse WiFi o hotspot se reconfigurou e o painel perdeu a
                // imagem no meio do trajeto.
                Text("Com o Hotspot Pessoal, o iPhone não pode estar conectado a outro Wi-Fi (casa/trabalho): ao sair do alcance dele o hotspot reinicia e o painel perde a imagem. Antes de sair, desconecte/esqueça essa rede — ou use \"Rede da moto\".")
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(Theme.warn)
            }
        }
    }

    private var actionsCard: some View {
        Card(title: "Ações", systemImage: "bolt.horizontal.circle") {
            Button(action: { ble.startScan() }) {
                Label("Conectar ao painel", systemImage: "bolt.horizontal.circle.fill")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(isBusy)
            .opacity(isBusy ? 0.45 : 1)

            Button(action: onShowPanel) {
                Label("Prévia do painel no celular", systemImage: "rectangle.on.rectangle")
            }
            .buttonStyle(SecondaryButtonStyle())

            // 25º teste: no campo, a única saída pra uma sessão travada era matar o app
            // inteiro. Este botão faz o mesmo por dentro (fecha as portas de mirror → painel
            // derruba a sessão → re-anuncia BLE → scan do zero).
            Button(action: { ble.userRequestedFullRestart() }) {
                Label("Reiniciar conexão (reset completo)", systemImage: "arrow.clockwise.circle")
            }
            .buttonStyle(SecondaryButtonStyle(color: Theme.warn))

            Button(action: {
                FrameLogger.shared.logEvent("UI: usuário tocou o botão \"Desconectar\"")
                ble.disconnect()
            }) {
                Label("Desconectar", systemImage: "xmark.circle")
            }
            .buttonStyle(SecondaryButtonStyle(color: Theme.bad))

            // Revisão da entrada 34: o app só reconecta no painel memorizado (outro painel por
            // perto — moto de amigo — é ignorado). Pra trocar de painel:
            if let otherPanel = ble.ignoredOtherPanelName {
                Text("Outro painel por perto (\(otherPanel)) foi ignorado: o app só conecta no painel memorizado. Trocou de painel? Toque em \"Esquecer painel memorizado\".")
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(Theme.warn)
            }
            if ble.hasKnownPanel {
                Button(action: { ble.forgetKnownPanel() }) {
                    Label("Esquecer painel memorizado", systemImage: "minus.circle")
                }
                .buttonStyle(SecondaryButtonStyle(color: .white.opacity(0.7)))
            }
        }
    }

    /// Linha com valor + botão de copiar (entrada 34 — SSID/senha da rede da moto pra
    /// colar em Ajustes → Wi-Fi → Outra…).
    private func copyableRow(_ title: String, _ value: String) -> some View {
        HStack {
            InfoRow(label: title, value: value)
            Button {
                UIPasteboard.general.string = value
            } label: {
                Image(systemName: "doc.on.doc").foregroundStyle(Theme.accent)
            }
            .buttonStyle(.borderless)
        }
    }

    /// Status do cmd 80 em português (entrada 34 — ver `ECPHandshake.BuildNetStatus`).
    private func describeBuildNet(_ status: Int) -> String {
        switch ECPHandshake.BuildNetStatus(rawValue: status) {
        case .authFail: return "\(status) — autenticação recusada"
        case .authPending: return "\(status) — autenticando"
        case .succeed: return "\(status) — rede montada"
        case .carProvidesNetwork: return "\(status) — moto oferece a rede dela"
        case .usePhoneAP: return "\(status) — moto pede o hotspot do celular"
        case .none: return "\(status)"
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
    // Entrada 30: favoritos persistidos (UserDefaults). @StateObject aqui porque só esta
    // aba usa — não precisa poluir o environment do app inteiro.
    @StateObject private var savedPlaces = SavedPlacesStore()
    // Entrada 31 (lote B): destino via PIN no mapa (toque longo) — ver MapPinPicker.swift.
    @State private var showMapPicker = false
    // Entrada 31 (lote B): apelido de favorito — favorito sendo renomeado + texto do alert.
    @State private var renamingPlace: SavedPlace?
    @State private var nicknameText: String = ""

    var body: some View {
        NavigationView {
            ZStack {
                Theme.background
                VStack(spacing: 0) {
                    if navigation.state == .idle {
                        searchSection
                    } else {
                        activeNavigationSection
                    }
                }
            }
            .navigationTitle("Navegação")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
        .sheet(isPresented: $showMapPicker) {
            MapPinPicker()
                // Repasse explícito — mesma ressalva do fullScreenCover da ContentView
                // (propagação de environmentObject pra sheets tem histórico de falhas).
                .environmentObject(navigation)
        }
        .alert("Apelido do local", isPresented: Binding(
            get: { renamingPlace != nil },
            set: { if !$0 { renamingPlace = nil } }
        )) {
            TextField("Ex.: Casa, Trabalho…", text: $nicknameText)
            Button("Salvar") {
                if let place = renamingPlace {
                    savedPlaces.setNickname(nicknameText, for: place.id)
                }
                renamingPlace = nil
            }
            Button("Cancelar", role: .cancel) { renamingPlace = nil }
        } message: {
            Text("Deixe vazio pra voltar ao endereço original.")
        }
    }

    private var searchSection: some View {
        VStack {
            TextField("Buscar endereço ou lugar", text: $query)
                .cardField()
                .padding(.horizontal)
                .padding(.top, 8)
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
            List {
                // Entrada 30: locais salvos — aparecem quando não há sugestões de busca
                // (busca vazia = tela inicial da aba). Um toque já traça a rota, sem
                // busca de rede pra resolver o endereço (a coordenada já está salva).
                // Entrada 31 (lote B): destino via PIN — pra onde a busca por texto não
                // chega (trilha, portão de trás, "aquela esquina").
                if navigation.searchSuggestions.isEmpty {
                    Section {
                        Button {
                            showMapPicker = true
                        } label: {
                            Label("Escolher destino no mapa", systemImage: "mappin.and.ellipse")
                        }
                    }
                }
                // Entrada 39: paradas perto de você (posto, restaurante, farmácia…).
                if navigation.searchSuggestions.isEmpty {
                    Section {
                        NearbyCard()
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
                if navigation.searchSuggestions.isEmpty, !savedPlaces.places.isEmpty {
                    Section("Locais salvos") {
                        ForEach(savedPlaces.places) { place in
                            Button {
                                navigation.requestAuthorization()
                                Task {
                                    await navigation.startNavigation(to: place.mapItem)
                                }
                            } label: {
                                VStack(alignment: .leading) {
                                    Label(place.displayName, systemImage: "star.fill")
                                    // Com apelido, mostra o endereço original embaixo —
                                    // senão "Casa" e "Casa da Vó" ficam indistinguíveis.
                                    if place.nickname != nil {
                                        Text(place.name)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            // Entrada 31: swipe customizado substitui o .onDelete do
                            // sistema — apelido (esquerda→direita) + apagar.
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    savedPlaces.remove(id: place.id)
                                } label: {
                                    Label("Apagar", systemImage: "trash")
                                }
                                Button {
                                    nicknameText = place.nickname ?? ""
                                    renamingPlace = place
                                } label: {
                                    Label("Apelido", systemImage: "pencil")
                                }
                                .tint(.blue)
                            }
                        }
                    }
                }
                ForEach(Array(navigation.searchSuggestions.enumerated()), id: \.offset) { pair in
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
                    // Entrada 31 (lote B): salvar direto da busca, sem precisar navegar
                    // até lá primeiro (antes o único caminho era o botão "Salvar
                    // destino" da navegação ativa). Resolve a sugestão (coordenada) e
                    // guarda — mesma garantia do fluxo antigo: só salva resolvido.
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            Task {
                                if let item = await navigation.resolve(suggestion) {
                                    savedPlaces.add(name: item.name ?? suggestion.title,
                                                    coordinate: item.placemark.coordinate)
                                }
                            }
                        } label: {
                            Label("Salvar", systemImage: "star")
                        }
                        .tint(.orange)
                    }
                }
            }
            .themedList()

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

            // Aviso "conecte no painel primeiro" removido na entrada 30 (pedido: "quero
            // apenas usar") — o estado da conexão já aparece na aba Conexão.
        }
    }

    private var activeNavigationSection: some View {
        ThemedScroll {
            switch navigation.state {
            case .searchingRoute:
                Card {
                    HStack(spacing: 10) {
                        ProgressView().tint(Theme.accent)
                        Text("Calculando rota…").foregroundStyle(.white)
                    }
                }
            case .navigating:
                if let info = navigation.lastSentInfo {
                    Card(title: navigation.destinationName ?? "Destino", systemImage: "location.fill") {
                        Text(info.roadName.isEmpty ? "Navegando…" : info.roadName)
                            .font(.system(size: 17, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                        HStack(spacing: 12) {
                            StatTile(value: Fmt.distance(Double(info.crossDestDis)), label: "próxima manobra", color: Theme.accent)
                            StatTile(value: Fmt.distance(Double(info.remainDis)), label: "restante")
                            // Entrada 31 (lote B): horário de chegada — mesmo valor que o painel
                            // mostra (ver NavigationManager.arrivalTime).
                            StatTile(value: navigation.arrivalTime.map { $0.formatted(date: .omitted, time: .shortened) } ?? "—",
                                     label: "chegada")
                        }
                        InfoRow(label: "Velocidade", value: "\(info.speedKmh) km/h")
                        if let after = navigation.pendingFinalName {
                            InfoRow(label: "Depois da parada", value: after, valueColor: Theme.accent)
                        }
                    }
                } else {
                    Card {
                        HStack(spacing: 10) {
                            ProgressView().tint(Theme.accent)
                            Text("Aguardando localização…").foregroundStyle(.white)
                        }
                    }
                }
            case .arrived:
                Card(title: "Chegou", systemImage: "flag.checkered") {
                    Text("Chegou ao destino 🏁")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    // Entrada 39: era uma parada no caminho — retoma a viagem pro destino final.
                    if let after = navigation.pendingFinalName {
                        Button {
                            Task { await navigation.resumeAfterStop() }
                        } label: {
                            Label("Retomar viagem para \(after)", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                        }
                        .buttonStyle(PrimaryButtonStyle())
                    }
                }
            case .error(let message):
                Card(title: "Erro", systemImage: "exclamationmark.triangle.fill") {
                    Text(message).foregroundStyle(Theme.bad)
                }
            default:
                EmptyView()
            }

            if navigation.state == .navigating {
                Button {
                    showPanelView = true
                } label: {
                    Label("Prévia do mapa no celular", systemImage: "map.fill")
                }
                .buttonStyle(PrimaryButtonStyle())

                // Entrada 39: paradas ao longo da rota.
                NearbyCard()

                // Entrada 30: salvar o destino atual como favorito — aqui porque neste
                // momento a coordenada já está resolvida e comprovadamente certa (a rota
                // foi traçada até ela).
                if navigation.pendingFinalDestination == nil,
                   let coordinate = navigation.destinationCoordinate,
                   let name = navigation.destinationName {
                    if savedPlaces.contains(name: name) {
                        Label("Destino salvo", systemImage: "star.fill")
                            .font(.system(size: 14, design: .rounded))
                            .foregroundStyle(.white.opacity(0.6))
                    } else {
                        Button {
                            savedPlaces.add(name: name, coordinate: coordinate)
                        } label: {
                            Label("Salvar destino", systemImage: "star")
                        }
                        .buttonStyle(SecondaryButtonStyle(color: Theme.warn))
                    }
                }
            }

            Button {
                navigation.stopNavigation()
            } label: {
                Label("Encerrar navegação", systemImage: "xmark.circle")
            }
            .buttonStyle(SecondaryButtonStyle(color: Theme.bad))
            // Disclaimer do crossCode heurístico removido na entrada 30 (pedido: "quero
            // apenas usar") — o aviso técnico segue em NavigationManager.swift.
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
                // Legenda do log (TX/RX/RX-raw/SCAN/EVENT/MARCA + autosave) removida na
                // entrada 30 — a explicação segue em FrameLogger.swift/ESTADO_DO_PROJETO.md.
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
            .themedList()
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
        .environmentObject(HotspotConfig())
        .environmentObject(ble.mirrorBridge)
}

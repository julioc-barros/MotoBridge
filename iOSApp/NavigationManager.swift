import Foundation
import MapKit
import CoreLocation
import Combine
import UIKit
import MotoBridgeProtocol

/// Gera navegação turn-by-turn a partir do MapKit e manda pro painel via COMMAND_NAVIGATE (20).
///
/// LIMITAÇÃO IMPORTANTE (leia antes de mexer): o MapKit não expõe um "tipo de manobra"
/// estruturado (enum de vira-à-esquerda/rotatória/etc.) como algumas APIs de rota fazem —
/// só dá `MKRoute.Step.instructions`, uma string tipo "Turn right onto Av. Paulista". Como
/// também não sabemos com certeza o que cada valor de `crossCode` desenha no painel (ver
/// comentário no topo de `ECPNavigation.swift` — o layout do comando 20 nunca foi validado
/// contra tráfego real), o mapeamento `crossCode` abaixo em `CrossCode` é um PALPITE duplo:
/// nem a leitura do lado MapKit nem a escrita do lado do painel foram confirmadas. Funciona
/// como esqueleto pra plugar e calibrar visualmente assim que o app rodar de verdade num
/// iPhone conectado ao painel — trate os ícones exibidos como desconhecidos até lá.
@MainActor
public final class NavigationManager: NSObject, ObservableObject {

    public enum NavState: Equatable {
        case idle
        case searchingRoute
        case navigating
        case arrived
        case error(String)
    }

    /// Palpite de mapeamento instruction-text -> crossCode. Ver aviso no topo do arquivo.
    private enum CrossCode: Int {
        case straight = 0
        case turnRight = 2
        case turnLeft = 1
        case slightRight = 5
        case slightLeft = 6
        case uTurn = 3
        case roundabout = 4
        case arrive = 7
    }

    @Published public private(set) var state: NavState = .idle
    @Published public private(set) var route: MKRoute?
    @Published public private(set) var currentStepIndex: Int = 0
    @Published public private(set) var destinationName: String?
    @Published public private(set) var lastSentInfo: ECPNavigation.NaviInfo?

    /// Horário estimado de CHEGADA (entrada 31, lote B): agora + tempo restante (já com a
    /// correção de trânsito, quando ligada). "Chego 18:42" responde mais rápido na moto do
    /// que "faltam 23 min" — é o mostrador que apps de navegação usam como primário.
    /// Atualizado a cada envio de NaviInfo (tick de 3s); nil fora de navegação.
    @Published public private(set) var arrivalTime: Date?

    /// Coordenada atual (via `lastLocation`) — exposta publicamente pra `MapFrameSource`
    /// centralizar os snapshots de `MKMapSnapshotter` sem precisar de uma cópia própria
    /// do `CLLocationManager` (que já teria que reautorizar/reconfigurar tudo de novo).
    /// Ver ESTADO_DO_PROJETO.md changelog "(15)".
    public var currentCoordinate: CLLocationCoordinate2D? { lastLocation?.coordinate }
    /// `course` do `CLLocation` (graus, 0=norte) — `-1` quando o SO não tem certeza
    /// suficiente do rumo, daí o `nil`. Usado só pra orientar a câmera do snapshot de
    /// mapa "de cabeça pra cima"; sem isso o snapshot usa norte fixo, o que ainda
    /// funciona, só menos parecido com um app de navegação de verdade.
    public var currentHeading: CLLocationDirection? {
        guard let course = lastLocation?.course, course >= 0 else { return nil }
        return course
    }

    /// `@Published` desde 2026-09-11 (Fase 1/PanelView): a câmera do mapa da PanelView
    /// precisa seguir a posição em tempo real (~1Hz do GPS), e antes disso a UI só era
    /// notificada a cada 3s via `lastSentInfo` (tick do envio BLE). Continua `private(set)`:
    /// só o delegate de localização escreve aqui.
    @Published public private(set) var lastLocation: CLLocation?

    /// Entrada 39: rumo da bússola (graus, 0 = norte verdadeiro quando disponível). Alimenta o
    /// painel inicial da moto. nil = sem leitura.
    @Published public private(set) var heading: CLLocationDirection?

    /// Entrada 39: destino FINAL guardado enquanto a navegação vai até uma parada (posto,
    /// restaurante…). Ao chegar na parada, "Retomar viagem" traça a rota até ele.
    @Published public private(set) var pendingFinalDestination: MKMapItem?
    public var pendingFinalName: String? { pendingFinalDestination?.name }

    private let locationManager = CLLocationManager()
    private weak var bleManager: BLEManager?
    private var steps: [MKRoute.Step] = []
    private var updateTimer: Timer?

    /// Distância (m) até o ponto da próxima manobra abaixo da qual avançamos pro próximo step.
    private let stepAdvanceThreshold: CLLocationDistance = 25

    // MARK: - Recálculo de rota (entrada 26, 25º teste: "a tela não recalcula a rota em
    // momento nenhum — mudei o trajeto e ela continuou me mostrando o caminho antigo")

    /// Destino da navegação atual — guardado pra poder recalcular a rota do ponto atual
    /// sem o usuário buscar de novo. Setado em `startNavigation`, limpo em
    /// `stopNavigation`/`finishArrival`.
    private var destinationItem: MKMapItem?
    /// Coordenadas da polyline da rota ATUAL — cache pro teste de "fora da rota" a cada
    /// fix de GPS (extrair da polyline é O(n), só refaz quando a rota muda).
    private var routeCoords: [CLLocationCoordinate2D] = []
    /// Leituras de GPS consecutivas fora da rota — 1 leitura ruim pode ser ruído/túnel;
    /// `offRouteStreakNeeded` seguidas é desvio de verdade.
    private var offRouteStreak = 0
    /// Recálculo já em voo — evita disparar vários MKDirections em paralelo.
    private var isRerouting = false
    /// Último recálculo — debounce: se o MKDirections devolver uma rota que o usuário
    /// TAMBÉM não vai seguir, não martela a API a cada fix de GPS.
    private var lastRerouteAt: Date?
    /// Entrada 28 (26º teste: "demora muito para perceber que eu mudei de rota") —
    /// afrouxado de 50m/3 fixes/20s pra 40m/2 fixes/12s: a ~1 fix/s do GPS, o desvio
    /// dispara em ~2s depois de passar dos 40m em vez de ~3s depois dos 50m, e a
    /// re-tentativa (se ele continuar fora) vem em 12s em vez de 20s. 40m ainda é o
    /// dobro do erro típico de GPS urbano (10-20m) — falso positivo continua improvável.
    private static let offRouteThresholdMeters: CLLocationDistance = 40
    private static let offRouteStreakNeeded = 2
    private static let rerouteDebounceSeconds: TimeInterval = 12

    // QUEBRA-LOOP de recálculo (entrada 31, logs 12–15/09): 53 recálculos no total, 20
    // numa única sessão — "FORA DA ROTA" a cada 12–16s pro MESMO destino, porque a rota
    // que o MKDirections devolve não bate com a rua que o usuário pegou (ele fica >40m
    // da polyline nova logo depois de adotá-la, e o ciclo recomeça). Os bursts ainda
    // coincidem com quedas de mirror/BLE nos logs (recálculo compete por rede/CPU com o
    // vídeo). A quebra: recálculos SEGUIDOS — sem ~30s contínuos DENTRO da rota entre
    // eles — escalam o cooldown (12→24→48→96s) e alargam o corredor (40→65→90→115m,
    // teto 120): o app passa a aceitar a rua que o usuário escolheu em vez de brigar
    // por ela a cada 12s. ~30s dentro da rota zera o escalonamento.
    private var consecutiveReroutes = 0
    private var onRouteFixesSinceReroute = 0
    private static let onRouteFixesToResetLoop = 30 // ~30s a 1 fix/s dentro da rota
    private static let rerouteDebounceCapSeconds: TimeInterval = 96
    private static let offRouteThresholdCapMeters: CLLocationDistance = 120

    /// Cooldown efetivo do recálculo: 12s no caso normal; dobra a cada recálculo
    /// seguido a partir do 2º (24, 48, 96s — teto).
    private var effectiveRerouteDebounce: TimeInterval {
        guard consecutiveReroutes >= 2 else { return Self.rerouteDebounceSeconds }
        let scaled = Self.rerouteDebounceSeconds * pow(2, Double(consecutiveReroutes - 1))
        return min(Self.rerouteDebounceCapSeconds, scaled)
    }
    /// Corredor efetivo: 40m no caso normal; +25m por recálculo seguido a partir do 2º
    /// (65, 90, 115m — teto 120).
    private var effectiveOffRouteThreshold: CLLocationDistance {
        guard consecutiveReroutes >= 2 else { return Self.offRouteThresholdMeters }
        return min(Self.offRouteThresholdCapMeters,
                   Self.offRouteThresholdMeters + 25 * Double(consecutiveReroutes - 1))
    }

    // MARK: - Trânsito em tempo real + rota alternativa (entrada 27, pedido do 25º teste:
    // "adicionar itens online como tráfego e tempo estimado com trânsito... um caminho
    // secundário (Em teste, mais rápido que o atual)... ativar por alguma configuração")

    /// Toggle de configuração (persistido). Ligado: (a) a cada `trafficCheckInterval` o
    /// MKDirections é consultado de novo (o `expectedTravelTime` dele JÁ considera
    /// trânsito em tempo real) e o ETA mostrado no painel é corrigido; (b) se uma rota
    /// ALTERNATIVA economizar ≥ `minSavingsToSwitchSeconds`, trocamos pra ela
    /// automaticamente (na moto com o celular bloqueado não há como "aceitar sugestão").
    /// 100% ONLINE — sem rede, a checagem falha em silêncio e nada muda.
    @Published public var trafficRoutingEnabled: Bool = {
        let d = UserDefaults.standard
        return d.object(forKey: "trafficRoutingEnabled") == nil ? true : d.bool(forKey: "trafficRoutingEnabled")
    }() {
        didSet {
            UserDefaults.standard.set(trafficRoutingEnabled, forKey: "trafficRoutingEnabled")
            if !trafficRoutingEnabled { // desligou = ETA volta ao estático, indicador some
                trafficETAFactor = 1.0
                trafficDelaySeconds = 0
            }
            FrameLogger.shared.logEvent("Config: trânsito/rota alternativa \(trafficRoutingEnabled ? "LIGADO" : "DESLIGADO")")
        }
    }
    /// Atraso por trânsito medido na última checagem (segundos, ≥0) — alimenta o
    /// indicador "+X min trânsito" do PanelView e da sidebar do modo bloqueado (28º
    /// pedido do 26º teste: "não vi nenhum negócio de tráfego com o celular bloqueado").
    /// Zerado junto com o `trafficETAFactor` (rota nova/stop/toggle off).
    @Published public private(set) var trafficDelaySeconds: TimeInterval = 0
    /// Timer da checagem periódica — criado em `beginTracking()`, morto no stop/chegada.
    private var trafficCheckTimer: Timer?
    /// Fator de correção do ETA por trânsito: (ETA com trânsito da última checagem) ÷
    /// (ETA estático que calculamos no mesmo instante). O `tick()` de 3s multiplica o ETA
    /// estático por isso — o valor decai naturalmente junto com a distância restante e é
    /// re-medido a cada checagem. 1.0 = sem correção.
    private var trafficETAFactor: Double = 1.0
    private static let trafficCheckInterval: TimeInterval = 300 // 5 min — não martela a API
    private static let minSavingsToSwitchSeconds: TimeInterval = 120 // troca só se ganhar ≥2 min
    /// Checagem em voo (mesmo papel do `isRerouting` — e os dois caminhos se excluem).
    private var isTrafficChecking = false

    /// Entrada 37: acesso pelos atalhos da Siri (MotoBridgeIntents.swift).
    public private(set) static weak var shared: NavigationManager?

    public init(bleManager: BLEManager) {
        self.bleManager = bleManager
        super.init()
        Self.shared = self
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .automotiveNavigation
        locationManager.headingFilter = 3
        searchCompleter.delegate = self
        searchCompleter.resultTypes = [.address, .pointOfInterest]
        observeAppLifecycle()
    }

    // MARK: - Fallback de mapa sintético (celular bloqueado) — ver MapFrameSource.swift
    //
    // IMPORTANTE — leia o comentário no topo de `MapFrameSource.swift` antes de assumir
    // que isso "resolve" navegação com celular bloqueado por completo: só funciona se o
    // mirror WiFi JÁ estava ativo (painel já fora da tela de QR, recebendo vídeo real do
    // ReplayKit) ANTES do celular ser bloqueado. `RPScreenRecorder` (sem Broadcast Upload
    // Extension) só captura em foreground — ver `MirrorVideoPipeline.swift` — então isso
    // não ajuda a tirar o painel da tela de QR do zero com o celular já bloqueado.

    /// Ver `BLEManager.observeAppLifecycle()` (mesmo padrão). Aqui a preocupação não é
    /// manter o BLE vivo, é trocar a fonte de vídeo do mirror pra snapshots de mapa
    /// enquanto o app estiver em background E uma navegação estiver ativa E o mirror já
    /// estava ligado — ver `handleDidEnterBackground()`.
    private func observeAppLifecycle() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleDidEnterBackground()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleWillEnterForeground()
            }
        }
    }

    /// Só ativa o fallback se: (a) há navegação ativa (`state == .navigating`) e (b) o
    /// mirror já ENTREGOU vídeo de verdade (`MirrorVideoPipeline.shared.hasDeliveredVideo`)
    /// — condição (b) é o que garante que o painel já saiu da tela de QR antes de
    /// tentarmos trocar a fonte de frames; sem isso ligado, não há nada de útil a fazer
    /// aqui (ver ressalva no topo desta seção).
    private func handleDidEnterBackground() {
        // Entrada 39: GPS/bússola "de painel" só em primeiro plano (bateria).
        if state != .navigating, state != .searchingRoute, !keepsGPSForPanel { stopPassiveUpdates() }
        guard state == .navigating, MirrorVideoPipeline.shared.hasDeliveredVideo else { return }
        FrameLogger.shared.logEvent("NavigationManager: app foi pra background com navegação ativa e mirror já ligado — ativando fallback de mapa sintético (MapFrameSource)")
        MirrorVideoPipeline.shared.enterSyntheticMode()
        MapFrameSource.shared.start()
    }

    /// `MapFrameSource.stop()`/`MirrorVideoPipeline.exitSyntheticMode()` são idempotentes
    /// — seguro chamar sempre, mesmo se o fallback nunca tiver sido ativado nesta sessão.
    /// `MirrorVideoPipeline.handleForeground()` (observador próprio, `didBecomeActive`)
    /// cuida de reiniciar a captura ReplayKit de verdade separadamente.
    private func handleWillEnterForeground() {
        startPassiveUpdates()
        // Entrada 40: no modo independente o painel segue sendo desenhado pelo app — não volta
        // pro espelhamento da tela.
        if MirrorVideoPipeline.shared.independentSession { return }
        MapFrameSource.shared.stop()
        MirrorVideoPipeline.shared.exitSyntheticMode()
    }

    /// Entrada 40: painel independente com o espelhamento de pé precisa de GPS (velocidade,
    /// bússola, hodômetro) mesmo com o app em segundo plano.
    private var keepsGPSForPanel: Bool {
        PanelMode.independent && SessionHealth.shared.mirrorUpSince != nil
    }

    /// Antes só pedia `.whenInUse` — suficiente pra rota/UI em primeiro plano, mas insuficiente
    /// pro pedido do usuário de "guiar na moto sem depender do celular estar desbloqueado"
    /// (ver ESTADO_DO_PROJETO.md seção 7.7): sem autorização `.authorizedAlways`, o iOS
    /// simplesmente para de entregar `didUpdateLocations` assim que o app vai pra background/
    /// tela bloqueada, e `allowsBackgroundLocationUpdates` (ligado em `beginTracking()`) nem
    /// pode ser ativado sem ela. Pede `.whenInUse` primeiro (prompt inicial padrão) e, se já
    /// concedido, pede o upgrade pra `.always` — é assim que a Apple espera o fluxo em 2
    /// etapas (pedir Always direto de cara é rejeitado/ignorado pelo iOS).
    public func requestAuthorization() {
        switch locationManager.authorizationStatus {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            // O iOS só mostra este prompt de upgrade UMA vez na vida do app — se o
            // usuário recusar, chamadas futuras são no-op silencioso e o caminho passa
            // a ser Ajustes (o banner da ContentView cobre isso). Com a entrada 28 o
            // background funciona mesmo sem o upgrade; `.always` continua desejável
            // (mais robusto contra o iOS encerrar o app).
            locationManager.requestAlwaysAuthorization()
        default:
            break
        }
    }

    /// Status atual da autorização de localização — publicado pra ContentView mostrar o
    /// aviso/atalho pros Ajustes quando não for `.authorizedAlways` (entrada 28).
    @Published public private(set) var locationAuthStatus: CLAuthorizationStatus = .notDetermined

    // MARK: - GPS/bússola passivos (entrada 39)

    /// Liga localização + bússola SEM navegação, só pro painel inicial da moto (velocidade,
    /// altitude, bússola, hodômetro). Só em primeiro plano; sem background e com filtro de 5 m.
    public func startPassiveUpdates() {
        guard state != .navigating, state != .searchingRoute else { return }
        // Chegada/parada com a tela bloqueada (ou via Siri): não religa GPS em background.
        guard UIApplication.shared.applicationState != .background || keepsGPSForPanel else { return }
        let auth = locationManager.authorizationStatus
        guard auth == .authorizedAlways || auth == .authorizedWhenInUse else { return }
        locationManager.allowsBackgroundLocationUpdates = PanelMode.independent
        if PanelMode.independent { locationManager.pausesLocationUpdatesAutomatically = false }
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        // Sem filtro de distância: parado, o iOS precisa seguir entregando fixes pra velocidade zerar.
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() { locationManager.startUpdatingHeading() }
    }

    public func stopPassiveUpdates() {
        locationManager.stopUpdatingLocation()
        locationManager.stopUpdatingHeading()
    }

    // MARK: - Paradas no caminho (entrada 39)

    /// Navega até uma parada (posto, restaurante…) guardando o destino atual (ou o final já
    /// guardado) pra retomar depois.
    public func navigateToStop(_ stop: MKMapItem) async {
        let finalDest = pendingFinalDestination ?? destinationItem
        await startNavigation(to: stop)
        if state == .navigating {
            if let finalDest, finalDest !== stop { pendingFinalDestination = finalDest }
        } else if let finalDest, finalDest !== stop {
            // Falhou traçar até a parada (sem rede/rota): volta pro destino que já tinha.
            await startNavigation(to: finalDest)
        }
    }

    /// Depois da parada: volta a navegar pro destino final guardado.
    public func resumeAfterStop() async {
        guard let finalDest = pendingFinalDestination else { return }
        pendingFinalDestination = nil
        await startNavigation(to: finalDest)
    }

    // MARK: - Busca de destino

    /// Sugestões em tempo real enquanto o usuário digita (entrada 26, pedido do 25º
    /// teste: "falta sugestões em tempo real enquanto eu estiver realizando a busca").
    /// Alimentado pelo `MKLocalSearchCompleter` (o MESMO motor de autocomplete do app
    /// Mapas da Apple) — cada tecla atualiza `queryFragment` e o delegate publica os
    /// resultados aqui. IMPORTANTE: é um serviço ONLINE (como todo o MapKit) — sem
    /// internet, sugestões e rotas não funcionam.
    @Published public private(set) var searchSuggestions: [MKLocalSearchCompletion] = []

    private let searchCompleter = MKLocalSearchCompleter()

    /// Chamado a cada tecla do campo de busca. Prioriza resultados perto da posição
    /// atual (região de ~40km) — "Rua XV" acha a da SUA cidade, não a de outro estado.
    public func updateSearchQuery(_ text: String) {
        guard !text.isEmpty else {
            searchCompleter.queryFragment = ""
            searchSuggestions = []
            return
        }
        if let coordinate = currentCoordinate {
            searchCompleter.region = MKCoordinateRegion(
                center: coordinate,
                latitudinalMeters: 40_000,
                longitudinalMeters: 40_000
            )
        }
        searchCompleter.queryFragment = text
    }

    /// Resolve uma sugestão escolhida num `MKMapItem` com coordenada (a sugestão do
    /// completer é só texto) — é o que `startNavigation(to:)` precisa.
    public func resolve(_ completion: MKLocalSearchCompletion) async -> MKMapItem? {
        let request = MKLocalSearch.Request(completion: completion)
        do {
            let response = try await MKLocalSearch(request: request).start()
            return response.mapItems.first
        } catch {
            FrameLogger.shared.logEvent("NavigationManager: falha ao resolver sugestão \"\(completion.title)\" — \(error.localizedDescription)")
            return nil
        }
    }

    /// Nome amigável pra uma coordenada escolhida por PIN no mapa (entrada 31, lote B):
    /// geocodificação reversa via CLGeocoder — "Rua X, 123" em vez de "(-25.43, -49.27)".
    /// ONLINE como todo o MapKit; sem rede, devolve nil e a UI usa um rótulo genérico.
    /// Instância local de propósito: CLGeocoder cancela o request anterior se reusado
    /// em paralelo, e o toque longo pode se repetir antes da resposta.
    public func placeName(for coordinate: CLLocationCoordinate2D) async -> String? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        guard let placemark = try? await CLGeocoder().reverseGeocodeLocation(location).first else {
            return nil
        }
        if let street = placemark.thoroughfare {
            if let number = placemark.subThoroughfare {
                return "\(street), \(number)"
            }
            return street
        }
        return placemark.name ?? placemark.locality
    }

    /// Busca direta por texto (fallback — usada se o usuário der Enter sem escolher
    /// uma sugestão).
    public func search(query: String, near region: MKCoordinateRegion? = nil) async -> [MKMapItem] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let region { request.region = region }
        do {
            let response = try await MKLocalSearch(request: request).start()
            return response.mapItems
        } catch {
            return []
        }
    }

    // MARK: - Início/fim de navegação

    /// Coordenada do destino atual (entrada 30) — usada pelo botão "Salvar destino"
    /// da UI pra guardar o favorito com a coordenada JÁ resolvida, sem nova busca.
    public var destinationCoordinate: CLLocationCoordinate2D? {
        destinationItem?.placemark.coordinate
    }

    public func startNavigation(to destination: MKMapItem) async {
        guard let origin = locationManager.location else {
            state = .error("Sem localização atual ainda")
            return
        }
        state = .searchingRoute
        destinationName = destination.name
        destinationItem = destination

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: origin.coordinate))
        request.destination = destination
        request.transportType = .automobile
        request.requestsAlternateRoutes = false

        do {
            let response = try await MKDirections(request: request).calculate()
            guard let firstRoute = response.routes.first else {
                state = .error("Nenhuma rota encontrada")
                return
            }
            route = firstRoute
            steps = firstRoute.steps.filter { !$0.instructions.isEmpty || $0 === firstRoute.steps.last }
            currentStepIndex = 0
            cacheRouteCoords(firstRoute)
            offRouteStreak = 0
            consecutiveReroutes = 0
            onRouteFixesSinceReroute = 0
            state = .navigating
            resetVoiceProgress()
            TripRecorder.shared.start(destination: destination.name)
            VoiceGuide.shared.speak("Navegação iniciada\(destination.name.map { " para \($0)" } ?? "").", interrupt: true)
            // Entrada (25/29): começa a baixar os tiles de mapa real da rota (OSM, com
            // cache em disco — baixa até em background) — ver MapSnapshotCache.swift.
            MapSnapshotCache.shared.routeDidChange(firstRoute)
            // EXPERIMENTAL (ver ESTADO_DO_PROJETO.md 7.9 e comentário em ECPNavigation.buildGuideFrame):
            // tentativa de "abrir" a tela de guia no painel antes de mandar o feed de cmd 20 —
            // no teste de 2026-09-09 o cmd 20 sozinho não tirou o painel da tela de QR.
            if let guideFrame = try? ECPNavigation.buildGuideFrame(active: true) {
                bleManager?.send(guideFrame)
            }
            beginTracking()
            sendCurrentNavInfo(distanceRemaining: firstRoute.distance,
                                timeRemaining: firstRoute.expectedTravelTime,
                                speedKmh: 0)
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    public func stopNavigation() {
        TripRecorder.shared.stop()
        resetVoiceProgress()
        updateTimer?.invalidate()
        updateTimer = nil
        trafficCheckTimer?.invalidate()
        trafficCheckTimer = nil
        trafficETAFactor = 1.0
        trafficDelaySeconds = 0
        isTrafficChecking = false
        if !keepsGPSForPanel { locationManager.stopUpdatingLocation() }
        if let frame = try? ECPNavigation.buildEndNavigationFrame() {
            bleManager?.send(frame)
        }
        if let guideFrame = try? ECPNavigation.buildGuideFrame(active: false) {
            bleManager?.send(guideFrame)
        }
        route = nil
        steps = []
        currentStepIndex = 0
        destinationName = nil
        destinationItem = nil
        routeCoords = []
        offRouteStreak = 0
        consecutiveReroutes = 0
        onRouteFixesSinceReroute = 0
        isRerouting = false
        lastRerouteAt = nil
        arrivalTime = nil
        pendingFinalDestination = nil
        AlongRoute.shared.clear()
        state = .idle
        MapSnapshotCache.shared.setPrefetchPaused(false)
        MapSnapshotCache.shared.routeDidChange(nil)
        startPassiveUpdates()
    }

    // MARK: - Tracking

    private func beginTracking() {
        // CORREÇÃO entrada 28 (achado dos logs do 26º teste: autorização travada em
        // `.authorizedWhenInUse` em TODAS as sessões — o prompt de upgrade pra "Sempre"
        // só aparece 1 vez na vida do app, e se o usuário escolher "Manter ao Usar",
        // fica assim pra sempre a menos que mude nos Ajustes). O gate antigo exigia
        // `.authorizedAlways`, mas a documentação da Apple permite
        // `allowsBackgroundLocationUpdates` TAMBÉM com `.authorizedWhenInUse`, desde que
        // `UIBackgroundModes` inclua `location` (inclui — ver project.yml) e as
        // atualizações comecem em FOREGROUND (nosso fluxo: escolher rota → bloquear).
        // `.always` só é obrigatório pra COMEÇAR updates já em background — não é o caso.
        // Com whenInUse o iOS mostra a pílula azul de "app usando localização" — ok.
        let auth = locationManager.authorizationStatus
        if auth == .authorizedAlways || auth == .authorizedWhenInUse {
            locationManager.allowsBackgroundLocationUpdates = true
            // Sem isso, o iOS pode pausar as atualizações sozinho se achar que o usuário
            // "parou" (ex.: parado num sinal) — ruim pra navegação turn-by-turn.
            locationManager.pausesLocationUpdatesAutomatically = false
        }
        FrameLogger.shared.logEvent("NavigationManager: beginTracking — autorização \(auth.rawValue) (3=whenInUse, 4=always), updates em background \(locationManager.allowsBackgroundLocationUpdates ? "LIGADOS" : "DESLIGADOS")")
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() { locationManager.startUpdatingHeading() }
        updateTimer?.invalidate()
        // Mesma cadência do keepalive do handshake (3s) — suficiente pra UI de navegação,
        // sem inundar o BLE de escritas.
        updateTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        // Trânsito (entrada 27): checagem periódica de ETA/rota alternativa. O timer roda
        // sempre que navegando; o guard do toggle fica DENTRO do trafficCheck() — assim
        // ligar o toggle no meio da navegação passa a valer na próxima checagem.
        trafficCheckTimer?.invalidate()
        trafficCheckTimer = Timer.scheduledTimer(withTimeInterval: Self.trafficCheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.trafficCheck() }
        }
    }

    private func tick() {
        guard let location = lastLocation, let route, state == .navigating else { return }
        advanceStepIfNeeded(location: location)

        guard currentStepIndex < steps.count else {
            finishArrival()
            return
        }

        let nextStep = steps[currentStepIndex]
        let distToManeuver = distanceToStepManeuverPoint(from: location, step: nextStep)
        let remainDis = remainingRouteDistance(from: location, route: route)
        let remainTime = remainingRouteTime(route: route, remainDis: remainDis)
        let speedKmh = max(0, (location.speed >= 0 ? location.speed : 0) * 3.6)

        sendCurrentNavInfo(distanceRemaining: remainDis,
                            timeRemaining: remainTime,
                            speedKmh: speedKmh,
                            crossDestDisOverride: distToManeuver,
                            step: nextStep)
        announceVoice(stepIndex: currentStepIndex, step: nextStep, distance: distToManeuver)
    }

    // MARK: - Voz (entrada 37)

    private var voiceStepIndex = -1
    private var voiceStage = 0

    private func resetVoiceProgress() {
        voiceStepIndex = -1
        voiceStage = 0
    }

    /// Avisos falados por manobra: ~800 m, ~250 m e "agora" (≤60 m). Cada estágio fala uma
    /// vez por passo; começar já perto de uma curva pula os estágios mais distantes.
    private func announceVoice(stepIndex: Int, step: MKRoute.Step, distance: CLLocationDistance) {
        if stepIndex != voiceStepIndex {
            voiceStepIndex = stepIndex
            voiceStage = 0
        }
        let instruction = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty, distance.isFinite else { return }
        func rounded(_ meters: Double, to unit: Double) -> Int {
            max(Int(unit), Int((meters / unit).rounded() * unit))
        }
        func lowerFirst(_ text: String) -> String {
            guard let first = text.first else { return text }
            return first.lowercased() + text.dropFirst()
        }
        if distance <= 60 {
            guard voiceStage < 3 else { return }
            voiceStage = 3
            VoiceGuide.shared.speak(instruction, interrupt: true)
        } else if distance <= 250 {
            guard voiceStage < 2 else { return }
            voiceStage = 2
            VoiceGuide.shared.speak("Em \(rounded(distance, to: 50)) metros, \(lowerFirst(instruction))")
        } else if distance <= 800 {
            guard voiceStage < 1 else { return }
            voiceStage = 1
            VoiceGuide.shared.speak("Em \(rounded(distance, to: 100)) metros, \(lowerFirst(instruction))")
        }
    }

    private func advanceStepIfNeeded(location: CLLocation) {
        guard currentStepIndex < steps.count else { return }
        let step = steps[currentStepIndex]
        let dist = distanceToStepManeuverPoint(from: location, step: step)
        if dist <= stepAdvanceThreshold, currentStepIndex < steps.count - 1 {
            currentStepIndex += 1
        }
    }

    private func finishArrival() {
        TripRecorder.shared.stop()
        VoiceGuide.shared.speak("Você chegou ao destino.", interrupt: true)
        resetVoiceProgress()
        state = .arrived
        updateTimer?.invalidate()
        updateTimer = nil
        trafficCheckTimer?.invalidate()
        trafficCheckTimer = nil
        trafficETAFactor = 1.0
        trafficDelaySeconds = 0
        isTrafficChecking = false
        if !keepsGPSForPanel { locationManager.stopUpdatingLocation() }
        if let frame = try? ECPNavigation.buildEndNavigationFrame() {
            bleManager?.send(frame)
        }
        if let guideFrame = try? ECPNavigation.buildGuideFrame(active: false) {
            bleManager?.send(guideFrame)
        }
        destinationItem = nil
        routeCoords = []
        offRouteStreak = 0
        consecutiveReroutes = 0
        onRouteFixesSinceReroute = 0
        isRerouting = false
        lastRerouteAt = nil
        arrivalTime = nil
        // Libera os tiles de mapa real — chegou, não precisa mais deles na memória.
        MapSnapshotCache.shared.setPrefetchPaused(false)
        MapSnapshotCache.shared.routeDidChange(nil)
        startPassiveUpdates()
    }

    // MARK: - Recálculo de rota (entrada 26) — detecção + reroute

    private func cacheRouteCoords(_ route: MKRoute) {
        let polyline = route.polyline
        var coords = [CLLocationCoordinate2D](
            repeating: kCLLocationCoordinate2DInvalid,
            count: polyline.pointCount
        )
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: polyline.pointCount))
        routeCoords = coords
    }

    /// Distância perpendicular (m) da posição ao segmento mais próximo da polyline —
    /// projeção POR SEGMENTO (mesma lição do `MapFrameSource.routeHeading`: por vértice
    /// falharia nas retas longas, onde os vértices ficam a centenas de metros).
    private func distanceFromRoute(_ coordinate: CLLocationCoordinate2D) -> CLLocationDistance? {
        guard routeCoords.count >= 2 else { return nil }
        let mLat = 111_132.0
        let mLon = 111_320.0 * cos(coordinate.latitude * .pi / 180)
        func local(_ c: CLLocationCoordinate2D) -> (e: Double, n: Double) {
            ((c.longitude - coordinate.longitude) * mLon,
             (c.latitude - coordinate.latitude) * mLat)
        }
        var bestD2 = Double.greatestFiniteMagnitude
        var a = local(routeCoords[0])
        for i in 0..<(routeCoords.count - 1) {
            let b = local(routeCoords[i + 1])
            let vx = b.e - a.e
            let vy = b.n - a.n
            let len2 = vx * vx + vy * vy
            let t = len2 > 0 ? max(0, min(1, -(a.e * vx + a.n * vy) / len2)) : 0
            let cx = a.e + t * vx
            let cy = a.n + t * vy
            let d2 = cx * cx + cy * cy
            if d2 < bestD2 { bestD2 = d2 }
            a = b
        }
        return bestD2.squareRoot()
    }

    /// Chamado a cada fix de GPS (`didUpdateLocations`) com navegação ativa. Funciona em
    /// BACKGROUND também (o app tem background mode `location`, e MKDirections é uma
    /// chamada de rede comum) — era exatamente o cenário do 25º teste: celular bloqueado,
    /// usuário muda o trajeto, e a tela seguia mostrando a rota velha até o fim.
    private func checkOffRouteAndMaybeReroute(_ location: CLLocation) {
        guard state == .navigating, !isRerouting, destinationItem != nil else { return }
        guard let dist = distanceFromRoute(location.coordinate) else { return }
        if dist <= effectiveOffRouteThreshold {
            offRouteStreak = 0
            // Quebra-loop (entrada 31): ~30s contínuos DENTRO da rota depois de um
            // recálculo = a rota "pegou" — zera o escalonamento.
            if consecutiveReroutes > 0 {
                onRouteFixesSinceReroute += 1
                if onRouteFixesSinceReroute >= Self.onRouteFixesToResetLoop {
                    FrameLogger.shared.logEvent("NavigationManager: quebra-loop — ~\(Self.onRouteFixesToResetLoop)s dentro da rota após \(consecutiveReroutes) recálculo(s) seguidos; escalonamento zerado (corredor volta a \(Int(Self.offRouteThresholdMeters))m, cooldown a \(Int(Self.rerouteDebounceSeconds))s)")
                    consecutiveReroutes = 0
                    onRouteFixesSinceReroute = 0
                }
            }
            return
        }
        onRouteFixesSinceReroute = 0
        offRouteStreak += 1
        guard offRouteStreak >= Self.offRouteStreakNeeded else { return }
        if let last = lastRerouteAt, Date().timeIntervalSince(last) < effectiveRerouteDebounce {
            return
        }
        offRouteStreak = 0
        lastRerouteAt = Date()
        consecutiveReroutes += 1
        let escalation = consecutiveReroutes >= 2
            ? String(format: " [quebra-loop: %dº seguido — corredor %.0fm, cooldown %.0fs]",
                     consecutiveReroutes, effectiveOffRouteThreshold, effectiveRerouteDebounce)
            : ""
        FrameLogger.shared.logEvent(String(format: "NavigationManager: FORA DA ROTA (%.0fm da polyline, %d fixes seguidos) — recalculando rota pro mesmo destino%@", dist, Self.offRouteStreakNeeded, escalation))
        Task { await self.reroute(from: location) }
    }

    /// Recalcula a rota da posição atual pro MESMO destino e troca tudo em voo — a
    /// navegação não "para": o próximo tick de NaviInfo e o próximo frame do
    /// `MapFrameSource` já usam a rota nova (a comparação por identidade do MKRoute nos
    /// caches faz o resto). LIMITAÇÃO honesta: os TILES de mapa real da rota nova só
    /// baixam no próximo foreground (MKMapSnapshotter é GPU, bloqueado em background) —
    /// enquanto isso o desenho vetorial (polyline azul nova) cobre o modo bloqueado.
    private func reroute(from location: CLLocation) async {
        guard let destination = destinationItem, state == .navigating else { return }
        isRerouting = true
        // Entrada 31: pausa o download de tiles OSM enquanto o MKDirections calcula —
        // nos logs, bursts de recálculo coincidiram com quedas de mirror/BLE (tiles +
        // recálculo + vídeo disputando a mesma rede/hotspot ao mesmo tempo).
        MapSnapshotCache.shared.setPrefetchPaused(true)
        defer {
            isRerouting = false
            MapSnapshotCache.shared.setPrefetchPaused(false)
        }

        // VIÉS DE RUMO (entrada 28, 26º teste: "ele sempre me dá o caminho mais próximo
        // e não entende quando eu pego outro caminho"): o MKDirections não aceita rumo
        // ("heading") no request — partindo da coordenada crua, ele muitas vezes devolve
        // uma rota que manda VOLTAR pro ponto mais próximo do trajeto velho (inclusive
        // com retorno/U-turn). Truque padrão de apps de navegação: projetar a ORIGEM
        // ~60m à frente no rumo atual do GPS — o snap-to-road do serviço cai na rua que
        // o usuário JÁ escolheu, no sentido em que ele anda, e a rota nova segue o fluxo
        // dele. Só com course confiável (≥0) e andando (>3m/s ≈ 11km/h); parado, a
        // coordenada crua é mais segura (course de GPS parado é lixo).
        var sourceCoordinate = location.coordinate
        if location.course >= 0, location.speed > 3 {
            sourceCoordinate = Self.coordinate(byProjecting: location.coordinate,
                                               meters: 60,
                                               courseDegrees: location.course)
            FrameLogger.shared.logEvent("NavigationManager: recálculo com viés de rumo — origem projetada 60m à frente (course \(Int(location.course))°)")
        }

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: sourceCoordinate))
        request.destination = destination
        request.transportType = .automobile
        request.requestsAlternateRoutes = false

        do {
            let response = try await MKDirections(request: request).calculate()
            // Usuário encerrou OU iniciou navegação pra OUTRO destino durante o cálculo:
            // descarta o resultado velho pra não sobrescrever a rota nova.
            guard state == .navigating, destinationItem === destination else { return }
            guard let newRoute = response.routes.first else {
                FrameLogger.shared.logEvent("NavigationManager: recálculo não achou rota nova — mantendo a atual")
                return
            }
            adoptRoute(newRoute, from: location, logPrefix: "rota RECALCULADA")
        } catch {
            // Sem rede (5G caído, visto no 25º teste) ou erro do serviço: loga e segue com
            // a rota velha — o debounce tenta de novo em ~12s se continuar fora dela.
            FrameLogger.shared.logEvent("NavigationManager: recálculo FALHOU (\(error.localizedDescription)) — mantendo rota atual, nova tentativa se seguir fora dela")
        }
    }

    /// Projeta uma coordenada `meters` metros na direção `courseDegrees` (0°=norte,
    /// 90°=leste) — equiretangular local, erro sub-métrico nessa escala.
    private static func coordinate(byProjecting coordinate: CLLocationCoordinate2D,
                                    meters: Double,
                                    courseDegrees: Double) -> CLLocationCoordinate2D {
        let rad = courseDegrees * .pi / 180
        let dNorth = cos(rad) * meters
        let dEast = sin(rad) * meters
        return CLLocationCoordinate2D(
            latitude: coordinate.latitude + dNorth / 111_132.0,
            longitude: coordinate.longitude + dEast / (111_320.0 * cos(coordinate.latitude * .pi / 180))
        )
    }

    /// Troca a rota ativa em voo (usado pelo recálculo por desvio E pela troca por
    /// trânsito). A rota nova SEMPRE parte da posição atual (o request é montado assim),
    /// então `currentStepIndex = 0` está correto — o 1º step da rota nova é "daqui".
    private func adoptRoute(_ newRoute: MKRoute, from location: CLLocation, logPrefix: String) {
        route = newRoute
        steps = newRoute.steps.filter { !$0.instructions.isEmpty || $0 === newRoute.steps.last }
        currentStepIndex = 0
        resetVoiceProgress()
        VoiceGuide.shared.speak("Rota recalculada.", repeatGap: 20)
        cacheRouteCoords(newRoute)
        offRouteStreak = 0
        // Rota nova = medição de trânsito velha não vale mais (era da rota anterior).
        trafficETAFactor = 1.0
        trafficDelaySeconds = 0
        MapSnapshotCache.shared.routeDidChange(newRoute)
        FrameLogger.shared.logEvent(String(format: "NavigationManager: %@ — %.1f km, ~%.0f min", logPrefix, newRoute.distance / 1000, newRoute.expectedTravelTime / 60))
        sendCurrentNavInfo(distanceRemaining: newRoute.distance,
                            timeRemaining: newRoute.expectedTravelTime,
                            speedKmh: max(0, (location.speed >= 0 ? location.speed : 0) * 3.6))
    }

    // MARK: - Trânsito em tempo real + rota alternativa (entrada 27)

    /// Chamado pelo timer de 5 min enquanto navega. Pede rotas de novo (com alternativas)
    /// da posição atual pro mesmo destino — o `expectedTravelTime` do MKDirections JÁ é
    /// com trânsito. Dois efeitos: corrige o ETA do painel (`trafficETAFactor`) e, se uma
    /// alternativa economizar ≥2 min, troca pra ela ("em teste, mais rápida" do Carbit).
    private func trafficCheck() async {
        guard trafficRoutingEnabled, state == .navigating, !isRerouting, !isTrafficChecking,
              let destination = destinationItem, let location = lastLocation, let currentRoute = route else { return }
        isTrafficChecking = true
        defer { isTrafficChecking = false }

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate))
        request.destination = destination
        request.transportType = .automobile
        request.requestsAlternateRoutes = true

        do {
            let response = try await MKDirections(request: request).calculate()
            guard state == .navigating, destinationItem === destination, route === currentRoute else { return }
            let candidates = response.routes
            guard !candidates.isEmpty else { return }

            // "Equivalente ao atual" = candidato com distância mais perto da nossa
            // distância RESTANTE (todos partem da posição atual) — o ETA dele é o nosso
            // ETA com trânsito. Comparação alternativa-vs-atual dentro da MESMA resposta,
            // então maçãs com maçãs.
            let remainDis = remainingRouteDistance(from: location, route: currentRoute)
            let sameish = candidates.min { abs($0.distance - remainDis) < abs($1.distance - remainDis) } ?? candidates[0]
            let fastest = candidates.min { $0.expectedTravelTime < $1.expectedTravelTime } ?? candidates[0]

            // (a) corrige o ETA: fator = com-trânsito ÷ estático, teto 0.5–2.0 (proteção
            // contra o "sameish" ser um caminho bem diferente do nosso). ESTÁTICO puro —
            // NÃO usar remainingRouteTime() aqui: ela já multiplica pelo fator anterior e
            // isso comporia o fator sobre si mesmo a cada checagem (feedback).
            let staticETA = currentRoute.distance > 0
                ? currentRoute.expectedTravelTime * min(1, max(0, remainDis / currentRoute.distance))
                : 0
            if staticETA > 60 { // perto da chegada a razão vira ruído
                trafficETAFactor = min(2.0, max(0.5, sameish.expectedTravelTime / staticETA))
                // Indicador "+X min trânsito" (entrada 28) — atraso absoluto, sem o teto
                // do fator (o teto protege o ETA; o indicador quer o número medido).
                trafficDelaySeconds = max(0, sameish.expectedTravelTime - staticETA)
                FrameLogger.shared.logEvent(String(format: "TRÂNSITO: ETA com trânsito ~%.0f min (estático ~%.0f min, fator %.2f) — %d rota(s) na resposta", sameish.expectedTravelTime / 60, staticETA / 60, trafficETAFactor, candidates.count))
            }

            // (b) rota alternativa: só troca se NÃO for o mesmo caminho e o ganho for real.
            let savings = sameish.expectedTravelTime - fastest.expectedTravelTime
            if fastest !== sameish, savings >= Self.minSavingsToSwitchSeconds {
                adoptRoute(fastest, from: location,
                           logPrefix: String(format: "TRÂNSITO: rota ALTERNATIVA %.0f min mais rápida — trocando", savings / 60))
            }
        } catch {
            // Sem rede: silêncio (o log de 5 em 5 min encheria o saco) — próxima checagem tenta de novo.
            FrameLogger.shared.logEvent("TRÂNSITO: checagem falhou (\(error.localizedDescription)) — mantendo rota/ETA atuais")
        }
    }

    // MARK: - Geometria da rota (aproximações — MapKit não dá distância residual pronta)

    private func distanceToStepManeuverPoint(from location: CLLocation, step: MKRoute.Step) -> CLLocationDistance {
        let points = step.polyline.points()
        let count = step.polyline.pointCount
        guard count > 0 else { return 0 }
        let last = points[count - 1].coordinate
        return location.distance(from: CLLocation(latitude: last.latitude, longitude: last.longitude))
    }

    /// Soma a distância do trecho restante do step atual + todos os steps seguintes.
    /// Aproximação por retas entre os pontos da polyline — próxima o bastante do valor
    /// real da rota, mas não é o cálculo exato que o motor de rota usa internamente.
    private func remainingRouteDistance(from location: CLLocation, route: MKRoute) -> CLLocationDistance {
        guard currentStepIndex < steps.count else { return 0 }
        var total = distanceToStepManeuverPoint(from: location, step: steps[currentStepIndex])
        if currentStepIndex + 1 < steps.count {
            for step in steps[(currentStepIndex + 1)...] {
                total += polylineLength(step.polyline)
            }
        }
        return total
    }

    private func remainingRouteTime(route: MKRoute, remainDis: CLLocationDistance) -> TimeInterval {
        guard route.distance > 0 else { return 0 }
        let ratio = min(1, max(0, remainDis / route.distance))
        // `trafficETAFactor` = correção por trânsito da última checagem (entrada 27);
        // 1.0 quando o toggle está off ou ainda não houve checagem nesta rota.
        return route.expectedTravelTime * ratio * trafficETAFactor
    }

    private func polylineLength(_ polyline: MKPolyline) -> CLLocationDistance {
        let points = polyline.points()
        guard polyline.pointCount > 1 else { return 0 }
        var total: CLLocationDistance = 0
        for i in 0..<(polyline.pointCount - 1) {
            let a = points[i].coordinate
            let b = points[i + 1].coordinate
            total += CLLocation(latitude: a.latitude, longitude: a.longitude)
                .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
        }
        return total
    }

    // MARK: - Envio do frame

    private func sendCurrentNavInfo(distanceRemaining: CLLocationDistance,
                                     timeRemaining: TimeInterval,
                                     speedKmh: Double,
                                     crossDestDisOverride: CLLocationDistance? = nil,
                                     step: MKRoute.Step? = nil) {
        let crossCode = (step.map(crossCode(for:)) ?? .straight).rawValue
        let roadName = step?.instructions ?? destinationName ?? ""
        let info = ECPNavigation.NaviInfo(
            status: .navigating,
            crossCode: crossCode,
            crossDestDis: Int(crossDestDisOverride ?? distanceRemaining),
            roadName: roadName,
            speedKmh: Int(speedKmh),
            remainDis: Int(distanceRemaining),
            remainTimeSeconds: Int(timeRemaining)
        )
        lastSentInfo = info
        arrivalTime = timeRemaining > 0 ? Date().addingTimeInterval(timeRemaining) : nil
        if let frame = try? ECPNavigation.buildFrame(info) {
            bleManager?.send(frame)
        }
    }

    /// Heurística de texto pra escolher um crossCode. Ver aviso de PALPITE no topo do arquivo.
    private func crossCode(for step: MKRoute.Step) -> CrossCode {
        let text = step.instructions.lowercased()
        if text.contains("u-turn") || text.contains("retorno") { return .uTurn }
        if text.contains("roundabout") || text.contains("rotatória") || text.contains("rotunda") { return .roundabout }
        if text.contains("slight right") || text.contains("leve à direita") { return .slightRight }
        if text.contains("slight left") || text.contains("leve à esquerda") { return .slightLeft }
        if text.contains("right") || text.contains("direita") { return .turnRight }
        if text.contains("left") || text.contains("esquerda") { return .turnLeft }
        if text.contains("arrive") || text.contains("chegar") || text.contains("destino") { return .arrive }
        return .straight
    }
}

extension NavigationManager: CLLocationManagerDelegate {
    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        Task { @MainActor in
            self.lastLocation = last
            RideStats.shared.ingest(last)
            if self.state == .navigating { TripRecorder.shared.add(last) }
            // Desliza a janela de tiles de mapa real (no-op em background/sem rota).
            if self.state == .navigating {
                MapSnapshotCache.shared.locationDidUpdate(last.coordinate)
                // Entrada 26: detecção de desvio de rota + recálculo automático.
                self.checkOffRouteAndMaybeReroute(last)
            }
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            // Entrada 39: com GPS passivo ligado em repouso, um erro de localização não pode
            // derrubar a aba Navegação pro estado de erro — só vale com rota em andamento.
            guard self.state == .navigating || self.state == .searchingRoute else { return }
            self.state = .error(error.localizedDescription)
            // Revisão da entrada 31: sem isto o horário de chegada ficava publicado
            // stale quando a navegação morre por erro de GPS (caminho que não passa
            // por stopNavigation/finishArrival).
            self.arrivalTime = nil
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let value = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        Task { @MainActor in self.heading = value >= 0 ? value : nil }
    }

    /// Log dedicado (não só o `logEvent` genérico do BLE) pra deixar claro, no log exportado
    /// da aba Debug, exatamente qual autorização foi concedida — essencial pra diagnosticar se
    /// "navegação parou ao bloquear a tela" é falta de `.authorizedAlways` ou outra causa.
    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.locationAuthStatus = status
            if status == .authorizedWhenInUse || status == .authorizedAlways { self.startPassiveUpdates() }
            FrameLogger.shared.logEvent("NavigationManager: autorização de localização mudou pra \(status.rawValue) (3=whenInUse, 4=always)")
        }
    }
}

// MARK: - Autocomplete (entrada 26) — delegate do MKLocalSearchCompleter

extension NavigationManager: MKLocalSearchCompleterDelegate {
    public nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        // Mesmo padrão dos outros delegates do arquivo: entrega fora do MainActor,
        // salto explícito pra publicar. Copia os results ANTES do salto (a propriedade
        // do completer pode mudar no meio-tempo com a próxima tecla).
        let results = completer.results
        Task { @MainActor in
            self.searchSuggestions = results
        }
    }

    public nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        // Típico: sem internet (MapKit é online — ver comentário de `searchSuggestions`).
        // Não é fatal: limpa as sugestões e loga; a próxima tecla tenta de novo.
        Task { @MainActor in
            self.searchSuggestions = []
            FrameLogger.shared.logEvent("NavigationManager: autocomplete falhou — \(error.localizedDescription) (MapKit precisa de internet)")
        }
    }
}

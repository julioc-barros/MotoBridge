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

    private let locationManager = CLLocationManager()
    private weak var bleManager: BLEManager?
    private var steps: [MKRoute.Step] = []
    private var updateTimer: Timer?

    /// Distância (m) até o ponto da próxima manobra abaixo da qual avançamos pro próximo step.
    private let stepAdvanceThreshold: CLLocationDistance = 25

    public init(bleManager: BLEManager) {
        self.bleManager = bleManager
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .automotiveNavigation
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
    /// mirror já estava capturando de verdade (`MirrorVideoPipeline.shared.isCapturing`)
    /// — condição (b) é o que garante que o painel já saiu da tela de QR antes de
    /// tentarmos trocar a fonte de frames; sem isso ligado, não há nada de útil a fazer
    /// aqui (ver ressalva no topo desta seção).
    private func handleDidEnterBackground() {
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
        MapFrameSource.shared.stop()
        MirrorVideoPipeline.shared.exitSyntheticMode()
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
            locationManager.requestAlwaysAuthorization()
        default:
            break
        }
    }

    // MARK: - Busca de destino

    /// Busca endereços/lugares por texto (autocomplete simples via MKLocalSearch).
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

    public func startNavigation(to destination: MKMapItem) async {
        guard let origin = locationManager.location else {
            state = .error("Sem localização atual ainda")
            return
        }
        state = .searchingRoute
        destinationName = destination.name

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
            state = .navigating
            // Entrada (25): começa a baixar os tiles de mapa real da rota (em foreground)
            // pro modo bloqueado compor um mapa de verdade — ver MapSnapshotCache.swift.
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
        updateTimer?.invalidate()
        updateTimer = nil
        locationManager.stopUpdatingLocation()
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
        state = .idle
        MapSnapshotCache.shared.routeDidChange(nil)
    }

    // MARK: - Tracking

    private func beginTracking() {
        // Só funciona (não é rejeitado silenciosamente/não derruba o app) se `.authorizedAlways`
        // JÁ tiver sido concedido E `UIBackgroundModes` incluir `location` (ver project.yml) —
        // ambas são pré-requisito documentado da Apple pra essa propriedade. Sem `.always`
        // (usuário só concedeu "Ao Usar o App"), a navegação simplesmente para de atualizar
        // assim que a tela bloquear — mesma limitação de antes, só que sem crash.
        if locationManager.authorizationStatus == .authorizedAlways {
            locationManager.allowsBackgroundLocationUpdates = true
            // Sem isso, o iOS pode pausar as atualizações sozinho se achar que o usuário
            // "parou" (ex.: parado num sinal) — ruim pra navegação turn-by-turn.
            locationManager.pausesLocationUpdatesAutomatically = false
        }
        locationManager.startUpdatingLocation()
        updateTimer?.invalidate()
        // Mesma cadência do keepalive do handshake (3s) — suficiente pra UI de navegação,
        // sem inundar o BLE de escritas.
        updateTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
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
        state = .arrived
        updateTimer?.invalidate()
        updateTimer = nil
        locationManager.stopUpdatingLocation()
        if let frame = try? ECPNavigation.buildEndNavigationFrame() {
            bleManager?.send(frame)
        }
        if let guideFrame = try? ECPNavigation.buildGuideFrame(active: false) {
            bleManager?.send(guideFrame)
        }
        // Libera os tiles de mapa real — chegou, não precisa mais deles na memória.
        MapSnapshotCache.shared.routeDidChange(nil)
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
        return route.expectedTravelTime * ratio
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
            // Desliza a janela de tiles de mapa real (no-op em background/sem rota).
            if self.state == .navigating {
                MapSnapshotCache.shared.locationDidUpdate(last.coordinate)
            }
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            self.state = .error(error.localizedDescription)
        }
    }

    /// Log dedicado (não só o `logEvent` genérico do BLE) pra deixar claro, no log exportado
    /// da aba Debug, exatamente qual autorização foi concedida — essencial pra diagnosticar se
    /// "navegação parou ao bloquear a tela" é falta de `.authorizedAlways` ou outra causa.
    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            FrameLogger.shared.logEvent("NavigationManager: autorização de localização mudou pra \(status.rawValue) (3=whenInUse, 4=always)")
        }
    }
}

import Foundation
import MapKit
import CoreLocation
import UIKit
import MotoBridgeProtocol

/// Fonte de frames SINTÉTICOS pro `MirrorVideoPipeline` quando o app vai pra background
/// com navegação ativa — ver ESTADO_DO_PROJETO.md changelog "(15)" (versão original com
/// `MKMapSnapshotter`) e "(22)" (esta reescrita, Fase 2 Degrau A do
/// PLANO_FEATURES_POS_ESTABILIDADE.md).
///
/// POR QUE NÃO USA MAIS `MKMapSnapshotter` (20º/21º testes): o snapshotter renderiza via
/// GPU/Metal, e o iOS restringe GPU em background — no 20º teste o log capturou "snapshot
/// pendurado há 5s sem completar (nem sucesso nem erro)", exatamente o sintoma previsto.
/// Resultado em campo: bloqueou o celular → 0 frames sintéticos → painel starved → sessão
/// morta → tela de QR. Esta versão desenha o frame inteiro com Core Graphics puro
/// (CPU-only, sem Metal em NENHUM ponto do caminho sintético — ver também o path CPU de
/// `MirrorVideoPipeline.feedSyntheticFrame`): tiles OSM (ou fundo claro sem tile) + polyline da rota (projeção
/// equiretangular local, course-up) + marcador de posição + sidebar com manobra/
/// distância/via/ETA — o mesmo conteúdo do `PanelView`, redesenhado sem UIKit
/// de tela. O risco restante da Fase 2 (o VTCompressionSession de hardware codificar em
/// background) fica instrumentado no pipeline — o 22º teste é o spike.
///
/// LIMITAÇÃO que CONTINUA valendo: isto NÃO abre a ponte de mirror do zero com o celular
/// já bloqueado — só mantém vivo um mirror que JÁ estava entregando vídeo quando o app
/// foi pra background (gate em `NavigationManager.handleDidEnterBackground()` via
/// `hasDeliveredVideo`).
@MainActor
final class MapFrameSource {
    static let shared = MapFrameSource()

    /// 5 frames/s (entrada 31, lote C — teste de campo): subido de 3fps pra deixar o
    /// giro/avanço do mapa mais fluido no modo bloqueado. Histórico: 1fps original;
    /// 3fps na entrada 26 (25º teste, "já virei a rua e ele ainda mostrava que eu tava
    /// lá atrás"). Render CPU medido em campo: 12-40ms/frame (logs de 17-29/09).
    /// Entrada 34: a premissa antiga ("custo de rádio ~4× menor que o mirror normal")
    /// estava ERRADA — todo frame era keyframe de ~180 KB (~6 Mbps); corrigido no
    /// `MirrorVideoPipeline.feedSyntheticFrame`. Valor agora vem de `SyntheticVideo`
    /// (fonte única, o encoder precisa do mesmo fps pro rate control).
    /// Trabalha em conjunto com o dead-reckoning (`deadReckonedCoordinate`), que corrige
    /// o resto da latência DESENHANDO a posição onde a moto deve estar AGORA.
    private static let frameInterval: TimeInterval = SyntheticVideo.frameInterval

    /// Queue só pro TICK do timer (mesma lógica anti-contenção de main thread dos outros
    /// arquivos) — o render em si roda na MainActor: é síncrono, barato (1-6ms/frame,
    /// <5% de um núcleo mesmo a 5fps) e evita qualquer risco de concorrência com `NavigationManager`/pipeline
    /// (ambos @MainActor). Sem compilador local, simplicidade > paralelismo aqui.
    private let queue = DispatchQueue(label: "com.motobridge.mirror.mapframe", qos: .utility)

    private weak var navigation: NavigationManager?
    private var timer: DispatchSourceTimer?
    private var generation = 0
    private var isRunning = false

    /// Cache das coordenadas da rota — extrair polyline é O(n) e a rota só muda quando o
    /// `NavigationManager` troca o objeto `MKRoute` inteiro (mesma comparação por
    /// identidade do `PanelView`).
    private var cachedRoute: MKRoute?
    private var cachedCoords: [CLLocationCoordinate2D] = []

    /// Último rumo confiável — quando o GPS reporta course -1 (parado num sinal), mantém
    /// o rumo anterior em vez de pular pro norte (mesma decisão do `PanelView`).
    /// Entrada (25): rumo agora é SUAVIZADO (ver `smoothedHeading`) — no 23º teste a rota
    /// aparecia "mudando de forma estranha": a 1fps, cada leitura ruidosa do GPS girava o
    /// mapa course-up inteiro de uma vez, em saltos.
    private var lastHeading: CLLocationDirection = 0
    /// Primeira leitura confiável entra DIRETO (sem suavizar a partir do 0/norte inicial —
    /// senão o primeiro frame apareceria girado errado convergindo aos poucos).
    private var hasHeadingFix = false

    // Instrumentação (herdada da entrada (19), adaptada): motivo de skip logado só quando
    // MUDA; contagem de frames entregues (1º + a cada 10); duração do render CPU logada
    // junto — evidência direta pro spike da Fase 2 ("o render CPU funciona em background?
    // quanto custa?").
    private var lastSkipReason: String?
    private var framesFed = 0
    /// Modo de composição do mapa ("snapshot real" vs "vetorial") — logado só na mudança.
    private var lastMapMode: String?
    /// Entrada 40: contador pra reduzir a página inicial (que muda devagar) a ~1,7 fps.
    private var idleTick = 0

    private func logSkip(_ reason: String) {
        guard reason != lastSkipReason else { return }
        lastSkipReason = reason
        FrameLogger.shared.logEvent("MapFrameSource: pulando frame — \(reason)")
    }

    private init() {}

    /// Injeta a referência ao `NavigationManager` — chamado uma vez em
    /// `MotoBridgeApp.init()`. `weak` porque o dono do ciclo de vida é o `@StateObject`.
    func configure(navigation: NavigationManager) {
        self.navigation = navigation
    }

    /// Idempotente. Chamado por `NavigationManager.handleDidEnterBackground()`.
    func start() {
        guard !isRunning else { return }
        guard navigation != nil else {
            FrameLogger.shared.logEvent("MapFrameSource: start() chamado sem NavigationManager configurado — abortando")
            return
        }
        isRunning = true
        generation &+= 1
        // Rumo da sessão anterior pode estar muito defasado (o usuário rodou em foreground
        // e mudou de direção) — re-semeia com a primeira leitura fresca em vez de girar
        // aos poucos do rumo velho até o atual (apontado na revisão independente).
        hasHeadingFix = false
        FrameLogger.shared.logEvent("MapFrameSource: iniciando frames sintéticos CPU-only (Fase 2 Degrau A — sem MKMapSnapshotter/GPU)")
        scheduleNext()
    }

    /// Idempotente. Chamado por `NavigationManager.handleWillEnterForeground()`.
    func stop() {
        guard isRunning else { return }
        isRunning = false
        generation &+= 1
        timer?.cancel()
        timer = nil
        FrameLogger.shared.logEvent("MapFrameSource: parado (\(framesFed) frames sintéticos entregues nesta ativação)")
        framesFed = 0
        idleTick = 0
        lastSkipReason = nil
        lastMapMode = nil
    }

    private func scheduleNext() {
        guard isRunning else { return }
        let gen = generation
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + Self.frameInterval)
        t.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == gen else { return }
                self.renderAndScheduleNext()
            }
        }
        timer = t
        t.resume()
    }

    private func renderAndScheduleNext() {
        guard isRunning else { return }
        renderFrame()
        scheduleNext()
    }

    private func renderFrame() {
        guard let navigation else { logSkip("NavigationManager não configurado"); return }
        guard navigation.state == .navigating else {
            // Entrada 40: sem navegação, o modo independente desenha a página inicial da moto.
            if MirrorVideoPipeline.shared.independentSession { renderHome(navigation) }
            else { logSkip("navegação não está ativa (state=\(navigation.state))") }
            return
        }
        guard let location = navigation.lastLocation else { logSkip("sem coordenada atual (GPS ainda não entregou posição)"); return }

        // Entrada 34: sem pipeline aceitando frame (sessão de mirror caiu e o painel ainda
        // não reconectou), não renderiza — no log de 29/09 foram ~30 min desenhando 5fps
        // pro nada (8.432 frames descartados), CPU e bateria gastos com o celular no bolso.
        // Quando o painel volta (cmdType=112 em background), o pipeline religa o modo
        // sintético e os frames voltam sozinhos neste mesmo timer.
        guard MirrorVideoPipeline.shared.isAcceptingSyntheticFrames else {
            logSkip("pipeline de vídeo não está aceitando frames (sessão de mirror caiu ou encoder indisponível) — aguardando o painel reconectar")
            return
        }
        // Revisão da entrada 34: fila cheia (painel parou de puxar) → nem desenha. O
        // próprio pipeline conta e loga (amostrado) o pulo.
        if MirrorVideoPipeline.shared.shouldSkipSyntheticFrameForBackpressure() { return }
        let width = MirrorVideoPipeline.shared.currentTargetWidth
        let height = MirrorVideoPipeline.shared.currentTargetHeight
        guard width > 0, height > 0 else {
            logSkip("pipeline sem dimensões alvo (width=\(width), height=\(height))")
            return
        }
        lastSkipReason = nil

        // Cache da rota por identidade (ver comentário de `cachedRoute`). ANTES do rumo:
        // o rumo agora é derivado da geometria da rota (abaixo) e precisa dos coords.
        if let route = navigation.route, route !== cachedRoute {
            let polyline = route.polyline
            var coords = [CLLocationCoordinate2D](
                repeating: kCLLocationCoordinate2DInvalid,
                count: polyline.pointCount
            )
            polyline.getCoordinates(&coords, range: NSRange(location: 0, length: polyline.pointCount))
            cachedRoute = route
            cachedCoords = coords
        } else if navigation.route == nil {
            cachedRoute = nil
            cachedCoords = []
        }

        // Entrada 26 (25º teste) — DEAD-RECKONING: desenha a posição onde a moto DEVE
        // estar agora, não onde o GPS a viu por último (ver `deadReckonedCoordinate`).
        let coordinate = Self.deadReckonedCoordinate(from: location, coords: cachedCoords)

        // Entrada (25) — rumo pela GEOMETRIA DA ROTA, não pelo course do GPS: no 24º teste
        // o mapa "ficava girando o tempo inteiro" — o course ruidoso girava o mundo a cada
        // leitura mesmo suavizado. A direção do trecho da rota onde o usuário está é
        // estável por natureza (só muda em curva de verdade). GPS course fica de fallback
        // pra quando estiver fora da rota (>80m).
        let headingTarget = Self.routeHeading(near: coordinate, coords: cachedCoords)
            ?? navigation.currentHeading
        if let headingTarget {
            if hasHeadingFix {
                lastHeading = Self.smoothedHeading(from: lastHeading, to: headingTarget)
            } else {
                lastHeading = headingTarget
                hasHeadingFix = true
            }
        }

        // Entrada (25) — tiles de mapa REAL pré-baixados em foreground (MapSnapshotCache);
        // sem tile em cache, o desenho vetorial continua de fallback.
        let mapTiles = MapSnapshotCache.shared.bestTiles(for: coordinate)
        let mapMode = mapTiles.isEmpty ? "vetorial (sem tile em cache)" : "snapshot real (\(mapTiles.count) tile(s))"
        if mapMode != lastMapMode {
            lastMapMode = mapMode
            FrameLogger.shared.logEvent("MapFrameSource: compondo mapa \(mapMode)")
        }

        let started = Date()
        let image = Self.composeFrame(
            size: CGSize(width: CGFloat(width), height: CGFloat(height)),
            center: coordinate,
            heading: lastHeading,
            routeCoords: cachedCoords,
            tiles: mapTiles,
            info: navigation.lastSentInfo,
            trafficDelaySeconds: navigation.trafficDelaySeconds,
            arrivalTime: navigation.arrivalTime
        )
        MirrorVideoPipeline.shared.feedSyntheticFrame(image)
        framesFed += 1
        if framesFed == 1 || framesFed % 10 == 0 {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            FrameLogger.shared.logEvent("MapFrameSource: frame sintético nº \(framesFed) entregue (render CPU em \(ms)ms)")
        }
    }

    // MARK: - Página inicial (entrada 40)

    /// Sem navegação, no modo independente: desenha a página inicial da moto (mesma do
    /// `HomePanelView`) em CPU e entrega ao pipeline. ~1,7 fps — o conteúdo muda devagar e o
    /// painel só precisa de frames mais frequentes que o timeout de starvation (~5 s).
    private func renderHome(_ navigation: NavigationManager) {
        idleTick += 1
        if idleTick % 3 != 1 { return }
        guard MirrorVideoPipeline.shared.isAcceptingSyntheticFrames else {
            logSkip("pipeline de vídeo não está aceitando frames (página inicial)")
            return
        }
        if MirrorVideoPipeline.shared.shouldSkipSyntheticFrameForBackpressure() { return }
        let width = MirrorVideoPipeline.shared.currentTargetWidth
        let height = MirrorVideoPipeline.shared.currentTargetHeight
        guard width > 0, height > 0 else { return }
        lastSkipReason = nil

        let loc = navigation.lastLocation
        var speed: Int?
        if let s = loc?.speed, s >= 0 {
            let kmh = Int((s * 3.6).rounded())
            speed = kmh < 3 ? 0 : kmh
        }
        var heading: Double? = navigation.heading
        if let l = loc, l.speed > 2, l.course >= 0 { heading = l.course }
        var altitude: Double?
        if let l = loc, l.verticalAccuracy >= 0 { altitude = l.altitude }

        let stats = RideStats.shared
        let fuel = FuelLog.shared
        let device = DeviceStatus.shared
        let health = SessionHealth.shared
        let status: (String, UIColor) = {
            if health.apDeaf { return ("Wi-Fi do painel travou", UIColor(red: 1.0, green: 0.38, blue: 0.38, alpha: 1)) }
            if navigation.state == .arrived {
                let text = navigation.pendingFinalName.map { "Parada · retomar: \($0)" } ?? "Chegou ao destino"
                return (text, UIColor(red: 0.25, green: 0.88, blue: 0.55, alpha: 1))
            }
            if let since = health.mirrorUpSince {
                return ("Painel conectado · \(StatusSummary.duration(Date().timeIntervalSince(since)))",
                        UIColor(red: 0.25, green: 0.88, blue: 0.55, alpha: 1))
            }
            return ("Aguardando o painel", UIColor(red: 1.0, green: 0.70, blue: 0.20, alpha: 1))
        }()
        let data = HomeFrameData(
            speedKmh: speed, maxSpeedKmh: Int(stats.maxSpeedKmh.rounded()),
            headingDegrees: heading, altitudeMeters: altitude,
            batteryPercent: device.batteryPercent, charging: device.charging,
            tripKm: stats.tripKm, odometerKm: stats.odometerKm,
            rangeKm: fuel.remainingRangeKm(odometerKm: stats.odometerKm),
            kmPerLiter: fuel.averageKmPerLiter,
            statusText: status.0, statusColor: status.1)
        let started = Date()
        let image = HomeFrameRenderer.compose(size: CGSize(width: CGFloat(width), height: CGFloat(height)), data: data)
        MirrorVideoPipeline.shared.feedSyntheticFrame(image)
        framesFed += 1
        if framesFed == 1 || framesFed % 20 == 0 {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            FrameLogger.shared.logEvent("MapFrameSource: página inicial nº \(framesFed) entregue (render CPU em \(ms)ms)")
        }
    }

    /// Fator da suavização exponencial do rumo (por frame). 0.45 ⇒ uma curva real de 90°
    /// converge em ~4 frames (90→49→27→15→8) — a 3fps (entrada 26) isso é ~1.3s, giro
    /// macio e responsivo; o alvo vem da geometria da rota (estável), então mais frames
    /// não reintroduzem o ruído do course do GPS.
    private static let headingSmoothingFactor: CLLocationDirection = 0.45

    /// Distância máxima da rota pra confiar no rumo derivado dela; além disso o usuário
    /// está fora da rota e o course do GPS (fallback) descreve melhor o movimento real.
    private static let offRouteThresholdMeters: Double = 80
    /// Quanto olhar À FRENTE na rota pra tirar o rumo — média de ~40m estabiliza
    /// micro-zigue-zagues da polyline sem atrasar curvas de verdade.
    private static let headingLookAheadMeters: Double = 40

    // MARK: - Dead-reckoning (entrada 26, 25º teste — "já virei a rua e ele ainda
    // mostrava que eu tava lá atrás")

    /// Compensação da latência do pipeline (encode H264 + fila + pull do painel + decode
    /// + refresh da tela): frames chegam ao olho do piloto ~1s depois de desenhados —
    /// somar isso à idade do fix do GPS aproxima o desenho do "agora" real.
    private static let pipelineLatencyCompensation: TimeInterval = 1.0
    /// Teto da extrapolação. Fix de GPS parado há mais que isso = extrapolação viraria
    /// chute (a moto pode ter parado num sinal); melhor desenhar atrasado que errado.
    private static let maxDeadReckonSeconds: TimeInterval = 4.0
    /// Abaixo de ~5 km/h não extrapola (manobra em pátio/parado: course e speed do GPS
    /// ficam ruidosos demais pra confiar).
    private static let minSpeedForDeadReckoning: CLLocationSpeed = 1.5

    /// Extrapola a posição pela velocidade do GPS × (idade do fix + latência do pipeline,
    /// capado). Na rota (<80m da polyline): projeta no segmento mais próximo e ANDA pela
    /// própria polyline — a posição extrapolada segue as curvas da rua em vez de cortar
    /// caminho em linha reta. Fora da rota: avança em linha reta pelo course do GPS.
    /// A matemática de projeção duplica a de `routeHeading` de propósito (função
    /// autocontida — sem compilador local, refatorar as duas num helper compartilhado
    /// tem mais risco que a duplicação).
    private static func deadReckonedCoordinate(
        from location: CLLocation,
        coords: [CLLocationCoordinate2D]
    ) -> CLLocationCoordinate2D {
        let origin = location.coordinate
        let speed = location.speed
        guard speed >= minSpeedForDeadReckoning else { return origin }
        let age = max(0, Date().timeIntervalSince(location.timestamp))
        let dt = min(age + pipelineLatencyCompensation, maxDeadReckonSeconds)
        let advance = speed * dt

        let mLat = 111_132.0
        let mLon = 111_320.0 * cos(origin.latitude * .pi / 180)
        func local(_ c: CLLocationCoordinate2D) -> (e: Double, n: Double) {
            ((c.longitude - origin.longitude) * mLon,
             (c.latitude - origin.latitude) * mLat)
        }
        func coordinate(e: Double, n: Double) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(
                latitude: origin.latitude + n / mLat,
                longitude: origin.longitude + e / mLon
            )
        }

        // Caso 1: na rota — projeta e anda `advance` metros pela polyline.
        if coords.count >= 2 {
            var bestSeg = -1
            var bestT = 0.0
            var bestD2 = Double.greatestFiniteMagnitude
            var a = local(coords[0])
            for i in 0..<(coords.count - 1) {
                let b = local(coords[i + 1])
                let vx = b.e - a.e
                let vy = b.n - a.n
                let len2 = vx * vx + vy * vy
                let t = len2 > 0 ? max(0, min(1, -(a.e * vx + a.n * vy) / len2)) : 0
                let cx = a.e + t * vx
                let cy = a.n + t * vy
                let d2 = cx * cx + cy * cy
                if d2 < bestD2 {
                    bestD2 = d2
                    bestSeg = i
                    bestT = t
                }
                a = b
            }
            if bestSeg >= 0, bestD2 <= offRouteThresholdMeters * offRouteThresholdMeters {
                let segA = local(coords[bestSeg])
                let segB = local(coords[bestSeg + 1])
                var curE = segA.e + bestT * (segB.e - segA.e)
                var curN = segA.n + bestT * (segB.n - segA.n)
                var targetE = segB.e
                var targetN = segB.n
                var i = bestSeg
                var remaining = advance
                while remaining > 0 {
                    let dx = targetE - curE
                    let dy = targetN - curN
                    let segLen = (dx * dx + dy * dy).squareRoot()
                    if segLen >= remaining {
                        if segLen > 0 {
                            curE += dx / segLen * remaining
                            curN += dy / segLen * remaining
                        }
                        remaining = 0
                    } else {
                        curE = targetE
                        curN = targetN
                        remaining -= segLen
                        i += 1
                        guard i + 1 < coords.count else { break } // fim da rota: para no destino
                        let next = local(coords[i + 1])
                        targetE = next.e
                        targetN = next.n
                    }
                }
                return coordinate(e: curE, n: curN)
            }
        }

        // Caso 2: fora da rota (ou sem rota) — linha reta pelo course do GPS.
        guard location.course >= 0 else { return origin }
        let rad = location.course * .pi / 180
        return coordinate(e: advance * sin(rad), n: advance * cos(rad))
    }

    /// Rumo pelo trecho da rota mais próximo da posição (a cura do "girando o tempo
    /// inteiro" do 24º teste): acha o ponto mais próximo POR SEGMENTO (não por vértice —
    /// apontado na revisão: numa reta longa de rodovia os vértices podem estar a centenas
    /// de metros e o teste por vértice cuspiria "fora da rota" justamente nas retas),
    /// anda ~40m à frente e devolve o bearing. `nil` se sem rota ou fora dela (>80m) —
    /// caller usa o course do GPS.
    private static func routeHeading(
        near coordinate: CLLocationCoordinate2D,
        coords: [CLLocationCoordinate2D]
    ) -> CLLocationDirection? {
        guard coords.count >= 2 else { return nil }
        let mLat = 111_132.0
        let mLon = 111_320.0 * cos(coordinate.latitude * .pi / 180)
        // Tudo em metros (leste, norte) relativos à posição atual — a posição é a origem.
        func local(_ c: CLLocationCoordinate2D) -> (e: Double, n: Double) {
            ((c.longitude - coordinate.longitude) * mLon,
             (c.latitude - coordinate.latitude) * mLat)
        }

        // Segmento mais próximo (projeção do ponto no segmento, t limitado a [0,1]).
        var bestSeg = -1
        var bestT = 0.0
        var bestD2 = Double.greatestFiniteMagnitude
        var a = local(coords[0])
        for i in 0..<(coords.count - 1) {
            let b = local(coords[i + 1])
            let vx = b.e - a.e
            let vy = b.n - a.n
            let len2 = vx * vx + vy * vy
            let t = len2 > 0 ? max(0, min(1, -(a.e * vx + a.n * vy) / len2)) : 0
            let cx = a.e + t * vx
            let cy = a.n + t * vy
            let d2 = cx * cx + cy * cy
            if d2 < bestD2 {
                bestD2 = d2
                bestSeg = i
                bestT = t
            }
            a = b
        }
        guard bestSeg >= 0, bestD2 <= offRouteThresholdMeters * offRouteThresholdMeters else { return nil }

        // Do ponto projetado, caminha ~40m à frente pela polyline.
        let segA = local(coords[bestSeg])
        let segB = local(coords[bestSeg + 1])
        let fromE = segA.e + bestT * (segB.e - segA.e)
        let fromN = segA.n + bestT * (segB.n - segA.n)
        var curE = segB.e
        var curN = segB.n
        var accumulated = ((curE - fromE) * (curE - fromE) + (curN - fromN) * (curN - fromN)).squareRoot()
        var i = bestSeg + 1
        while accumulated < headingLookAheadMeters, i + 1 < coords.count {
            let next = local(coords[i + 1])
            accumulated += ((next.e - curE) * (next.e - curE) + (next.n - curN) * (next.n - curN)).squareRoot()
            curE = next.e
            curN = next.n
            i += 1
        }

        var east = curE - fromE
        var north = curN - fromN
        if east == 0, north == 0 {
            // Projetado exatamente no fim da rota (chegando): usa a direção do segmento.
            east = segB.e - segA.e
            north = segB.n - segA.n
            guard east != 0 || north != 0 else { return nil }
        }
        var bearing = atan2(east, north) * 180 / .pi
        if bearing < 0 { bearing += 360 }
        return bearing
    }

    /// Interpola do rumo atual pro alvo pelo CAMINHO ANGULAR MAIS CURTO (wrap em ±180°:
    /// 350°→10° gira +20°, não −340°). Resultado normalizado pra [0, 360).
    private static func smoothedHeading(
        from current: CLLocationDirection,
        to target: CLLocationDirection
    ) -> CLLocationDirection {
        var delta = (target - current).truncatingRemainder(dividingBy: 360)
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        var result = (current + delta * headingSmoothingFactor).truncatingRemainder(dividingBy: 360)
        if result < 0 { result += 360 }
        return result
    }

    // MARK: - Desenho (Core Graphics puro, sem Metal)

    private static let sidebarWidth: CGFloat = 230
    /// Alcance vertical visível do mapa em metros — ~500m de estrada à frente dá contexto
    /// suficiente sem deixar a polyline fina demais (valia a 1fps, segue valendo a 5fps).
    private static let visibleSpanMeters: CGFloat = 500
    /// Máximo de pontos desenhados da polyline — rotas longas têm milhares; decimar por
    /// stride mantém o desenho O(600) sem mudar a forma visível da rota.
    private static let maxDrawnRoutePoints = 600

    /// Layout espelha o `PanelView` (sidebar de manobra à esquerda, mapa à direita) — o
    /// motociclista vê a MESMA organização de tela com o celular aberto ou bloqueado, só
    /// muda a fidelidade do mapa.
    private static func composeFrame(
        size: CGSize,
        center: CLLocationCoordinate2D,
        heading: CLLocationDirection,
        routeCoords: [CLLocationCoordinate2D],
        tiles: [MapSnapshotCache.Tile],
        info: ECPNavigation.NaviInfo?,
        trafficDelaySeconds: TimeInterval,
        arrivalTime: Date?
    ) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1 // pixels puros — o pipeline espera exatamente width×height
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            let cg = ctx.cgContext

            // Fundo: sidebar preta, área de mapa cinza CLARO (entrada 31 — os tiles OSM
            // oficiais são tema claro; fundo escuro deixava frestas pretas nas emendas
            // e no fallback vetorial o contraste invertia em relação aos tiles).
            UIColor.black.setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            let mapRect = CGRect(x: sidebarWidth, y: 0, width: size.width - sidebarWidth, height: size.height)
            UIColor(white: 0.93, alpha: 1).setFill()
            cg.fill(mapRect)

            drawMap(cg, mapRect: mapRect, center: center, heading: heading, routeCoords: routeCoords, tiles: tiles)
            drawSidebar(size: size, info: info, trafficDelaySeconds: trafficDelaySeconds, arrivalTime: arrivalTime)

            // Selo do modo (mesma função da versão antiga: deixar claro no painel que é o
            // fallback de celular bloqueado, não o mirror real travado).
            let badgeAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: UIColor.yellow,
                .backgroundColor: UIColor.black.withAlphaComponent(0.6),
            ]
            (" mapa " as NSString)
                .draw(at: CGPoint(x: mapRect.minX + 8, y: 8), withAttributes: badgeAttrs)

            // Relógio da entrada 28 REMOVIDO (feedback: o painel da moto já mostra
            // relógio/velocidade/conexão abaixo do espelhamento). No lugar, a atribuição
            // dos tiles OSM (entrada 29 — obrigatória pela licença ODbL; entrada 31:
            // sem CARTO, tile oficial OSM).
            let attributionAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 10, weight: .regular),
                .foregroundColor: UIColor.lightGray,
                .backgroundColor: UIColor.black.withAlphaComponent(0.5),
            ]
            let attribution = " © OpenStreetMap " as NSString
            let attributionSize = attribution.size(withAttributes: attributionAttrs)
            attribution.draw(
                at: CGPoint(x: mapRect.maxX - attributionSize.width - 6,
                            y: mapRect.maxY - attributionSize.height - 6),
                withAttributes: attributionAttrs
            )
        }
    }

    /// Rota + posição em projeção equiretangular local (bom o bastante pra uma janela de
    /// ~500m: o erro de curvatura da Terra nessa escala é sub-pixel), rotacionada pra
    /// course-up (rumo atual aponta pra cima, como todo app de navegação).
    private static func drawMap(
        _ cg: CGContext,
        mapRect: CGRect,
        center: CLLocationCoordinate2D,
        heading: CLLocationDirection,
        routeCoords: [CLLocationCoordinate2D],
        tiles: [MapSnapshotCache.Tile]
    ) {
        cg.saveGState()
        cg.clip(to: mapRect)

        // Posição do "eu" na tela: centro horizontal da área de mapa, 65% pra baixo —
        // mais estrada visível À FRENTE do que atrás.
        let origin = CGPoint(x: mapRect.midX, y: mapRect.minY + mapRect.height * 0.65)
        let scale = mapRect.height / visibleSpanMeters // pontos por metro

        // metros por grau (equiretangular local, longitude corrigida pelo cosseno da latitude)
        let metersPerDegLat: CGFloat = 111_132
        let metersPerDegLon: CGFloat = 111_320 * CGFloat(cos(center.latitude * .pi / 180))
        let h = CGFloat(heading * .pi / 180)
        let sinH = sin(h)
        let cosH = cos(h)

        // Entrada (25): fundo de mapa REAL — tiles norte-pra-cima do MapSnapshotCache,
        // rotacionados pra course-up em CPU. A rotação do CGContext por -h reproduz a
        // MESMA transformação da `project()` abaixo (verificado: com α=-h a matriz do
        // CGAffineTransform vira x'=E·cosH−N·sinH, y'=−(N·cosH+E·sinH)), então o tile e a
        // polyline caem alinhados. Desenho do mais distante pro mais próximo (o mais
        // próximo por cima cobre a emenda entre tiles).
        for tile in tiles {
            let eastOffset = CGFloat(center.longitude - tile.center.longitude) * metersPerDegLon
            let northOffset = CGFloat(center.latitude - tile.center.latitude) * metersPerDegLat
            // Posição do usuário DENTRO do tile, em points da imagem (y de imagem cresce
            // pra baixo ⇒ norte diminui y).
            let positionInTile = CGPoint(
                x: tile.centerPoint.x + eastOffset / tile.metersPerPoint,
                y: tile.centerPoint.y - northOffset / tile.metersPerPoint
            )
            let s = scale * tile.metersPerPoint // points de tela por point de tile
            cg.saveGState()
            cg.translateBy(x: origin.x, y: origin.y)
            cg.rotate(by: -h)
            cg.scaleBy(x: s, y: s)
            tile.image.draw(in: CGRect(
                x: -positionInTile.x,
                y: -positionInTile.y,
                width: tile.sizePoints.width,
                height: tile.sizePoints.height
            ))
            cg.restoreGState()
        }

        /// leste/norte (m) relativos ao centro → ponto de tela (rotação course-up:
        /// x' = E·cos(h) − N·sin(h); y' = −(N·cos(h) + E·sin(h)); +y de tela é pra baixo).
        func project(_ coord: CLLocationCoordinate2D) -> CGPoint {
            let east = CGFloat(coord.longitude - center.longitude) * metersPerDegLon
            let north = CGFloat(coord.latitude - center.latitude) * metersPerDegLat
            let x = east * cosH - north * sinH
            let y = -(north * cosH + east * sinH)
            return CGPoint(x: origin.x + x * scale, y: origin.y + y * scale)
        }

        if !routeCoords.isEmpty {
            let stride = max(1, routeCoords.count / maxDrawnRoutePoints)
            let path = CGMutablePath()
            var first = true
            var index = 0
            while index < routeCoords.count {
                let point = project(routeCoords[index])
                if first {
                    path.move(to: point)
                    first = false
                } else {
                    path.addLine(to: point)
                }
                index += stride
            }
            // Garante o último ponto (o stride pode pular o destino).
            if stride > 1, let last = routeCoords.last {
                path.addLine(to: project(last))
            }
            cg.addPath(path)
            cg.setStrokeColor(UIColor.systemBlue.cgColor)
            cg.setLineWidth(10)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.strokePath()

            // Destino: bandeirinha simplificada (círculo) no fim da rota, se cair na janela.
            let end = project(routeCoords[routeCoords.count - 1])
            if mapRect.insetBy(dx: -20, dy: -20).contains(end) {
                cg.setFillColor(UIColor.systemRed.cgColor)
                cg.fillEllipse(in: CGRect(x: end.x - 7, y: end.y - 7, width: 14, height: 14))
            }
        }

        // Marcador de posição: seta apontando "pra cima" (course-up — o mundo gira, a
        // seta não), no estilo dos apps de navegação.
        let arrow = CGMutablePath()
        arrow.move(to: CGPoint(x: origin.x, y: origin.y - 14))
        arrow.addLine(to: CGPoint(x: origin.x + 10, y: origin.y + 10))
        arrow.addLine(to: CGPoint(x: origin.x, y: origin.y + 4))
        arrow.addLine(to: CGPoint(x: origin.x - 10, y: origin.y + 10))
        arrow.closeSubpath()
        cg.addPath(arrow)
        cg.setFillColor(UIColor.white.cgColor)
        cg.fillPath()
        cg.addPath(arrow)
        cg.setStrokeColor(UIColor.systemBlue.cgColor)
        cg.setLineWidth(2)
        cg.strokePath()

        cg.restoreGState()
    }

    /// Sidebar com o MESMO conteúdo dos cartões do `PanelView` (manobra, distância, via,
    /// restante/chegada) — desenhada à mão porque aqui não tem SwiftUI.
    /// Entrada 31: fontes MAIORES (lote B — distância 44→50, via 20→24, stats 22→26)
    /// e "chegada" agora é HORÁRIO ("18:42", verde), não duração.
    /// Entrada 32: velocidade REMOVIDA (pedido: "a moto já mostra embaixo" — o painel
    /// tem velocímetro próprio abaixo do espelhamento); o bloco de stats desceu pra
    /// ocupar o rodapé que era dela.
    /// O modo bloqueado mantém o layout de sidebar (não os cartões flutuantes do
    /// PanelView): compositor CPU 2D — cartões translúcidos sobre tiles custariam
    /// blending extra por frame a 5fps sem ganho de leitura.
    private static func drawSidebar(size: CGSize, info: ECPNavigation.NaviInfo?, trafficDelaySeconds: TimeInterval, arrivalTime: Date?) {
        let margin: CGFloat = 14
        let contentWidth = sidebarWidth - margin * 2

        guard let info else {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 18, weight: .semibold),
                .foregroundColor: UIColor.white,
            ]
            let text = "Aguardando GPS…" as NSString
            let textSize = text.size(withAttributes: attrs)
            text.draw(
                at: CGPoint(x: (sidebarWidth - textSize.width) / 2, y: size.height / 2 - textSize.height / 2),
                withAttributes: attrs
            )
            return
        }

        // Manobra (SF Symbol rasterizado — CPU, sem view). Mapeamento de crossCode idêntico
        // ao `PanelView.maneuverSymbol` — manter os dois em sincronia.
        if let symbol = UIImage(
            systemName: maneuverSymbolName(crossCode: info.crossCode),
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 64, weight: .bold)
        )?.withTintColor(.white, renderingMode: .alwaysOriginal) {
            let symbolSize = symbol.size
            symbol.draw(in: CGRect(
                x: (sidebarWidth - symbolSize.width) / 2,
                y: 18,
                width: symbolSize.width,
                height: symbolSize.height
            ))
        }

        // Distância até a manobra — verde, grande, centralizada.
        let distanceAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 50, weight: .heavy),
            .foregroundColor: UIColor.systemGreen,
        ]
        let distance = formatDistance(info.crossDestDis) as NSString
        let distanceSize = distance.size(withAttributes: distanceAttrs)
        distance.draw(at: CGPoint(x: (sidebarWidth - distanceSize.width) / 2, y: 100), withAttributes: distanceAttrs)

        // Nome da via (quebra em até ~2 linhas dentro do rect — fonte maior, menos linhas).
        let roadAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 24, weight: .semibold),
            .foregroundColor: UIColor.white,
        ]
        let road = (info.roadName.isEmpty ? "Navegando…" : info.roadName) as NSString
        road.draw(in: CGRect(x: margin, y: 166, width: contentWidth, height: 84), withAttributes: roadAttrs)

        // Bloco inferior: restante | chegada (velocidade removida na entrada 32 — o
        // bloco desceu de -130 pra -76 pra ocupar o rodapé da sidebar).
        let valueAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 26, weight: .bold),
            .foregroundColor: UIColor.white,
        ]
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: UIColor.gray,
        ]
        let statsY = size.height - 76

        // Trânsito (entrada 28): "+X min trânsito" em laranja acima do bloco de stats,
        // só quando a última checagem mediu atraso ≥60s (senão é ruído — não desenha).
        // Gate em SEGUNDOS pra casar exatamente com a regra do PanelView (>= 60).
        if trafficDelaySeconds >= 60 {
            let delayMinutes = Int((trafficDelaySeconds / 60).rounded())
            let trafficAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 20, weight: .bold),
                .foregroundColor: UIColor.systemOrange,
            ]
            let traffic = "+\(delayMinutes) min trânsito" as NSString
            let trafficSize = traffic.size(withAttributes: trafficAttrs)
            traffic.draw(
                at: CGPoint(x: (sidebarWidth - trafficSize.width) / 2, y: statsY - 34),
                withAttributes: trafficAttrs
            )
        }

        (formatDistance(info.remainDis) as NSString)
            .draw(at: CGPoint(x: margin, y: statsY), withAttributes: valueAttrs)
        ("restante" as NSString)
            .draw(at: CGPoint(x: margin, y: statsY + 32), withAttributes: labelAttrs)
        // Chegada como HORÁRIO (entrada 31, lote B — mesma fonte de verdade do app/painel:
        // `NavigationManager.arrivalTime`). Fallback local por remainTimeSeconds cobre o
        // frame raro entre o info chegar e o published atualizar.
        let arrivalDate = arrivalTime ?? Date().addingTimeInterval(TimeInterval(max(0, info.remainTimeSeconds)))
        let etaValueAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 26, weight: .bold),
            .foregroundColor: UIColor.systemGreen,
        ]
        let eta = arrivalDate.formatted(date: .omitted, time: .shortened) as NSString
        let etaSize = eta.size(withAttributes: etaValueAttrs)
        eta.draw(at: CGPoint(x: sidebarWidth - margin - etaSize.width, y: statsY), withAttributes: etaValueAttrs)
        let etaLabel = "chegada" as NSString
        let etaLabelSize = etaLabel.size(withAttributes: labelAttrs)
        etaLabel.draw(
            at: CGPoint(x: sidebarWidth - margin - etaLabelSize.width, y: statsY + 32),
            withAttributes: labelAttrs
        )
        // Velocidade centralizada embaixo REMOVIDA na entrada 32 — a moto já mostra a
        // velocidade no próprio painel, abaixo da área de espelhamento.
    }

    // MARK: - Formatação (mesmas regras do PanelView — manter em sincronia)

    private static func maneuverSymbolName(crossCode: Int) -> String {
        switch crossCode {
        case 1: return "arrow.turn.up.left"
        case 2: return "arrow.turn.up.right"
        case 3: return "arrow.uturn.left"
        case 4: return "arrow.triangle.2.circlepath"
        case 5: return "arrow.up.right"
        case 6: return "arrow.up.left"
        case 7: return "flag.checkered"
        default: return "arrow.up"
        }
    }

    private static func formatDistance(_ meters: Int) -> String {
        if meters >= 1000 {
            return String(format: "%.1f km", Double(meters) / 1000)
        }
        return "\(meters) m"
    }

    // formatETA(seconds:) removido na entrada 31: a sidebar agora mostra HORÁRIO de
    // chegada (não duração) — a duração continua visível no PanelView (foreground).
}

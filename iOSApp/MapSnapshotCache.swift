import Foundation
import MapKit
import UIKit

/// Entrada (25) — o "mapa 100%" do modo bloqueado (decisão do Julio no 23º/24º teste:
/// "os dois em sequência", este é o passo maior).
///
/// PROBLEMA: em background o iOS bloqueia GPU/Metal, então `MKMapSnapshotter` pendura
/// (provado em campo no 20º teste) e o `MapFrameSource` desenha só um mapa vetorial pobre
/// ("uns traços em azul" — 23º/24º testes).
///
/// SOLUÇÃO: tirar os snapshots REAIS (ruas, nomes) ANTECIPADAMENTE, em FOREGROUND (GPU
/// permitida), ao longo da rota — e guardá-los como bitmaps. No modo bloqueado, o
/// `MapFrameSource` compõe esses bitmaps em CPU pura (rotação course-up via CGContext,
/// que é raster CPU no nosso caminho já validado em campo) — nenhum toque em GPU.
///
/// Modelo: "tiles" quadrados norte-pra-cima centrados em pontos a cada
/// `centersSpacingMeters` ao longo da polyline da rota. Só uma janela deslizante ao redor
/// da posição atual fica em memória (~9 tiles ≈ 23MB) — tiles muito atrás são descartados
/// e os à frente são baixados conforme o GPS avança (sempre em foreground; em background
/// nada é baixado, só consumido).
@MainActor
final class MapSnapshotCache {
    static let shared = MapSnapshotCache()

    /// Um snapshot norte-pra-cima + os números necessários pra CPU compor sem o objeto
    /// `MKMapSnapshotter.Snapshot` (que só existe no momento da captura): posição do
    /// centro geográfico DENTRO da imagem (em points) e a escala metros-por-point.
    struct Tile {
        let image: UIImage
        let center: CLLocationCoordinate2D
        let centerPoint: CGPoint
        let metersPerPoint: CGFloat
        let sizePoints: CGSize
    }

    /// Lado do tile em metros. 1600m com viewport de ~500m dá margem pra rotação
    /// course-up sem mostrar borda na maioria das posições (e o `MapFrameSource` compõe
    /// até 2 tiles pra cobrir as emendas).
    private static let tileSpanMeters: CLLocationDistance = 1600
    /// Lado do tile em points (displayScale forçado a 1 ⇒ points == pixels). 800px pra
    /// 1600m = 2m/px; no viewport de 500m o upscale é ~1.9× — ruas e nomes legíveis.
    private static let tileSizePoints = CGSize(width: 800, height: 800)
    /// Espaçamento dos centros ao longo da rota — 600m com tiles de 1600m = sobreposição
    /// grande de propósito (a posição atual nunca fica a mais de ~300m de um centro).
    private static let centersSpacingMeters: CLLocationDistance = 600
    /// Janela deslizante: quantos tiles atrás/à frente do mais próximo manter em memória.
    private static let windowBehind = 1
    private static let windowAhead = 7
    /// Teto duro de tiles em memória (~2.56MB cada) — eviction remove os mais distantes.
    private static let maxTiles = 12

    /// Centros planejados (um por tile, na ordem da rota).
    private var routeCenters: [CLLocationCoordinate2D] = []
    /// Tiles prontos, chaveados pelo índice em `routeCenters`.
    private var tiles: [Int: Tile] = [:]
    /// Entrada 28 (26º teste: "quando vai por um caminho bem diferente ele some as ruas
    /// e volta a ficar só o caminho azul") — tiles "aposentados" da rota ANTERIOR.
    /// Cenário: recálculo de rota em BACKGROUND (agora funciona — GPS destravado) chama
    /// `routeDidChange`, que antes ZERAVA o cache; como em background nada baixa
    /// (snapshotter pendura), o modo bloqueado perdia o mapa real na hora e caía pro
    /// vetorial. Agora os tiles da rota velha são mantidos aqui e continuam sendo
    /// candidatos no `bestTiles` — o usuário acabou de sair daquele corredor, então eles
    /// ainda cobrem a vizinhança. Evicção: por distância (>3.2km da posição) no
    /// `locationDidUpdate`, por superposição quando um tile novo baixa, e teto duro.
    private var retiredTiles: [Tile] = []
    /// 6 × ~2.56MB ≈ 15MB — cobre os últimos ~3.6km do corredor antigo sem arriscar o
    /// teto de memória de background (o app já segura o pipeline de vídeo inteiro).
    private static let maxRetiredTiles = 6
    private static let retiredEvictionDistance: CLLocationDistance = tileSpanMeters * 2
    /// Índice do centro mais próximo da última posição conhecida.
    private var lastNearestIndex = 0
    /// Só baixa em foreground — em background o snapshotter pendura (20º teste).
    private var isForeground = true
    private var snapshotter: MKMapSnapshotter?
    private var snapshotInFlightIndex: Int?
    /// Invalida completions/watchdogs de rotas antigas (mesmo padrão do
    /// `restartGeneration` do pipeline).
    private var generation = 0
    /// Falhas por índice — depois de `maxFailuresPerTile` o índice é pulado (evita
    /// loop quente re-tentando o mesmo tile pra sempre, ex.: modo avião).
    private var failureCounts: [Int: Int] = [:]
    private static let maxFailuresPerTile = 3
    /// Pausa antes de re-tentar a fila após uma falha (não martelar rede/serviço).
    private static let retryDelayNs: UInt64 = 2_000_000_000

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleBackground() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleForeground() }
        }
    }

    // MARK: - API (chamada pelo NavigationManager, tudo MainActor)

    /// Rota nova (ou `nil` ao encerrar navegação): replaneja os centros e zera o cache
    /// indexado — mas APOSENTA os tiles já baixados em vez de jogar fora (entrada 28,
    /// ver `retiredTiles`): num recálculo em background eles são a única cobertura de
    /// mapa real disponível até o próximo foreground.
    func routeDidChange(_ route: MKRoute?) {
        generation &+= 1
        snapshotter?.cancel()
        snapshotter = nil
        snapshotInFlightIndex = nil
        if route != nil, !tiles.isEmpty {
            // Mais recentes primeiro (eram os da janela ao redor da posição atual).
            retiredTiles = Array((retiredTiles + tiles.values).suffix(Self.maxRetiredTiles))
        }
        tiles.removeAll()
        failureCounts.removeAll()
        lastNearestIndex = 0
        guard let route else {
            routeCenters = []
            retiredTiles = []
            return
        }
        routeCenters = Self.planCenters(along: route.polyline)
        let retainedNote = retiredTiles.isEmpty ? "" : " — \(retiredTiles.count) tile(s) da rota anterior mantidos pro modo bloqueado"
        FrameLogger.shared.logEvent("MapSnapshotCache: rota nova — \(routeCenters.count) tiles planejados (\(Int(Self.tileSpanMeters))m cada, espaçados \(Int(Self.centersSpacingMeters))m)\(retainedNote)")
        prefetchNextIfNeeded()
    }

    /// Posição nova: desliza a janela e baixa o que faltar (foreground); em qualquer
    /// modo, descarta tiles aposentados que ficaram longe demais pra compor (>2× o
    /// span — o `bestTiles` corta em 0.75× de qualquer jeito).
    func locationDidUpdate(_ coordinate: CLLocationCoordinate2D) {
        if !retiredTiles.isEmpty {
            let mLat = 111_132.0
            let mLon = 111_320.0 * cos(coordinate.latitude * .pi / 180)
            retiredTiles.removeAll { tile in
                let east = (tile.center.longitude - coordinate.longitude) * mLon
                let north = (tile.center.latitude - coordinate.latitude) * mLat
                return (east * east + north * north).squareRoot() > Self.retiredEvictionDistance
            }
        }
        guard isForeground, !routeCenters.isEmpty else { return }
        lastNearestIndex = nearestCenterIndex(to: coordinate)
        evictOutsideWindowIfNeeded()
        prefetchNextIfNeeded()
    }

    /// Melhores tiles pra compor a posição dada: até 2, do mais distante pro mais
    /// próximo (ordem de desenho — o mais próximo por cima cobre a emenda).
    func bestTiles(for coordinate: CLLocationCoordinate2D) -> [Tile] {
        // Tiles da rota atual + aposentados da anterior (entrada 28) — o filtro de
        // distância escolhe naturalmente o que cobre a posição, venha de onde vier.
        let pool = Array(tiles.values) + retiredTiles
        guard !pool.isEmpty else { return [] }
        let mLat = 111_132.0
        let mLon = 111_320.0 * cos(coordinate.latitude * .pi / 180)
        let maxDistance = Self.tileSpanMeters * 0.75 // além disso o tile não cobre o viewport
        let candidates = pool
            .map { tile -> (Tile, Double) in
                let east = (tile.center.longitude - coordinate.longitude) * mLon
                let north = (tile.center.latitude - coordinate.latitude) * mLat
                return (tile, (east * east + north * north).squareRoot())
            }
            .filter { $0.1 <= maxDistance }
            .sorted { $0.1 < $1.1 }
            .prefix(2)
        return candidates.reversed().map { $0.0 }
    }

    // MARK: - Ciclo de vida

    private func handleBackground() {
        isForeground = false
        // Snapshotter em background pendura (20º teste) — cancela e deixa a janela como está.
        if snapshotInFlightIndex != nil {
            FrameLogger.shared.logEvent("MapSnapshotCache: app foi pra background — snapshot em andamento cancelado (\(tiles.count) tiles em cache pro modo bloqueado)")
        }
        snapshotter?.cancel()
        snapshotter = nil
        snapshotInFlightIndex = nil
    }

    private func handleForeground() {
        isForeground = true
        // Voltar ao foreground é um bom momento pra re-tentar tiles que tinham
        // desistido (ex.: rede voltou depois de um túnel/modo avião).
        failureCounts.removeAll()
        prefetchNextIfNeeded()
    }

    // MARK: - Prefetch

    /// Baixa UM tile por vez (o snapshotter é pesado; fila sequencial evita pressionar
    /// rede/CPU enquanto o mirror real está rodando). Ordem: janela à frente primeiro.
    private func prefetchNextIfNeeded() {
        guard isForeground, snapshotInFlightIndex == nil, !routeCenters.isEmpty else { return }
        guard let index = nextMissingIndex() else { return }
        startSnapshot(index: index)
    }

    private func desiredWindow() -> ClosedRange<Int> {
        let lower = max(0, lastNearestIndex - Self.windowBehind)
        let upper = min(routeCenters.count - 1, lastNearestIndex + Self.windowAhead)
        return lower...upper
    }

    private func nextMissingIndex() -> Int? {
        // Da posição atual pra frente (o que o motociclista vai precisar primeiro),
        // depois o de trás. Índices que já falharam demais são pulados.
        let window = desiredWindow()
        func wanted(_ index: Int) -> Bool {
            tiles[index] == nil && failureCounts[index, default: 0] < Self.maxFailuresPerTile
        }
        for index in lastNearestIndex...window.upperBound where wanted(index) {
            return index
        }
        for index in window.lowerBound..<lastNearestIndex where wanted(index) {
            return index
        }
        return nil
    }

    /// Registra falha do índice e re-tenta a fila após uma pausa (Bug 3 do review:
    /// sem isso, falha instantânea — ex.: sem rede — vira loop quente no mesmo tile).
    private func noteFailureAndRetryLater(index: Int, detail: String) {
        failureCounts[index, default: 0] += 1
        let count = failureCounts[index, default: 0]
        let suffix = count >= Self.maxFailuresPerTile ? " — desistindo deste tile" : ""
        FrameLogger.shared.logEvent("MapSnapshotCache: snapshot do tile \(index + 1)/\(routeCenters.count) falhou (\(count)ª vez) — \(detail)\(suffix)")
        let gen = generation
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.retryDelayNs)
            guard self.generation == gen else { return }
            self.prefetchNextIfNeeded()
        }
    }

    private func startSnapshot(index: Int) {
        let center = routeCenters[index]
        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(
            center: center,
            latitudinalMeters: Self.tileSpanMeters,
            longitudinalMeters: Self.tileSpanMeters
        )
        options.size = Self.tileSizePoints
        // Dark (legível de dia com viseira, mesmo tema do resto) + displayScale 1
        // (points==pixels, memória sob controle).
        options.traitCollection = UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: .dark),
            UITraitCollection(displayScale: 1),
        ])
        // `Options.preferredConfiguration` só existe no iOS 17+ (pegadinha: no MKMapView
        // é 16+ — o CI #30 quebrou nisso). No 16, o default já é o mapa standard; só
        // filtramos os POIs (API de 13+).
        if #available(iOS 17.0, *) {
            let config = MKStandardMapConfiguration(elevationStyle: .flat)
            config.pointOfInterestFilter = .excludingAll
            config.showsTraffic = false
            options.preferredConfiguration = config
        } else {
            options.pointOfInterestFilter = .excludingAll
        }

        let snap = MKMapSnapshotter(options: options)
        snapshotter = snap
        snapshotInFlightIndex = index
        let gen = generation
        let started = Date()

        snap.start(with: .main) { [weak self] snapshot, error in
            Task { @MainActor in
                // Guarda de identidade: completions de snapshotters já cancelados
                // (watchdog/background) chegam mesmo assim — sem checar `=== snap`
                // elas soltariam a fila de novo e criaria snapshotters duplicados.
                guard let self, self.generation == gen,
                      self.snapshotInFlightIndex == index, self.snapshotter === snap else { return }
                self.snapshotInFlightIndex = nil
                self.snapshotter = nil
                if let snapshot {
                    if self.store(snapshot: snapshot, index: index, center: center, started: started) {
                        self.prefetchNextIfNeeded()
                    } else {
                        self.noteFailureAndRetryLater(index: index, detail: "geometria degenerada — descartado")
                    }
                } else {
                    self.noteFailureAndRetryLater(index: index, detail: error?.localizedDescription ?? "sem detalhe")
                }
            }
        }

        // Watchdog: se nem sucesso nem erro vierem em 15s (rede ruim/limite do serviço),
        // solta a fila — sem isso um snapshot pendurado congela o prefetch inteiro
        // (mesma lição do `snapshotInFlight` da entrada (20)).
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard self.generation == gen, self.snapshotInFlightIndex == index,
                  self.snapshotter === snap else { return }
            snap.cancel()
            self.snapshotter = nil
            self.snapshotInFlightIndex = nil
            self.noteFailureAndRetryLater(index: index, detail: "sem resposta em 15s — cancelado")
        }
    }

    /// Retorna `false` se o snapshot veio com geometria degenerada (não armazenado).
    private func store(snapshot: MKMapSnapshotter.Snapshot, index: Int, center: CLLocationCoordinate2D, started: Date) -> Bool {
        // Converte a geometria do snapshot em números simples ANTES de descartar o objeto:
        // posição do centro na imagem + metros-por-point medidos com um ponto de prova
        // ~222m ao norte (0.002° de latitude).
        let centerPoint = snapshot.point(for: center)
        let probe = CLLocationCoordinate2D(latitude: center.latitude + 0.002, longitude: center.longitude)
        let probePoint = snapshot.point(for: probe)
        let probeMeters = 0.002 * 111_132.0
        let deltaY = abs(Double(centerPoint.y - probePoint.y))
        guard deltaY > 0.1 else { return false }
        let tile = Tile(
            image: snapshot.image,
            center: center,
            centerPoint: centerPoint,
            metersPerPoint: CGFloat(probeMeters / deltaY),
            sizePoints: snapshot.image.size
        )
        tiles[index] = tile
        // Tile novo cobre a área — aposentados sobrepostos (centro a <0.5× span) já
        // eram: libera a memória deles (entrada 28).
        if !retiredTiles.isEmpty {
            let mLat = 111_132.0
            let mLon = 111_320.0 * cos(center.latitude * .pi / 180)
            let overlapDistance = Self.tileSpanMeters * 0.5
            retiredTiles.removeAll { retired in
                let east = (retired.center.longitude - center.longitude) * mLon
                let north = (retired.center.latitude - center.latitude) * mLat
                return (east * east + north * north).squareRoot() < overlapDistance
            }
        }
        evictOutsideWindowIfNeeded()
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        FrameLogger.shared.logEvent("MapSnapshotCache: tile \(index + 1)/\(routeCenters.count) pronto em \(ms)ms (\(tiles.count) em cache)")
        return true
    }

    private func evictOutsideWindowIfNeeded() {
        guard tiles.count > Self.maxTiles else { return }
        let window = desiredWindow()
        // Remove primeiro os fora da janela, mais distantes do índice atual.
        let removable = tiles.keys
            .filter { !window.contains($0) }
            .sorted { abs($0 - lastNearestIndex) > abs($1 - lastNearestIndex) }
        var count = tiles.count
        for key in removable {
            guard count > Self.maxTiles else { break }
            tiles.removeValue(forKey: key)
            count -= 1
        }
    }

    // MARK: - Geometria

    private func nearestCenterIndex(to coordinate: CLLocationCoordinate2D) -> Int {
        let mLat = 111_132.0
        let mLon = 111_320.0 * cos(coordinate.latitude * .pi / 180)
        var best = 0
        var bestD2 = Double.greatestFiniteMagnitude
        for (index, c) in routeCenters.enumerated() {
            let dx = (c.longitude - coordinate.longitude) * mLon
            let dy = (c.latitude - coordinate.latitude) * mLat
            let d2 = dx * dx + dy * dy
            if d2 < bestD2 {
                bestD2 = d2
                best = index
            }
        }
        return best
    }

    /// Caminha a polyline acumulando distância e solta um centro a cada
    /// `centersSpacingMeters` (mais o primeiro e o último ponto).
    private static func planCenters(along polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        let count = polyline.pointCount
        guard count > 0 else { return [] }
        var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: count)
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))

        var centers: [CLLocationCoordinate2D] = [coords[0]]
        var accumulated: CLLocationDistance = 0
        for i in 1..<count {
            let a = coords[i - 1]
            let b = coords[i]
            accumulated += CLLocation(latitude: a.latitude, longitude: a.longitude)
                .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
            if accumulated >= centersSpacingMeters {
                centers.append(b)
                accumulated = 0
            }
        }
        // Garante cobertura do destino (o último trecho pode não ter fechado o
        // espaçamento) — mas sem duplicar um centro praticamente igual ao anterior.
        if let last = coords.last {
            let prev = centers[centers.count - 1]
            let d = CLLocation(latitude: prev.latitude, longitude: prev.longitude)
                .distance(from: CLLocation(latitude: last.latitude, longitude: last.longitude))
            if d > 150 {
                centers.append(last)
            }
        }
        return centers
    }
}

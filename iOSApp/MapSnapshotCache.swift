import Foundation
import MapKit
import UIKit

/// Entrada (29) — mapa OSM ("Tente implementar o mapa inteiro com OSM para a gente ver
/// se dá certo"). Substitui o `MKMapSnapshotter` (entrada 25) por composição CPU de
/// tiles raster OpenStreetMap (oficial, tema claro), o que muda TRÊS limitações de uma vez:
///
/// 1. **Funciona em BACKGROUND**: o snapshotter renderiza via GPU/Metal e pendurava com
///    o app em background (20º teste). Baixar PNG por URLSession + compor com
///    UIGraphicsImageRenderer é CPU puro — o mesmo caminho raster já validado em campo.
///    O gate de foreground do prefetch FOI REMOVIDO: com o background mode `location`
///    ativo o app segue vivo e baixando tiles novos depois de um recálculo bloqueado.
/// 2. **Cache OFFLINE em disco** (pedido do 26º teste): cada tile OSM 256px vai pra
///    `Caches/osm_tiles/` e é reusado pra sempre (poda por tamanho no init). Trajetos
///    repetidos ficam 100% offline na parte do MAPA. (O recálculo de ROTA continua
///    online — MKDirections; roteamento offline é um projeto futuro.)
/// 3. O interim dos `retiredTiles` (entrada 28) continua valendo pra quando a rede cair
///    no meio do recálculo.
///
/// O produto final é o MESMO `Tile` de antes (bitmap 800×800 norte-pra-cima, 1600m,
/// 2 m/px por construção) — o `MapFrameSource` não precisou mudar NADA na composição.
///
/// Fonte dos tiles (entrada 31): tile OFICIAL OSM, tema claro — o CARTO dark_all passou
/// a exigir API key ("API key required" estampado nos tiles). Atribuição
/// "© OpenStreetMap" desenhada nos dois modos.
@MainActor
final class MapSnapshotCache {
    static let shared = MapSnapshotCache()

    /// Um bitmap norte-pra-cima + os números pra CPU compor: posição do centro
    /// geográfico DENTRO da imagem (points) e a escala metros-por-point.
    struct Tile {
        let image: UIImage
        let center: CLLocationCoordinate2D
        let centerPoint: CGPoint
        let metersPerPoint: CGFloat
        let sizePoints: CGSize
    }

    /// Lado do tile em metros. 1600m com viewport de ~500m dá margem pra rotação
    /// course-up sem mostrar borda (o `MapFrameSource` compõe até 2 pra cobrir emendas).
    private static let tileSpanMeters: CLLocationDistance = 1600
    /// 800px pra 1600m = exatamente 2 m/px (por construção da composição Mercator).
    private static let tileSizePoints = CGSize(width: 800, height: 800)
    /// Espaçamento dos centros ao longo da rota — sobreposição grande de propósito.
    private static let centersSpacingMeters: CLLocationDistance = 600
    private static let windowBehind = 1
    private static let windowAhead = 7
    private static let maxTiles = 12

    // MARK: OSM

    /// z16 ≈ 2.2 m/px em latitudes do Brasil — casa com os 2 m/px do nosso bitmap com
    /// upscale desprezível, e cada Tile de 1600m consome só ~9–16 tiles OSM de 256px.
    private static let osmZoom = 16
    /// Compartilhado com o `PanelView` (MKTileOverlay usa o mesmo template).
    /// Entrada 31: trocado do CARTO dark_all pro tile OFICIAL OSM — o CARTO passou a
    /// exigir API key e serve os tiles com a marca d'água "API key required" no meio do
    /// mapa. Tema claro (aceito na decisão); atribuição vira só "© OpenStreetMap".
    static let tileURLTemplate = "https://tile.openstreetmap.org/{z}/{x}/{y}.png"
    /// Teto do cache em disco (~30KB/tile ⇒ ~5000 tiles ≈ uma cidade inteira).
    private static let maxDiskCacheBytes: Int64 = 150 * 1024 * 1024

    private static let diskCacheURL: URL = {
        // "_v2" (entrada 31): as chaves z/x/y são as mesmas do CARTO — sem trocar a
        // pasta, os tiles ESCUROS antigos seriam reusados no meio do mapa claro novo.
        // A pasta velha ("osm_tiles") é apagada no init.
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("osm_tiles_v2", isDirectory: true)
    }()

    /// UA identificando o app (política de uso dos serviços de tile) + timeout curto
    /// (o watchdog manual do snapshotter foi substituído por isto).
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.httpAdditionalHeaders = ["User-Agent": "MotoBridge/1.0 (github.com/julioc-barros/MotoBridge)"]
        config.urlCache = nil // cache próprio em disco, sem duplicar
        return URLSession(configuration: config)
    }()

    private enum OSMError: LocalizedError {
        case badURL
        case badResponse
        var errorDescription: String? {
            switch self {
            case .badURL: return "URL de tile inválida"
            case .badResponse: return "resposta inválida do servidor de tiles"
            }
        }
    }

    // MARK: Estado

    private var routeCenters: [CLLocationCoordinate2D] = []
    private var tiles: [Int: Tile] = [:]
    /// Entrada 28 — tiles "aposentados" da rota ANTERIOR: num recálculo, continuam
    /// candidatos no `bestTiles` até os novos baixarem (agora baixam até em background,
    /// mas SEM REDE eles seguem sendo a única cobertura real).
    private var retiredTiles: [Tile] = []
    private static let maxRetiredTiles = 6
    private static let retiredEvictionDistance: CLLocationDistance = tileSpanMeters * 2
    private var lastNearestIndex = 0
    private var buildInFlightIndex: Int?
    /// Entrada 31: true enquanto um recálculo de rota (MKDirections) está em voo — o
    /// `NavigationManager` pausa o prefetch pra não disputar a rede/hotspot com o
    /// recálculo E o vídeo do mirror ao mesmo tempo (bursts de recálculo coincidiram
    /// com quedas de mirror/BLE nos logs 12–15/09). O build já em voo termina; só o
    /// PRÓXIMO é segurado. Despausar retoma de onde parou.
    private var prefetchPaused = false
    /// Invalida builds/retries de rotas antigas.
    private var generation = 0
    private var failureCounts: [Int: Int] = [:]
    private static let maxFailuresPerTile = 3
    private static let retryDelayNs: UInt64 = 2_000_000_000

    private init() {
        try? FileManager.default.createDirectory(at: Self.diskCacheURL, withIntermediateDirectories: true)
        // Entrada 31: remove o cache antigo de tiles ESCUROS do CARTO (até 150MB mortos).
        let legacyDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("osm_tiles", isDirectory: true)
        if FileManager.default.fileExists(atPath: legacyDir.path) {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: legacyDir)
            }
        }
        // Voltar ao foreground re-tenta tiles que desistiram (rede pode ter voltado).
        // O observer de background foi REMOVIDO: nada mais precisa ser cancelado —
        // download+composição são CPU/rede puros e continuam em background.
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleForeground() }
        }
        Self.pruneDiskCache()
    }

    // MARK: - API (chamada pelo NavigationManager, tudo MainActor)

    /// Rota nova (ou `nil` ao encerrar): replaneja centros, zera o cache indexado mas
    /// APOSENTA os tiles já prontos (entrada 28).
    func routeDidChange(_ route: MKRoute?) {
        generation &+= 1
        buildInFlightIndex = nil
        if route != nil, !tiles.isEmpty {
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
        let retainedNote = retiredTiles.isEmpty ? "" : " — \(retiredTiles.count) tile(s) da rota anterior mantidos"
        FrameLogger.shared.logEvent("MapSnapshotCache: rota nova — \(routeCenters.count) tiles OSM planejados (\(Int(Self.tileSpanMeters))m cada, espaçados \(Int(Self.centersSpacingMeters))m)\(retainedNote)")
        prefetchNextIfNeeded()
    }

    /// Posição nova: desliza a janela e baixa o que faltar (foreground OU background);
    /// descarta aposentados longe demais pra compor.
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
        guard !routeCenters.isEmpty else { return }
        lastNearestIndex = nearestCenterIndex(to: coordinate)
        evictOutsideWindowIfNeeded()
        prefetchNextIfNeeded()
    }

    /// Entrada 31 — ver comentário de `prefetchPaused`. Idempotente.
    func setPrefetchPaused(_ paused: Bool) {
        guard prefetchPaused != paused else { return }
        prefetchPaused = paused
        FrameLogger.shared.logEvent("MapSnapshotCache: prefetch de tiles \(paused ? "PAUSADO (recálculo de rota em voo)" : "retomado")")
        if !paused { prefetchNextIfNeeded() }
    }

    /// Melhores tiles pra compor a posição dada: até 2, do mais distante pro mais
    /// próximo (ordem de desenho — o mais próximo por cima cobre a emenda).
    func bestTiles(for coordinate: CLLocationCoordinate2D) -> [Tile] {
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

    private func handleForeground() {
        failureCounts.removeAll()
        prefetchNextIfNeeded()
    }

    // MARK: - Prefetch

    /// UM Tile (800×800) por vez — dentro dele os ~9–16 tiles OSM baixam em paralelo,
    /// mas Tiles são sequenciais pra não pressionar rede/CPU com o mirror rodando.
    private func prefetchNextIfNeeded() {
        guard !prefetchPaused, buildInFlightIndex == nil, !routeCenters.isEmpty else { return }
        guard let index = nextMissingIndex() else { return }
        startTileBuild(index: index)
    }

    private func desiredWindow() -> ClosedRange<Int> {
        let lower = max(0, lastNearestIndex - Self.windowBehind)
        let upper = min(routeCenters.count - 1, lastNearestIndex + Self.windowAhead)
        return lower...upper
    }

    private func nextMissingIndex() -> Int? {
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

    private func noteFailureAndRetryLater(index: Int, detail: String) {
        failureCounts[index, default: 0] += 1
        let count = failureCounts[index, default: 0]
        let suffix = count >= Self.maxFailuresPerTile ? " — desistindo deste tile" : ""
        FrameLogger.shared.logEvent("MapSnapshotCache: tile OSM \(index + 1)/\(routeCenters.count) falhou (\(count)ª vez) — \(detail)\(suffix)")
        let gen = generation
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.retryDelayNs)
            guard self.generation == gen else { return }
            self.prefetchNextIfNeeded()
        }
    }

    private func startTileBuild(index: Int) {
        let center = routeCenters[index]
        buildInFlightIndex = index
        let gen = generation
        let started = Date()
        Task { @MainActor in
            do {
                let tile = try await Self.buildTile(center: center, session: self.session)
                guard self.generation == gen, self.buildInFlightIndex == index else { return }
                self.buildInFlightIndex = nil
                self.storeTile(tile, index: index, started: started)
                self.prefetchNextIfNeeded()
            } catch {
                guard self.generation == gen, self.buildInFlightIndex == index else { return }
                self.buildInFlightIndex = nil
                self.noteFailureAndRetryLater(index: index, detail: error.localizedDescription)
            }
        }
    }

    private func storeTile(_ tile: Tile, index: Int, started: Date) {
        tiles[index] = tile
        // Tile novo cobre a área — aposentados sobrepostos liberam memória (entrada 28).
        if !retiredTiles.isEmpty {
            let mLat = 111_132.0
            let mLon = 111_320.0 * cos(tile.center.latitude * .pi / 180)
            let overlapDistance = Self.tileSpanMeters * 0.5
            retiredTiles.removeAll { retired in
                let east = (retired.center.longitude - tile.center.longitude) * mLon
                let north = (retired.center.latitude - tile.center.latitude) * mLat
                return (east * east + north * north).squareRoot() < overlapDistance
            }
        }
        evictOutsideWindowIfNeeded()
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        FrameLogger.shared.logEvent("MapSnapshotCache: tile OSM \(index + 1)/\(routeCenters.count) pronto em \(ms)ms (\(tiles.count) em cache)")
    }

    private func evictOutsideWindowIfNeeded() {
        guard tiles.count > Self.maxTiles else { return }
        let window = desiredWindow()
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

    // MARK: - Composição OSM (Web Mercator)

    /// Monta o bitmap 800×800 (1600m, norte-pra-cima) centrado em `center` a partir dos
    /// tiles raster OSM de 256px do zoom `osmZoom` — disco primeiro, rede se faltar.
    /// `nonisolated` (revisão da entrada 29): rede/disco/decodificação/composição rodam
    /// FORA da MainActor — os downloads paralelos não serializam I/O na main thread
    /// (UIGraphicsImageRenderer é thread-safe; só o resultado volta pra MainActor).
    private nonisolated static func buildTile(center: CLLocationCoordinate2D, session: URLSession) async throws -> Tile {
        let z = osmZoom
        let worldTiles = 1 << z
        let n = Double(worldTiles) * 256.0
        let clampedLat = min(85.05112878, max(-85.05112878, center.latitude))
        let latRad = clampedLat * .pi / 180
        // Centro em "pixels-mundo" do Mercator (y cresce pro sul, como imagem).
        let cx = (center.longitude + 180) / 360 * n
        let cy = (1 - asinh(tan(latRad)) / .pi) / 2 * n
        // Metros de CHÃO por pixel-mundo nesta latitude (o cos(lat) desfaz a distorção
        // do Mercator) — daí o bitmap sai com exatamente 1600m de largura real.
        let res = 40_075_016.686 * cos(latRad) / n
        let halfPx = (tileSpanMeters / 2) / res
        let minX = Int(floor((cx - halfPx) / 256))
        let maxX = Int(floor((cx + halfPx) / 256))
        let minY = max(0, Int(floor((cy - halfPx) / 256)))
        let maxY = min(worldTiles - 1, Int(floor((cy + halfPx) / 256)))

        // Baixa (ou lê do disco) todos os tiles OSM necessários, em paralelo.
        var images: [String: UIImage] = [:]
        try await withThrowingTaskGroup(of: (String, UIImage).self) { group in
            for tx in minX...maxX {
                for ty in minY...maxY {
                    let wrappedX = ((tx % worldTiles) + worldTiles) % worldTiles
                    group.addTask {
                        let image = try await fetchOSMTile(z: z, x: wrappedX, y: ty, session: session)
                        return ("\(tx)_\(ty)", image)
                    }
                }
            }
            for try await (key, image) in group {
                images[key] = image
            }
        }

        let s = (tileSizePoints.width / 2) / halfPx // pixels de imagem por pixel-mundo
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: tileSizePoints, format: format)
        let composed = renderer.image { ctx in
            // Fundo claro (entrada 31): combina com o tema claro do tile oficial OSM —
            // um buraco sem tile aparece como "papel" claro, não um quadrado preto.
            UIColor(white: 0.93, alpha: 1).setFill()
            ctx.cgContext.fill(CGRect(origin: .zero, size: tileSizePoints))
            for (key, image) in images {
                let parts = key.split(separator: "_")
                guard parts.count == 2, let tx = Int(parts[0]), let ty = Int(parts[1]) else { continue }
                // +0.5px de sobreposição mata a linha fina entre tiles vizinhos.
                image.draw(in: CGRect(
                    x: (Double(tx) * 256 - (cx - halfPx)) * s,
                    y: (Double(ty) * 256 - (cy - halfPx)) * s,
                    width: 256 * s + 0.5,
                    height: 256 * s + 0.5
                ))
            }
        }
        return Tile(
            image: composed,
            center: center,
            centerPoint: CGPoint(x: tileSizePoints.width / 2, y: tileSizePoints.height / 2),
            metersPerPoint: CGFloat(tileSpanMeters) / tileSizePoints.width,
            sizePoints: tileSizePoints
        )
    }

    private nonisolated static func fetchOSMTile(z: Int, x: Int, y: Int, session: URLSession) async throws -> UIImage {
        let fileURL = diskCacheURL.appendingPathComponent("\(z)_\(x)_\(y).png")
        if let data = try? Data(contentsOf: fileURL), let image = UIImage(data: data) {
            return image
        }
        let urlString = tileURLTemplate
            .replacingOccurrences(of: "{z}", with: String(z))
            .replacingOccurrences(of: "{x}", with: String(x))
            .replacingOccurrences(of: "{y}", with: String(y))
        guard let url = URL(string: urlString) else { throw OSMError.badURL }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let image = UIImage(data: data) else { throw OSMError.badResponse }
        try? data.write(to: fileURL, options: .atomic)
        return image
    }

    /// Poda o cache em disco pelo teto (`maxDiskCacheBytes`), mais antigos primeiro —
    /// fora da MainActor (I/O de listagem pode ser lento com milhares de arquivos).
    private static func pruneDiskCache() {
        let dir = diskCacheURL
        let limit = maxDiskCacheBytes
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
            ) else { return }
            var entries: [(url: URL, date: Date, size: Int64)] = []
            var total: Int64 = 0
            for file in files {
                let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let size = Int64(values?.fileSize ?? 0)
                total += size
                entries.append((file, values?.contentModificationDate ?? .distantPast, size))
            }
            guard total > limit else { return }
            for entry in entries.sorted(by: { $0.date < $1.date }) {
                guard total > limit else { break }
                try? fm.removeItem(at: entry.url)
                total -= entry.size
            }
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

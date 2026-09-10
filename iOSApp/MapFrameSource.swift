import Foundation
import MapKit
import CoreLocation
import UIKit
import MotoBridgeProtocol

/// Fonte de frames SINTÉTICOS (snapshots de mapa, não a tela real) pro `MirrorVideoPipeline`
/// quando o app vai pra background com navegação ativa — ver ESTADO_DO_PROJETO.md changelog
/// "(15)".
///
/// LIMITAÇÃO CRÍTICA — leia antes de assumir que isso "resolve navegação com celular
/// bloqueado" por completo: `RPScreenRecorder` (captura in-app, SEM Broadcast Upload
/// Extension — ver comentário no topo de `MirrorVideoPipeline.swift`, decisão arquitetural já
/// tomada e não reconsiderada aqui) só funciona com o app em FOREGROUND. Este arquivo NÃO
/// contorna isso pra abrir a ponte de mirror do ZERO com o celular já bloqueado — comandos BLE
/// isolados (cmd 20/COMMAND_NAVIGATE, cmd 5/COMMAND_GUIDE) nunca foram confirmados a tirar o
/// painel da tela de QR sozinhos (ver ESTADO_DO_PROJETO.md seção 7.9, "Resumo pra próxima
/// sessão de teste"). O que isso FAZ: se o mirror JÁ estava ativo (painel já recebendo vídeo
/// real, keyframe do ReplayKit já entregue) e o usuário bloqueia o celular DEPOIS disso,
/// `MirrorVideoPipeline` troca a fonte de frames de ReplayKit (que para de entregar frames em
/// background) por snapshots de `MKMapSnapshotter` (funciona headless, sem precisar de tela
/// renderizada) + overlay de texto com a manobra atual — mantendo o painel com ALGUMA
/// informação útil em vez de congelar. Assim que o celular desbloqueia,
/// `MirrorVideoPipeline.handleForeground()` (já existente) troca de volta pro ReplayKit real.
/// NÃO VALIDADO em teste de campo ainda — ver ESTADO_DO_PROJETO.md.
@MainActor
final class MapFrameSource {
    static let shared = MapFrameSource()

    /// Intervalo entre snapshots — `MKMapSnapshotter` não é rápido (tipicamente
    /// 200-800ms por snapshot num iPhone) e não faz sentido gerar mais rápido do que o
    /// painel consegue mostrar algo útil; 1 frame/s é uma escolha pragmática pro fallback
    /// (bem mais devagar que os ~20fps do ReplayKit, mas o conteúdo — mapa + texto — muda
    /// devagar também).
    private static let snapshotInterval: TimeInterval = 1.0

    /// Queue dedicada — mesma lógica de "não competir com a main thread" já aplicada em
    /// `MirrorStreamListener`/`BLEManager` (ver comentários lá, hipótese do Bug B).
    private let queue = DispatchQueue(label: "com.motobridge.mirror.mapsnapshot", qos: .utility)

    private weak var navigation: NavigationManager?
    private var timer: DispatchSourceTimer?
    private var isRunning = false
    private var snapshotInFlight = false

    private init() {}

    /// Injeta a referência ao `NavigationManager` — chamado uma vez em
    /// `MotoBridgeApp.init()` (mesmo padrão que `TelemetryStore`/`NavigationManager`
    /// recebem `bleManager` injetado). `weak` porque quem é dono do ciclo de vida é o
    /// `@StateObject` em `MotoBridgeApp`, não este singleton.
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
        FrameLogger.shared.logEvent("MapFrameSource: iniciando snapshots sintéticos de mapa (fallback pra celular bloqueado)")
        scheduleNext()
    }

    /// Idempotente. Chamado por `NavigationManager.handleWillEnterForeground()` (e
    /// indiretamente sempre que `MirrorVideoPipeline.stop()` roda, via
    /// `exitSyntheticMode()` — mas por segurança quem inicia o timer é só quem para ele).
    func stop() {
        guard isRunning else { return }
        isRunning = false
        timer?.cancel()
        timer = nil
        FrameLogger.shared.logEvent("MapFrameSource: parado")
    }

    private func scheduleNext() {
        guard isRunning else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + Self.snapshotInterval)
        t.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.captureAndScheduleNext()
            }
        }
        timer = t
        t.resume()
    }

    private func captureAndScheduleNext() {
        guard isRunning else { return }
        takeSnapshot()
        scheduleNext()
    }

    private func takeSnapshot() {
        guard !snapshotInFlight, isRunning,
              let navigation, navigation.state == .navigating,
              let coordinate = navigation.currentCoordinate else {
            return
        }
        snapshotInFlight = true

        let width = MirrorVideoPipeline.shared.currentTargetWidth
        let height = MirrorVideoPipeline.shared.currentTargetHeight
        guard width > 0, height > 0 else {
            snapshotInFlight = false
            return
        }
        let size = CGSize(width: CGFloat(width), height: CGFloat(height))

        let options = MKMapSnapshotter.Options()
        options.size = size
        options.scale = 1
        options.showsBuildings = false
        options.pointOfInterestFilter = .excludingAll
        // Câmera "de cabeça pra cima" (heading = rumo atual) quando disponível — mais
        // parecido com um app de navegação de verdade; sem rumo confiável, cai pro norte
        // fixo (heading=0), que ainda funciona, só menos natural.
        let heading = navigation.currentHeading ?? 0
        options.camera = MKMapCamera(lookingAtCenter: coordinate, fromDistance: 400, pitch: 0, heading: heading)

        // Snapshot da manobra atual JÁ mandada pro painel via BLE (cmd 20) — reaproveita
        // os mesmos dados, não inventa nada novo, só apresenta visualmente o que a
        // navegação já está enviando por baixo.
        let info = navigation.lastSentInfo

        let snapshotter = MKMapSnapshotter(options: options)
        snapshotter.start(with: queue) { [weak self] snapshot, error in
            Task { @MainActor in
                guard let self else { return }
                self.snapshotInFlight = false
                guard self.isRunning else { return }
                guard let snapshot, error == nil else {
                    if let error {
                        FrameLogger.shared.logEvent("MapFrameSource: snapshot falhou — \(error.localizedDescription)")
                    }
                    return
                }
                let composed = Self.composeFrame(snapshot: snapshot, size: size, info: info)
                MirrorVideoPipeline.shared.feedSyntheticFrame(composed)
            }
        }
    }

    /// Desenha um marcador da posição atual (sempre no centro — a câmera do snapshot já
    /// está centrada em `navigation.currentCoordinate`) + uma faixa inferior com a
    /// manobra atual (nome da via + distância + velocidade), reaproveitando o mesmo
    /// `ECPNavigation.NaviInfo` que já mandamos pro painel via BLE.
    private static func composeFrame(snapshot: MKMapSnapshotter.Snapshot, size: CGSize, info: ECPNavigation.NaviInfo?) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            snapshot.image.draw(at: .zero)

            let dotRadius: CGFloat = 8
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let dotRect = CGRect(x: center.x - dotRadius, y: center.y - dotRadius, width: dotRadius * 2, height: dotRadius * 2)
            let dotPath = UIBezierPath(ovalIn: dotRect)
            UIColor.systemBlue.setFill()
            dotPath.fill()
            ctx.cgContext.setStrokeColor(UIColor.white.cgColor)
            ctx.cgContext.setLineWidth(2)
            dotPath.stroke()

            // Selo pequeno deixando claro que é o fallback de mapa (não o mirror real da
            // tela) — evita o usuário confundir uma troca repentina de UI no painel com
            // uma trava/bug.
            let badgeAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: UIColor.yellow,
                .backgroundColor: UIColor.black.withAlphaComponent(0.6),
            ]
            (" modo mapa (celular bloqueado) " as NSString).draw(at: CGPoint(x: 8, y: 8), withAttributes: badgeAttrs)

            guard let info else { return }
            let bandHeight: CGFloat = 56
            let bandRect = CGRect(x: 0, y: size.height - bandHeight, width: size.width, height: bandHeight)
            UIColor.black.withAlphaComponent(0.65).setFill()
            ctx.fill(bandRect)

            let title = info.roadName.isEmpty ? "Navegando..." : info.roadName
            let subtitle = "\(info.crossDestDis) m — \(info.speedKmh) km/h"
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: 20),
                .foregroundColor: UIColor.white,
            ]
            let subtitleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 16),
                .foregroundColor: UIColor.white.withAlphaComponent(0.85),
            ]
            let margin: CGFloat = 12
            (title as NSString).draw(at: CGPoint(x: margin, y: size.height - bandHeight + 6), withAttributes: titleAttrs)
            (subtitle as NSString).draw(at: CGPoint(x: margin, y: size.height - bandHeight + 30), withAttributes: subtitleAttrs)
        }
    }
}

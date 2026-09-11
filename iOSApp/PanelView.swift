import SwiftUI
import MapKit
import MotoBridgeProtocol

/// Fase 1 do PLANO_FEATURES_POS_ESTABILIDADE.md — a "tela do painel".
///
/// PREMISSA ESTRATÉGICA (ver o plano): os testes de campo provaram que o painel ignora os
/// comandos ECP de conteúdo (cmd 20 etc.) e só consome o mirror H264 da tela do app. Logo,
/// a tela do painel É a tela do app: esta view é desenhada PRO PAINEL (1024×480 negociado,
/// paisagem), não pra mão — o ReplayKit captura ela e o painel a exibe.
///
/// POR QUE FORÇAR PAISAGEM (a reclamação "torto e apertado" do 19º teste): o
/// `MirrorVideoPipeline` faz stretch simples do buffer capturado pra 1024×480 sem correção
/// de aspecto (decisão documentada lá). Com o app em retrato, um buffer ~9:19.5 é esticado
/// pra 2.13:1 — tudo fica achatado e "torto". Com o iPhone em paisagem, o buffer (~19.5:9 ≈
/// 2.17:1) praticamente casa com os 2.13:1 do painel — distorção residual imperceptível.
/// A rotação é forçada via `AppDelegate.orientationMask` + `requestGeometryUpdate` (iOS 16+)
/// no onAppear/onDisappear — ver `MotoBridgeApp.swift`.
///
/// Um toque em qualquer lugar sai do modo painel (sem encerrar a navegação) — requisito do
/// plano: "um toque discreto sai do modo".
struct PanelView: View {
    @EnvironmentObject private var navigation: NavigationManager
    /// Chamado no toque de saída — o dono do estado de apresentação é o ContentView.
    let onExit: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 230)
                .background(Color.black)

            PanelMapView(
                route: navigation.route,
                location: navigation.lastLocation
            )
            .ignoresSafeArea()
        }
        .background(Color.black)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .contentShape(Rectangle())
        .onTapGesture { onExit() }
        .onAppear { PanelOrientation.enterLandscape() }
        .onDisappear { PanelOrientation.exitToPortrait() }
    }

    /// Barra lateral fixa: manobra, distância até ela, instrução, e embaixo ETA/restante/
    /// velocidade — fontes grandes, alto contraste, tema escuro (legível com sol e viseira).
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let info = navigation.lastSentInfo {
                Image(systemName: Self.maneuverSymbol(crossCode: info.crossCode))
                    .font(.system(size: 64, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 12)

                Text(Self.formatDistance(info.crossDestDis))
                    .font(.system(size: 44, weight: .heavy, design: .rounded))
                    .foregroundStyle(.green)
                    .frame(maxWidth: .infinity, alignment: .center)

                Text(info.roadName.isEmpty ? (navigation.destinationName ?? "Navegando…") : info.roadName)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(3)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Spacer()

                bottomStats(info: info)
            } else {
                Spacer()
                ProgressView("Aguardando GPS…")
                    .tint(.white)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .center)
                Spacer()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func bottomStats(info: ECPNavigation.NaviInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                statBlock(value: Self.formatDistance(info.remainDis), label: "restante")
                Spacer()
                statBlock(value: Self.formatETA(seconds: info.remainTimeSeconds), label: "chegada")
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(info.speedKmh)")
                    .font(.system(size: 40, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                Text("km/h")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.gray)
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(.bottom, 8)
    }

    private func statBlock(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.gray)
        }
    }

    /// Ícone SF Symbol pro `crossCode` — MESMO palpite heurístico do
    /// `NavigationManager.CrossCode` (o mapeamento instruction→código nunca foi validado;
    /// aqui pelo menos o desenho é NOSSO, então o que a heurística escolher é o que aparece —
    /// diferente do cmd 20, onde nem sabíamos o que o painel desenharia).
    private static func maneuverSymbol(crossCode: Int) -> String {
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

    private static func formatETA(seconds: Int) -> String {
        let minutes = max(0, seconds) / 60
        if minutes >= 60 {
            return "\(minutes / 60)h\(String(format: "%02d", minutes % 60))"
        }
        return "\(minutes) min"
    }
}

// MARK: - Rotação forçada (paisagem no modo painel)

/// Helpers de orientação — dependem do `AppDelegate.orientationMask` (ver
/// `MotoBridgeApp.swift`) pro iOS aceitar a mudança, e do `requestGeometryUpdate` (iOS 16+)
/// pra aplicá-la imediatamente sem esperar o usuário girar o aparelho.
///
/// HISTÓRICO (21º teste — "a maioria das vezes ele envia de forma vertical"): a versão
/// anterior chamava `requestGeometryUpdate` ANTES de `setNeedsUpdateOfSupportedInterfaceOrientations`,
/// então o sistema avaliava o pedido com o conjunto de orientações ANTIGO ainda em vigor e
/// recusava — o log de campo capturou exatamente isso: "Requested: landscapeRight;
/// Supported: portrait". E só cutucava o rootViewController: o PanelView vive num
/// fullScreenCover, cujo VC apresentado também precisa do `setNeedsUpdate...`. Ordem
/// corrigida (mask → setNeedsUpdate na cadeia inteira → requestGeometryUpdate) + uma
/// re-tentativa 400ms depois caso o sistema ainda recuse na primeira (transição do
/// fullScreenCover em andamento).
@MainActor
enum PanelOrientation {
    static func enterLandscape() {
        AppDelegate.orientationMask = .landscapeRight
        apply(.landscapeRight, retryOnFailure: true)
    }

    static func exitToPortrait() {
        AppDelegate.orientationMask = .portrait
        apply(.portrait, retryOnFailure: true)
    }

    private static func apply(_ mask: UIInterfaceOrientationMask, retryOnFailure: Bool) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first else { return }

        // 1º: avisar TODA a cadeia de VCs (root + apresentados — o fullScreenCover do modo
        // painel é um presentedViewController) que o conjunto suportado mudou. Precisa vir
        // ANTES do requestGeometryUpdate, senão o pedido é avaliado contra o conjunto velho.
        var vc = scene.keyWindow?.rootViewController
        while let current = vc {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            vc = current.presentedViewController
        }

        // 2º: pedir a rotação imediata.
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            FrameLogger.shared.logEvent("PanelView: requestGeometryUpdate falhou — \(error.localizedDescription)")
            guard retryOnFailure else { return }
            // Falha típica: onAppear dispara no meio da transição do fullScreenCover e o
            // sistema ainda não reavaliou o conjunto suportado. Re-tenta uma vez, sem novo
            // retry (evita loop se a orientação for recusada por outro motivo).
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 400_000_000)
                // Só re-tenta se a máscara pedida ainda é a vigente (o usuário pode já
                // ter saído do modo painel nesse meio tempo).
                guard AppDelegate.orientationMask == mask else { return }
                FrameLogger.shared.logEvent("PanelView: re-tentando requestGeometryUpdate (\(mask == .portrait ? "portrait" : "landscape"))")
                apply(mask, retryOnFailure: false)
            }
        }
    }
}

// MARK: - Mapa (MKMapView via UIViewRepresentable)

/// `MKMapView` direto em vez do `Map` do SwiftUI: o controle de câmera programático
/// (seguir posição + rumo) do `Map` só ficou utilizável no iOS 17 (`MapCameraPosition`),
/// e o deployment target é 16.0. Interação de toque desligada — a view é um mostrador
/// (o painel nem tem toque de volta: `supportScreenTouch:false`), e o toque precisa
/// "vazar" pro gesto de saída do modo painel.
private struct PanelMapView: UIViewRepresentable {
    let route: MKRoute?
    let location: CLLocation?

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.overrideUserInterfaceStyle = .dark
        map.isUserInteractionEnabled = false
        map.showsUserLocation = true
        map.pointOfInterestFilter = .excludingAll
        map.showsBuildings = false
        map.isPitchEnabled = false
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        // Rota (re)desenhada só quando muda de fato — comparar por identidade basta
        // (o NavigationManager troca o objeto MKRoute inteiro a cada rota nova).
        if context.coordinator.renderedRoute !== route {
            map.removeOverlays(map.overlays)
            if let route {
                map.addOverlay(route.polyline, level: .aboveRoads)
            }
            context.coordinator.renderedRoute = route
        }

        if let location {
            // "De cabeça pra cima": rumo atual quando o GPS tem confiança (course >= 0);
            // senão mantém o último rumo aplicado em vez de pular pro norte (evita a
            // câmera "chacoalhar" a cada parada em sinal, quando o course fica -1).
            if location.course >= 0 {
                context.coordinator.lastHeading = location.course
            }
            let camera = MKMapCamera(
                lookingAtCenter: location.coordinate,
                fromDistance: 600,
                pitch: 0,
                heading: context.coordinator.lastHeading
            )
            map.setCamera(camera, animated: true)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var renderedRoute: MKRoute?
        var lastHeading: CLLocationDirection = 0

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polyline = overlay as? MKPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = MKPolylineRenderer(polyline: polyline)
            renderer.strokeColor = .systemBlue
            renderer.lineWidth = 10
            renderer.lineCap = .round
            return renderer
        }
    }
}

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
/// PRÉ-DISTORÇÃO (entrada 23 — substitui a rotação forçada, que FALHOU em campo): nos
/// testes 21 e 22 o `requestGeometryUpdate` foi recusado SEMPRE ("Requested: landscapeRight;
/// Supported: portrait"), mesmo com a ordem corrigida (mask → setNeedsUpdate na cadeia toda
/// → request) e retry de 400ms — o container do fullScreenCover avalia o pedido contra o
/// conjunto antigo e não há como forçar no nosso stack. Solução que NÃO depende de rotação:
/// o `MirrorVideoPipeline` faz stretch simples (por eixo, sem preservar aspecto) do buffer
/// capturado pra 1024×480. Então renderizamos o layout do painel num canvas FIXO de
/// 1024×480 e aplicamos `scaleEffect(x: telaW/1024, y: telaH/480)` pra encher a tela em
/// retrato: a captura + stretch multiplica de volta por (1024/telaW, 480/telaH) e o painel
/// recebe o canvas EXATO, paisagem perfeita, com o iPhone parado em retrato no bolso/suporte.
/// (Na tela do celular a imagem aparece espremida de propósito — o "errado" no celular é o
/// "certo" no painel. Rotacionar o conteúdo dentro do canvas NÃO funciona: o stretch é por
/// eixo e não desfaz rotação.) O app fica travado em retrato sempre — `PanelOrientation`
/// e a máscara dinâmica do AppDelegate foram removidos.
///
/// Um toque em qualquer lugar sai do modo painel (sem encerrar a navegação) — requisito do
/// plano: "um toque discreto sai do modo".
struct PanelView: View {
    @EnvironmentObject private var navigation: NavigationManager
    /// Chamado no toque de saída — o dono do estado de apresentação é o ContentView.
    let onExit: () -> Void

    /// Dimensões do canvas = defaults negociados no ReqConfigCapture (cmdType 16). Se o
    /// painel um dia negociar outro tamanho, o stretch do pipeline continua compensando —
    /// o que importa é o canvas casar com o alvo do stretch (1024×480 hoje, hardcoded nos
    /// dois lugares).
    private static let canvasWidth: CGFloat = 1024
    private static let canvasHeight: CGFloat = 480

    var body: some View {
        GeometryReader { geo in
            panelCanvas
                .frame(width: Self.canvasWidth, height: Self.canvasHeight)
                .scaleEffect(
                    x: geo.size.width / Self.canvasWidth,
                    y: geo.size.height / Self.canvasHeight,
                    anchor: .topLeading
                )
        }
        .ignoresSafeArea()
        .background(Color.black)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .contentShape(Rectangle())
        .onTapGesture { onExit() }
    }

    /// O layout "de verdade" do painel, desenhado em 1024×480 (ver comentário do arquivo).
    ///
    /// REDESIGN entrada 31 (lote C, "estilo CarPlay"): a sidebar fixa de 230pt virou
    /// cartões flutuantes SOBRE o mapa em tela cheia — banner de manobra no topo-esquerdo,
    /// barra de chegada embaixo-esquerdo, velocidade embaixo-direito. O mapa ganha os
    /// 1024×480 inteiros (antes só 794), e todas as fontes SUBIRAM (lote B, "fontes
    /// maiores": manobra 64→76, distância 44→58, instrução 20→26, velocidade 40→54).
    private var panelCanvas: some View {
        ZStack {
            PanelMapView(
                route: navigation.route,
                location: navigation.lastLocation,
                showsTraffic: navigation.trafficRoutingEnabled
            )

            if let info = navigation.lastSentInfo {
                VStack {
                    HStack {
                        maneuverBanner(info: info)
                        Spacer()
                    }
                    Spacer()
                    HStack(alignment: .bottom) {
                        arrivalBar(info: info)
                        Spacer()
                        speedCard(info: info)
                    }
                }
                .padding(16)
            } else {
                ProgressView("Aguardando GPS…")
                    .tint(.white)
                    .foregroundStyle(.white)
                    .padding(24)
                    .background(Self.cardBackground)
            }
        }
        .background(Color.black)
        // Relógio da entrada 28 REMOVIDO (feedback: o painel da moto já mostra
        // relógio/velocidade/conexão abaixo do espelhamento). Atribuição OSM
        // (entrada 29) — obrigatória pela licença dos tiles. Topo-direito desde a
        // entrada 31 (o canto de baixo agora tem o cartão de velocidade).
        .overlay(alignment: .topTrailing) {
            Text("© OpenStreetMap")
                .font(.system(size: 10))
                .foregroundStyle(.gray)
                .padding(.horizontal, 4)
                .background(Color.black.opacity(0.5))
                .padding(4)
        }
    }

    /// Fundo comum dos cartões: preto translúcido + canto arredondado (o "vidro" do
    /// CarPlay real é Material, mas Material sobre MKMapView + captura ReplayKit +
    /// H264 vira borrão cinza — opacidade fixa comprime melhor e lê melhor no sol).
    private static var cardBackground: some View {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
            .fill(Color.black.opacity(0.78))
    }

    /// Banner de manobra (topo-esquerdo): seta + distância lado a lado, instrução embaixo.
    private func maneuverBanner(info: ECPNavigation.NaviInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 14) {
                Image(systemName: Self.maneuverSymbol(crossCode: info.crossCode))
                    .font(.system(size: 76, weight: .bold))
                    .foregroundStyle(.white)
                Text(Self.formatDistance(info.crossDestDis))
                    .font(.system(size: 58, weight: .heavy, design: .rounded))
                    .foregroundStyle(.green)
            }
            Text(info.roadName.isEmpty ? (navigation.destinationName ?? "Navegando…") : info.roadName)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.6)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(maxWidth: 460, alignment: .leading)
        .background(Self.cardBackground)
    }

    /// Barra de chegada (embaixo-esquerdo): horário de chegada (lote B) + restante +
    /// tempo — os três mostradores da barra inferior do CarPlay.
    private func arrivalBar(info: ECPNavigation.NaviInfo) -> some View {
        HStack(spacing: 22) {
            arrivalStat(value: arrivalTimeText(fallbackSeconds: info.remainTimeSeconds),
                        label: "chegada", valueColor: .green)
            arrivalStat(value: Self.formatDistance(info.remainDis),
                        label: "restante", valueColor: .white)
            arrivalStat(value: Self.formatETA(seconds: info.remainTimeSeconds),
                        label: "tempo", valueColor: .white)
            // Trânsito (entrada 28): atraso medido na última checagem de 5 min —
            // mesma regra do modo bloqueado: só desenha com atraso ≥1 min.
            if navigation.trafficDelaySeconds >= 60 {
                arrivalStat(value: "+\(Int((navigation.trafficDelaySeconds / 60).rounded())) min",
                            label: "trânsito", valueColor: .orange)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(Self.cardBackground)
    }

    private func arrivalStat(value: String, label: String, valueColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value)
                .font(.system(size: 34, weight: .heavy, design: .rounded))
                .foregroundStyle(valueColor)
            Text(label)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.gray)
        }
    }

    /// Velocidade atual (embaixo-direito), estilo mostrador.
    private func speedCard(info: ECPNavigation.NaviInfo) -> some View {
        VStack(spacing: 0) {
            Text("\(info.speedKmh)")
                .font(.system(size: 54, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
            Text("km/h")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.gray)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Self.cardBackground)
    }

    /// Horário de chegada como relógio ("18:42") — lote B. Usa o `arrivalTime` publicado
    /// (já com correção de trânsito); fallback pro cálculo local se ainda for nil.
    private func arrivalTimeText(fallbackSeconds: Int) -> String {
        let date = navigation.arrivalTime ?? Date().addingTimeInterval(TimeInterval(max(0, fallbackSeconds)))
        return date.formatted(date: .omitted, time: .shortened)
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

// MARK: - Mapa (MKMapView via UIViewRepresentable)

/// `MKMapView` direto em vez do `Map` do SwiftUI: o controle de câmera programático
/// (seguir posição + rumo) do `Map` só ficou utilizável no iOS 17 (`MapCameraPosition`),
/// e o deployment target é 16.0. Interação de toque desligada — a view é um mostrador
/// (o painel nem tem toque de volta: `supportScreenTouch:false`), e o toque precisa
/// "vazar" pro gesto de saída do modo painel.
private struct PanelMapView: UIViewRepresentable {
    let route: MKRoute?
    let location: CLLocation?
    /// Entrada 27: `showsTraffic` da Apple. Entrada 29: com a base OSM substituindo o
    /// mapa Apple (`canReplaceMapContent`), esta camada NÃO desenha mais — mantida
    /// inócua caso a base OSM seja revertida; o indicador "+X min trânsito" e a troca
    /// automática de rota (MKDirections) continuam funcionando normalmente.
    let showsTraffic: Bool

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.overrideUserInterfaceStyle = .dark
        map.isUserInteractionEnabled = false
        map.showsUserLocation = true
        map.pointOfInterestFilter = .excludingAll
        map.showsBuildings = false
        // Entrada 31 (lote C): mapa INCLINADO estilo navegação de verdade. `isPitchEnabled`
        // precisa ser true pra câmera programática com pitch valer (com false o MKMapView
        // zera o pitch aplicado) — interação do usuário continua toda desligada pelo
        // `isUserInteractionEnabled` acima. SÓ aqui no foreground: o modo bloqueado
        // (MapFrameSource) segue plano — compositor CPU 2D, sem projeção 3D.
        map.isPitchEnabled = true
        // Entrada 29: base OSM (mesmo template/tema do modo bloqueado) NO LUGAR do mapa
        // Apple — `canReplaceMapContent` esconde a base da Apple e o MKMapView vira só
        // motor de câmera/render dos nossos tiles. Mesmo nível (.aboveRoads) da polyline:
        // dentro do nível vale a ordem de inserção, e o OSM entra primeiro (fica abaixo).
        // HONESTO: `showsTraffic` da Apple NÃO desenha sobre base substituída — a camada
        // colorida de trânsito do foreground morre com o OSM (o "+X min trânsito" e a
        // troca de rota continuam, são MKDirections e independem da base).
        let osm = MKTileOverlay(urlTemplate: MapSnapshotCache.tileURLTemplate)
        osm.canReplaceMapContent = true
        osm.maximumZ = 19
        map.addOverlay(osm, level: .aboveRoads)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        if map.showsTraffic != showsTraffic {
            map.showsTraffic = showsTraffic
        }
        // Rota (re)desenhada só quando muda de fato — comparar por identidade basta
        // (o NavigationManager troca o objeto MKRoute inteiro a cada rota nova).
        // NUNCA remover o MKTileOverlay (a base OSM vive pra sempre).
        if context.coordinator.renderedRoute !== route {
            map.removeOverlays(map.overlays.filter { !($0 is MKTileOverlay) })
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
            // Pitch 55° (entrada 31, lote C): visão inclinada "por cima do guidão", como
            // CarPlay/Waze. Distância um pouco maior que os 600 planos — inclinada, a
            // mesma distância mostraria menos rua à frente.
            let camera = MKMapCamera(
                lookingAtCenter: location.coordinate,
                fromDistance: 700,
                pitch: 55,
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
            if let tileOverlay = overlay as? MKTileOverlay {
                return MKTileOverlayRenderer(tileOverlay: tileOverlay)
            }
            guard let polyline = overlay as? MKPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = MKPolylineRenderer(polyline: polyline)
            renderer.strokeColor = .systemBlue
            renderer.lineWidth = 10
            renderer.lineCap = .round
            return renderer
        }
    }
}

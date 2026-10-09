import Foundation
import ReplayKit
import VideoToolbox
import CoreMedia
import CoreVideo
import CoreImage
import Metal
import UIKit

/// Entrada 34: cadência do modo sintético (celular bloqueado) — fonte ÚNICA pro timer do
/// `MapFrameSource` e pro rate control do encoder (que precisa saber o fps real pra
/// repartir o bitrate entre os frames; ver `feedSyntheticFrame`). Fora da classe
/// `@MainActor` de propósito: constantes puras, sem isolamento.
enum SyntheticVideo {
    static let fps = 5
    static let frameInterval: TimeInterval = 1.0 / Double(fps)
    /// IDR periódico no modo sintético: 1 a cada 2s (10 frames) — P-frames no meio.
    static let keyFrameIntervalSeconds: Double = 2.0
}

/// Pipeline de captura+codificação de vídeo H264 REAL pra alimentar a porta 10920 (ver
/// `MirrorStreamListener.swift` e `ESTADO_DO_PROJETO.md` seção 7.6). Usa ReplayKit em modo
/// "captura in-app" (`RPScreenRecorder.startCapture`, SEM Broadcast Upload Extension — grava
/// só a UI do nosso próprio app; evita target/entitlement extra e mantém compatível com o
/// sideload por Apple ID grátis) + VideoToolbox (`VTCompressionSession`) pra codificar cada
/// frame em H264. Formato de saída no fio (achado por engenharia reversa do decompilado,
/// seção 7.6): Annex-B (start code `00 00 00 01`), SPS+PPS embutidos ANTES do keyframe na
/// MESMA mensagem (sem comando dedicado de parâmetros de codec), sem timestamp (cmdType 96 de
/// negociação de timestamp ainda não implementado — painel usa o default, que é sem
/// timestamp).
///
/// Primeira versão pragmática: resize por stretch simples (sem correção de aspect ratio) via
/// CoreImage/CVPixelBufferPool. Estado atual: gera vídeo H264 de verdade, mas ainda não foi
/// validado em teste de campo (ver seção 7.6 — próximo teste decide se isso é suficiente pra
/// tirar o painel da tela de QR).
@MainActor
final class MirrorVideoPipeline {
    static let shared = MirrorVideoPipeline()

    struct EncodedFrame {
        let data: Data
        let isKeyframe: Bool
    }

    private let recorder = RPScreenRecorder.shared()
    private var compressionSession: VTCompressionSession?
    private var pixelBufferPool: CVPixelBufferPool?
    /// 2026-09-10, estabilização do Mirror (ver ESTADO_DO_PROJETO.md): antes era `CIContext()`
    /// puro, que não garante backend Metal. O resize por CoreImage roda na MainActor a cada
    /// frame aceito (ver `encode(pixelBuffer:presentationTime:)`) — um `CIContext` não acelerado
    /// custa CPU real nesse thread, competindo com o BLE pela main thread (hipótese principal do
    /// Bug B, ver seção 7.8/7.9). Força Metal explicitamente (com fallback pro default caso o
    /// dispositivo não tenha Metal, o que não deve acontecer em nenhum iPhone suportado) e pula
    /// color management (`workingColorSpace: NSNull()`) — desnecessário pra um stretch simples de
    /// BGRA que vai direto pro encoder H264.
    private let ciContext: CIContext = {
        let options: [CIContextOption: Any] = [.useSoftwareRenderer: false, .workingColorSpace: NSNull()]
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options)
    }()

    private var targetWidth: Int = 1024
    private var targetHeight: Int = 480
    private var targetFPS: Int = 20
    private var targetBitRate: Int = 2_000_000
    // Reduzido de 2_000_000 pra 1_500_000 em 2026-09-10 (estabilização do Mirror) — margem de
    // segurança extra além do DataRateLimits (ver `setUpCompressionSession()`): menos tráfego
    // WiFi sustentado e menos trabalho de encode por segundo, ambos candidatos a contenção com o
    // BLE. Painel é um mostrador pequeno (1024x480, conteúdo majoritariamente estático) — deve
    // continuar legível.
    private static let maxBitRateCap: Int = 1_500_000

    private var isRunning = false
    /// Acesso público read-only de `isRunning` — usado por `MirrorStreamListener` pra
    /// decidir se vale a pena disparar `BLEManager.reconnectMirrorBridge()` quando uma
    /// conexão de mirror cai (só faz sentido recuperar se a captura ainda estava ativa;
    /// se o pipeline já tinha parado por outro motivo, uma queda de conexão é esperada,
    /// não um caso de recuperação).
    var isCapturing: Bool { isRunning }
    /// Mais preciso que `isCapturing` pra saber se o painel JÁ recebeu conteúdo de vídeo
    /// de verdade nesta sessão — `isRunning`/`isCapturing` viram `true` SINCRONAMENTE no
    /// início de `start()`, antes de qualquer frame real ter sido codificado/entregue
    /// (ver `hasDeliverableKeyframe`, que só vira `true` quando `enqueue()` recebe o
    /// primeiro keyframe de verdade). Usado pelo gate do fallback de mapa sintético
    /// (`NavigationManager.handleDidEnterBackground()`) pra garantir que só ativamos o
    /// fallback se o painel já tinha saído da tela de QR de verdade, não só que a captura
    /// tinha sido pedida.
    var hasDeliveredVideo: Bool { hasDeliverableKeyframe }

    /// Timestamp da última entrega REAL de frame ao painel (`nextFrame()` devolveu algo) —
    /// base do `isActivelyDeliveringVideo` abaixo. Zerado em `start()`.
    private var lastFrameDeliveredAt: Date?
    /// Entrega considerada "fresca" se o painel puxou um frame há menos de 5s — o painel
    /// saudável puxa a ~2-18 req/s, então 5s de silêncio já significa starvation real
    /// (background sem frames sintéticos, painel travado, etc.).
    private static let deliveryFreshnessWindow: TimeInterval = 5.0
    /// 2026-09-11, análise do 20º teste (entrada 21): diferente de `hasDeliveredVideo`
    /// (STICKY — `true` pra sempre depois do 1º keyframe da sessão), isto exige entrega
    /// FRESCA. Usado pelo throttle do keepalive BLE (`BLEManager`): no 20º teste o cmd80
    /// ficou com cadência reduzida (6s) o teste inteiro — inclusive em background com 0
    /// frames entregues — porque o flag sticky continuava `true`; possível contribuinte
    /// pro timeout BLE (CBErrorDomain code=6) às 09:56:03. O gate do
    /// `NavigationManager.handleDidEnterBackground()` continua usando o sticky de
    /// propósito (lá a semântica certa é "já entregou vídeo alguma vez nesta sessão").
    var isActivelyDeliveringVideo: Bool {
        guard let last = lastFrameDeliveredAt else { return false }
        return Date().timeIntervalSince(last) < Self.deliveryFreshnessWindow
    }

    /// Liga quando `feedSyntheticFrame` deve alimentar o encoder em vez do handler do
    /// ReplayKit — ver `enterSyntheticMode()`/`MapFrameSource.swift`. Não desliga a
    /// captura ReplayKit de verdade (ela já para de entregar frames sozinha em
    /// background); só serve pra `encode(pixelBuffer:...)` ignorar o que (raramente)
    /// ainda chegar dela e pra `feedSyntheticFrame` saber que tem permissão de codificar.
    private var usingSyntheticSource = false

    /// Entrada 40: sessão no modo "painel independente" — o app desenha os quadros (página
    /// inicial/mapa via `MapFrameSource`) mesmo em primeiro plano, sem ReplayKit. Nesse modo o
    /// vídeo não depende de qual tela do iPhone está aberta.
    private(set) var independentSession = false

    /// Entrada 34: o `MapFrameSource` consulta isto antes de gastar CPU renderizando — no
    /// log de 29/09 ele desenhou 8.432 frames (~30 min, 5fps) com a sessão de mirror MORTA
    /// desde o 2º minuto: cada frame era jogado fora pelo guard de `feedSyntheticFrame`.
    var isAcceptingSyntheticFrames: Bool {
        isRunning && usingSyntheticSource && compressionSession != nil
    }

    /// Entrada 34: depois de `requestKeyframe`, descarta P-frames ainda em voo no encoder
    /// até o IDR forçado sair — o decoder novo do painel não tem referência pra eles.
    private var awaitingRequestedKeyframe = false

    /// Entrada 34 — ver `handleForeground()`: momento da última ida REAL pra background
    /// e do último start da captura, pra distinguir "voltou do background" (ReplayKit
    /// precisa reiniciar) de "didBecomeActive por um alerta/prompt do sistema" (o app nem
    /// saiu da tela — a captura segue entregando frames e reiniciar só cria um buraco).
    private var lastBackgroundAt: Date?
    private var captureStartedAt: Date?
    /// Último buffer recebido do ReplayKit (antes do throttle de FPS) — prova de vida da
    /// captura no `handleForeground()`.
    private var lastReplayKitBufferAt: Date?
    /// Entrada 34 (revisão): `true` do instante em que o `recorder.startCapture` é CHAMADO
    /// até `stop()`/falha do start — diferente de `captureConfirmedStarted`, que só liga
    /// quando o completion confirma. No prompt "Permitir gravar a tela?" do próprio
    /// ReplayKit, o `didBecomeActive` chega quando o alerta fecha, ANTES dessa confirmação:
    /// com `captureConfirmedStarted` o `handleForeground()` reiniciava a captura na hora
    /// (o buraco que a entrada 34 queria evitar).
    private var replayKitRequested = false
    private var backgroundObserver: NSObjectProtocol?
    /// Dimensões negociadas, expostas read-only pra `MapFrameSource` gerar snapshots do
    /// tamanho certo sem duplicar esse estado.
    var currentTargetWidth: Int { targetWidth }
    var currentTargetHeight: Int { targetHeight }

    /// SPS+PPS em Annex-B, cacheados assim que o VideoToolbox informa o
    /// `CMFormatDescription` pela primeira vez (equivalente ao `INFO_OUTPUT_FORMAT_CHANGED`
    /// do `MediaCodec` no app oficial, ver seção 7.6) — reusado em todo keyframe seguinte
    /// (caso o formato não mude, o que é o caso normal aqui).
    private var cachedParameterSets: Data?

    private static let maxQueuedFrames = 3
    private var pendingFrames: [EncodedFrame] = []

    /// Timestamp do último frame ACEITO pro encode (ver `encode(pixelBuffer:presentationTime:)`)
    /// — usado pra jogar fora frames que a ReplayKit manda mais rápido que `targetFPS`.
    private var lastAcceptedPresentationTime: CMTime?

    /// `true` assim que um keyframe entra na fila (ou logo após um flush) — controla se um
    /// P-frame pode ser enfileirado. Ver comentário em `enqueue(_:)`.
    private var hasDeliverableKeyframe = false
    /// Pede pro encoder forçar o PRÓXIMO frame codificado a ser um keyframe (IDR), via
    /// `kVTEncodeFrameOptionKey_ForceKeyFrame`. Setado no `start()` (garante que o 1º frame da
    /// sessão já seja um IDR) e sempre que `enqueue(_:)` precisa descartar a fila por overflow.
    private var forceKeyframeOnNextEncode = false

    /// Contador de frames REALMENTE codificados (não os descartados pelo throttle de FPS) —
    /// 2026-09-10, adicionado junto com o overlay de debug (ver `encode(pixelBuffer:presentationTime:)`)
    /// pra dar confirmação visual direta, na tela física do painel, de que o vídeo está sendo
    /// decodificado/exibido — até agora só tínhamos confirmação de frames saindo pela porta
    /// 10920 via log, nunca confirmação de que o painel de fato mostra eles (ver
    /// ESTADO_DO_PROJETO.md seção 7.9, item "(6)"). Resetado a cada `start()`.
    private var frameCounter: Int = 0

    /// `true` só depois que o `completionHandler` do `recorder.startCapture` confirma sucesso
    /// — 2026-09-10, corrige a race `stopCapture erro — Falha devido a tentativa de parar uma
    /// gravação que não estava em estado de gravação` (vista no teste de campo, ver
    /// ESTADO_DO_PROJETO.md seção 7.9 item "(10)"): `isRunning` vira `true` SINCRONAMENTE em
    /// `start()`, antes do ReplayKit confirmar que a gravação de fato começou no nível do OS.
    /// Se `stop()` for chamado nesse meio-tempo (ex.: painel manda STOP logo depois de START,
    /// ou a cascata mirror-falha aciona um stop rápido), `recorder.stopCapture` era chamado
    /// mesmo sem gravação real rodando ainda, e o ReplayKit reporta erro. Ver `start()`/`stop()`.
    private var captureConfirmedStarted = false

    /// Contador de frames pulados por backpressure (ver `encode(pixelBuffer:presentationTime:)`)
    /// — só pra logar sem spam (loga a cada N pulos). Resetado a cada `start()`.
    private var backpressureSkipCount = 0

    /// Contador de estouros da fila (ver `enqueue(_:)`) — só pra amostrar o log (entrada
    /// 22). Resetado a cada `start()`.
    private var queueOverflowCount = 0

    /// 2026-09-10, análise do 15º teste de campo: no ciclo 2 (dos 3 do log), o app foi pra
    /// background por ~4.6s com a captura ativa — a entrega de frames parou exatamente nesse
    /// momento e NUNCA voltou, mesmo depois do app voltar pro foreground 4.6s depois (o
    /// detector de "gap grande" chegou a logar uma "recuperação" às 15:19:31.646, mas nenhum
    /// frame real foi entregue depois disso — só "sem frame disponível" até a desconexão). A
    /// captura in-app do ReplayKit (`RPScreenRecorder.startCapture`, sem Broadcast Upload
    /// Extension) grava a UI do PRÓPRIO app — quando ele sai de foreground não tem mais UI
    /// própria pra capturar, e a sessão não retoma sozinha quando o app volta. Guarda os
    /// últimos parâmetros negociados pra poder reiniciar a captura do zero ao voltar do
    /// background.
    private var lastRequestedBitRate: Int = 2_000_000
    private var foregroundObserver: NSObjectProtocol?

    /// 2026-09-11, análise do 20º teste (entrada 21): no reinício pós-background, os 500ms
    /// fixos de graça entre `stop()` e `start()` NEM SEMPRE bastam pro `stopCapture`
    /// terminar no nível do OS — às 09:56:12 o `startCapture` falhou com "tentativa de
    /// iniciar uma gravação durante um estado de gravação" e, sem retry, a captura ficou
    /// MORTA em definitivo (painel só via "sem frame" até a desconexão manual). Armado em
    /// `handleForeground()` (só nesse fluxo — falha num start "normal" continua sem retry,
    /// como antes), consumido/re-agendado no `completionHandler` de `start()` em caso de
    /// erro, zerado quando o start confirma OK.
    private var foregroundRestartRetriesRemaining = 0
    private static let foregroundRestartMaxRetries = 5
    /// Entrada 24 (23º teste): token por tentativa de retry — o retry agora é encadeado no
    /// completion do `stopCapture` pré-retry (com fallback de 5s se o completion nunca vier),
    /// e o token garante que só UM dos dois caminhos dispara o `start()`.
    private var retryStartToken = 0
    /// Token de geração pros restarts AGENDADOS (o de 500ms do `handleForeground()` e os
    /// retries encadeados acima): TODO `stop()` — mesmo redundante — incrementa isto, e o Task
    /// agendado compara o valor capturado antes de chamar `start()`. Sem isso (apontado na
    /// revisão independente), um restart agendado antes de um `stop()` (ex.: usuário
    /// desconectou durante a janela de sleep) ressuscitava a captura ReplayKit sem sessão
    /// de mirror nenhuma — indicador de gravação ligado, encoder rodando, ninguém puxando.
    private var restartGeneration = 0

    private init() {
        // Observer via bloco (não selector) porque essa classe não herda de NSObject — o
        // token retornado é guardado só por disciplina (o singleton nunca é desalocado, então
        // nunca precisa remover o observer, mas guardar evita warning de resultado não-usado).
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleForeground()
            }
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.lastBackgroundAt = Date()
            }
        }
    }

    /// Ver comentário de `foregroundObserver`. Reinicia a captura ReplayKit do zero quando o
    /// app volta pro foreground com uma sessão de mirror supostamente ativa, já que a captura
    /// in-app não retoma frames sozinha depois de um período em background.
    ///
    /// Entrada 34: `didBecomeActive` também dispara quando um ALERTA do sistema fecha sem o
    /// app ter saído da tela (o prompt "Permitir gravar a tela?" do próprio ReplayKit, o de
    /// localização, Central de Controle...). No log de 29/09 isso reiniciou a captura 2× em
    /// 4s logo no começo (18:03:25 e 18:03:28), com o vídeo já fluindo — cada reinício é um
    /// buraco na imagem e mais uma chance de cair no "estado de gravação preso" do OS. Agora:
    /// voltou mesmo do background (ou está no modo sintético) → reinicia como antes; senão,
    /// só reinicia se a captura não entregar nenhum buffer nos 2s seguintes.
    private func handleForeground() {
        guard isRunning else { return }
        // Entrada 40: no modo independente não há captura ReplayKit pra reiniciar.
        guard !independentSession else { return }
        var cameFromBackground = false
        if let background = lastBackgroundAt {
            cameFromBackground = background >= (captureStartedAt ?? .distantPast)
        }
        // `replayKitRequested` (revisão da entrada 34): só faz sentido "esperar pra ver" se a
        // captura ReplayKit já foi PEDIDA ao OS — confirmada ou não (o alerta de permissão
        // fecha antes da confirmação). Pipeline que nasceu no modo sintético (cmdType=112
        // com o celular bloqueado) volta pro foreground sem ReplayKit nenhum — aí reinicia
        // na hora, como antes (esperar deixaria o painel sem frame nesse meio-tempo).
        if !usingSyntheticSource && !cameFromBackground && replayKitRequested {
            let markedAt = Date()
            let generation = restartGeneration
            Task { @MainActor in
                // 2s pra captura provar que está viva; se o start ainda nem foi confirmado
                // (completion do startCapture pendente logo depois do alerta), mais 3s.
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard self.restartGeneration == generation, self.isRunning, !self.usingSyntheticSource else { return }
                if !self.captureConfirmedStarted && self.lastReplayKitBufferAt == nil {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard self.restartGeneration == generation, self.isRunning, !self.usingSyntheticSource else { return }
                }
                if let last = self.lastReplayKitBufferAt, last > markedAt {
                    FrameLogger.shared.logEvent("MirrorVideoPipeline: app ficou ativo sem ter ido pra background (alerta/prompt do sistema) e a captura segue entregando frames — reinício do ReplayKit dispensado")
                    return
                }
                FrameLogger.shared.logEvent("MirrorVideoPipeline: nenhum frame do ReplayKit depois do didBecomeActive (sem ida pra background) — reiniciando a captura")
                self.restartReplayKitCapture()
            }
            return
        }
        restartReplayKitCapture()
    }

    /// Reinício da captura (antes era o corpo inteiro do `handleForeground()`). Espera meio
    /// segundo antes de reiniciar pra dar tempo do `stopCapture` disparado por `stop()`
    /// terminar no nível do OS antes de chamar `recorder.startCapture` de novo.
    private func restartReplayKitCapture() {
        guard isRunning else { return }
        FrameLogger.shared.logEvent("MirrorVideoPipeline: app voltou ao foreground com captura ativa — reiniciando ReplayKit (captura in-app não retoma frames sozinha após background)")
        let width = targetWidth
        let height = targetHeight
        let fps = targetFPS
        let bitRate = lastRequestedBitRate
        stop()
        foregroundRestartRetriesRemaining = Self.foregroundRestartMaxRetries // ver comentário do campo
        let generation = restartGeneration // capturado DEPOIS do stop() acima (que incrementa)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard self.restartGeneration == generation else { return } // stop() no meio-tempo
            self.start(width: width, height: height, bitRate: bitRate, fps: fps)
        }
    }

    // MARK: - Controle

    /// Chamado pelo `MirrorStreamListener` quando o painel manda `cmdType=112`
    /// (`REQ_RV_DATA_START`) — inicia captura+encode com os parâmetros negociados no
    /// `ReqConfigCapture` (cmdType=16). Idempotente.
    func start(width: Int, height: Int, bitRate: Int, fps: Int) {
        guard !isRunning else {
            // Entrada 34: o painel mandou cmdType=112 de novo com o pipeline rodando =
            // decoder NOVO do lado dele (reconexão `supportMirrorReconnect`). Antes era
            // no-op: o painel recebia P-frames sem referência até o próximo IDR periódico
            // (até 2s de imagem quebrada/cinza). Força um IDR já.
            requestKeyframe(reason: "start() com o pipeline já rodando (painel repetiu cmdType=112 ou reinício interno)")
            return
        }
        captureStartedAt = Date()
        lastReplayKitBufferAt = nil
        awaitingRequestedKeyframe = false
        targetWidth = width > 0 ? width : 1024
        targetHeight = height > 0 ? height : 480
        targetFPS = fps > 0 ? fps : 20
        let requestedBitRate = bitRate > 0 ? bitRate : 2_000_000
        // Cap defensivo — teste de campo 2026-09-09 negociou 4194304bps (~4Mbps) e teve
        // desconexões BLE recorrentes (~desconexão local/esperada, sem erro) toda vez que o
        // vídeo estava fluindo, nunca com o BLE ocioso. Hipótese ainda não confirmada:
        // contenção de rádio 2.4GHz entre o tráfego WiFi pesado do mirror e a conexão BLE
        // (comum em chips combo BT+WiFi baratos, que é o perfil provável do painel). Reduzir o
        // bitrate reduz o tráfego WiFi sustentado sem mudar o protocolo negociado — é uma
        // mitigação experimental pro próximo teste de campo, não uma correção confirmada (ver
        // ESTADO_DO_PROJETO.md).
        targetBitRate = min(requestedBitRate, Self.maxBitRateCap)
        lastRequestedBitRate = requestedBitRate
        if targetBitRate != requestedBitRate {
            FrameLogger.shared.logEvent("MirrorVideoPipeline: bitRate pedido pelo painel (\(requestedBitRate)) capado pra \(targetBitRate) — mitigação experimental de possível contenção BLE/WiFi")
        }

        // 25º TESTE (entrada 26): chamar `recorder.startCapture` com o app em background/
        // tela bloqueada não captura NADA — e ainda ENFILEIRA o alerta de permissão de
        // gravação do ReplayKit pro próximo desbloqueio (visto em campo: o usuário
        // desbloqueava pra checar a reconexão e levava o prompt na cara, bem na hora
        // errada). Se este start chegou com o app fora de foreground (típico: o painel
        // reconectou e mandou cmdType=112 com o celular bloqueado no bolso), pula o
        // ReplayKit por completo — vai direto pro modo sintético (encoder de SOFTWARE,
        // único que aceita frames em background — entrada 23 — + MapFrameSource desenhando
        // o mapa). A captura REAL começa no próximo didBecomeActive via `handleForeground()`
        // (que faz stop()+start() já em foreground). O guard `recorder.isAvailable` é
        // irrelevante neste caminho — ReplayKit não é usado.
        let independent = PanelMode.independent
        if independent || UIApplication.shared.applicationState != .active {
            setUpCompressionSession(softwareEncoder: true)
            guard compressionSession != nil else { return }
            cachedParameterSets = nil
            pendingFrames.removeAll()
            hasDeliverableKeyframe = false
            forceKeyframeOnNextEncode = true
            lastAcceptedPresentationTime = nil
            lastFrameDeliveredAt = nil
            frameCounter = 0
            backpressureSkipCount = 0
            queueOverflowCount = 0
            encodeCallbackErrorCount = 0
            encoderDropCount = 0
            captureConfirmedStarted = false
            isRunning = true
            usingSyntheticSource = true
            independentSession = independent
            if independent {
                FrameLogger.shared.logEvent("MirrorVideoPipeline: start() em modo PAINEL INDEPENDENTE — sem ReplayKit, frames desenhados pelo app (\(targetWidth)x\(targetHeight), encoder de software)")
            } else {
            FrameLogger.shared.logEvent("MirrorVideoPipeline: start() com app em background — pulando ReplayKit (evita o prompt de gravação enfileirado pro desbloqueio, 25º teste) e indo direto pro modo sintético (\(targetWidth)x\(targetHeight), encoder de software)")
            }
            MapFrameSource.shared.start()
            return
        }

        guard recorder.isAvailable else {
            FrameLogger.shared.logEvent("MirrorVideoPipeline: RPScreenRecorder indisponível neste dispositivo — vídeo real não vai rolar, painel continua só com \"sem frame\"")
            return
        }

        setUpCompressionSession()
        guard compressionSession != nil else { return }

        cachedParameterSets = nil
        pendingFrames.removeAll()
        hasDeliverableKeyframe = false
        forceKeyframeOnNextEncode = true
        lastAcceptedPresentationTime = nil
        lastFrameDeliveredAt = nil
        frameCounter = 0
        backpressureSkipCount = 0
        queueOverflowCount = 0
        encodeCallbackErrorCount = 0
        encoderDropCount = 0
        captureConfirmedStarted = false
        isRunning = true
        recorder.isMicrophoneEnabled = false
        recorder.isCameraEnabled = false

        FrameLogger.shared.logEvent("MirrorVideoPipeline: iniciando captura ReplayKit (\(targetWidth)x\(targetHeight) @\(targetFPS)fps, bitRate=\(targetBitRate))")

        replayKitRequested = true
        recorder.startCapture(handler: { [weak self] sampleBuffer, bufferType, error in
            guard bufferType == .video, error == nil else { return }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            // ReplayKit chama esse handler numa queue interna própria (não MainActor).
            // CVPixelBuffer/CMTime são valores CF-implicit-bridged, seguros de capturar e
            // atravessar o salto de actor.
            Task { @MainActor [weak self] in
                self?.encode(pixelBuffer: pixelBuffer, presentationTime: presentationTime)
            }
        }, completionHandler: { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    FrameLogger.shared.logEvent("MirrorVideoPipeline: startCapture falhou — \(error.localizedDescription)")
                    self.isRunning = false
                    self.captureConfirmedStarted = false
                    self.replayKitRequested = false
                    // Retry só no fluxo de reinício pós-background (ver
                    // `foregroundRestartRetriesRemaining`): a falha típica é o estado de
                    // gravação do OS preso ("iniciar uma gravação durante um estado de
                    // gravação"). ENTRADA 24 (23º teste): retries em timer fixo de 1s
                    // FALHARAM em campo — o daemon do ReplayKit ficou travado ~10s após o
                    // lock; as 3 tentativas queimaram em 3s e os completions dos stopCapture
                    // pré-retry chegaram todos em rajada 7s DEPOIS, tarde demais. Fix:
                    // encadear o retry no COMPLETION do stopCapture (dispara quando o OS
                    // destravar, seja lá quando for) + fallback de 5s caso o completion
                    // nunca venha. `retryStartToken` garante que só UM dos dois caminhos
                    // chama start() — quem consome o token primeiro ganha.
                    if self.foregroundRestartRetriesRemaining > 0 {
                        self.foregroundRestartRetriesRemaining -= 1
                        let attempt = Self.foregroundRestartMaxRetries - self.foregroundRestartRetriesRemaining
                        FrameLogger.shared.logEvent("MirrorVideoPipeline: re-tentando startCapture após o stopCapture destravar (tentativa \(attempt)/\(Self.foregroundRestartMaxRetries) do reinício pós-background)")
                        let width = self.targetWidth
                        let height = self.targetHeight
                        let fps = self.targetFPS
                        let bitRate = self.lastRequestedBitRate
                        let generation = self.restartGeneration
                        self.retryStartToken &+= 1
                        let token = self.retryStartToken
                        self.recorder.stopCapture { stopError in
                            Task { @MainActor in
                                if let stopError {
                                    FrameLogger.shared.logEvent("MirrorVideoPipeline: stopCapture pré-retry — \(stopError.localizedDescription) (esperado se o OS já não gravava)")
                                } else {
                                    FrameLogger.shared.logEvent("MirrorVideoPipeline: stopCapture pré-retry OK — estado de gravação preso no OS foi destravado")
                                }
                                guard self.retryStartToken == token,
                                      self.restartGeneration == generation else { return }
                                self.retryStartToken &+= 1 // consome: o fallback não dispara mais
                                // Respiro curto entre o destravamento e o novo start — o OS
                                // acabou de processar o stop, 500ms evita colar os dois.
                                try? await Task.sleep(nanoseconds: 500_000_000)
                                guard self.restartGeneration == generation else { return }
                                self.start(width: width, height: height, bitRate: bitRate, fps: fps)
                            }
                        }
                        // Fallback: se o completion do stopCapture não vier em 5s, tenta
                        // o start mesmo assim (pior caso: falha de novo e re-entra aqui,
                        // agora com o daemon 5s mais perto de destravar).
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 5_000_000_000)
                            guard self.retryStartToken == token,
                                  self.restartGeneration == generation else { return }
                            self.retryStartToken &+= 1 // consome: o completion não dispara mais
                            FrameLogger.shared.logEvent("MirrorVideoPipeline: stopCapture pré-retry sem resposta em 5s — tentando startCapture assim mesmo")
                            self.start(width: width, height: height, bitRate: bitRate, fps: fps)
                        }
                    }
                } else {
                    FrameLogger.shared.logEvent("MirrorVideoPipeline: startCapture OK, capturando")
                    self.captureConfirmedStarted = true
                    self.foregroundRestartRetriesRemaining = 0
                    if !self.isRunning {
                        // `stop()` já foi chamado antes dessa confirmação chegar (ver
                        // comentário de `captureConfirmedStarted`) — a gravação só começou de
                        // verdade agora no OS, então só agora dá pra parar ela de verdade.
                        self.captureConfirmedStarted = false
                        self.recorder.stopCapture { error in
                            Task { @MainActor in
                                if let error {
                                    FrameLogger.shared.logEvent("MirrorVideoPipeline: stopCapture (pós-confirmação tardia) erro — \(error.localizedDescription)")
                                } else {
                                    FrameLogger.shared.logEvent("MirrorVideoPipeline: stopCapture (pós-confirmação tardia) OK")
                                }
                            }
                        }
                    }
                }
            }
        })
    }

    /// Entrada 34: esvazia a fila e força IDR no próximo encode — chamado quando o painel
    /// abre um decoder novo (reconexão do canal 10920 ou cmdType=112 repetido). NÃO mexe
    /// em `hasDeliverableKeyframe` (base do `hasDeliveredVideo`, que libera o fallback
    /// sintético ao bloquear o celular): a fila só volta a aceitar P-frames depois do IDR.
    func requestKeyframe(reason: String) {
        guard isRunning else { return }
        pendingFrames.removeAll()
        forceKeyframeOnNextEncode = true
        awaitingRequestedKeyframe = true
        FrameLogger.shared.logEvent("MirrorVideoPipeline: keyframe forçado — \(reason)")
    }

    /// Chamado pelo `MirrorStreamListener.stop()`. Idempotente.
    func stop() {
        // ANTES do guard de propósito: mesmo um stop() redundante (isRunning já false —
        // ex.: o handleForeground() já tinha parado e o usuário desconectou durante a
        // janela de sleep do restart) precisa invalidar restarts agendados. Ver
        // `restartGeneration`.
        restartGeneration &+= 1
        guard isRunning else { return }
        isRunning = false
        replayKitRequested = false
        // 2026-09-10: só chama `recorder.stopCapture` se o `startCapture` já confirmou que a
        // gravação realmente começou no OS (ver `captureConfirmedStarted`) — corrige a race
        // `stopCapture erro — Falha devido a tentativa de parar uma gravação que não estava em
        // estado de gravação` vista no teste de campo. Se ainda não confirmou, o
        // `completionHandler` de `start()` cuida de parar quando (e se) a confirmação chegar.
        if captureConfirmedStarted {
            captureConfirmedStarted = false
            recorder.stopCapture { error in
                Task { @MainActor in
                    if let error {
                        FrameLogger.shared.logEvent("MirrorVideoPipeline: stopCapture erro — \(error.localizedDescription)")
                    } else {
                        FrameLogger.shared.logEvent("MirrorVideoPipeline: captura parada")
                    }
                }
            }
        } else {
            FrameLogger.shared.logEvent("MirrorVideoPipeline: stop() chamado antes do startCapture confirmar início — pulando stopCapture (será tratado pelo completionHandler de start() se a confirmação ainda chegar)")
        }
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
        }
        compressionSession = nil
        pixelBufferPool = nil
        pendingFrames.removeAll()
        cachedParameterSets = nil
        hasDeliverableKeyframe = false
        forceKeyframeOnNextEncode = false
        lastAcceptedPresentationTime = nil
        lastFrameDeliveredAt = nil
        frameCounter = 0
        usingSyntheticSource = false
        independentSession = false
        MapFrameSource.shared.stop()
        awaitingRequestedKeyframe = false
        lastReplayKitBufferAt = nil
        // Apontado na revisão independente: sem zerar aqui, um retry de reinício
        // pós-background armado ANTES deste stop() (ex.: usuário desconectou no meio)
        // podia ressuscitar a captura ReplayKit sem sessão de mirror nenhuma.
        foregroundRestartRetriesRemaining = 0
    }

    // MARK: - Fallback de mapa sintético (celular bloqueado) — ver MapFrameSource.swift e
    // NavigationManager.handleDidEnterBackground()/handleWillEnterForeground().

    /// Chamado quando o app vai pra background com navegação ativa e o mirror já estava
    /// capturando de verdade (ver `NavigationManager.handleDidEnterBackground()`).
    /// Idempotente.
    ///
    /// ENTRADA 23 (resposta do spike da Fase 2, 22º teste): em background o encoder de
    /// HARDWARE recusa TODO frame com kVTInvalidSessionErr (-12903) — o render CPU do
    /// `MapFrameSource` funcionou (1-6ms/frame) mas nenhum frame saiu do encoder, o painel
    /// starvou em ~5s e derrubou a sessão (tela de QR). Plano B do plano de features:
    /// recriar o VTCompressionSession pedindo encoder de SOFTWARE, que o iOS permite em
    /// background. Volta pro hardware no `exitSyntheticMode()` (e o stop()/start() do
    /// `handleForeground()` recriaria de qualquer forma).
    func enterSyntheticMode() {
        guard isRunning, !usingSyntheticSource else { return }
        usingSyntheticSource = true
        FrameLogger.shared.logEvent("MirrorVideoPipeline: entrando em modo sintético (mapa) — app em background com navegação ativa")
        rebuildCompressionSession(softwareEncoder: true)
    }

    /// Idempotente — seguro chamar mesmo se nunca tiver entrado em modo sintético.
    func exitSyntheticMode() {
        guard usingSyntheticSource else { return }
        usingSyntheticSource = false
        FrameLogger.shared.logEvent("MirrorVideoPipeline: saindo do modo sintético (mapa)")
        // Volta pro encoder de hardware (mais eficiente pros ~20fps do ReplayKit). Na
        // volta do background isso é redundante com o stop()/start() do handleForeground()
        // (didBecomeActive vem depois do willEnterForeground), mas é barato e cobre
        // qualquer caminho em que só o exit aconteça.
        if isRunning {
            rebuildCompressionSession(softwareEncoder: false)
        }
    }

    /// Recria o VTCompressionSession no meio de uma sessão de mirror ativa (troca
    /// hardware ↔ software, entrada 23). Encoder novo = SPS/PPS potencialmente diferentes
    /// e nenhum frame de referência válido — zera o cache de parameter sets, esvazia a
    /// fila e força IDR no próximo encode (o `handleEncodedSample` re-embute SPS+PPS
    /// novos antes do keyframe, que é como o painel espera receber mudança de codec).
    private func rebuildCompressionSession(softwareEncoder: Bool) {
        setUpCompressionSession(softwareEncoder: softwareEncoder)
        cachedParameterSets = nil
        pendingFrames.removeAll()
        hasDeliverableKeyframe = false
        forceKeyframeOnNextEncode = true
    }

    /// Alimenta um frame sintético (desenhado 100% em CPU pelo `MapFrameSource`, Fase 2
    /// Degrau A) no MESMO `VTCompressionSession` que o ReplayKit usa — o resultado passa
    /// pelo mesmo callback/`enqueue()`/`pendingFrames` de sempre, então a porta 10920 não
    /// precisa saber a origem do frame. Só aceita quando `usingSyntheticSource` está
    /// ligado (`enterSyntheticMode()`); chamadas fora disso são ignoradas.
    ///
    /// FASE 2 / CPU-ONLY (entrada 22): a versão anterior usava `ciContext.render` pra
    /// copiar a imagem no `CVPixelBuffer` — mas o `ciContext` é Metal (GPU), restrito em
    /// background, exatamente o problema que matou o `MKMapSnapshotter` no 20º teste. O
    /// caminho sintético agora escreve no buffer via `CGContext` direto sobre a memória
    /// (CPU puro). O ÚNICO elo com risco de background que resta é o próprio
    /// VTCompressionSession (encoder de hardware) — é o spike da Fase 2: se o encode
    /// falhar bloqueado, os logs de status abaixo + `handleEncodeCallbackFailure` dizem
    /// exatamente onde e com que código (aí o plano B é encoder de software).
    ///
    /// Cadência 5fps (ver `MapFrameSource.frameInterval`).
    ///
    /// Entrada 34 — CORREÇÃO DA TAXA DO MODO BLOQUEADO: até a 0.33 cada chamada forçava um
    /// keyframe E o timestamp avançava 1s "virtual" por frame (resquício da época de 1fps).
    /// A 5fps o rate control enxergava 1 frame/s e dava a CADA frame o orçamento de um
    /// segundo inteiro: os logs de 17, 23, 24 e 29/09 mostram keyframes de 113–198 KB a
    /// ~4–5 fps ≈ 5–6 Mbps no WiFi (4× o teto de 1,5 Mbps; em foreground o mesmo mapa
    /// sai em P-frames de ~1 KB). Agora: timestamp do relógio real (o rate control vê os
    /// 5fps verdadeiros), P-frames entre IDRs periódicos (`MaxKeyFrameInterval` do modo
    /// sintético, 2s) e IDR forçado só quando precisa (início, troca de encoder, estouro
    /// de fila, decoder novo do painel) — mesma política do caminho ReplayKit.
    /// Mesma contrapressão do caminho ReplayKit: com a fila cheia (painel parou de puxar —
    /// WiFi engasgado ou sessão morrendo), não vale codificar um frame que o próximo
    /// estouro de fila descartaria. Entrada 34 (revisão): o `MapFrameSource` consulta isto
    /// ANTES de desenhar — antes desenhava o frame inteiro pra ele ser jogado fora aqui.
    func shouldSkipSyntheticFrameForBackpressure() -> Bool {
        guard !forceKeyframeOnNextEncode && pendingFrames.count >= Self.maxQueuedFrames else { return false }
        backpressureSkipCount += 1
        if backpressureSkipCount == 1 || backpressureSkipCount % 30 == 0 {
            FrameLogger.shared.logEvent("MirrorVideoPipeline: pulando frame sintético por contrapressão (fila cheia, painel não está puxando) — \(backpressureSkipCount) pulos nesta sessão")
        }
        return true
    }

    func feedSyntheticFrame(_ image: UIImage) {
        guard isRunning, usingSyntheticSource, let session = compressionSession,
              let pool = pixelBufferPool else { return }
        if shouldSkipSyntheticFrameForBackpressure() { return }
        guard let cgImage = image.cgImage else {
            FrameLogger.shared.logEvent("MirrorVideoPipeline: feedSyntheticFrame — UIImage sem CGImage, frame descartado")
            return
        }

        var outputBuffer: CVPixelBuffer?
        _ = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outputBuffer)
        guard let bufferToEncode = outputBuffer else { return }

        // Cópia CPU-only pro pixel buffer BGRA (pool criado com kCVPixelFormatType_32BGRA
        // = premultipliedFirst + byteOrder32Little no vocabulário do CGContext). O draw
        // estica pro tamanho alvo se precisar (o MapFrameSource já desenha no tamanho
        // certo, então normalmente é 1:1).
        CVPixelBufferLockBaseAddress(bufferToEncode, [])
        guard let base = CVPixelBufferGetBaseAddress(bufferToEncode) else {
            CVPixelBufferUnlockBaseAddress(bufferToEncode, [])
            return
        }
        guard let cgContext = CGContext(
            data: base,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(bufferToEncode),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            CVPixelBufferUnlockBaseAddress(bufferToEncode, [])
            FrameLogger.shared.logEvent("MirrorVideoPipeline: feedSyntheticFrame — falha ao criar CGContext sobre o pixel buffer, frame descartado")
            return
        }
        cgContext.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        CVPixelBufferUnlockBaseAddress(bufferToEncode, [])

        // Timestamps sintéticos (entrada 34): relógio REAL do host (mesma base de tempo do
        // ReplayKit) — o rate control precisa ver o intervalo verdadeiro entre frames pra
        // repartir o bitrate. Antes avançava 1s "virtual" por frame (ver comentário da
        // função). Garante monotonia estrita (reordering desligado exige PTS crescente).
        var presentationTime = CMClockGetTime(CMClockGetHostTimeClock())
        var frameDuration = CMTime(value: 1, timescale: CMTimeScale(SyntheticVideo.fps))
        if let last = lastAcceptedPresentationTime {
            if CMTimeCompare(presentationTime, last) <= 0 {
                presentationTime = CMTimeAdd(last, CMTime(value: 1, timescale: 1000))
            }
            let delta = CMTimeSubtract(presentationTime, last)
            let deltaSeconds = CMTimeGetSeconds(delta)
            if deltaSeconds > 0.01 && deltaSeconds < 2.0 {
                frameDuration = delta
            }
        }
        lastAcceptedPresentationTime = presentationTime

        frameCounter += 1
        var flags = VTEncodeInfoFlags()
        var frameProperties: CFDictionary?
        if forceKeyframeOnNextEncode {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            forceKeyframeOnNextEncode = false
        }
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: bufferToEncode,
            presentationTimeStamp: presentationTime,
            duration: frameDuration,
            frameProperties: frameProperties,
            sourceFrameRefcon: nil,
            infoFlagsOut: &flags
        )
        // Entrada 23: spike respondido — o 22º teste logou -12903 aqui em TODO frame de
        // background (encoder de hardware invalidado). Agora o modo sintético entra com
        // encoder de software (ver `enterSyntheticMode()`); se MESMO ASSIM a sessão for
        // invalidada (ex.: race na transição, ou iOS < 17.4), recria na hora — a cadência
        // é 1fps, então o custo de recriar por frame no pior caso é aceitável e
        // auto-recupera assim que o OS deixar.
        if status != noErr {
            FrameLogger.shared.logEvent("MirrorVideoPipeline: VTCompressionSessionEncodeFrame (sintético) falhou — status=\(status)")
            // Entrada 34: com P-frames, um frame que falhou quebra a cadeia — o próximo
            // precisa ser IDR (o pedido de IDR, se havia, foi consumido acima).
            forceKeyframeOnNextEncode = true
            if status == kVTInvalidSessionErr {
                FrameLogger.shared.logEvent("MirrorVideoPipeline: sessão de encode inválida no modo sintético — recriando com encoder de software")
                rebuildCompressionSession(softwareEncoder: true)
            }
        }
    }

    /// Chamado pelo handler de `REQ_RV_DATA_NEXT` (cmdType=114, porta 10920) — devolve e
    /// remove o frame mais antigo da fila, se tiver algum pronto. `nil` = painel recebe a
    /// resposta "sem frame" de sempre.
    func nextFrame() -> EncodedFrame? {
        guard !pendingFrames.isEmpty else { return nil }
        lastFrameDeliveredAt = Date() // ver `isActivelyDeliveringVideo`
        return pendingFrames.removeFirst()
    }

    // MARK: - VTCompressionSession

    /// `softwareEncoder: true` = modo sintético/background (entrada 23): pede
    /// explicitamente um encoder NÃO acelerado por hardware — os de hardware são
    /// invalidados pelo iOS quando o app sai de foreground (o -12903 do 22º teste). A
    /// chave `kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder` só
    /// existe no iOS 17.4+; abaixo disso segue com o default e loga (vai falhar em
    /// background como no 22º teste, mas com a evidência certa no log).
    private func setUpCompressionSession(softwareEncoder: Bool = false) {
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }

        var encoderSpec: CFDictionary?
        if softwareEncoder {
            if #available(iOS 17.4, *) {
                encoderSpec = [
                    kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanFalse as Any
                ] as CFDictionary
            } else {
                FrameLogger.shared.logEvent("MirrorVideoPipeline: iOS < 17.4 — sem chave pra pedir encoder de software; seguindo com o default (encode em background deve falhar com -12903)")
            }
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(targetWidth),
            height: Int32(targetHeight),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: mirrorVideoCompressionOutputCallback,
            refcon: refcon,
            compressionSessionOut: &session
        )
        guard status == noErr, let compressionSession = session else {
            FrameLogger.shared.logEvent("MirrorVideoPipeline: VTCompressionSessionCreate falhou (status=\(status), software=\(softwareEncoder))")
            return
        }
        if softwareEncoder {
            FrameLogger.shared.logEvent("MirrorVideoPipeline: VTCompressionSession recriado com encoder de SOFTWARE (modo sintético/background)")
        }

        _ = VTSessionSetProperty(compressionSession, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        _ = VTSessionSetProperty(compressionSession, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        _ = VTSessionSetProperty(compressionSession, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        _ = VTSessionSetProperty(compressionSession, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: targetBitRate))
        // AverageBitRate é só uma META SUAVE — não limita o tamanho de um frame/keyframe
        // individual. Teste de campo de 2026-09-10 viu keyframes de 20-76KB apesar do cap médio
        // de 2Mbps, provavelmente contribuindo pra picos de trabalho (encode + envio TCP) que
        // competem com o BLE pela main thread. DataRateLimits capa qualquer janela de 1s a
        // 1.5x a taxa média configurada — força o encoder a quantizar mais keyframes grandes em
        // vez de deixar o pico passar. 2026-09-10, estabilização do Mirror.
        let dataRateLimits: [NSNumber] = [
            NSNumber(value: Int(Double(targetBitRate) / 8.0 * 1.5)), // bytes por janela
            NSNumber(value: 1), // janela em segundos
        ]
        _ = VTSessionSetProperty(compressionSession, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits as CFArray)
        if softwareEncoder {
            // Entrada 34: o encoder de software só é usado no modo sintético (celular
            // bloqueado, `MapFrameSource` a `SyntheticVideo.fps`) — informa o fps REAL e
            // pede IDR a cada `keyFrameIntervalSeconds` (P-frames no meio). Antes herdava
            // os 20fps do ReplayKit e todo frame era IDR forçado (ver `feedSyntheticFrame`).
            let keyFrameEvery = Int((Double(SyntheticVideo.fps) * SyntheticVideo.keyFrameIntervalSeconds).rounded())
            _ = VTSessionSetProperty(compressionSession, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: SyntheticVideo.fps))
            _ = VTSessionSetProperty(compressionSession, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: keyFrameEvery))
            _ = VTSessionSetProperty(compressionSession, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: SyntheticVideo.keyFrameIntervalSeconds))
        } else {
            _ = VTSessionSetProperty(compressionSession, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: targetFPS))
            _ = VTSessionSetProperty(compressionSession, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: targetFPS * 2))
        }
        _ = VTCompressionSessionPrepareToEncodeFrames(compressionSession)

        self.compressionSession = compressionSession

        let poolAttrs: [String: Any] = [:]
        let pixelAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: targetWidth,
            kCVPixelBufferHeightKey as String: targetHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        var pool: CVPixelBufferPool?
        _ = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, pixelAttrs as CFDictionary, &pool)
        pixelBufferPool = pool
    }

    /// Redimensiona (stretch simples, sem preservar aspect ratio — ver comentário no topo do
    /// arquivo) o buffer nativo do ReplayKit pro tamanho negociado com o painel, sobrepõe um
    /// overlay de debug (contador de frame + timestamp, ver `overlayImage(text:)`/
    /// `frameCounter`) e manda pro encoder. 2026-09-10: passa a sempre alocar um buffer novo
    /// do `pixelBufferPool` (antes só fazia isso quando precisava redimensionar) — o overlay
    /// precisa desenhar em cima de ALGUM buffer, e não dá pra escrever de volta no buffer
    /// original da ReplayKit (ela pode reusar/ter referência interna a ele).
    private func encode(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        // Em modo sintético (celular bloqueado, ver `enterSyntheticMode()`), ignora
        // qualquer frame que ainda chegue do handler do ReplayKit — a fonte de verdade
        // agora é `feedSyntheticFrame`. Na prática o SO já deve ter parado de invocar o
        // handler do ReplayKit em background, mas essa guarda evita misturar as duas
        // fontes no raro caso de uma race na transição foreground/background.
        guard isRunning, !usingSyntheticSource, let session = compressionSession else { return }
        // Entrada 34: prova de vida da captura pro `handleForeground()` (antes do throttle
        // de FPS e da contrapressão — o que interessa é o ReplayKit estar entregando).
        lastReplayKitBufferAt = Date()

        // ACHADO no log do teste de campo 2026-09-10: a ReplayKit chama esse handler no
        // ritmo NATIVO de captura da tela (bem mais rápido que os ~20fps negociados) — o
        // `duration`/`targetFPS` passados pro VTCompressionSession são só metadado de
        // rate-control, não throttling de verdade. Resultado: a fila de `pendingFrames`
        // estourava (>3 quadros) a cada ~66ms de forma sustentada (615 vezes numa sessão de
        // 3.5min), forçando um keyframe novo quase a cada frame — cada um ~30KB em vez de
        // inter-frames de <1KB, o que (a) destrói a razão de compressão (piora a qualidade
        // mesmo com o fix de eviction) e (b) sobrecarrega a CPU de encode continuamente, o
        // que é a suspeita mais forte agora pro NOVO tipo de erro visto nesse teste —
        // `CBErrorDomain code=6` ("connection has timed out") — a app pode estar demorando
        // demais pra atender o runloop do BLE enquanto codifica keyframe atrás de keyframe.
        // Fix: descarta (não codifica) frames que chegam antes do intervalo nominal de
        // `targetFPS` — a ReplayKit continua entregando rápido, a gente só ignora o excesso.
        let duration = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
        if let last = lastAcceptedPresentationTime {
            let deltaSeconds = CMTimeGetSeconds(CMTimeSubtract(presentationTime, last))
            // 2026-09-10: descontinuidade de timestamp (presentationTime andou pra trás, ou
            // pulou tanto pra frente que não faz sentido como frame nativo da ReplayKit) —
            // ANTES disso, um valor anômalo travava `lastAcceptedPresentationTime` num patamar
            // alto pra sempre: toda comparação seguinte dava "cedo demais" e o encode parava de
            // vez, silenciosamente (sem log nenhum). Hipótese principal pro stall de ~55s visto
            // no teste de campo 2026-09-10 (ver ESTADO_DO_PROJETO.md seção 7.9 item "(10)").
            // Reseta em vez de confiar cegamente na comparação, e loga os dois casos (volta no
            // tempo, ou gap grande = pipeline travou e se recuperou sozinho) pra dar visibilidade
            // no próximo teste de campo.
            if deltaSeconds < 0 {
                FrameLogger.shared.logEvent(String(format: "MirrorVideoPipeline: presentationTime andou pra trás (%.3fs) — resetando throttle de FPS pra não travar o encode", deltaSeconds))
                lastAcceptedPresentationTime = nil
            } else if deltaSeconds > 2.0 {
                FrameLogger.shared.logEvent(String(format: "MirrorVideoPipeline: gap grande entre frames aceitos (%.2fs) — pipeline pode ter travado e se recuperou", deltaSeconds))
            } else if CMTimeCompare(CMTimeSubtract(presentationTime, last), duration) < 0 {
                return
            }
        }
        lastAcceptedPresentationTime = presentationTime

        // 2026-09-10, mitigação do "estouro de fila" crônico visto no teste de campo (ver
        // `enqueue(_:)`): se a fila já está no teto e não estamos no meio de forçar um keyframe
        // novo (que reseta a fila de qualquer forma), não vale a pena gastar CPU compondo +
        // codificando um frame que só ia ser descartado pelo próximo estouro — o painel
        // (cmdType=114) puxa bem mais devagar (~300-500ms) do que a gente codifica (~50ms), e
        // o overflow crônico forçava keyframe atrás de keyframe (20-76KB cada), piorando tanto
        // a qualidade quanto a carga de CPU. Aqui a gente simplesmente espera o painel abrir
        // espaço (via `nextFrame()`) antes de codificar o próximo.
        if !forceKeyframeOnNextEncode && pendingFrames.count >= Self.maxQueuedFrames {
            backpressureSkipCount += 1
            if backpressureSkipCount == 1 || backpressureSkipCount % 30 == 0 {
                FrameLogger.shared.logEvent("MirrorVideoPipeline: pulando encode por backpressure (fila cheia, painel puxando mais devagar que a gente codifica) — \(backpressureSkipCount) pulos nesta sessão")
            }
            return
        }

        let sourceWidth = CVPixelBufferGetWidth(pixelBuffer)
        let sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard sourceWidth > 0, sourceHeight > 0 else { return }

        guard let pool = pixelBufferPool else { return }
        var outputBuffer: CVPixelBuffer?
        _ = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outputBuffer)
        guard let bufferToEncode = outputBuffer else { return }

        var sourceImage = CIImage(cvPixelBuffer: pixelBuffer)
        if sourceWidth != targetWidth || sourceHeight != targetHeight {
            let scaleX = CGFloat(targetWidth) / CGFloat(sourceWidth)
            let scaleY = CGFloat(targetHeight) / CGFloat(sourceHeight)
            sourceImage = sourceImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        }

        // Overlay de debug (contador de frame + timestamp) burned-in — 2026-09-10, dá
        // confirmação visual direta no painel físico de que o vídeo está sendo
        // decodificado/exibido (ver comentário de `frameCounter` e ESTADO_DO_PROJETO.md
        // seção 7.9). Canto superior esquerdo, 8pt de margem.
        frameCounter += 1
        let overlayText = "#\(frameCounter) t=\(String(format: "%.2f", CMTimeGetSeconds(presentationTime)))s"
        let overlay = Self.overlayImage(text: overlayText)
        let positionedOverlay = overlay.transformed(by: CGAffineTransform(
            translationX: 8,
            y: CGFloat(targetHeight) - overlay.extent.height - 8
        ))
        let composited = positionedOverlay.composited(over: sourceImage)
        ciContext.render(composited, to: bufferToEncode)

        var flags = VTEncodeInfoFlags()
        var frameProperties: CFDictionary?
        if forceKeyframeOnNextEncode {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            forceKeyframeOnNextEncode = false
        }
        _ = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: bufferToEncode,
            presentationTimeStamp: presentationTime,
            duration: duration,
            frameProperties: frameProperties,
            sourceFrameRefcon: nil,
            infoFlagsOut: &flags
        )
    }

    /// Renderiza texto branco sobre fundo preto semi-transparente como uma `CIImage`, pro
    /// overlay de debug (ver `encode(pixelBuffer:presentationTime:)`). `format.scale = 1` é
    /// importante: sem isso o `UIGraphicsImageRenderer` usa a escala da tela do device
    /// (2x/3x), gerando uma imagem com mais pixels do que o `size` (em pontos) pedido — o que
    /// desalinharia a composição, já que o `CIImage` de origem (do `CVPixelBuffer`) está em
    /// espaço de pixels puro, sem noção de "pontos" de UIKit.
    private static func overlayImage(text: String) -> CIImage {
        let font = UIFont.monospacedSystemFont(ofSize: 26, weight: .bold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.white,
            .backgroundColor: UIColor.black.withAlphaComponent(0.55),
        ]
        let attributed = NSAttributedString(string: " \(text) ", attributes: attributes)
        let size = attributed.size()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let rendered = renderer.image { _ in attributed.draw(at: .zero) }
        return CIImage(image: rendered) ?? CIImage.empty()
    }

    // MARK: - Recebendo o resultado codificado (chamado pelo callback C no fim do arquivo)

    /// Spike da Fase 2 (entrada 22): o callback do VTCompressionSession descartava erros em
    /// silêncio (`guard status == noErr ... else { return }` sem log) — se o encoder de
    /// hardware for restrito em background, é AQUI que a evidência apareceria e se perdia.
    /// Amostrado 1º + a cada 10 (o ReplayKit a ~20fps poderia gerar rajadas).
    private var encodeCallbackErrorCount = 0
    private var encoderDropCount = 0
    fileprivate func handleEncodeCallbackFailure(_ status: OSStatus) {
        // Entrada 34 (revisão): o frame não saiu do encoder. Se era o IDR pedido (ou a fila
        // está sem keyframe base), pede outro JÁ — senão o painel esperava o IDR periódico
        // (até 2s de imagem parada) com `awaitingRequestedKeyframe` ligado descartando tudo.
        if awaitingRequestedKeyframe || !hasDeliverableKeyframe {
            forceKeyframeOnNextEncode = true
        }
        // status == noErr sem sampleBuffer = o encoder DESCARTOU o frame (real-time sob
        // carga) — não é erro; loga à parte, amostrado.
        if status == noErr {
            encoderDropCount += 1
            if encoderDropCount == 1 || encoderDropCount % 30 == 0 {
                FrameLogger.shared.logEvent("MirrorVideoPipeline: encoder descartou um frame (sem erro — carga/tempo real), ocorrência nº \(encoderDropCount) (log amostrado 1/30)")
            }
            return
        }
        encodeCallbackErrorCount += 1
        if encodeCallbackErrorCount == 1 || encodeCallbackErrorCount % 10 == 0 {
            FrameLogger.shared.logEvent("MirrorVideoPipeline: callback de encode falhou — status=\(status), ocorrência nº \(encodeCallbackErrorCount) (log amostrado 1/10). Se em background: possível restrição do encoder de hardware (spike Fase 2)")
        }
    }

    fileprivate func handleEncodedSample(_ sampleBuffer: CMSampleBuffer) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        let isKeyframe = Self.isKeyframeSample(sampleBuffer)
        var payload = Data()

        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            if let paramSets = Self.parameterSetsAnnexB(from: formatDesc) {
                cachedParameterSets = paramSets
            }
            if let paramSets = cachedParameterSets {
                payload.append(paramSets)
            }
        }

        guard let nalPayload = Self.annexBPayload(from: dataBuffer) else { return }
        payload.append(nalPayload)

        enqueue(EncodedFrame(data: payload, isKeyframe: isKeyframe))
    }

    /// Confirmado no log do teste de campo de 2026-09-09: dropar só o frame MAIS ANTIGO no
    /// overflow (comportamento antigo) quebra a cadeia de predição H264 — P-frames dependem
    /// sequencialmente uns dos outros, então o painel acaba recebendo P-frames "órfãos" sem
    /// referência válida (o 1º frame que o painel recebeu na sessão já era assim, mandado
    /// ~500ms ANTES do 1º keyframe real ter sido enfileirado). Isso é o que deixou "a tela bem
    /// ruim de ver". Política nova: um keyframe sempre reinicia a fila do zero (ele já é
    /// auto-decodificável, não precisa de nada antes dele); um P-frame só entra na fila se já
    /// existir um keyframe "base" desde o último reset; e se a fila ainda assim estourar
    /// (painel puxando — cmdType=114 — mais devagar do que a gente codifica), descarta tudo e
    /// força um keyframe novo na próxima amostra em vez de deixar a corrupção se arrastar.
    private func enqueue(_ frame: EncodedFrame) {
        if frame.isKeyframe {
            pendingFrames.removeAll()
            pendingFrames.append(frame)
            hasDeliverableKeyframe = true
            awaitingRequestedKeyframe = false
            return
        }
        guard hasDeliverableKeyframe, !awaitingRequestedKeyframe else {
            // P-frame chegou antes de termos um keyframe base (ex.: logo após um flush, ou
            // em voo no encoder quando o painel abriu um decoder novo — `requestKeyframe`)
            // — descarta; o próximo keyframe forçado reabre a fila.
            return
        }
        pendingFrames.append(frame)
        guard pendingFrames.count > Self.maxQueuedFrames else { return }
        pendingFrames.removeAll()
        hasDeliverableKeyframe = false
        forceKeyframeOnNextEncode = true
        // Amostrado (entrada 22): no 21º teste esse log apareceu em rajada (11:09:24-40)
        // e contribuiu pra encher o ring buffer — o fenômeno é crônico por natureza
        // (painel puxa mais devagar que o encode), então contar + amostrar preserva a
        // informação sem o spam.
        queueOverflowCount += 1
        if queueOverflowCount == 1 || queueOverflowCount % 10 == 0 {
            FrameLogger.shared.logEvent("MirrorVideoPipeline: fila de frames estourou (painel puxando mais devagar que o encode) — descartando tudo e forçando keyframe novo (ocorrência nº \(queueOverflowCount), log amostrado 1/10)")
        }
    }

    // MARK: - Conversão AVCC → Annex-B / extração SPS+PPS

    private static func isKeyframeSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let attachments = attachmentsArray.first else {
            return true // sem attachments = "not sync" não marcado = keyframe, convenção do VideoToolbox
        }
        let notSync = attachments[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        return !notSync
    }

    /// Extrai SPS+PPS de um `CMFormatDescription` e monta um blob Annex-B com os dois
    /// (start code + bytes, um atrás do outro) — equivalente ao que `q0.java` (`w()`) monta
    /// no app oficial (ver seção 7.6).
    private static func parameterSetsAnnexB(from formatDescription: CMFormatDescription) -> Data? {
        var count = 0
        var status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDescription, parameterSetIndex: 0, parameterSetPointerOut: nil,
            parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
        )
        guard status == noErr, count > 0 else { return nil }

        var result = Data()
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            )
            guard status == noErr, let pointer else { continue }
            result.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
            result.append(UnsafeBufferPointer(start: pointer, count: size))
        }
        return result.isEmpty ? nil : result
    }

    /// Converte o `CMBlockBuffer` de saída do VideoToolbox — AVCC (cada NAL prefixado por um
    /// `int32` BIG-endian com o tamanho) — pro formato Annex-B (start code `00 00 00 01`) que
    /// o painel espera na porta 10920 (ver seção 7.6). Lê o tamanho manualmente byte a byte
    /// (sem `load(as:)`) pra não depender de alinhamento de memória do ponteiro retornado por
    /// `CMBlockBufferGetDataPointer`.
    private static func annexBPayload(from blockBuffer: CMBlockBuffer) -> Data? {
        var totalLength = 0
        var lengthAtOffset = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &totalLength, dataPointerOut: &dataPointer)
        guard status == noErr, let dataPointer, totalLength > 0, lengthAtOffset == totalLength else { return nil }

        var result = Data()
        result.reserveCapacity(totalLength + 16)
        let bytes = UnsafeRawPointer(dataPointer).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        while offset + 4 <= totalLength {
            let nalLength = (Int(bytes[offset]) << 24) | (Int(bytes[offset + 1]) << 16) | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
            offset += 4
            guard nalLength > 0, offset + nalLength <= totalLength else { break }
            result.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
            result.append(UnsafeBufferPointer(start: bytes + offset, count: nalLength))
            offset += nalLength
        }
        return result.isEmpty ? nil : result
    }
}

/// Callback C do `VTCompressionSession` — PRECISA ser uma função top-level (não pode ser
/// closure capturando contexto, nem método de instância) porque VideoToolbox chama isso via
/// ponteiro de função C puro (`@convention(c)`, inferido automaticamente aqui pela
/// assinatura bater com `VTCompressionOutputCallback`). `refcon` carrega o
/// `Unmanaged<MirrorVideoPipeline>` passado em `VTCompressionSessionCreate` — usamos
/// `passUnretained` na criação (o pipeline é um singleton que nunca desaloca), então aqui é
/// só reconstituir a referência sem dar retain extra.
private func mirrorVideoCompressionOutputCallback(
    outputCallbackRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTEncodeInfoFlags,
    sampleBuffer: CMSampleBuffer?
) {
    guard let refcon = outputCallbackRefCon else { return }
    let pipeline = Unmanaged<MirrorVideoPipeline>.fromOpaque(refcon).takeUnretainedValue()
    guard status == noErr, let sampleBuffer else {
        // Entrada 22 (spike Fase 2): erro de encode não é mais descartado mudo — ver
        // `handleEncodeCallbackFailure`.
        Task { @MainActor in
            pipeline.handleEncodeCallbackFailure(status)
        }
        return
    }
    // Callback do VideoToolbox roda numa queue interna dele, não MainActor — CMSampleBuffer é
    // CF-implicit-bridged (memória gerenciada automaticamente pelo Swift), seguro de capturar
    // no Task e atravessar o salto de actor.
    Task { @MainActor in
        pipeline.handleEncodedSample(sampleBuffer)
    }
}

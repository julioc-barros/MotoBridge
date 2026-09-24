import Foundation
import CoreBluetooth
import Combine
import NetworkExtension
import UIKit
import MotoBridgeProtocol

/// Gerencia a conexão BLE com o painel da Urban 150.
///
/// IMPORTANTE (bug corrigido em 2026-09-08 — app ficava travado em "Procurando
/// painel..." pra sempre): o serviço/característica GATT usados depois de conectar
/// SÃO os validados byte a byte na captura (RELATORIO_PROTOCOLO.md, seção 7.1):
///
///   Serviço GATT:        0000b360-d6d8-c7ec-bdf0-eab1bfc6bcbc
///   Característica GATT: 0000b362-d6d8-c7ec-bdf0-eab1bfc6bcbc  (write/writeWithoutResponse/notify)
///
/// Só que esse UUID de 128 bits NUNCA aparece no pacote de advertisement/scan-response
/// do painel — ele só existe depois que já dá pra conectar (é o service discovery via
/// GATT). O scan original filtrava com `scanForPeripherals(withServices: [serviceUUID])`
/// usando esse mesmo UUID de 128 bits, e por isso nunca achava nada: `didDiscover`
/// nunca era chamado, e a tela ficava em "scanning" indefinidamente.
///
/// Reanalisando o `btsnoop_hci.log` real byte a byte (não só o relatório), o painel
/// (endereço BLE `DD:0D:30:03:BD:B5`) na verdade anuncia:
///   - Nome local: `WSB_EC_BDB5` (mesmo nome que aparece em Configurações → "Connect
///     Bluetooth" no app oficial — confirmado também numa captura de tela real).
///   - UUID de serviço de 16 bits: `6967` (não é um UUID oficial da Bluetooth SIG, só
///     um valor arbitrário que esse chip usa no advertisement — comum em módulos BLE
///     chineses baratos).
/// Por isso o scan agora filtra por esse UUID de 16 bits (`advertisedServiceUUID`), com
/// um fallback pra escanear sem filtro nenhum e casar pelo prefixo do nome, caso o
/// UUID de advertisement mude de firmware pra firmware.
@MainActor
public final class BLEManager: NSObject, ObservableObject {

    public enum ConnectionState: Equatable {
        case idle
        case scanning
        case connecting
        case discoveringServices
        case handshaking
        case connected
        /// 25º teste (entrada 26): o BLE caiu mas a sessão de mirror WiFi segue viva
        /// (painel puxando vídeo ~21 req/s). O painel NÃO re-anuncia BLE enquanto a
        /// sessão de mirror dele vive — escanear aqui é inútil e ainda rouba rádio
        /// 2.4GHz do WiFi que carrega o vídeo. Ficamos neste estado, o piloto continua
        /// vendo o mapa, e só quando a sessão de mirror morrer
        /// (`mirrorSessionRecoveryNeeded`) fazemos o reset completo + scan.
        case connectedMirrorOnly
        case disconnected(reason: String?)
    }

    /// UUID de 16 bits visto no advertisement/scan-response real (btsnoop_hci.log) —
    /// é o que usamos pra filtrar o scan. Diferente do UUID de 128 bits do serviço GATT
    /// (só aparece depois de já estar conectado).
    static let advertisedServiceUUID = CBUUID(string: "6967")
    /// Nome local visto no mesmo advertisement e confirmado em Configurações do app
    /// oficial ("Connect Bluetooth: WSB_EC_BDB5") — usado como fallback de correspondência
    /// caso o scan sem filtro de UUID seja necessário.
    static let expectedNamePrefix = "WSB_EC_"
    // UUIDs GATT confirmados na captura real (usados só depois de conectar)
    static let serviceUUID = CBUUID(string: "0000b360-d6d8-c7ec-bdf0-eab1bfc6bcbc")
    static let characteristicUUID = CBUUID(string: "0000b362-d6d8-c7ec-bdf0-eab1bfc6bcbc")

    // Loga toda transição de estado no FrameLogger — adicionado em 2026-09-08 pra teste de
    // campo mais rico: antes, uma desconexão/falha só mudava essa propriedade, sem deixar
    // rastro no log exportado (o usuário só via os frames TX/RX pararem, sem saber por quê).
    @Published public private(set) var state: ConnectionState = .idle {
        didSet { FrameLogger.shared.logEvent("estado: \(state)") }
    }
    @Published public private(set) var handshakeStatus: Int? = nil

    /// Credenciais do Hotspot Pessoal (digitadas pelo usuário), injetado pelo
    /// `MotoBridgeApp`. Quando configurado e o handshake BLE fecha (status 2), manda
    /// cmd 82 (`ECPWifiBridge.buildAPInfo`) pra tentar subir a ponte WiFi/mirror.
    public var hotspotConfig: HotspotConfig?
    /// Cliente do "identity check" TCP na porta 10930 do painel (ver
    /// ESTADO_DO_PROJETO.md seção 7.1) — conectado assim que o cmd 83 reporta o IP dele.
    public let mirrorBridge = MirrorBridgeClient()
    /// Evita mandar cmd 82 de novo a cada ping de keepalive depois que a ponte já foi
    /// oferecida uma vez nesta sessão de conexão.
    private var didOfferWifiBridge = false
    /// Evita chamar `NEHotspotConfigurationManager.apply` de novo a cada cmd80 com
    /// status=1 (o painel manda esse status repetidamente enquanto espera o celular
    /// entrar no AP dele) — uma tentativa por sessão de conexão.
    private var didAttemptPanelWifiJoin = false
    /// Entrada 33 (achado da revisão): ssid/pwd da última tentativa de join. Se chegar
    /// credencial DIFERENTE (ex.: status 1 traz senha nova depois de uma tentativa com
    /// a credencial salva obsoleta no status -1, ou depois de um "Não conectar" do
    /// usuário), a flag acima é ignorada e tenta de novo — senão a credencial fresca
    /// viraria no-op pela sessão inteira.
    private var lastAttemptedPanelJoin: (ssid: String, pwd: String)?
    /// Modo "rede da moto" (entrada 32): evita reanunciar o IP do celular (cmd 82 com
    /// campo `"ip"`) a cada resposta de keepalive depois que o anúncio já saiu nesta
    /// sessão de conexão. Só é setada quando o envio realmente acontece (se o en0 ainda
    /// não tem IP — usuário não entrou no AP do painel — fica false e tenta de novo no
    /// próximo cmd 80).
    private var didOfferMotoNetBridge = false
    /// Últimas credenciais do AP do painel vistas no cmd 80 status==1 NESTA sessão de
    /// conexão — o `offerMotoNetBridgeIfNeeded` devolve exatamente esse ssid/pwd/auth no
    /// cmd 82 (o painel valida que estamos falando da rede DELE).
    private var lastCarNetInfo: ECPHandshake.CarNetDeviceInfo?
    /// Fallback do identity-check no modo rede da moto: se ~2.5s depois do cmd 82 o
    /// painel não mandar o cmd 83 (com o IP dele), chuta o gateway da faixa do celular
    /// (último octeto → .1 — no AP do painel o gateway É o painel, historicamente
    /// 192.168.13.1). Cancelado assim que o cmd 83 chegar.
    private var motoNetIdentityFallbackTimer: Timer?
    /// Evita logar "aguardando IP no en0" a cada keepalive enquanto o usuário ainda não
    /// entrou na rede do painel — loga uma vez por sessão de conexão.
    private var didLogAwaitingMotoNetIP = false
    /// IP do celular anunciado no último cmd 82 do modo rede da moto — se o IP do en0
    /// mudar depois (ex.: 1º envio saiu com o IP do WiFi de casa e o usuário só então
    /// entrou no AP do painel), o anúncio é refeito com o IP novo.
    private var lastAnnouncedMotoNetIP: String?

    /// true só quando o usuário aperta "Desconectar" de propósito — diferencia isso de
    /// uma queda inesperada (Bug B, ver ESTADO_DO_PROJETO.md seção 7.8) pra saber se deve
    /// tentar reconectar sozinho. Sem isso, cada desconexão no meio do teste de campo exige
    /// o usuário parar a moto e mexer no celular pra apertar "Conectar" nde nvo — o que
    /// pode fazer perder justamente a janela em que o painel mudaria de tela.
    private var userInitiatedDisconnect = false
    /// Timer do reconnect automático — 2026-09-10, ver comentário acima e `didDisconnectPeripheral`.
    private var reconnectTimer: Timer?
    /// Quantas vezes já reconectou sozinho nesta sessão de app — só pra aparecer no log,
    /// ajuda a ver o padrão (ex.: "reconectou 4x em 3min" é o mesmo Bug B de sempre).
    private var autoReconnectCount = 0

    /// Frames C2P (moto -> celular) já reassemblados e prontos pra quem quiser consumir.
    /// Hoje sem assinantes (a camada de telemetria foi removida na entrada 31 — o painel
    /// nunca envia telemetria), mas fica como ponto de extensão barato. Publicado via
    /// Combine pra não travar o BLE thread.
    public let incomingFrames = PassthroughSubject<ECPFrame.Parsed, Never>()

    /// Queue dedicada pro CBCentralManager — 2026-09-08→2026-09-10: antes usava `queue: nil`
    /// (delegate entregue na main queue). Teste de campo de 2026-09-10 mostrou desconexões
    /// (Bug B, ver ESTADO_DO_PROJETO.md seção 7.8/7.9) só durante espelhamento de vídeo ativo,
    /// nunca com BLE ocioso — hipótese principal agora é contenção na MAIN THREAD/MainActor
    /// (CoreImage/VideoToolbox do MirrorVideoPipeline + I/O de rede do MirrorStreamListener
    /// competindo com o processamento BLE pelo mesmo thread único). Dar ao CoreBluetooth uma
    /// queue própria evita que a ENTREGA dos callbacks (didDiscover/didUpdateValueFor/etc.)
    /// fique presa atrás de trabalho pesado de vídeo — cada callback continua saltando pro
    /// MainActor via `Task` logo em seguida (só a entrega inicial muda de thread).
    private let bleQueue = DispatchQueue(label: "com.motobridge.ble", qos: .userInitiated)
    private var centralManager: CBCentralManager!
    private var panelPeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private let assembler = ECPFrameAssembler()
    /// Queue dedicada pro timer de keepalive (cmd80) — ver `startHandshakeLoop()`. Trocado de
    /// `Timer` (dependia do RunLoop da main thread, que pode ficar ocupado ou entrar em modos
    /// que atrasam timers) pra `DispatchSourceTimer` numa queue própria — 2026-09-10,
    /// estabilização do Mirror.
    private let handshakeQueue = DispatchQueue(label: "com.motobridge.ble.handshake", qos: .userInitiated)
    private var handshakeTimerSource: DispatchSourceTimer?
    /// Timer de fallback: se depois de X segundos filtrando pelo UUID de 16 bits
    /// (`advertisedServiceUUID`) nada aparecer, reescaneia sem filtro nenhum e casa
    /// pelo prefixo do nome (`expectedNamePrefix`). Existe pra cobrir o caso de uma
    /// variante de firmware que anuncie um UUID diferente.
    private var fallbackScanTimer: Timer?
    /// true depois que já demos `stopScan()`/conectamos, pra não disparar o fallback
    /// à toa se o achado já aconteceu bem na hora.
    private var didFindPeripheral = false
    /// true enquanto o scan atual está filtrando por `advertisedServiceUUID` (fase 1);
    /// false depois que caiu pro fallback sem filtro (fase 2), quando passamos a exigir
    /// o match por prefixo de nome em vez de confiar no filtro do CoreBluetooth.
    private var isUUIDFilteredScan = false

    /// Identificador estável do celular, mandado no COMMAND_EC_BTP_CLIENT_INFO (48).
    /// Gerar uma vez e persistir (ex.: UserDefaults) em vez de recriar a cada sessão.
    public var phoneID: String

    /// Task estendida do iOS pra sobreviver um pouco mais em background — adicionado em
    /// 2026-09-08 porque o teste que o usuário vai fazer a seguir (trocar pro app
    /// Ajustes/Wi-Fi mantendo o MotoBridge conectado) manda o app pro background bem na
    /// hora em que mais importa o keepalive (Timer com cmd80) continuar rodando. Sem
    /// isso, o iOS pode suspender o app quase imediatamente e a BLE cai sozinha — o que já
    /// bateu com os "connection has timed out unexpectedly" vistos nos logs anteriores.
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    /// Referência global fraca pra essa (única) instância do BLEManager — setada no fim
    /// de `init`. Diferente de `FrameLogger.shared`/`MirrorStreamListener.shared`/etc.
    /// (singletons "de verdade", com `init()` sem parâmetros), `BLEManager` precisa do
    /// `phoneID` no init e é dono de estado que só faz sentido existir uma vez (é criado
    /// como `@StateObject` em `MotoBridgeApp.init()`). Esse `shared` é só um ponto de
    /// acesso pra essa mesma instância única, pra permitir que camadas sem referência
    /// direta a ela (ex.: `MirrorStreamListener`, que detecta quedas de conexão do mirror
    /// via keepalive mas não tem — e não deveria precisar ter — uma referência ao
    /// `BLEManager` injetada) consigam disparar `reconnectMirrorBridge()` quando
    /// necessário. Ver ESTADO_DO_PROJETO.md, changelog "(15)".
    public private(set) static weak var shared: BLEManager?

    /// Último IP do painel reportado pelo cmd 83 (`networkInterfaceReport`) nesta sessão
    /// de conexão BLE — antes só existia como `let ip` local dentro do callback que trata
    /// esse frame; persistir aqui é o que permite `reconnectMirrorBridge()` reconectar o
    /// mirror bridge sem precisar esperar um novo cmd 83 do painel.
    private var lastKnownPanelIP: String?
    /// Timestamp da última tentativa de recuperação do mirror bridge — ver
    /// `reconnectMirrorBridge()`. Evita disparar reconexões em rajada quando as 3 portas
    /// de mirror (10920/10921/10922) falham quase juntas (mesma causa raiz).
    private var lastMirrorReconnectAttempt: Date?
    private static let mirrorReconnectMinInterval: TimeInterval = 5.0

    /// Conta os disparos do timer de handshake (a cada 3s) — usado só pra decidir quando
    /// PULAR o envio do cmd 80 (ver `handshakeSkipDivisorWhileMirroring`), não pra nada
    /// além disso.
    private var handshakeTickCount = 0

    /// Escalada do scan (25º teste, entrada 26): se um scan roda `scanEscalationTimeout`
    /// sem achar o painel E os listeners de mirror ainda estão abertos, o painel
    /// provavelmente está preso numa sessão de mirror "zumbi" conosco (ele não re-anuncia
    /// BLE enquanto acha que a sessão vive — no 25º teste o scan rodou 10 min em vão e a
    /// única saída foi matar o app). O reset completo fecha as portas → painel derruba a
    /// sessão → volta a anunciar. Roda no máximo 1× por episódio: o próprio reset fecha
    /// os listeners, então a condição `isStarted` nunca é true no scan seguinte.
    private var scanEscalationTimer: Timer?
    private static let scanEscalationTimeout: TimeInterval = 20.0
    /// Bug A (entrada 31, logs 12–15/09): nº de "chutes" já dados na sessão zumbi do
    /// painel durante o scan atual — só pra log (ver `kickZombieMirrorSession`).
    private var zombieKickCount = 0
    /// true durante a janela de ~2.5s em que o chute do Bug A mantém os listeners
    /// reabertos — impede o tick seguinte da escalada de interpretar `isStarted == true`
    /// como "sessão zumbi com listeners abertos" e disparar um reset completo em cima
    /// do próprio chute.
    private var isZombieKickInProgress = false
    /// Guarda de reentrância do `fullResetAndReconnect` (watchdog + janela de graça +
    /// escalada do scan podem pedir reset quase juntos).
    private var isFullResetInProgress = false
    /// Bug B (entrada 31, log 15/09 21:46): timer DEDICADO do rearme do reset completo.
    /// Antes o rearme usava o `reconnectTimer` COMPARTILHADO — `didDisconnectPeripheral`
    /// e `startScan` invalidam/reatribuem esse timer o tempo todo, e quando isso
    /// acontecia antes do clear de 3s rodar, `isFullResetInProgress` ficava presa em
    /// true pra sempre: todo reset seguinte virava no-op ("reset já em andamento") e o
    /// watchdog escalou 15s→50s→85s em `connectedMirrorOnly` com TODAS as portas mortas
    /// sem nunca resetar — o usuário teve que apertar "Reiniciar conexão" na mão.
    private var fullResetRearmTimer: Timer?
    /// Failsafe do Bug B: momento em que o reset atual começou. Se um novo pedido de
    /// reset chegar com a flag ainda true há mais de `fullResetStuckTimeout` (o rearm
    /// inteiro leva 3s — 10s é folga generosa), a flag é considerada órfã e o reset
    /// passa mesmo assim, em vez de ficar bloqueado até intervenção manual.
    private var fullResetStartedAt: Date?
    private static let fullResetStuckTimeout: TimeInterval = 10.0
    /// Momento do último re-convite LEVE (`reconnectMirrorBridge`) disparado pelo
    /// `mirrorSessionRecoveryNeeded`. Se o watchdog reportar a mesma morte de novo dentro
    /// de `lightRecoveryEscalationWindow`, o convite não funcionou → reset completo.
    private var lastLightMirrorRecoveryAt: Date?
    /// > rearme do watchdog (30s) + folga, < tempo de duas mortes independentes típicas.
    private static let lightRecoveryEscalationWindow: TimeInterval = 90.0
    /// 2026-09-10: hipótese nova pro padrão de quedas em rajada (~15s) visto no log do
    /// teste de campo de hoje — contenção de rádio no iPhone entre BLE (handshake a cada
    /// 3s) e o hotspot WiFi carregando vídeo H264 real, os dois no mesmo chip/antena
    /// 2.4GHz. Enquanto o mirror já está entregando vídeo de verdade
    /// (`MirrorVideoPipeline.hasDeliveredVideo`), pula um tick de cada
    /// `handshakeSkipDivisorWhileMirroring`, reduzindo o cmd 80 de a cada 3s pra a cada 6s
    /// (valor=2) nesse período — tenta sobrar mais rádio pro WiFi sem parar de mandar o
    /// keepalive de vez (não sabemos se o painel exige cmd 80 numa cadência mínima pra não
    /// cair a conexão BLE por conta própria — reduzir pela metade em vez de zerar é a
    /// escolha conservadora). EXPERIMENTAL, não validado em campo ainda — se o BLE cair
    /// sozinho mais depois disso, é o primeiro suspeito a reverter.
    private static let handshakeSkipDivisorWhileMirroring = 2

    public init(phoneID: String) {
        self.phoneID = phoneID
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: bleQueue)
        observeAppLifecycle()
        NetworkDiagnostics.shared.start()
        Self.shared = self
    }

    /// Loga toda transição de foreground/background e pede tempo extra de execução ao
    /// entrar em background — ver comentário de `backgroundTask` acima. Não é garantia de
    /// que o BLE sobrevive (o iOS pode revogar antes dos ~30s típicos), mas dá visibilidade
    /// exata, no log exportado, de quando o app foi suspenso — informação que faltava nos
    /// testes de campo anteriores pra diferenciar "painel não responde" de "app foi
    /// suspenso pelo iOS".
    private func observeAppLifecycle() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                FrameLogger.shared.logEvent("app foi para background — estado BLE atual: \(self.state)")
                self.beginBackgroundTask()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                FrameLogger.shared.logEvent("app voltou pro foreground — estado BLE atual: \(self.state)")
                self.endBackgroundTask()
            }
        }
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "motobridge-ble-keepalive") { [weak self] in
            Task { @MainActor in
                FrameLogger.shared.logEvent("background task EXPIROU (iOS revogou o tempo extra) — keepalive BLE pode parar agora")
                self?.endBackgroundTask()
            }
        }
        let remaining = UIApplication.shared.backgroundTimeRemaining
        FrameLogger.shared.logEvent("background task iniciada — tempo estimado restante: \(remaining)s")
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    public func startScan() {
        guard centralManager.state == .poweredOn else { return }
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        userInitiatedDisconnect = false
        state = .scanning
        didFindPeripheral = false
        isUUIDFilteredScan = true
        // Fase 1: filtra pelo UUID de 16 bits realmente visto no advertisement (6967).
        // Diferente do bug antigo, isso NÃO usa o UUID de 128 bits do serviço GATT
        // (esse só existe depois de conectar — ver comentário da classe).
        centralManager.scanForPeripherals(withServices: [Self.advertisedServiceUUID], options: nil)

        // Fase 2 (fallback): se em ~6s a fase 1 não achou nada — por exemplo, uma
        // variante de firmware que anuncie um UUID diferente — reescaneia sem filtro
        // nenhum e casa pelo prefixo do nome local (WSB_EC_) em didDiscover.
        fallbackScanTimer?.invalidate()
        fallbackScanTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.didFindPeripheral else { return }
                // Mesma defesa do `didDiscover` (ver comentário lá, achado no 16º teste) —
                // se `disconnect()` invalidou esse timer bem no instante em que ele ia
                // disparar, essa checagem evita reabrir um scan sem filtro depois que o
                // usuário já pediu pra desconectar.
                guard !self.userInitiatedDisconnect else { return }
                self.isUUIDFilteredScan = false
                self.centralManager.stopScan()
                self.centralManager.scanForPeripherals(withServices: nil, options: nil)
            }
        }

        // Escalada (25º teste + Bug A, entrada 31) — agora REPETITIVA, com dois casos:
        //  1. Listeners ainda abertos (caso original do 25º teste): reset completo, 1×
        //     por episódio (o próprio reset fecha os listeners e invalida este timer).
        //  2. Listeners FECHADOS (scan pós-reset — Bug A, logs 12–15/09): o painel às
        //     vezes NÃO re-anuncia BLE mesmo com nossos listeners fechados — ele segura
        //     a sessão de mirror antiga como zumbi (o FIN/RST da queda provavelmente se
        //     perdeu no mesmo WiFi instável que causou o reset) e o scan roda pra sempre
        //     em "SCAN [sem match]". A escalada antiga exigia `isStarted`, sempre false
        //     aqui, então NUNCA disparava de novo. Agora: chuta a sessão zumbi
        //     (`kickZombieMirrorSession`) a cada tick, quantas vezes precisar.
        scanEscalationTimer?.invalidate()
        zombieKickCount = 0
        scanEscalationTimer = Timer.scheduledTimer(withTimeInterval: Self.scanEscalationTimeout, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .scanning, !self.didFindPeripheral,
                      !self.userInitiatedDisconnect, !self.isZombieKickInProgress else { return }
                if MirrorStreamListener.shared.isStarted {
                    self.fullResetAndReconnect(reason: "scan sem achados por \(Int(Self.scanEscalationTimeout))s com listeners de mirror ainda abertos — painel provavelmente preso em sessão zumbi")
                } else {
                    self.kickZombieMirrorSession()
                }
            }
        }
    }

    /// Bug A (entrada 31): "chute" na sessão de mirror zumbi que o painel segura após um
    /// reset completo. Reabre os listeners por ~2.5s — o painel, que acha a sessão viva,
    /// reconecta as portas na hora — e fecha de novo, agora com FIN/RST entregues em
    /// conexões recém-estabelecidas → o painel derruba a sessão zumbi e volta a anunciar
    /// BLE. Sem isso, o campo mostrou scans infinitos que só o kill do app resolvia.
    private func kickZombieMirrorSession() {
        zombieKickCount += 1
        isZombieKickInProgress = true
        FrameLogger.shared.logEvent("Bug A: scan sem achados e listeners fechados — chute #\(zombieKickCount) na sessão zumbi (reabrindo listeners por 2.5s pra entregar o RST e forçar o painel a re-anunciar BLE)")
        MirrorStreamListener.shared.start()
        Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isZombieKickInProgress = false
                // Se o usuário desconectou ou o scan já achou/conectou nesse meio tempo,
                // não mexe nos listeners (disconnect() já os fechou; se conectou, o cmd 83
                // vai reaproveitá-los — start() é idempotente).
                guard !self.userInitiatedDisconnect, self.state == .scanning else { return }
                MirrorStreamListener.shared.stop()
                FrameLogger.shared.logEvent("Bug A: chute #\(self.zombieKickCount) concluído — listeners fechados de novo; scan segue rodando")
            }
        }
    }

    public func disconnect() {
        FrameLogger.shared.logEvent("BLEManager.disconnect() chamado — call stack: "
            + Thread.callStackSymbols.prefix(6).joined(separator: " | "))
        userInitiatedDisconnect = true
        // 2026-09-10, análise do 16º teste de campo: achado um bug real — se um scan já
        // estivesse rodando (ex.: auto-reconnect disparado por uma queda espontânea de BLE
        // logo antes do usuário tocar "Desconectar"), esse método nunca dava `stopScan()`.
        // `didDiscover` continuava disparando, achava o painel de novo e reconectava — o app
        // ignorava a intenção explícita do usuário de desconectar (log do 16º teste:
        // 17:12:02.623 usuário tocou Desconectar, mas o app reconectou sozinho em 17:12:09.866
        // e voltou a espelhar vídeo). `stopScan()` é idempotente/seguro mesmo se não tiver
        // scan rolando.
        centralManager.stopScan()
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        fallbackScanTimer?.invalidate()
        fallbackScanTimer = nil
        scanEscalationTimer?.invalidate()
        scanEscalationTimer = nil
        fullResetRearmTimer?.invalidate()
        fullResetRearmTimer = nil
        isFullResetInProgress = false
        fullResetStartedAt = nil
        isZombieKickInProgress = false
        lastLightMirrorRecoveryAt = nil
        handshakeTimerSource?.cancel()
        handshakeTimerSource = nil
        didOfferWifiBridge = false
        didAttemptPanelWifiJoin = false
        lastAttemptedPanelJoin = nil
        didOfferMotoNetBridge = false
        didLogAwaitingMotoNetIP = false
        lastAnnouncedMotoNetIP = nil
        lastCarNetInfo = nil
        motoNetIdentityFallbackTimer?.invalidate()
        motoNetIdentityFallbackTimer = nil
        lastKnownPanelIP = nil
        lastMirrorReconnectAttempt = nil
        handshakeTickCount = 0
        mirrorBridge.disconnect()
        MirrorStreamListener.shared.stop()
        if let peripheral = panelPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
    }

    /// Reexecuta o mesmo "convite" que originalmente tirou o painel da tela de QR (abrir
    /// os listeners de mirror + reconectar o identity-check na porta 10930) — chamado por
    /// `MirrorStreamListener` quando o keepalive detecta que uma conexão de mirror morreu
    /// enquanto o `MirrorVideoPipeline` ainda está rodando (ver ESTADO_DO_PROJETO.md,
    /// changelog "(15)"). Antes disso, o app só DETECTAVA a queda (fix do keepalive,
    /// "(13)"/"(14)") mas nunca tentava se recuperar — o vídeo ficava congelado até o
    /// usuário desconectar/reconectar o BLE manualmente (caso real: teste #16, 59.8s
    /// parado no ciclo 2).
    ///
    /// Debounced (`mirrorReconnectMinInterval`): se as 3 portas de mirror caírem quase
    /// juntas (mesma causa raiz — ex. app foi suspenso, WiFi caiu), só a primeira chamada
    /// dispara de fato uma tentativa; as demais dentro da janela de debounce são
    /// ignoradas, pra não martelar o painel com handshakes de identity-check repetidos.
    public func reconnectMirrorBridge() {
        guard state == .connected else {
            FrameLogger.shared.logEvent("reconnectMirrorBridge: ignorado — BLE não está conectado (estado atual: \(state))")
            return
        }
        guard let ip = lastKnownPanelIP else {
            FrameLogger.shared.logEvent("reconnectMirrorBridge: ignorado — ainda não temos o IP do painel nesta sessão")
            return
        }
        if let last = lastMirrorReconnectAttempt, Date().timeIntervalSince(last) < Self.mirrorReconnectMinInterval {
            FrameLogger.shared.logEvent("reconnectMirrorBridge: ignorado — última tentativa há menos de \(Self.mirrorReconnectMinInterval)s (debounce)")
            return
        }
        lastMirrorReconnectAttempt = Date()
        FrameLogger.shared.logEvent("reconnectMirrorBridge: mirror caiu com BLE ainda conectado — reabrindo listeners e reconectando identity-check em \(ip)")
        MirrorStreamListener.shared.start()
        mirrorBridge.connect(toPanelIP: ip)
    }

    /// Ponto único de decisão quando a sessão de MIRROR morre (chamado pelo watchdog de
    /// silêncio e pela janela de graça do `MirrorStreamListener` — 25º teste, entrada 26).
    /// Com BLE ainda conectado, o re-convite leve (`reconnectMirrorBridge`) resolve; sem
    /// BLE, aquele caminho era um beco sem saída (guard `state == .connected`) — agora cai
    /// no reset completo, que fecha os listeners pra forçar o painel a re-anunciar BLE.
    /// Botão "Reiniciar conexão" da UI (25º teste: no campo faltava um botão que fizesse
    /// o equivalente a matar o app — este é ele). Limpa a intenção de desconectar (o
    /// usuário está pedindo pra RECONECTAR) antes de disparar o reset completo.
    public func userRequestedFullRestart() {
        FrameLogger.shared.logEvent("UI: usuário tocou \"Reiniciar conexão\"")
        userInitiatedDisconnect = false
        isFullResetInProgress = false
        fullResetStartedAt = nil
        fullResetAndReconnect(reason: "pedido manual do usuário (Reiniciar conexão)")
    }

    public func mirrorSessionRecoveryNeeded(reason: String) {
        FrameLogger.shared.logEvent("mirrorSessionRecoveryNeeded: \(reason) — estado BLE atual: \(state)")
        // Escalada: se o re-convite leve já foi tentado há pouco e o watchdog está
        // reportando a MESMA morte de novo (rearme de 30s), o convite não surtiu efeito —
        // vai direto pro reset completo em vez de re-convidar pra sempre.
        if state == .connected {
            if let last = lastLightMirrorRecoveryAt,
               Date().timeIntervalSince(last) < Self.lightRecoveryEscalationWindow {
                FrameLogger.shared.logEvent("mirrorSessionRecoveryNeeded: re-convite leve há \(Int(Date().timeIntervalSince(last)))s não ressuscitou a sessão — ESCALANDO pro reset completo")
                lastLightMirrorRecoveryAt = nil
                fullResetAndReconnect(reason: "escalada: re-convite leve falhou (\(reason))")
            } else {
                lastLightMirrorRecoveryAt = Date()
                reconnectMirrorBridge()
            }
        } else {
            fullResetAndReconnect(reason: reason)
        }
    }

    /// O "matar o app sem matar o app" (25º teste): no campo, a única forma de recuperar
    /// era fechar o app inteiro — porque isso fecha os listeners TCP, o painel percebe a
    /// sessão de mirror morta, desiste dela e VOLTA a anunciar BLE. Este método reproduz
    /// exatamente esse efeito por dentro: fecha listeners + identity-check, zera todo o
    /// estado de sessão e recomeça o scan do zero após uma pausa curta (dando tempo do
    /// painel processar a queda e reabrir o advertisement).
    public func fullResetAndReconnect(reason: String) {
        guard !userInitiatedDisconnect else {
            FrameLogger.shared.logEvent("fullResetAndReconnect: ignorado — usuário pediu desconexão")
            return
        }
        if isFullResetInProgress {
            // Failsafe do Bug B (entrada 31): se a flag está presa há mais que o ciclo
            // inteiro de rearme (3s + folga), o timer de rearme morreu no caminho — a
            // flag é órfã. Ignorar a guarda aqui é o que evita o cenário do log 15/09
            // 21:46 (todas as portas mortas, watchdog reportando, e cada reset virando
            // no-op até o usuário resetar na mão).
            if let startedAt = fullResetStartedAt,
               Date().timeIntervalSince(startedAt) > Self.fullResetStuckTimeout {
                FrameLogger.shared.logEvent("fullResetAndReconnect: flag de reset presa há \(Int(Date().timeIntervalSince(startedAt)))s (rearme nunca rodou?) — flag órfã, IGNORANDO a guarda e resetando mesmo assim")
            } else {
                FrameLogger.shared.logEvent("fullResetAndReconnect: ignorado — reset já em andamento")
                return
            }
        }
        isFullResetInProgress = true
        fullResetStartedAt = Date()
        FrameLogger.shared.logEvent("fullResetAndReconnect: RESET COMPLETO — \(reason). Fechando listeners de mirror (painel vai derrubar a sessão e re-anunciar BLE), zerando estado de sessão e reescaneando em 3s")
        centralManager.stopScan()
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        fallbackScanTimer?.invalidate()
        fallbackScanTimer = nil
        scanEscalationTimer?.invalidate()
        scanEscalationTimer = nil
        handshakeTimerSource?.cancel()
        handshakeTimerSource = nil
        MirrorStreamListener.shared.stop()
        mirrorBridge.disconnect()
        didOfferWifiBridge = false
        didAttemptPanelWifiJoin = false
        lastAttemptedPanelJoin = nil
        didOfferMotoNetBridge = false
        didLogAwaitingMotoNetIP = false
        lastAnnouncedMotoNetIP = nil
        lastCarNetInfo = nil
        motoNetIdentityFallbackTimer?.invalidate()
        motoNetIdentityFallbackTimer = nil
        lastKnownPanelIP = nil
        lastMirrorReconnectAttempt = nil
        lastLightMirrorRecoveryAt = nil
        handshakeTickCount = 0
        handshakeStatus = nil
        if let peripheral = panelPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
            panelPeripheral = nil
            writeCharacteristic = nil
        }
        state = .disconnected(reason: "reset completo: \(reason)")
        // Bug B (entrada 31): rearme num timer DEDICADO — o `reconnectTimer`
        // compartilhado era invalidado/reatribuído por `didDisconnectPeripheral`/
        // `startScan` antes do clear rodar, deixando `isFullResetInProgress` presa.
        fullResetRearmTimer?.invalidate()
        fullResetRearmTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isFullResetInProgress = false
                self.fullResetStartedAt = nil
                guard !self.userInitiatedDisconnect else { return }
                self.startScan()
            }
        }
    }

    /// Modo HOTSPOT (fluxo antigo, entradas 28–31): manda cmd 82 com as credenciais do
    /// Hotspot Pessoal assim que o handshake BLE fecha (status 2) — uma vez por conexão.
    /// O painel deve responder com cmd 83 (`networkInterfaceReport`), tratado em
    /// `didUpdateValueFor`, que dispara a conexão do `mirrorBridge` na porta 10930.
    /// Entrada 32: só roda quando `bridgeMode == .hotspot` — no modo padrão (rede da
    /// moto) quem cuida do cmd 82 é `offerMotoNetBridgeIfNeeded`.
    private func offerWifiBridgeIfNeeded() {
        guard hotspotConfig?.bridgeMode == .hotspot else { return }
        guard !didOfferWifiBridge, let config = hotspotConfig, config.isConfigured else { return }
        didOfferWifiBridge = true
        let info = ECPWifiBridge.APInfo(auth: "WPA2", ssid: config.ssid, pwd: config.password, ip: nil)
        if let apInfoFrame = try? ECPWifiBridge.buildAPInfo(info) {
            send(apInfoFrame)
        }
    }

    /// Modo REDE DA MOTO (entrada 32, padrão) — réplica do fluxo "connectByAp" do app
    /// oficial (`WifiNetworkOwner.tryConnectToServer`, achado na análise do APK): o
    /// CELULAR entra no AP do painel (`AP630_BDB5`/`88888888`, anunciado no cmd 80
    /// status==1) e então anuncia o próprio IP nessa rede via cmd 82 (campo `"ip"` do
    /// `buildAPInfo` — o app oficial manda exatamente isso, capturado como
    /// `"ip":"192.168.49.1"`). Com o IP em mãos o painel sabe onde estão os servidores
    /// TCP do celular (10920/21/22) e conecta de volta.
    ///
    /// Por que isso resolve a queda crônica: a rede do painel não depende de internet —
    /// diferente do Hotspot Pessoal, que o iOS derruba sozinho sem rede celular (NWError
    /// 49 "Can't assign requested address" nos logs de 12–15/09 e 17–23/09, entrada 57).
    ///
    /// Chamado a cada cmd 80 (status 1 ou 2): enquanto o en0 não tiver IP (usuário ainda
    /// fora do AP do painel — NEHotspot falha com code 8 no sideload grátis, então o
    /// join costuma ser manual em Ajustes), não seta a flag e tenta de novo no próximo
    /// tick. Falso positivo (celular no WiFi de casa) é inofensivo: o painel não alcança
    /// o IP anunciado e continua em status 1; quando o usuário trocar pro AP do painel o
    /// IP do en0 muda, mas aí a sessão BLE continua a mesma — por isso o reanúncio também
    /// acontece se o IP mudar depois do primeiro envio (ver `lastAnnouncedMotoNetIP`).
    private func offerMotoNetBridgeIfNeeded() {
        guard hotspotConfig?.bridgeMode == .motoNet else { return }
        guard let phoneIP = NetworkDiagnostics.currentWiFiIPv4() else {
            if !didLogAwaitingMotoNetIP {
                didLogAwaitingMotoNetIP = true
                let hint = lastCarNetInfo?.ssid ?? hotspotConfig?.panelSSID ?? "AP do painel"
                FrameLogger.shared.logEvent("rede da moto: aguardando IP no en0 — conecte o iPhone no WiFi \"\(hint)\" (Ajustes → Wi-Fi) se o join automático falhar; vou reanunciar sozinho quando o IP aparecer")
            }
            return
        }
        // Reanuncia se ainda não anunciou nesta sessão OU se o IP mudou (ex.: primeiro
        // envio saiu com o IP do WiFi de casa e o usuário só depois entrou no AP do
        // painel — sem isso o painel ficaria com um IP inalcançável pra sempre).
        guard !didOfferMotoNetBridge || phoneIP != lastAnnouncedMotoNetIP else { return }
        let ssid = lastCarNetInfo?.ssid ?? hotspotConfig?.panelSSID ?? ""
        let pwd = lastCarNetInfo?.pwd ?? hotspotConfig?.panelPassword ?? ""
        let auth = lastCarNetInfo?.auth ?? "WPA2"
        let info = ECPWifiBridge.APInfo(auth: auth, ssid: ssid, pwd: pwd, ip: phoneIP)
        // Flags só DEPOIS do build dar certo (achado da revisão independente): se o
        // frame falhar, nada foi anunciado — deixa tentar de novo no próximo cmd 80.
        guard let apInfoFrame = try? ECPWifiBridge.buildAPInfo(info) else {
            FrameLogger.shared.logEvent("rede da moto: buildAPInfo falhou — cmd 82 NÃO enviado (tenta de novo no próximo cmd 80)")
            return
        }
        didOfferMotoNetBridge = true
        lastAnnouncedMotoNetIP = phoneIP
        FrameLogger.shared.logEvent("rede da moto: anunciando IP do celular \(phoneIP) via cmd 82 (ssid=\(ssid.isEmpty ? "(desconhecido)" : ssid))")
        // Abre os servidores TCP ANTES do anúncio: o painel pode conectar de volta
        // imediatamente ao processar o cmd 82.
        MirrorStreamListener.shared.start()
        send(apInfoFrame)
        // Fallback do identity-check: o fluxo canônico é o painel responder com cmd 83
        // (IP dele) e aí conectamos na 10930. Se em 2.5s não vier, chuta o gateway da
        // faixa do celular (no AP do painel, o gateway É o painel — historicamente
        // 192.168.13.1).
        motoNetIdentityFallbackTimer?.invalidate()
        motoNetIdentityFallbackTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.lastKnownPanelIP == nil else { return } // cmd 83 já chegou
                var octets = phoneIP.split(separator: ".").map(String.init)
                guard octets.count == 4 else { return }
                octets[3] = "1"
                let guessedIP = octets.joined(separator: ".")
                FrameLogger.shared.logEvent("rede da moto: cmd 83 não chegou em 2.5s — tentando identity-check no gateway presumido \(guessedIP):10930")
                self.mirrorBridge.connect(toPanelIP: guessedIP)
            }
        }
    }

    /// Descoberto em 2026-09-08 (teste de campo + captura do app oficial fazendo
    /// exatamente isso): o painel hospeda seu PRÓPRIO AP WiFi (SSID tipo `AP630_BDB5`,
    /// senha fixa, WPA2) e manda essas credenciais no cmd 80 quando `status == 1` — uma
    /// variante nunca documentada antes (só conhecíamos -1 e 2). A hipótese anterior
    /// (celular sobe hotspot e manda pro painel via cmd 82) estava invertida: quem tem
    /// que entrar na rede é o CELULAR. Isso explica a trava na tela de QR code: sem
    /// entrar nesse AP, o celular nunca tem rota de rede até o IP que o painel reporta
    /// no cmd 83, e o "identity check" TCP na porta 10930 falha silenciosamente sempre.
    /// Ver ECPHandshake.swift (`CarNetDeviceInfo`) e ESTADO_DO_PROJETO.md.
    /// Entrada 33: assinatura mudou de `CarNetDeviceInfo` pra `(ssid:pwd:)` — agora
    /// também é chamada no status -1 com as credenciais SALVAS de sessão anterior
    /// (`HotspotConfig.panelSSID/panelPassword`), sem esperar o painel reofertar o AP.
    private func joinPanelWifiIfNeeded(ssid: String, pwd: String) {
        // Entrada 32: só no modo rede da moto — no modo hotspot o WiFi do iPhone está
        // em modo AP (hospedando o Hotspot Pessoal); entrar no AP do painel derrubaria
        // o próprio hotspot que o painel deveria usar.
        guard hotspotConfig?.bridgeMode == .motoNet else { return }
        guard !ssid.isEmpty, !pwd.isEmpty else { return }
        if didAttemptPanelWifiJoin {
            // Mesmas credenciais da última tentativa → no-op (inclui o caso code 7,
            // "Não conectar": não re-perguntar a cada poll). Credenciais NOVAS (ex.:
            // painel trocou a senha e o status 1 trouxe a fresca) → remove a config
            // antiga do iOS (senha obsoleta persistida) e tenta de novo.
            guard ssid != lastAttemptedPanelJoin?.ssid || pwd != lastAttemptedPanelJoin?.pwd else { return }
            // Remove pela última tentada (cobre troca de SSID, não só de senha); se
            // igual à nova, dá no mesmo.
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: lastAttemptedPanelJoin?.ssid ?? ssid)
            FrameLogger.shared.logEvent("credenciais do AP do painel mudaram — removendo config antiga e tentando de novo")
        }
        didAttemptPanelWifiJoin = true
        lastAttemptedPanelJoin = (ssid, pwd)
        // Diagnóstico (entrada 33): SSIDs que o iOS já tem configurados via NEHotspot.
        // Se o usuário já aceitou o prompt numa sessão anterior, o SSID aparece aqui e
        // o apply abaixo é silencioso (sem novo prompt) — é assim que o app oficial
        // "pergunta uma vez e depois conecta sozinho".
        NEHotspotConfigurationManager.shared.getConfiguredSSIDs { ssids in
            Task { @MainActor in
                FrameLogger.shared.logEvent("NEHotspot: SSIDs já configurados: \(ssids.isEmpty ? "(nenhum)" : ssids.joined(separator: ", "))")
            }
        }
        FrameLogger.shared.logEvent("tentando entrar no AP do painel: ssid=\(ssid) (rede oculta, hidden=true)")
        let configuration = NEHotspotConfiguration(ssid: ssid, passphrase: pwd, isWEP: false)
        configuration.joinOnce = false
        // Entrada 33: o AP do painel é REDE OCULTA — não aparece na lista de WiFi do
        // iPhone (relato do 29º teste). Sem esta flag o iOS procura o SSID só no scan
        // público (beacon), não acha e falha; com ela faz probe dirigido pelo nome.
        // O prompt do sistema "Deseja conectar-se à rede Wi-Fi ...?" é o consent do
        // próprio NEHotspotConfiguration — a mesma UX do app oficial descrita pelo
        // usuário ("me pergunta se desejo conectar e já conecta sozinho").
        // (Revisão da entrada 33: a propriedade chama `hidden` — `hiddenSSID` é o
        // nome do análogo Android e não compila.)
        configuration.hidden = true
        NEHotspotConfigurationManager.shared.apply(configuration) { [weak self] error in
            Task { @MainActor in
                if let error {
                    // Loga também code/domain crus do NSError, não só localizedDescription —
                    // adicionado em 2026-09-08 porque "internal error" (NEHotspotConfigurationError
                    // .internal, code 8) só ficou claro depois de inspecionar o NSError bruto no
                    // 7º teste; com isso no log, futuras tentativas não dependem de reproduzir e
                    // debugar de novo se o erro mudar (ex.: pra "invalid" após a 2ª entitlement).
                    let nsError = error as NSError
                    // Entrada 33 — triagem por código (só no NEHotspotConfigurationErrorDomain):
                    // 13 (alreadyAssociated) = o iPhone JÁ está nesse AP → é sucesso na
                    // prática; sem isso entraria em loop de retry a cada cmd 80.
                    let isHotspotDomain = nsError.domain == NEHotspotConfigurationErrorDomain
                    if isHotspotDomain, nsError.code == 13 {
                        FrameLogger.shared.logEvent("já estava no AP do painel (\(ssid)) — alreadyAssociated (code 13)")
                        self?.offerMotoNetBridgeIfNeeded()
                        return
                    }
                    FrameLogger.shared.logEvent("FALHA ao entrar no AP do painel (\(ssid)): \(error.localizedDescription) [domain=\(nsError.domain) code=\(nsError.code)]")
                    // 7 (userDenied) = usuário tocou "Não conectar" no prompt → NÃO
                    // reseta a flag (senão o prompt voltaria a cada ~3s, no ritmo do
                    // polling do cmd 80). Fica pro fallback manual nesta sessão.
                    if isHotspotDomain, nsError.code == 7 { return }
                    // Demais erros (ex.: 8 internal): deixa tentar de novo no próximo
                    // cmd 80, já que essa tentativa não teve sucesso.
                    self?.didAttemptPanelWifiJoin = false
                } else {
                    FrameLogger.shared.logEvent("entrou (ou já estava) no AP do painel: \(ssid)")
                    // Entrada 33: o DHCP no AP novo pode demorar uns segundos — chama já
                    // (se o en0 ainda não tem IP, só loga "aguardando"; o próximo cmd 80
                    // do polling reanuncia sozinho quando o IP aparecer).
                    self?.offerMotoNetBridgeIfNeeded()
                }
            }
        }
    }

    /// Manda um frame ECP já pronto (ver `ECPFrame.build` / helpers em `ECPNavigation`,
    /// `ECPHandshake` etc.) pra característica de escrita.
    public func send(_ frame: [UInt8]) {
        guard let peripheral = panelPeripheral, let characteristic = writeCharacteristic else { return }
        if let parsed = try? ECPFrame.parse(frame) {
            FrameLogger.shared.log(direction: .tx, command: parsed.command, payload: parsed.payload)
        }
        let data = Data(frame)
        // writeWithoutResponse é o mesmo tipo usado pelo app oficial na captura (ATT
        // opcode 0x52 "Write Command") — mais rápido, sem confirmação por pacote.
        peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
    }

    private func startHandshakeLoop() {
        // Réplica do comportamento observado na captura: um ping (cmd 80) a cada ~poucos
        // segundos até receber status=2; continuar mandando como keepalive depois disso.
        // DispatchSourceTimer numa queue própria (não Timer/RunLoop da main thread) — ver
        // comentário de `handshakeQueue` acima.
        handshakeTimerSource?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: handshakeQueue)
        timer.schedule(deadline: .now(), repeating: 3.0)
        timer.setEventHandler { [weak self] in
            let firedAt = Date()
            Task { @MainActor in
                guard let self else { return }
                // 2026-09-10: mede o atraso entre o timer disparar (na `handshakeQueue`, fora
                // da main thread) e este Task realmente rodar no MainActor — prova direta (ou
                // não) de que as mudanças de estabilização (queues dedicadas pro BLE/mirror,
                // DispatchSourceTimer em vez de Timer/RunLoop) reduziram a contenção do
                // MainActor suspeita como causa do Bug B (ver ESTADO_DO_PROJETO.md seção
                // 7.8/7.9/(7)). Só loga acima de 150ms pra não encher o log com entradas de
                // rotina a cada 3s — o interessante é quando o MainActor demora a pegar o
                // Task, não o caso comum.
                let delay = Date().timeIntervalSince(firedAt)
                if delay > 0.15 {
                    FrameLogger.shared.logEvent(String(format: "keepalive: MainActor demorou %.0fms pra rodar após o timer disparar", delay * 1000))
                }
                self.handshakeTickCount += 1
                // tick==1 sempre manda — cobre o caso de reconexão BLE automática (Bug B)
                // em que o pipeline de vídeo não é parado; sem essa exceção, o primeiro
                // cmd80 pós-reconexão seria pulado, atrasando o status=2 bem na hora em
                // que a reconexão mais precisa dele. Achado da revisão independente.
                // 2026-09-11, análise do 20º teste (entrada 21): trocado
                // `hasDeliveredVideo` (STICKY — `true` pra sempre após o 1º keyframe) por
                // `isActivelyDeliveringVideo` (exige entrega de frame <5s atrás): no 20º
                // teste a cadência ficou reduzida (6s) até em background com ZERO frames
                // entregues — possível contribuinte pro timeout BLE (CBErrorDomain code=6)
                // às 09:56:03. Sem vídeo fluindo de verdade não há contenção de rádio a
                // aliviar — volta pra cadência cheia (3s) sozinho.
                let shouldThrottle = self.handshakeTickCount > 1
                    && MirrorVideoPipeline.shared.isActivelyDeliveringVideo
                    && self.handshakeTickCount % Self.handshakeSkipDivisorWhileMirroring != 0
                if shouldThrottle {
                    FrameLogger.shared.logEvent("keepalive: pulando cmd80 (tick \(self.handshakeTickCount)) — mirror entregando vídeo ATIVAMENTE, reduzindo cadência BLE pra aliviar contenção de rádio")
                } else if let ping = try? ECPHandshake.buildHandshakePing() {
                    self.send(ping)
                }
            }
        }
        timer.resume()
        handshakeTimerSource = timer
    }
}

extension BLEManager: CBCentralManagerDelegate {
    public nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            FrameLogger.shared.logEvent("Bluetooth central state: \(central.state.rawValue)")
            if central.state == .poweredOn {
                // pronto pra escanear quando a UI chamar startScan()
            } else {
                state = .disconnected(reason: "Bluetooth indisponível (\(central.state.rawValue))")
            }
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                            advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        // Se chegou aqui via scan com filtro (fase 1, [advertisedServiceUUID]), já é um
        // match garantido pelo próprio CoreBluetooth. Se chegou via scan sem filtro
        // (fase 2, fallback), só aceitamos se o nome bater com o prefixo esperado —
        // senão ficaríamos conectando em qualquer periférico BLE por perto.
        let matchedByName = name?.hasPrefix(Self.expectedNamePrefix) ?? false
        Task { @MainActor in
            guard !didFindPeripheral else { return }
            // Defesa extra além do `stopScan()` em `disconnect()` (ver comentário lá) — um
            // `didDiscover` já pode estar em voo (na queue do CoreBluetooth) no instante exato
            // em que `disconnect()` roda, então checar a flag aqui de novo garante que nenhuma
            // reconexão comece depois que o usuário pediu pra desconectar.
            guard !userInitiatedDisconnect else { return }
            let accepted = isUUIDFilteredScan || matchedByName
            FrameLogger.shared.logDiscovery(name: name, rssi: RSSI.intValue, matchedFilter: accepted)
            guard accepted else { return }
            didFindPeripheral = true
            fallbackScanTimer?.invalidate()
            fallbackScanTimer = nil
            scanEscalationTimer?.invalidate()
            scanEscalationTimer = nil
            centralManager.stopScan()
            panelPeripheral = peripheral
            peripheral.delegate = self
            state = .connecting
            centralManager.connect(peripheral, options: nil)
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            FrameLogger.shared.logEvent("conectou no periférico BLE (nível CoreBluetooth, antes do GATT/handshake)")
            state = .discoveringServices
            peripheral.discoverServices([Self.serviceUUID])
        }
    }

    /// Antes de 2026-09-08 esse delegate nem existia — uma falha aqui (ex.: painel fora de
    /// alcance no exato momento do connect) deixava o app preso silenciosamente em
    /// "conectando", sem nada no log pra explicar.
    public nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            FrameLogger.shared.logEvent("FALHA ao conectar no periférico: \(error?.localizedDescription ?? "sem detalhe")")
            state = .disconnected(reason: error?.localizedDescription ?? "falha ao conectar")
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            // Deixa explícito no log se foi o painel que derrubou a conexão (error != nil,
            // ex.: depois de mandarmos o eco do cmd 89) ou se fomos nós que desconectamos
            // de propósito (error == nil, ex.: botão Desconectar).
            // Antes só logava `localizedDescription` (ou o fallback "local/esperada" quando
            // `error == nil`) — pouco pra diferenciar "nós cancelamos de propósito" de "o
            // painel/rádio derrubou sem detalhe". Teste de campo 2026-09-09: 4 ciclos de
            // conecta→espelha→desconecta, os 3 primeiros SEMPRE com error==nil (sugere
            // cancelamento local, mas o único código que chama `cancelPeripheralConnection` é
            // o botão Desconectar — não bateu com o timing), e SEMPRE só depois do vídeo
            // começar a fluir pela ponte WiFi (nunca com o BLE ocioso). Hipótese: contenção de
            // rádio 2.4GHz entre WiFi (mirror) e BLE. Logar domain+code do NSError agora pra
            // o próximo teste dar o veredito (ex.: CBErrorDomain code 7 = peripheralDisconnected,
            // code 6 = connectionTimeout, etc. — ver ESTADO_DO_PROJETO.md).
            let nsError = error as NSError?
            let reason = nsError.map { "\($0.localizedDescription) [domain=\($0.domain) code=\($0.code)]" }
                ?? "desconexão local/esperada (error==nil — CoreBluetooth não deu detalhe)"
            FrameLogger.shared.logEvent("DESCONECTOU do painel: \(reason)")
            handshakeTimerSource?.cancel()
            handshakeTimerSource = nil
            writeCharacteristic = nil
            panelPeripheral = nil

            // 25º TESTE (entrada 26), ACHADO-CHAVE: o BLE cai (CBErrorDomain code=6)
            // minutos após o bloqueio, mas a sessão de mirror WiFi sobrevive sozinha —
            // e o painel NÃO re-anuncia BLE enquanto a sessão dele vive. Escanear aqui
            // rodou 10 min em vão no campo e ainda roubava rádio 2.4GHz do WiFi que
            // carrega o vídeo. Se o mirror está vivo, ficamos em `.connectedMirrorOnly`
            // (o piloto continua vendo o mapa!) e NÃO escaneamos; quando a sessão de
            // mirror morrer, o watchdog do MirrorStreamListener chama
            // `mirrorSessionRecoveryNeeded` → reset completo → scan.
            if !userInitiatedDisconnect, MirrorStreamListener.shared.isMirrorSessionAlive {
                FrameLogger.shared.logEvent("BLE caiu mas a sessão de MIRROR está viva — entrando em connectedMirrorOnly (sem scan: o painel não re-anuncia BLE com mirror ativo; vídeo segue fluindo)")
                state = .connectedMirrorOnly
                return
            }

            state = .disconnected(reason: error?.localizedDescription)

            // Auto-reconnect (2026-09-10): se não fomos nós que pedimos pra desconectar,
            // tenta escanear/conectar de novo sozinho depois de 2s — ver comentário de
            // `userInitiatedDisconnect`. Cobre tanto o Bug B (contenção de rádio durante
            // vídeo) quanto qualquer outra queda espúria, sem depender do usuário mexer no
            // celular no meio do teste.
            guard !userInitiatedDisconnect else { return }
            autoReconnectCount += 1
            FrameLogger.shared.logEvent("auto-reconnect #\(autoReconnectCount) agendado em 2s")
            reconnectTimer?.invalidate()
            reconnectTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, !self.userInitiatedDisconnect else { return }
                    self.startScan()
                }
            }
        }
    }
}

extension BLEManager: CBPeripheralDelegate {
    public nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for service in services where service.uuid == Self.serviceUUID {
            peripheral.discoverCharacteristics([Self.characteristicUUID], for: service)
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let characteristics = service.characteristics else { return }
        for characteristic in characteristics where characteristic.uuid == Self.characteristicUUID {
            Task { @MainActor in
                writeCharacteristic = characteristic
            }
            peripheral.setNotifyValue(true, for: characteristic)
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.isNotifying else { return }
        Task { @MainActor in
            state = .handshaking
            // primeiro frame da sessão real: identificação do cliente
            if let info = try? ECPHandshake.buildClientInfo(phoneID: phoneID) {
                send(info)
            }
            startHandshakeLoop()
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.characteristicUUID, let data = characteristic.value else { return }
        let bytes = [UInt8](data)
        Task { @MainActor in
            FrameLogger.shared.logRaw(direction: .rxRaw, bytes: bytes)
            let frames = assembler.feed(bytes)
            for frame in frames {
                FrameLogger.shared.log(direction: .rx, command: frame.command, payload: frame.payload)
                incomingFrames.send(frame)
                if frame.command == ECPCommand.connHandshake,
                   let status = ECPHandshake.parseHandshakeStatus(frame.payload) {
                    handshakeStatus = status.status
                    if status.status == -1, let config = hotspotConfig,
                       config.bridgeMode == .motoNet, config.hasPanelNetwork {
                        // Entrada 33: com credenciais salvas de sessão anterior, tenta
                        // entrar no AP do painel já no status -1 (pendente) — não espera
                        // o painel reofertar o AP via status 1. No 29º teste o painel
                        // ficou preso no hotspot lembrado e o status 1 nunca veio; se o
                        // iOS já tem a config aceita, o apply é silencioso e instantâneo.
                        joinPanelWifiIfNeeded(ssid: config.panelSSID, pwd: config.panelPassword)
                    }
                    if status.status == 1, let carNetInfo = status.carNetDeviceInfo {
                        // Entrada 32: guarda as credenciais do AP do painel (sessão +
                        // persistido pra dica de conexão manual na UI) e, no modo rede
                        // da moto, já tenta anunciar o IP do celular — não espera o
                        // status 2: o app oficial fecha a ponte ANTES (é a própria
                        // conexão na 10930 que leva o painel ao status 2).
                        lastCarNetInfo = carNetInfo
                        hotspotConfig?.rememberPanelNetwork(ssid: carNetInfo.ssid, password: carNetInfo.pwd)
                        joinPanelWifiIfNeeded(ssid: carNetInfo.ssid, pwd: carNetInfo.pwd)
                        offerMotoNetBridgeIfNeeded()
                    }
                    if status.status == 2 {
                        state = .connected
                        offerWifiBridgeIfNeeded()      // modo hotspot (fluxo antigo)
                        offerMotoNetBridgeIfNeeded()   // modo rede da moto (reanúncio se IP mudou / status pulou o 1)
                    }
                }
                if frame.command == ECPCommand.networkInterfaceReport,
                   let ifaces = ECPWifiBridge.parseNetworkInterfaceReport(frame.payload),
                   let ip = ifaces.first(where: { !$0.ip.isEmpty && $0.ip != "0.0.0.0" })?.ip {
                    // Persiste o IP — ver comentário de `lastKnownPanelIP` — pra permitir
                    // `reconnectMirrorBridge()` recuperar uma queda de mirror sem esperar
                    // um novo cmd 83 do painel.
                    lastKnownPanelIP = ip
                    // Entrada 32: o cmd 83 chegou — cancela o fallback de "chutar o
                    // gateway" do modo rede da moto (fluxo canônico venceu).
                    motoNetIdentityFallbackTimer?.invalidate()
                    motoNetIdentityFallbackTimer = nil
                    // Abre 10920/10921/10922 ANTES do identity check terminar — ver
                    // MirrorStreamListener.swift e ESTADO_DO_PROJETO.md seção 7.2.
                    MirrorStreamListener.shared.start()
                    mirrorBridge.connect(toPanelIP: ip)
                }
                if frame.command == ECPCommand.deviceAuthAnnounce {
                    // 2026-09-10: logar supportFunction (bitmask, offset 68-71) — nunca lido
                    // até agora. Principal hipótese pra explicar por que comandos do roadmap
                    // (clima/altitude/GPS/genericMessage/guide) não produzem reação no painel
                    // (ver ESTADO_DO_PROJETO.md seção 7.9). Log em hex/binário além de decimal
                    // pra facilitar inspecionar bit a bit depois do teste.
                    if let inner = ECPDeviceAuth.parseInnerResponse(frame.payload) {
                        let hex = String(format: "0x%08X", inner.supportFunction)
                        let binary = String(inner.supportFunction, radix: 2)
                        FrameLogger.shared.logEvent("cmd89 supportFunction=\(inner.supportFunction) (\(hex), bin=\(binary)) blesdk=\(inner.blesdk.map(String.init) ?? "?")")
                    } else {
                        FrameLogger.shared.logEvent("cmd89: payload curto demais pra ler supportFunction (\(frame.payload.count) bytes)")
                    }
                    // Teste experimental (2026-09-08): ecoar cmd 89 de volta — ver
                    // ECPHandshake.swift (ECPDeviceAuth) e ESTADO_DO_PROJETO.md pra hipótese
                    // completa.
                    if let echo = try? ECPDeviceAuth.buildEchoResponse(payload: frame.payload) {
                        send(echo)
                    }
                }
            }
        }
    }
}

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
/// (endereço BLE exemplo `AA:BB:CC:DD:EE:FF` — o MAC real varia por aparelho) na
/// verdade anuncia:
///   - Nome local: `WSB_EC_` + os 2 últimos bytes do MAC em hex, ex. `WSB_EC_EEFF`
///     (mesmo padrão que aparece em Configurações → "Connect Bluetooth" no app
///     oficial — confirmado também numa captura de tela real).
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
    /// oficial ("Connect Bluetooth: WSB_EC_EEFF") — usado como fallback de correspondência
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
    /// Entrada 34: depois de uma falha do NEHotspot (fora o "Não conectar"), espera 30s
    /// antes de tentar de novo — o code 8 se repetia a cada keepalive (~3s).
    private var panelWifiJoinRetryNotBefore: Date?
    /// Últimas credenciais da rede do painel vistas no cmd 80 status 1 NESTA sessão.
    private var lastCarNetInfo: ECPHandshake.CarNetDeviceInfo?
    /// Entrada 34 — o painel ofereceu a rede própria (status 1) nesta sessão, e o IP do
    /// en0 naquele momento: se o IP mudar depois disso, o iPhone trocou de rede (provável
    /// entrada na rede do painel) e vale tentar o identity-check no gateway.
    private var didSeeCarNetworkOffer = false
    private var en0IPAtCarNetworkOffer: String?
    /// Entrada 34 — controle das tentativas de identity-check do modo rede da moto (uma
    /// a cada `motoNetRetryInterval` pro mesmo par IP-do-celular/alvo).
    private var lastMotoNetAttempt: (phoneIP: String, target: String, at: Date)?
    private static let motoNetRetryInterval: TimeInterval = 8.0

    /// Entrada 35: nº da tentativa de identity-check neste IP do celular — gira o caminho de
    /// rede (`MirrorBridgeClient.RouteStrategy`) e o IP-alvo. O log de 02/10 mostrou a
    /// estratégia única da entrada 34 (Wi-Fi obrigatório) falhando 9 vezes igual.
    private var motoNetAttempt: (phoneIP: String, count: Int)?
    private static let motoNetStrategyKey = "motobridge.motonet.strategy"
    /// Caminho que já foi ACEITO pelo painel (persiste entre sessões; começa por ele).
    private var preferredMotoNetStrategy: MirrorBridgeClient.RouteStrategy? {
        get { UserDefaults.standard.string(forKey: Self.motoNetStrategyKey).flatMap(MirrorBridgeClient.RouteStrategy.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: Self.motoNetStrategyKey) }
    }

    /// Entrada 35 (Hotspot Pessoal): reenvio periódico do cmd 82 enquanto o painel não
    /// entra no hotspot. Nos logs de 06/10 o BLE voltou mas o painel nunca reentrou no
    /// hotspot (sem cmd 83 por 2–7 min) — o cmd 82 único foi perdido/ignorado.
    private var wifiBridgeResendTimer: Timer?
    private var wifiBridgeResendCount = 0
    private static let wifiBridgeResendInterval: TimeInterval = 30
    private static let wifiBridgeResendMax = 6
    /// Entrada 34 (revisão): identity-checks feitos pela heurística "o IP mudou depois da
    /// oferta" (IP fora da faixa conhecida da rede da moto) sem aceite, por IP do celular.
    /// A heurística também pega um Wi-Fi qualquer em que o iPhone entre depois (café,
    /// casa) — depois de `motoNetHeuristicMaxAttempts` tentativas, desiste daquele IP.
    private var motoNetHeuristicAttempts: (phoneIP: String, count: Int)?
    private static let motoNetHeuristicMaxAttempts = 4
    /// Entrada 36 ("AP surdo"): no 1º log em Rede da moto (08/10) o Wi-Fi do painel parou de
    /// responder no meio da viagem com o BLE saudável — o iPhone seguia com IP na faixa mas o
    /// SYN ficava sem retorno no .1 e o ARP falhava no .2/.254. Só reiniciar o AP (ligar/
    /// desligar a moto, ou o iPhone reassociar) resolveu. Quando um ciclo completo de
    /// caminhos falha numa faixa onde o painel JÁ aceitou há pouco, o app para de girar
    /// pelos IPs-alvo (.2/.254 só geram "Host is down"), espaça as tentativas e avisa o
    /// usuário do que fazer.
    private static let motoNetDeafRetryInterval: TimeInterval = 20.0
    private static let motoNetDeafWindow: TimeInterval = 30 * 60
    private var motoNetLastAccepted: (prefix: String, at: Date)?
    private var motoNetDeaf = false
    /// Entrada 37: o app foi relançado pelo iOS (State Restoration) — recomeça a conexão assim
    /// que o Bluetooth estiver ligado.
    private var restoredByOS = false
    /// 2ª revisão: o NEHotspot confirmou a entrada na rede do painel (apply OK ou code 13
    /// "alreadyAssociated") — com o IP do en0 de ANTES do join, pra reconhecer o IP novo.
    private var panelNetworkJoinConfirmation: (ipBeforeJoin: String?, alreadyAssociated: Bool)?
    /// IP do en0 confirmado como sendo da rede do painel nesta sessão (ver acima).
    private var confirmedPanelNetworkPhoneIP: String?
    /// 2ª revisão: a tentativa de join em andamento começou ANTES da 1ª oferta da sessão
    /// (a especulativa do status -1). Se ela falhar depois que a oferta chegou, a falha não
    /// arma a espera de 30s — a rede só subiu agora, a próxima oferta tenta na hora.
    private var panelJoinStartedBeforeOffer = false
    /// Faixa vista nas sessões em que o iPhone entrou na rede do painel (8º teste:
    /// celular 192.168.13.20/.21, painel 192.168.13.1). Substituída pela faixa aprendida
    /// no primeiro identity-check aceito (`HotspotConfig.panelSubnetPrefix`).
    private static let defaultPanelSubnetPrefix = "192.168.13."
    /// Mensagens já logadas uma vez por sessão (status 2 no modo rede da moto, painel no
    /// Hotspot Pessoal, status desconhecido...).
    private var loggedOnceKeys: Set<String> = []

    /// Entrada 34: situação da ponte no modo "Rede da moto", pra UI (aba Conexão) mostrar
    /// o que está acontecendo e o que o usuário precisa fazer — antes o único retorno era
    /// o log exportado.
    @Published public private(set) var motoNetHint: String?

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

    /// Entrada 34 — RECONEXÃO EM BACKGROUND (causa nº 1 da "tela que cai e não volta"):
    /// nos 4 logs de campo (17, 23, 24 e 29/09) o scan pós-reset rodou de 2 a 30 min com o
    /// celular bloqueado SEM achar NADA (nem "sem match"), e no instante em que o app
    /// voltava pro foreground apareciam dezenas de aparelhos. Dois motivos somados:
    ///  1. a fase 2 do scan (`withServices: nil`) é CEGA em background — o iOS só entrega
    ///     resultado de scan com filtro de serviço quando o app não está ativo;
    ///  2. o painel só põe o UUID 6967 e o nome `WSB_EC_` no SCAN RESPONSE — o anúncio
    ///     principal (ADV_IND) leva só manufacturer data com o MAC (conferido no
    ///     btsnoop_hci.log: ADV_IND = [0xFF <6 bytes do MAC>]; SCAN_RSP = [0x03 6967,
    ///     0x16 b360…, 0x09 "WSB_EC_<4 hex do MAC>"]), o que deixa até o scan COM filtro frágil
    ///     com o celular bloqueado.
    /// A saída canônica do iOS pra reconectar num aparelho JÁ CONHECIDO é a conexão
    /// pendente: `retrievePeripherals(withIdentifiers:)` + `connect()` — não expira, não
    /// depende do conteúdo do anúncio e funciona em background (`bluetooth-central`): o
    /// próprio controlador BLE conecta assim que o painel anunciar.
    private static let knownPanelIdentifierKey = "motobridge.panel.peripheralID"
    /// Identificador (CBPeripheral.identifier) do painel da última sessão que fechou o
    /// handshake (status 2) — persistido pra sobreviver a reinício do app.
    private var knownPanelIdentifier: UUID? {
        get { UserDefaults.standard.string(forKey: Self.knownPanelIdentifierKey).flatMap(UUID.init(uuidString:)) }
        set {
            UserDefaults.standard.set(newValue?.uuidString, forKey: Self.knownPanelIdentifierKey)
            hasKnownPanel = newValue != nil || knownPanelName != nil
        }
    }
    /// Entrada 34 (2ª revisão): nome anunciado do painel memorizado (`WSB_EC_` + fim do
    /// MAC, ex.: `WSB_EC_EEFF`). O identificador do iOS pode mudar (Redefinir Ajustes de
    /// Rede, cache do Bluetooth limpo) — sem o nome, o próprio painel do usuário passaria a
    /// ser ignorado como "outro painel" pra sempre.
    private static let knownPanelNameKey = "motobridge.panel.name"
    private var knownPanelName: String? {
        get { UserDefaults.standard.string(forKey: Self.knownPanelNameKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.knownPanelNameKey)
            hasKnownPanel = knownPanelIdentifier != nil || newValue != nil
        }
    }
    /// Nome anunciado do periférico aceito pelo scan nesta procura (pra memorizar junto).
    private var lastDiscoveredPanelName: String?
    /// true enquanto há um `connect()` pendente pro painel conhecido (evita rearmar em
    /// cima de si mesmo quando `startScan()` é chamado duas vezes seguidas — ex.:
    /// auto-reconnect + rearme do reset completo).
    private var hasPendingKnownConnect = false
    /// Entrada 34 (revisão): falhas SEGUIDAS da conexão pendente com o scan rodando — o
    /// rearme usa respiro crescente (2, 4, 8, 16, 30s) pra uma falha persistente não virar
    /// um ciclo que acorda o app a cada 2s. Zera quando conecta.
    private var pendingConnectFailures = 0
    private var pendingRearmTimer: Timer?
    /// Entrada 34 (revisão): watchdog das fases de conexão que não têm timeout no
    /// CoreBluetooth (connect direto depois do scan, descoberta de serviço/característica
    /// GATT). Sem ele, um aparelho que não responde (ou sem o serviço b360) prendia o app em
    /// "Conectando…"/"Descobrindo serviços…" pra sempre. NÃO cobre a conexão pendente (essa
    /// nunca expira de propósito — o estado fica em `.scanning` enquanto ela espera).
    private var connectWatchdogTimer: Timer?
    private static let connectWatchdogTimeout: TimeInterval = 15.0
    /// Entrada 34 (revisão), pra UI: existe painel memorizado (botão "Esquecer painel") e o
    /// nome de outro painel visto e IGNORADO nesta procura (rolê em grupo / troca de painel).
    @Published public private(set) var hasKnownPanel = false
    @Published public private(set) var ignoredOtherPanelName: String?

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
        // Entrada 37: State Restoration — se o iOS encerrar o app em background com a conexão
        // pendente com o painel armada, ele relança o app quando o painel anunciar
        // (`willRestoreState`) em vez de esperar o usuário abrir o app.
        centralManager = CBCentralManager(delegate: self, queue: bleQueue,
                                          options: [CBCentralManagerOptionRestoreIdentifierKey: "com.jcbarros.motobridge.central"])
        // Entrada 34: identity-check aceito → guarda o IP do painel (recuperação leve) e,
        // no modo rede da moto, aprende a faixa da rede do painel.
        mirrorBridge.onAccepted = { [weak self] panelIP in
            self?.handleIdentityAccepted(panelIP: panelIP)
        }
        hasKnownPanel = knownPanelIdentifier != nil || knownPanelName != nil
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
                self.adaptScanToBackground()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                FrameLogger.shared.logEvent("app voltou pro foreground — estado BLE atual: \(self.state)")
                self.endBackgroundTask()
                self.adaptScanToForeground()
            }
        }
    }

    /// Entrada 34: se o app vai pra background no meio de um scan que já caiu pra fase 2
    /// (sem filtro), volta pro scan COM filtro — o sem filtro não entrega nada em
    /// background (ver `knownPanelIdentifierKey`) — e garante a conexão pendente armada.
    private func adaptScanToBackground() {
        guard state == .scanning, !didFindPeripheral, !userInitiatedDisconnect else { return }
        fallbackScanTimer?.invalidate()
        fallbackScanTimer = nil
        if !isUUIDFilteredScan {
            isUUIDFilteredScan = true
            centralManager.stopScan()
            centralManager.scanForPeripherals(withServices: [Self.advertisedServiceUUID], options: nil)
            FrameLogger.shared.logEvent("scan: app foi pra background — voltando pro scan COM filtro (o sem filtro é cego em background)")
        }
        armPendingConnectToKnownPanel()
    }

    /// Entrada 34: na volta pro foreground com scan em andamento, recomeça as fases do
    /// zero — garante os parâmetros de foreground (scan ativo, que lê o scan response) e
    /// reabre a janela do fallback por nome. A conexão pendente continua armada.
    private func adaptScanToForeground() {
        guard state == .scanning, !didFindPeripheral, !userInitiatedDisconnect else { return }
        FrameLogger.shared.logEvent("scan: app voltou pro foreground — reiniciando o scan (filtro 6967 e, em 6s, fallback por nome)")
        beginScanPhases()
        armPendingConnectToKnownPanel()
    }

    /// Entrada 34: arma (ou mantém) a conexão pendente com o painel conhecido — ver
    /// `knownPanelIdentifierKey`. Roda em paralelo ao scan: quem achar primeiro ganha.
    private func armPendingConnectToKnownPanel() {
        guard let identifier = knownPanelIdentifier else { return }
        if hasPendingKnownConnect, panelPeripheral?.identifier == identifier { return }
        guard let peripheral = centralManager.retrievePeripherals(withIdentifiers: [identifier]).first else {
            // 2ª revisão: identificador que o iOS não conhece mais (Redefinir Ajustes de Rede
            // etc.) não serve nem pra pendente nem pra reconhecer o painel no scan — sem o
            // nome memorizado, esquece (o próximo painel que autenticar vira o memorizado).
            if let name = knownPanelName {
                FrameLogger.shared.logEvent("reconexão: painel conhecido não está mais no cache do iOS — fica só o scan (reconhece o painel pelo nome \(name))")
            } else {
                FrameLogger.shared.logEvent("reconexão: painel conhecido não está mais no cache do iOS e não temos o nome dele — esquecendo; fica só o scan")
            }
            knownPanelIdentifier = nil
            return
        }
        panelPeripheral = peripheral
        peripheral.delegate = self
        hasPendingKnownConnect = true
        centralManager.connect(peripheral, options: nil)
        FrameLogger.shared.logEvent("reconexão: conexão PENDENTE armada com o painel conhecido (não expira; o iOS conecta sozinho quando ele anunciar, inclusive com o celular bloqueado)")
    }

    /// Entrada 34 (revisão): botão "Esquecer painel memorizado" — pra trocar de painel.
    /// Cancela a conexão pendente com o antigo; o próximo painel que fechar a autenticação
    /// vira o memorizado (se estiver conectado agora, é este mesmo, no próximo cmd 80).
    public func forgetKnownPanel() {
        FrameLogger.shared.logEvent("UI: usuário tocou \"Esquecer painel memorizado\"")
        knownPanelIdentifier = nil
        knownPanelName = nil
        ignoredOtherPanelName = nil
        pendingRearmTimer?.invalidate()
        pendingRearmTimer = nil
        if hasPendingKnownConnect, let pending = panelPeripheral {
            hasPendingKnownConnect = false
            panelPeripheral = nil
            centralManager.cancelPeripheralConnection(pending)
        }
    }

    /// Reconexão automática 2s depois de uma queda/falha que não foi pedida pelo usuário.
    private func scheduleAutoReconnect() {
        autoReconnectCount += 1
        FrameLogger.shared.logEvent("auto-reconnect #\(autoReconnectCount) agendado em 2s")
        reconnectTimer?.invalidate()
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.userInitiatedDisconnect else { return }
                // Entrada 34 (revisão): só recomeça se continuar desconectado — nesses 2s
                // um didDiscover, a conexão pendente ou um toque em Conectar podem já ter
                // avançado o estado, e um startScan() por cima voltaria pra `.scanning` no
                // meio da conexão (com o scan rodando junto com o painel já conectado).
                guard case .disconnected = self.state else { return }
                self.startScan()
            }
        }
    }

    /// Entrada 34 (revisão) — ver `connectWatchdogTimer`. Rearma a cada fase (o estado
    /// esperado é o atual); se em 15s o estado não mudou, derruba a tentativa e recomeça.
    private func armConnectWatchdog(phase: String, onlyInForeground: Bool = false) {
        connectWatchdogTimer?.invalidate()
        let expectedState = state
        connectWatchdogTimer = Timer.scheduledTimer(withTimeInterval: Self.connectWatchdogTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.userInitiatedDisconnect, self.state == expectedState else { return }
                // 2ª revisão: em background o connect() não expira (é o que queremos) e o
                // Timer só roda quando o app acorda — às vezes ATRASADO, antes do próprio
                // didConnect que acordou o app, derrubando uma conexão boa. Nessa fase o
                // watchdog só decide com o app ativo; em background, rearma.
                if onlyInForeground && UIApplication.shared.applicationState != .active {
                    self.armConnectWatchdog(phase: phase, onlyInForeground: true)
                    return
                }
                FrameLogger.shared.logEvent("watchdog BLE: \(Int(Self.connectWatchdogTimeout))s sem progresso em \(self.state) (\(phase)) — cancelando a tentativa e reconectando")
                self.connectWatchdogTimer = nil
                // `panelPeripheral = nil` antes do cancelamento: o callback dele cai no guard
                // de "periférico que não é mais o atual" (sem auto-reconnect duplicado).
                if let peripheral = self.panelPeripheral {
                    self.panelPeripheral = nil
                    self.centralManager.cancelPeripheralConnection(peripheral)
                }
                self.hasPendingKnownConnect = false
                self.writeCharacteristic = nil
                self.state = .disconnected(reason: "sem progresso em \(phase)")
                self.scheduleAutoReconnect()
            }
        }
    }

    private func cancelConnectWatchdog() {
        connectWatchdogTimer?.invalidate()
        connectWatchdogTimer = nil
    }

    /// Entrada 34 (revisão): a conexão PENDENTE falhou com o scan ainda rodando — rearma
    /// só ela, com respiro crescente (ver `pendingConnectFailures`).
    private func schedulePendingConnectRearm() {
        pendingConnectFailures += 1
        let delay = min(30.0, 2.0 * Double(1 << min(pendingConnectFailures - 1, 4)))
        FrameLogger.shared.logEvent("reconexão: conexão pendente falhou (\(pendingConnectFailures)ª seguida) com o scan rodando — rearmando em \(Int(delay))s")
        pendingRearmTimer?.invalidate()
        pendingRearmTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.userInitiatedDisconnect, self.state == .scanning,
                      !self.didFindPeripheral else { return }
                self.pendingRearmTimer = nil
                self.armPendingConnectToKnownPanel()
            }
        }
    }

    /// Para o scan e os timers dele — usado quando o painel foi achado (scan) ou
    /// conectou direto pela conexão pendente.
    private func stopScanAndScanTimers() {
        didFindPeripheral = true
        fallbackScanTimer?.invalidate()
        fallbackScanTimer = nil
        scanEscalationTimer?.invalidate()
        scanEscalationTimer = nil
        pendingRearmTimer?.invalidate()
        pendingRearmTimer = nil
        centralManager.stopScan()
    }

    /// Fases do scan: 1) filtro pelo UUID 6967; 2) depois de 6s sem achado, sem filtro +
    /// casamento por nome — SÓ com o app ativo (entrada 34: em background a fase 2 é cega,
    /// então lá o scan fica na fase 1 e a conexão pendente faz o trabalho pesado).
    private func beginScanPhases() {
        isUUIDFilteredScan = true
        centralManager.stopScan()
        // Fase 1: filtra pelo UUID de 16 bits realmente visto no scan response (6967).
        // Diferente do bug antigo, isso NÃO usa o UUID de 128 bits do serviço GATT
        // (esse só existe depois de conectar — ver comentário da classe).
        centralManager.scanForPeripherals(withServices: [Self.advertisedServiceUUID], options: nil)

        // Fase 2 (fallback): se em ~6s a fase 1 não achou nada — por exemplo, uma
        // variante de firmware que anuncie um UUID diferente — reescaneia sem filtro
        // nenhum e casa pelo prefixo do nome local (WSB_EC_) em didDiscover.
        fallbackScanTimer?.invalidate()
        fallbackScanTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.didFindPeripheral, self.state == .scanning else { return }
                // Mesma defesa do `didDiscover` (ver comentário lá, achado no 16º teste) —
                // se `disconnect()` invalidou esse timer bem no instante em que ele ia
                // disparar, essa checagem evita reabrir um scan sem filtro depois que o
                // usuário já pediu pra desconectar.
                guard !self.userInitiatedDisconnect else { return }
                guard UIApplication.shared.applicationState == .active else {
                    FrameLogger.shared.logEvent("scan: app em background — mantendo o scan COM filtro (sem filtro o iOS não entrega nada em background); conexão pendente segue armada")
                    return
                }
                self.isUUIDFilteredScan = false
                self.centralManager.stopScan()
                self.centralManager.scanForPeripherals(withServices: nil, options: nil)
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
        cancelConnectWatchdog()
        pendingRearmTimer?.invalidate()
        pendingRearmTimer = nil
        userInitiatedDisconnect = false
        state = .scanning
        didFindPeripheral = false
        ignoredOtherPanelName = nil
        lastDiscoveredPanelName = nil
        // Entrada 34: modo da ponte + se já existe painel conhecido no início de cada
        // procura — o log de 29/09 não permitia saber nem o modo nem o build em uso.
        FrameLogger.shared.logEvent("scan: procurando o painel (ponte WiFi em modo \(hotspotConfig?.bridgeMode.label ?? "?"); painel conhecido: \(hasKnownPanel ? "sim\(knownPanelName.map { " (\($0))" } ?? "")" : "não"))")
        beginScanPhases()
        // Entrada 34: conexão pendente com o painel conhecido, em paralelo ao scan — é o
        // que funciona com o celular bloqueado (ver `knownPanelIdentifierKey`).
        armPendingConnectToKnownPanel()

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
        if zombieKickCount == 1 || zombieKickCount % 5 == 0 { logNetworkInterfaces("chute #\(zombieKickCount) na sessão zumbi") }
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

    /// Zera o estado POR SESSÃO da ponte WiFi (os dois modos) — usado no "Desconectar" e
    /// no reset completo. Entrada 34: centralizado (antes eram duas listas iguais).
    private func resetBridgeSessionState() {
        didOfferWifiBridge = false
        didAttemptPanelWifiJoin = false
        lastAttemptedPanelJoin = nil
        panelWifiJoinRetryNotBefore = nil
        lastCarNetInfo = nil
        didSeeCarNetworkOffer = false
        en0IPAtCarNetworkOffer = nil
        lastMotoNetAttempt = nil
        motoNetAttempt = nil
        motoNetDeaf = false
        stopWifiBridgeResend()
        loggedOnceKeys.removeAll()
        lastKnownPanelIP = nil
        motoNetHint = nil
        motoNetHeuristicAttempts = nil
        panelNetworkJoinConfirmation = nil
        confirmedPanelNetworkPhoneIP = nil
        panelJoinStartedBeforeOffer = false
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
        resetBridgeSessionState()
        lastMirrorReconnectAttempt = nil
        handshakeTickCount = 0
        hasPendingKnownConnect = false
        pendingConnectFailures = 0
        pendingRearmTimer?.invalidate()
        pendingRearmTimer = nil
        cancelConnectWatchdog()
        mirrorBridge.disconnect()
        MirrorStreamListener.shared.stop()
        // Cancela também uma conexão PENDENTE (entrada 34) — senão o iOS reconectaria
        // sozinho depois do "Desconectar" do usuário.
        if let peripheral = panelPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
            // 2ª revisão: sem conexão estabelecida (scan com pendente / connect direto) não
            // há callback garantido, e um callback atrasado não pode ser confundido com a
            // PRÓXIMA tentativa (Desconectar → Conectar rápido) — solta o periférico já.
            if state == .scanning || state == .connecting {
                panelPeripheral = nil
                writeCharacteristic = nil
            }
        }
        // Sem conexão estabelecida não há garantia de `didDisconnectPeripheral` — sem isto
        // a UI ficava em "Procurando painel…" (botão Conectar desabilitado) depois de um
        // "Desconectar" tocado durante o scan. Entrada 34 (revisão): idem em
        // `.connectedMirrorOnly` (o BLE já tinha caído — nenhum callback vai chegar) e em
        // qualquer estado sem periférico.
        if panelPeripheral == nil || state == .scanning || state == .connecting || state == .connectedMirrorOnly {
            state = .disconnected(reason: "desconectado pelo usuário")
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
        mirrorBridge.connect(toPanelIP: ip, strategy: routeStrategy(forPanelIP: ip))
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
        SessionHealth.shared.mirrorDown(reason: reason)
        AlertCenter.shared.mirrorDropped()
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
        logNetworkInterfaces("reset completo")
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
        resetBridgeSessionState()
        lastMirrorReconnectAttempt = nil
        lastLightMirrorRecoveryAt = nil
        handshakeTickCount = 0
        handshakeStatus = nil
        hasPendingKnownConnect = false
        pendingRearmTimer?.invalidate()
        pendingRearmTimer = nil
        cancelConnectWatchdog()
        if let peripheral = panelPeripheral {
            // `panelPeripheral = nil` logo em seguida faz o `didDisconnectPeripheral`
            // deste cancelamento cair no guard de "periférico que não é mais o atual"
            // (entrada 34) — o recomeço fica só com o rearme abaixo, sem o auto-reconnect
            // duplicado que o log de 29/09 mostrava (dois "estado: scanning" em 1s).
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
                // 2ª revisão: nos 3s o botão Conectar fica habilitado — se o usuário já
                // recomeçou (scan/conexão em andamento), não volta pra `.scanning` por cima.
                guard case .disconnected = self.state else { return }
                self.startScan()
            }
        }
    }

    /// Modo HOTSPOT (fluxo antigo, entradas 28–31): manda cmd 82 com as credenciais do
    /// Hotspot Pessoal assim que o handshake BLE fecha (status 2) — uma vez por conexão.
    /// O painel deve responder com cmd 83 (`networkInterfaceReport`), tratado em
    /// `didUpdateValueFor`, que dispara a conexão do `mirrorBridge` na porta 10930.
    /// Entrada 32: só roda quando `bridgeMode == .hotspot`. Entrada 34: é a resposta ao
    /// status 2 do cmd 80 ("use o AP do celular", ver `ECPHandshake.BuildNetStatus`); no
    /// modo rede da moto não existe cmd 82 (ver `connectOverMotoNetIfPossible`).
    private func offerWifiBridgeIfNeeded() {
        guard hotspotConfig?.bridgeMode == .hotspot else { return }
        guard !didOfferWifiBridge, let config = hotspotConfig, config.isConfigured else { return }
        didOfferWifiBridge = true
        // Entrada 34 (log de 29/09): o iPhone estava em outra rede WiFi (ex.: en0=10.0.0.x)
        // E com o Hotspot Pessoal ligado; ao sair do alcance desse WiFi o hotspot se
        // reconfigurou e o painel perdeu a imagem 80s depois de sair, sem voltar. Deixa
        // isso explícito no log (o en0 com IP = iPhone associado a OUTRA rede WiFi).
        if let otherWiFiIP = NetworkDiagnostics.currentWiFiIPv4() {
            FrameLogger.shared.logEvent("ATENÇÃO ponte em modo Hotspot Pessoal com o iPhone também conectado a outra rede WiFi (en0=\(otherWiFiIP)): ao sair do alcance dela o hotspot reinicia e o painel cai. Prefira o modo \"Rede da moto\" ou desligue/esqueça essa rede antes de sair")
        } else {
            FrameLogger.shared.logEvent("ponte em modo Hotspot Pessoal — mandando cmd 82 com o SSID do hotspot")
        }
        logNetworkInterfaces("ao mandar o cmd 82")
        sendHotspotAPInfo(config: config)
        startWifiBridgeResend()
    }

    private func sendHotspotAPInfo(config: HotspotConfig) {
        let info = ECPWifiBridge.APInfo(auth: "WPA2", ssid: config.ssid, pwd: config.password, ip: nil)
        if let apInfoFrame = try? ECPWifiBridge.buildAPInfo(info) {
            send(apInfoFrame)
        }
    }

    /// Entrada 35: enquanto o painel não aparece no hotspot (sem cmd 83 e sem mirror), reenvia o
    /// cmd 82 a cada 30s (até 6x) e registra se o hotspot do iPhone (`bridge100`) está no ar.
    private func startWifiBridgeResend() {
        stopWifiBridgeResend()
        wifiBridgeResendTimer = Timer.scheduledTimer(withTimeInterval: Self.wifiBridgeResendInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.wifiBridgeResendTick() }
        }
    }

    private func stopWifiBridgeResend() {
        wifiBridgeResendTimer?.invalidate()
        wifiBridgeResendTimer = nil
        wifiBridgeResendCount = 0
    }

    private func wifiBridgeResendTick() {
        guard state == .connected, hotspotConfig?.bridgeMode == .hotspot, !userInitiatedDisconnect,
              let config = hotspotConfig, config.isConfigured else {
            stopWifiBridgeResend()
            return
        }
        // O painel já entrou (cmd 83) ou o identity-check/mirror estão de pé → nada a reenviar.
        if lastKnownPanelIP != nil || MirrorStreamListener.shared.isMirrorSessionAlive
            || mirrorBridge.status == .connecting || mirrorBridge.status == .sentIdentity {
            stopWifiBridgeResend()
            return
        }
        wifiBridgeResendCount += 1
        if wifiBridgeResendCount > Self.wifiBridgeResendMax {
            FrameLogger.shared.logEvent("hotspot: painel não entrou no Hotspot Pessoal após \(Self.wifiBridgeResendMax) reenvios do cmd 82 — desisto de reenviar (confira o hotspot do iPhone: \"Permitir que outros entrem\" e a senha)")
            stopWifiBridgeResend()
            return
        }
        logNetworkInterfaces("painel ainda fora do hotspot, reenvio \(wifiBridgeResendCount)/\(Self.wifiBridgeResendMax)")
        FrameLogger.shared.logEvent("hotspot: reenviando o cmd 82 (\(wifiBridgeResendCount)/\(Self.wifiBridgeResendMax)) — o painel ainda não reportou IP (cmd 83)")
        sendHotspotAPInfo(config: config)
    }

    /// Entrada 35: foto das interfaces IPv4 do iPhone + se o Personal Hotspot está no ar
    /// (`bridge100`). Decide, nos logs, se a falha é "o iPhone não transmite o hotspot" ou
    /// "o painel não entra".
    private func logNetworkInterfaces(_ context: String) {
        let hotspotIP = NetworkDiagnostics.hotspotInterfaceIP()
        FrameLogger.shared.logEvent("interfaces (\(context)): \(NetworkDiagnostics.interfacesSummary()) — Hotspot Pessoal do iPhone \(hotspotIP.map { "ATIVO em \($0)" } ?? "INATIVO (sem bridge)")")
    }

    /// Modo REDE DA MOTO (entrada 32; reescrito na entrada 34) — réplica do fluxo
    /// "connectByAp" do app oficial, agora lido direto no APK decompilado:
    /// `WifiNetworkOwner.tryConnectToServer()` → `MDNSClient.connectByAp(IP do painel,
    /// 10930)`, com o socket preso à interface WiFi. Ou seja: com o iPhone NA rede do
    /// painel, o celular abre os servidores (10920/21/22) e faz o identity-check direto no
    /// IP do painel; o painel aprende o IP do celular pela própria conexão e disca de volta.
    ///
    /// Entrada 34 — SEM cmd 82 neste modo: no decompilado o cmd 82 é o
    /// "EcBtpRequestBuildNet" com o AP do CELULAR (PhoneApInfo), resposta ao status 2
    /// ("use o AP do celular") — é o fluxo do hotspot/P2P. A 0.32/0.33 mandava cmd 82 com
    /// o SSID do PRÓPRIO painel + IP do celular, o que no máximo confunde o painel (pode
    /// até fazê-lo tentar entrar na própria rede como cliente).
    ///
    /// Alvo do identity-check: IP do cmd 83 se o painel mandar; senão o gateway da faixa do
    /// iPhone (último octeto → .1 — no AP do painel o gateway É o painel, 192.168.13.1 nos
    /// testes de setembro). Só tenta quando há sinal de que o en0 está na rede do painel
    /// (IP na faixa conhecida, ou o IP mudou depois que o painel ofereceu a rede) — senão
    /// ficaria batendo no roteador de casa/trabalho a cada keepalive.
    private func connectOverMotoNetIfPossible() {
        guard hotspotConfig?.bridgeMode == .motoNet else { return }
        // Sessão de mirror já de pé, ou identity-check em andamento → nada a fazer.
        if MirrorStreamListener.shared.isMirrorSessionAlive { return }
        if mirrorBridge.status == .connecting || mirrorBridge.status == .sentIdentity { return }
        let networkName = lastCarNetInfo?.ssid ?? hotspotConfig?.panelSSID ?? ""
        guard let phoneIP = NetworkDiagnostics.currentWiFiIPv4() else {
            // Entrada 36: Wi-Fi sem IP = o iPhone vai reassociar; recomeça o giro do zero.
            motoNetAttempt = nil
            if motoNetDeaf { motoNetHint = "Wi-Fi do iPhone sem IP — aguardando reconectar na rede da moto…" }
            motoNetDeaf = false
            logOnce("motoNetNoIP", "rede da moto: aguardando o iPhone entrar na rede do painel\(networkName.isEmpty ? "" : " (\(networkName))") — Wi-Fi sem IP (Wi-Fi desligado ou ainda conectando)")
            return
        }
        // 2ª revisão: o NEHotspot confirmou a entrada na rede do painel (apply OK ou code 13)
        // → o 1º IP do en0 depois disso (diferente do de antes do join) É dessa rede — vale
        // pra qualquer faixa, inclusive uma que não é a padrão nem a aprendida.
        if let joined = panelNetworkJoinConfirmation, joined.alreadyAssociated || phoneIP != joined.ipBeforeJoin {
            panelNetworkJoinConfirmation = nil
            confirmedPanelNetworkPhoneIP = phoneIP
            FrameLogger.shared.logEvent("rede da moto: entrada confirmada pelo iOS — en0=\(phoneIP) é a rede do painel")
        }
        // Alvo: o IP do painel já visto NESTA faixa (cmd 83 / identity-check aceito), senão o
        // gateway. Entrada 34 (revisão): um IP de painel de OUTRA faixa (ex.: 172.20.10.x,
        // de quando o painel entrou no Hotspot Pessoal) não serve na rede da moto.
        let phonePrefix = Self.subnetPrefix(of: phoneIP)
        let knownPanelIPHere = lastKnownPanelIP.flatMap { ip -> String? in
            guard let phonePrefix, ip.hasPrefix(phonePrefix) else { return nil }
            return ip
        }
        let knownPrefix = hotspotConfig?.panelSubnetPrefix ?? Self.defaultPanelSubnetPrefix
        // Prova de que o en0 está na rede do painel: faixa padrão/aprendida, entrada
        // confirmada pelo NEHotspot, ou o próprio painel reportou um IP nesta faixa.
        let onPanelNetwork = phoneIP.hasPrefix(knownPrefix)
            || phoneIP == confirmedPanelNetworkPhoneIP
            || knownPanelIPHere != nil
        let switchedNetworkAfterOffer = didSeeCarNetworkOffer && phoneIP != en0IPAtCarNetworkOffer
        guard onPanelNetwork || switchedNetworkAfterOffer else {
            logOnce("motoNetOtherWiFi", "rede da moto: o iPhone está em outra rede Wi-Fi (en0=\(phoneIP)) — aguardando entrar na rede do painel\(networkName.isEmpty ? "" : " (\(networkName))")")
            return
        }
        guard let target = knownPanelIPHere ?? Self.gatewayGuess(forPhoneIP: phoneIP) else { return }
        // Entrada 34 (revisão): sem prova, só chega aqui pela heurística "o IP mudou depois
        // da oferta", que também pega um Wi-Fi qualquer (café, casa) — depois de N
        // identity-checks sem aceite nesse IP, desiste dele (volta a tentar se o IP mudar,
        // num Reiniciar conexão, ou quando o iOS confirmar a entrada na rede do painel).
        if !onPanelNetwork, let attempts = motoNetHeuristicAttempts, attempts.phoneIP == phoneIP,
           attempts.count >= Self.motoNetHeuristicMaxAttempts {
            logOnce("motoNetGaveUp-\(phoneIP)", "rede da moto: \(attempts.count) identity-checks sem resposta em \(target) — o Wi-Fi atual (en0=\(phoneIP)) não parece ser a rede da moto; parando de tentar nele")
            let hint = "O Wi-Fi atual (\(phoneIP)) não respondeu como a moto. Entre na rede \(networkName.isEmpty ? "da moto" : networkName) e toque em Reiniciar conexão."
            if motoNetHint != hint { motoNetHint = hint }
            return
        }
        if let last = lastMotoNetAttempt, last.phoneIP == phoneIP,
           Date().timeIntervalSince(last.at) < (motoNetDeaf ? Self.motoNetDeafRetryInterval : Self.motoNetRetryInterval) {
            return
        }
        // Entrada 35: gira caminho de rede e IP-alvo a cada tentativa (ver `motoNetAttempt`).
        let order = Self.motoNetStrategyOrder(preferred: preferredMotoNetStrategy)
        let index = motoNetAttempt?.phoneIP == phoneIP ? (motoNetAttempt?.count ?? 0) : 0
        motoNetAttempt = (phoneIP, index + 1)
        let strategy = order[index % order.count]
        let candidates = motoNetTargetCandidates(phoneIP: phoneIP, knownPanelIP: knownPanelIPHere)
        // Entrada 36: ciclo completo falhou numa faixa onde o painel já aceitou → "AP surdo".
        if !motoNetDeaf, index >= order.count, let accepted = motoNetLastAccepted,
           Self.subnetPrefix(of: phoneIP) == accepted.prefix,
           Date().timeIntervalSince(accepted.at) < Self.motoNetDeafWindow {
            motoNetDeaf = true
            SessionHealth.shared.panelDeaf()
            AlertCenter.shared.panelNetworkDeaf()
            FrameLogger.shared.logEvent("rede da moto: AP DO PAINEL SURDO — o iPhone tem IP (\(phoneIP)) mas o painel não atende (já aceitou há \(Int(Date().timeIntervalSince(accepted.at)))s nesta faixa, ciclo completo de caminhos falhou). Parando de girar IPs-alvo e espaçando as tentativas (\(Int(Self.motoNetDeafRetryInterval))s)")
        }
        let chosenTarget: String
        if motoNetDeaf {
            chosenTarget = candidates.first ?? target
        } else {
            chosenTarget = candidates.isEmpty ? target : candidates[(index / order.count) % candidates.count]
        }
        lastMotoNetAttempt = (phoneIP, chosenTarget, Date())
        if !onPanelNetwork {
            let previous = motoNetHeuristicAttempts?.phoneIP == phoneIP ? (motoNetHeuristicAttempts?.count ?? 0) : 0
            motoNetHeuristicAttempts = (phoneIP, previous + 1)
        }
        if index % order.count == 0 { logNetworkInterfaces("rede da moto, ciclo \(index / order.count + 1)") }
        FrameLogger.shared.logEvent("rede da moto: iPhone na rede do painel (en0=\(phoneIP)) — identity-check #\(index + 1) em \(chosenTarget):10930, caminho \"\(strategy.label)\" (connectByAp do app oficial, sem cmd 82)")
        if motoNetDeaf {
            motoNetHint = "O Wi-Fi do painel parou de responder (o iPhone segue com IP \(phoneIP), mas a moto não atende). Desligue e ligue o Wi-Fi do iPhone; se não voltar, reinicie a moto. Tento de novo sozinho a cada \(Int(Self.motoNetDeafRetryInterval))s."
        } else if index >= order.count, let detail = mirrorBridge.lastFailureDetail {
            motoNetHint = "Entrei na rede da moto (\(phoneIP)) mas o painel não respondeu: \(detail). Tentando outros caminhos (#\(index + 1))… Se persistir, exporte o log."
        } else {
            motoNetHint = "iPhone na rede da moto (\(phoneIP)) — ligando o espelhamento…"
        }
        // Abre os servidores TCP ANTES: o painel disca de volta logo após aceitar a identidade.
        MirrorStreamListener.shared.start()
        mirrorBridge.connect(toPanelIP: chosenTarget, strategy: strategy)
    }

    /// Entrada 35: ordem dos caminhos de rede — o que já funcionou vem primeiro.
    private static func motoNetStrategyOrder(preferred: MirrorBridgeClient.RouteStrategy?) -> [MirrorBridgeClient.RouteStrategy] {
        var order: [MirrorBridgeClient.RouteStrategy] = [.avoidCellular, .rawBoundEn0, .localBind, .wifiRequired]
        if let preferred, let i = order.firstIndex(of: preferred), i != 0 {
            order.remove(at: i)
            order.insert(preferred, at: 0)
        }
        return order
    }

    /// Entrada 35: IPs candidatos a "painel" na rede da moto — o já visto, os gateways que o
    /// iOS reporta e os palpites .1/.2/.254 (o log de 02/10 nunca confirmou o 192.168.13.1).
    private func motoNetTargetCandidates(phoneIP: String, knownPanelIP: String?) -> [String] {
        var list: [String] = []
        let prefix = Self.subnetPrefix(of: phoneIP)
        if let knownPanelIP { list.append(knownPanelIP) }
        for gateway in NetworkDiagnostics.shared.wifiGateways where prefix.map({ gateway.hasPrefix($0) }) ?? true {
            list.append(gateway)
        }
        if let prefix { list += [prefix + "1", prefix + "2", prefix + "254"] }
        var seen = Set<String>()
        return list.filter { $0 != phoneIP && seen.insert($0).inserted }
    }

    /// Caminho de rede do identity-check numa recuperação (`reconnectMirrorBridge`/cmd 83):
    /// rede da moto → o que já funcionou; hotspot → sem restrição.
    private func routeStrategy(forPanelIP ip: String) -> MirrorBridgeClient.RouteStrategy {
        guard hotspotConfig?.bridgeMode == .motoNet, !ip.hasPrefix("172.20.10.") else { return .plain }
        return preferredMotoNetStrategy ?? .avoidCellular
    }

    /// Entrada 34 — reação a cada resposta do cmd 80 ("build net", ver
    /// `ECPHandshake.BuildNetStatus`). Antes só o status 2 virava "conectado"; no fluxo da
    /// rede da moto o painel responde 1 (oferece a rede dele) e depois 0 (rede montada) —
    /// o app ficaria em "Autenticando…" pra sempre. Qualquer status >= 0 = autenticado.
    private func handleBuildNetStatus(_ status: ECPHandshake.HandshakeStatus) {
        let mode = hotspotConfig?.bridgeMode ?? .motoNet
        if status.isAuthenticated {
            if state != .connected { state = .connected }
            // Autenticação fechada = é o painel de verdade — guarda o identificador pra
            // conexão pendente das próximas reconexões (e o nome anunciado, 2ª revisão).
            if let peripheral = panelPeripheral {
                if knownPanelIdentifier != peripheral.identifier {
                    knownPanelIdentifier = peripheral.identifier
                    FrameLogger.shared.logEvent("reconexão: painel memorizado pra conexão pendente (funciona com o celular bloqueado)")
                }
                // Só nome no formato anunciado (`WSB_EC_…`) — depois de conectar o
                // `peripheral.name` pode virar o nome GAP do chip, que o scan não vê.
                if let name = [lastDiscoveredPanelName, peripheral.name].compactMap({ $0 }).first(where: { $0.hasPrefix(Self.expectedNamePrefix) }),
                   knownPanelName != name {
                    knownPanelName = name
                    FrameLogger.shared.logEvent("reconexão: nome do painel memorizado: \(name)")
                }
            }
        }
        switch status.buildNet {
        case .authPending:
            if mode == .motoNet, let config = hotspotConfig, config.hasPanelNetwork {
                // Entrada 33: com credenciais salvas de sessão anterior, tenta entrar na
                // rede do painel já no status -1 — se o iOS já tem a config aceita, o
                // apply é silencioso e instantâneo.
                joinPanelWifiIfNeeded(ssid: config.panelSSID, pwd: config.panelPassword)
            }
        case .carProvidesNetwork:
            if let carNetInfo = status.carNetDeviceInfo {
                if !didSeeCarNetworkOffer {
                    didSeeCarNetworkOffer = true
                    en0IPAtCarNetworkOffer = NetworkDiagnostics.currentWiFiIPv4()
                    // Entrada 34 (revisão): a 1ª oferta da sessão = a rede do painel está no
                    // ar AGORA — a espera de 30s de uma falha anterior (ex.: a tentativa
                    // especulativa do status -1, feita antes de a rede subir) não vale aqui.
                    panelWifiJoinRetryNotBefore = nil
                    FrameLogger.shared.logEvent("painel OFERECEU a rede própria (status 1): ssid=\(carNetInfo.ssid) — modo \(mode.label)")
                    if mode == .motoNet {
                        motoNetHint = "A moto ofereceu a rede \(carNetInfo.ssid) — aceite o aviso \"Deseja conectar?\" do iPhone."
                    }
                }
                lastCarNetInfo = carNetInfo
                hotspotConfig?.rememberPanelNetwork(ssid: carNetInfo.ssid, password: carNetInfo.pwd)
                joinPanelWifiIfNeeded(ssid: carNetInfo.ssid, pwd: carNetInfo.pwd)
            }
            connectOverMotoNetIfPossible()
        case .usePhoneAP:
            offerWifiBridgeIfNeeded()   // modo hotspot: manda as credenciais do Hotspot (cmd 82)
            if mode == .motoNet {
                logOnce("motoNetGotStatus2", "rede da moto: o painel pediu o hotspot do CELULAR (status 2) mesmo com phoneType=iPhone — ele ainda não ofereceu a rede própria")
                if motoNetHint == nil {
                    motoNetHint = "A moto está pedindo o hotspot do celular em vez de oferecer a rede dela. Desligue o Hotspot Pessoal e toque em Reiniciar conexão; se continuar, use o modo Hotspot Pessoal."
                }
                // Cobre o caso do iPhone já estar na rede do painel (entrou à mão / lembrada).
                connectOverMotoNetIfPossible()
            }
        case .succeed:
            logOnce("buildNetSucceed", "painel: rede montada (status 0)")
            connectOverMotoNetIfPossible()
        case .authFail:
            logOnce("authFail", "painel RECUSOU a autenticação (status -2)")
        case .none:
            logOnce("unknownStatus\(status.status)", "painel: status \(status.status) desconhecido no cmd 80")
        }
    }

    /// "192.168.13.20" → "192.168.13." (faixa /24).
    private static func subnetPrefix(of ip: String) -> String? {
        let octets = ip.split(separator: ".")
        guard octets.count == 4 else { return nil }
        return octets.prefix(3).joined(separator: ".") + "."
    }

    /// "192.168.13.20" → "192.168.13.1" (no AP do painel o gateway é o próprio painel).
    private static func gatewayGuess(forPhoneIP phoneIP: String) -> String? {
        subnetPrefix(of: phoneIP).map { $0 + "1" }
    }

    /// Entrada 34: identity-check ACEITO (qualquer modo) — guarda o IP do painel pra
    /// recuperação leve (`reconnectMirrorBridge`) e, no modo rede da moto, aprende a faixa
    /// da rede do painel pras próximas sessões.
    private func handleIdentityAccepted(panelIP: String) {
        // 2ª revisão: sempre o IP do ÚLTIMO aceite (antes só se vazio — um cmd 83 antigo com
        // 172.20.10.x ficava e a recuperação leve batia no IP errado).
        lastKnownPanelIP = panelIP
        motoNetHeuristicAttempts = nil
        motoNetDeaf = false
        SessionHealth.shared.mirrorUp(route: mirrorBridge.currentStrategy.label, panelIP: panelIP)
        AlertCenter.shared.mirrorRecovered()
        guard hotspotConfig?.bridgeMode == .motoNet else { return }
        if panelIP.hasPrefix("172.20.10.") {
            motoNetHint = "Espelhamento ativo, mas pelo Hotspot Pessoal (o painel entrou nele). Pra usar a rede da moto: desligue o Hotspot Pessoal e toque em Reiniciar conexão."
            return
        }
        hotspotConfig?.rememberPanelSubnet(fromPanelIP: panelIP)
        if let prefix = Self.subnetPrefix(of: panelIP) { motoNetLastAccepted = (prefix, Date()) }
        // Entrada 35: guarda o caminho de rede que funcionou (próximas sessões começam por ele).
        let worked = mirrorBridge.currentStrategy
        if worked != .plain { preferredMotoNetStrategy = worked }
        motoNetAttempt = nil
        FrameLogger.shared.logEvent("rede da moto: caminho que funcionou = \"\(worked.label)\" (memorizado)")
        motoNetHint = "Espelhamento pela rede da moto ativo ✅"
        FrameLogger.shared.logEvent("rede da moto: identity-check ACEITO pelo painel em \(panelIP) — esperando ele discar nas 10920/21/22")
    }

    /// Loga `text` só na primeira vez por sessão de conexão (chave `key`).
    private func logOnce(_ key: String, _ text: String) {
        guard !loggedOnceKeys.contains(key) else { return }
        loggedOnceKeys.insert(key)
        FrameLogger.shared.logEvent(text)
    }

    /// Descoberto em 2026-09-08 (teste de campo + captura do app oficial fazendo
    /// exatamente isso): o painel hospeda seu PRÓPRIO AP WiFi (SSID tipo `AP630_EEFF`,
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
        // Entrada 34: já está na rede do painel (IP na faixa conhecida, ou confirmado pelo
        // iOS nesta sessão) → não pede de novo.
        if let phoneIP = NetworkDiagnostics.currentWiFiIPv4(),
           phoneIP.hasPrefix(hotspotConfig?.panelSubnetPrefix ?? Self.defaultPanelSubnetPrefix)
            || phoneIP == confirmedPanelNetworkPhoneIP {
            return
        }
        let sameAsLastAttempt = ssid == lastAttemptedPanelJoin?.ssid && pwd == lastAttemptedPanelJoin?.pwd
        // Entrada 34 (revisão): a espera de 30s pós-falha vale só pra MESMA credencial —
        // credencial nova (ex.: status 1 trouxe senha diferente da salva) tenta na hora.
        if sameAsLastAttempt, let notBefore = panelWifiJoinRetryNotBefore, Date() < notBefore { return }
        if didAttemptPanelWifiJoin {
            // Mesmas credenciais da última tentativa → no-op (inclui o caso code 7,
            // "Não conectar": não re-perguntar a cada poll). Credenciais NOVAS (ex.:
            // painel trocou a senha e o status 1 trouxe a fresca) → remove a config
            // antiga do iOS (senha obsoleta persistida) e tenta de novo.
            guard !sameAsLastAttempt else { return }
            // Remove pela última tentada (cobre troca de SSID, não só de senha); se
            // igual à nova, dá no mesmo.
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: lastAttemptedPanelJoin?.ssid ?? ssid)
            FrameLogger.shared.logEvent("credenciais do AP do painel mudaram — removendo config antiga e tentando de novo")
        }
        didAttemptPanelWifiJoin = true
        lastAttemptedPanelJoin = (ssid, pwd)
        panelJoinStartedBeforeOffer = !didSeeCarNetworkOffer
        let ipBeforeJoin = NetworkDiagnostics.currentWiFiIPv4()
        // Diagnóstico (entrada 33): SSIDs que o iOS já tem configurados via NEHotspot.
        // Se o usuário já aceitou o prompt numa sessão anterior, o SSID aparece aqui e
        // o apply abaixo é silencioso (sem novo prompt) — é assim que o app oficial
        // "pergunta uma vez e depois conecta sozinho".
        NEHotspotConfigurationManager.shared.getConfiguredSSIDs { ssids in
            Task { @MainActor in
                FrameLogger.shared.logEvent("NEHotspot: SSIDs já configurados: \(ssids.isEmpty ? "(nenhum)" : ssids.joined(separator: ", "))")
            }
        }
        FrameLogger.shared.logEvent("tentando entrar no AP do painel: ssid=\(ssid) (NEHotspot, hidden=true)")
        let configuration = NEHotspotConfiguration(ssid: ssid, passphrase: pwd, isWEP: false)
        configuration.joinOnce = false
        // Entrada 33: `hidden = true` faz o iOS procurar o SSID por probe dirigido, o que
        // funciona com rede oculta OU visível. (Entrada 34: a rede "não aparecia na lista"
        // provavelmente porque nem estava no ar — anunciando-se como Android, o celular
        // fazia o painel ficar no modo "use o hotspot do celular" e não subir o AP dele.)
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
                        self?.panelNetworkJoinConfirmation = (ipBeforeJoin, true)
                        self?.connectOverMotoNetIfPossible()
                        return
                    }
                    FrameLogger.shared.logEvent("FALHA ao entrar no AP do painel (\(ssid)): \(error.localizedDescription) [domain=\(nsError.domain) code=\(nsError.code)]")
                    // 7 (userDenied) = usuário tocou "Não conectar" no prompt → NÃO
                    // reseta a flag (senão o prompt voltaria a cada ~3s, no ritmo do
                    // polling do cmd 80). Fica pro fallback manual nesta sessão.
                    if isHotspotDomain, nsError.code == 7 {
                        self?.motoNetHint = "Você recusou entrar na rede \(ssid). Pra tentar de novo: Reiniciar conexão — ou entre manualmente em Ajustes → Wi-Fi."
                        return
                    }
                    if isHotspotDomain, nsError.code == 8 {
                        // Entrada 34: code 8 ("internal") foi o resultado de TODAS as
                        // tentativas de setembro — típico de app sem a entitlement
                        // HotspotConfiguration na assinatura (o IPA do CI saía sem
                        // assinatura nenhuma, então o Sideloadly não tinha como saber dela;
                        // a partir da 0.34 o CI embute as entitlements). Caminho garantido:
                        // entrar uma vez à mão — o iOS lembra e reentra sozinho depois.
                        self?.motoNetHint = "O iOS bloqueou a conexão automática (code 8). Entre uma vez à mão: Ajustes → Wi-Fi → Outra… → Nome \(ssid), Segurança WPA2/WPA3, Senha abaixo. O iPhone lembra e entra sozinho nas próximas vezes."
                    }
                    // Demais erros (ex.: 8 internal): tenta de novo — mas no máximo a cada
                    // 30s (antes era a cada cmd 80, ~3s: 33 falhas seguidas no 7º teste).
                    // 2ª revisão: exceto se a tentativa que falhou começou ANTES da 1ª oferta
                    // (a especulativa do status -1, talvez com a rede nem no ar) e a oferta já
                    // chegou — aí a próxima oferta tenta na hora.
                    let startedBeforeOffer = self?.panelJoinStartedBeforeOffer ?? false
                    let offerSeen = self?.didSeeCarNetworkOffer ?? false
                    if startedBeforeOffer && offerSeen {
                        FrameLogger.shared.logEvent("a tentativa que falhou começou antes de a moto oferecer a rede — a próxima oferta tenta de novo na hora")
                        self?.panelWifiJoinRetryNotBefore = nil
                    } else {
                        self?.panelWifiJoinRetryNotBefore = Date().addingTimeInterval(30)
                    }
                    self?.didAttemptPanelWifiJoin = false
                } else {
                    FrameLogger.shared.logEvent("entrou (ou já estava) no AP do painel: \(ssid)")
                    self?.motoNetHint = "Entrou na rede da moto (\(ssid)) — aguardando IP…"
                    self?.panelNetworkJoinConfirmation = (ipBeforeJoin, false)
                    // O DHCP no AP novo pode demorar uns segundos — chama já; se o en0 ainda
                    // não tem IP, o próximo cmd 80 do polling tenta de novo.
                    self?.connectOverMotoNetIfPossible()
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
    /// Entrada 37: o iOS relançou o app por causa de um evento BLE pendente (State Restoration).
    public nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let peripherals = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral]) ?? []
        let names = peripherals.map { $0.name ?? $0.identifier.uuidString }.joined(separator: ", ")
        // Começa do zero (o handshake/estado dessas conexões morreu junto com o processo
        // antigo): cancela as restauradas e deixa o `startScan` armar a pendente de novo.
        for peripheral in peripherals { central.cancelPeripheralConnection(peripheral) }
        Task { @MainActor in
            FrameLogger.shared.logEvent("State Restoration: iOS relançou o app por evento BLE (periféricos restaurados: \(peripherals.isEmpty ? "nenhum" : names)) — recomeçando a conexão")
            self.restoredByOS = true
        }
    }

    public nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let newState = central.state
        Task { @MainActor in
            FrameLogger.shared.logEvent("Bluetooth central state: \(newState.rawValue)")
            if newState == .poweredOn {
                if self.restoredByOS {
                    self.restoredByOS = false
                    if !self.userInitiatedDisconnect, self.hasKnownPanel { self.startScan() }
                }
                // Na abertura do app: pronto pra escanear quando a UI chamar startScan().
                // Entrada 34 (revisão): se o Bluetooth VOLTOU (reset do iOS, liga/desliga na
                // Central de Controle) depois de uma sessão, recomeça sozinho — antes ficava
                // em "Bluetooth indisponível" até tocar Conectar (com o celular bloqueado:
                // nunca mais voltava).
                if case .disconnected = state, !userInitiatedDisconnect, !isFullResetInProgress {
                    FrameLogger.shared.logEvent("Bluetooth voltou — recomeçando a procura pelo painel")
                    startScan()
                }
            } else {
                // Bluetooth desligado/reset invalida qualquer conexão pendente (entrada 34) e
                // o periférico atual — o iOS não garante `didDisconnectPeripheral` aqui.
                hasPendingKnownConnect = false
                pendingRearmTimer?.invalidate()
                pendingRearmTimer = nil
                cancelConnectWatchdog()
                handshakeTimerSource?.cancel()
                handshakeTimerSource = nil
                writeCharacteristic = nil
                panelPeripheral = nil
                if !userInitiatedDisconnect, MirrorStreamListener.shared.isMirrorSessionAlive {
                    // Mesma regra do `didDisconnectPeripheral`: vídeo segue pelo WiFi.
                    state = .connectedMirrorOnly
                } else {
                    state = .disconnected(reason: "Bluetooth indisponível (\(newState.rawValue))")
                }
            }
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                            advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        // Entrada 34 (revisão): o aceite sai do CONTEÚDO do anúncio, lido aqui na entrega —
        // UUID 6967 anunciado (o que a fase 1 com filtro garante), nome `WSB_EC_` (fase 2,
        // sem filtro) ou o painel memorizado. Antes dependia da flag `isUUIDFilteredScan`
        // lida DEPOIS, no MainActor: a flag vira "com filtro" com descobertas da fase sem
        // filtro ainda na fila do BLE, e qualquer fone/relógio por perto virava "match".
        let advertisedServices = ((advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? [])
            + ((advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID]) ?? [])
        let matchedByService = advertisedServices.contains(Self.advertisedServiceUUID)
        let matchedByName = name?.hasPrefix(Self.expectedNamePrefix) ?? false
        let identifier = peripheral.identifier
        Task { @MainActor in
            guard !didFindPeripheral else { return }
            // Defesa extra além do `stopScan()` em `disconnect()` (ver comentário lá) — um
            // `didDiscover` já pode estar em voo (na queue do CoreBluetooth) no instante exato
            // em que `disconnect()` roda, então checar a flag aqui de novo garante que nenhuma
            // reconexão comece depois que o usuário pediu pra desconectar.
            guard !userInitiatedDisconnect else { return }
            // É o painel memorizado: mesmo identificador do iOS, ou mesmo nome anunciado
            // (`WSB_EC_` + fim do MAC — cobre o identificador que mudou, 2ª revisão).
            let isKnownPanel = identifier == knownPanelIdentifier || (name != nil && name == knownPanelName)
            let accepted = matchedByService || matchedByName || isKnownPanel
            FrameLogger.shared.logDiscovery(name: name, rssi: RSSI.intValue, matchedFilter: accepted)
            guard accepted else { return }
            // Entrada 34 (revisão): com painel memorizado, OUTRO painel (moto de um amigo
            // num rolê) é ignorado — antes o app largava a conexão pendente com o painel do
            // usuário, conectava no do amigo e ainda o memorizava. Pra trocar de painel de
            // verdade: botão "Esquecer painel memorizado".
            if hasKnownPanel && !isKnownPanel {
                logOnce("otherPanel-\(identifier.uuidString)", "scan: outro painel por perto (\(name ?? "sem nome")) IGNORADO — o app só conecta no painel memorizado\(knownPanelName.map { " (\($0))" } ?? "") (pra trocar: Esquecer painel memorizado)")
                if ignoredOtherPanelName == nil { ignoredOtherPanelName = name ?? "painel sem nome" }
                return
            }
            stopScanAndScanTimers()
            state = .connecting
            lastDiscoveredPanelName = name
            // Só decide com o app ativo (em background o connect não expira — ver o watchdog).
            armConnectWatchdog(phase: "conexão BLE depois do scan", onlyInForeground: true)
            // Entrada 34: o scan achou o MESMO painel da conexão pendente → ela conecta
            // sozinha (o painel está anunciando agora); não duplica o connect.
            if hasPendingKnownConnect, panelPeripheral?.identifier == identifier { return }
            panelPeripheral = peripheral
            peripheral.delegate = self
            centralManager.connect(peripheral, options: nil)
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            // Entrada 34: conexão de um periférico que deixou de ser o alvo (ex.: pendente
            // antiga que venceu a corrida com o cancelamento) — derruba e ignora.
            guard panelPeripheral?.identifier == peripheral.identifier else {
                FrameLogger.shared.logEvent("conectou num periférico que não é mais o alvo — cancelando")
                centralManager.cancelPeripheralConnection(peripheral)
                return
            }
            // Corrida com o "Desconectar" do usuário: a pendente pode completar no mesmo
            // instante do cancelamento — respeita a intenção do usuário.
            guard !userInitiatedDisconnect else {
                centralManager.cancelPeripheralConnection(peripheral)
                return
            }
            let viaPendingConnect = hasPendingKnownConnect
            hasPendingKnownConnect = false
            pendingConnectFailures = 0
            ignoredOtherPanelName = nil
            if state == .scanning {
                // A conexão pendente venceu o scan (caso típico com o celular bloqueado).
                stopScanAndScanTimers()
            }
            FrameLogger.shared.logEvent("conectou no periférico BLE (nível CoreBluetooth, antes do GATT/handshake)\(viaPendingConnect ? " — via conexão pendente com o painel conhecido" : "")")
            state = .discoveringServices
            armConnectWatchdog(phase: "descoberta do serviço GATT b360")
            peripheral.discoverServices([Self.serviceUUID])
        }
    }

    /// Antes de 2026-09-08 esse delegate nem existia — uma falha aqui (ex.: painel fora de
    /// alcance no exato momento do connect) deixava o app preso silenciosamente em
    /// "conectando", sem nada no log pra explicar.
    public nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            FrameLogger.shared.logEvent("FALHA ao conectar no periférico: \(error?.localizedDescription ?? "sem detalhe")")
            guard panelPeripheral?.identifier == peripheral.identifier else { return }
            let wasPending = hasPendingKnownConnect
            hasPendingKnownConnect = false
            panelPeripheral = nil
            writeCharacteristic = nil
            cancelConnectWatchdog()
            guard !userInitiatedDisconnect else { return }
            // Entrada 34 (revisão): falhou a conexão PENDENTE com o scan ainda rodando — o
            // scan segue; só rearma a pendente, com respiro crescente (uma falha persistente
            // não pode virar um ciclo que acorda o app a cada 2s). Antes ia pra
            // `.disconnected` + auto-reconnect, que corria com o scan ainda vivo.
            if wasPending, state == .scanning {
                schedulePendingConnectRearm()
                return
            }
            state = .disconnected(reason: error?.localizedDescription ?? "falha ao conectar")
            // Entrada 34: antes o app parava aqui pra sempre (nenhum retry) — com o
            // celular bloqueado isso era outra forma de nunca mais voltar.
            scheduleAutoReconnect()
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
            // Entrada 34: callback de um periférico que já não é o atual — o cancelamento
            // do reset completo (que zera `panelPeripheral` na hora) ou uma conexão
            // pendente obsoleta abandonada. Só registra: quem recomeça é o próprio reset
            // (rearme de 3s) ou o alvo novo. Antes este caminho agendava um auto-reconnect
            // em cima do rearme (dois scans em 1s no log de 29/09).
            guard panelPeripheral?.identifier == peripheral.identifier else {
                FrameLogger.shared.logEvent("DESCONECTOU (periférico que não é mais o atual — reset/troca de alvo): \(reason)")
                return
            }
            FrameLogger.shared.logEvent("DESCONECTOU do painel: \(reason)")
            hasPendingKnownConnect = false
            cancelConnectWatchdog()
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
            scheduleAutoReconnect()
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
        let identifier = peripheral.identifier
        for characteristic in characteristics where characteristic.uuid == Self.characteristicUUID {
            Task { @MainActor in
                // 2ª revisão: callback de uma tentativa já abandonada (watchdog/reset) não
                // mexe na tentativa atual.
                guard panelPeripheral?.identifier == identifier else { return }
                writeCharacteristic = characteristic
            }
            peripheral.setNotifyValue(true, for: characteristic)
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.isNotifying else { return }
        let identifier = peripheral.identifier
        Task { @MainActor in
            // 2ª revisão: só vale pra tentativa ATUAL e na fase certa — um callback atrasado
            // de uma tentativa que o watchdog/reset já derrubou punha `.handshaking` e ligava
            // o keepalive sem periférico ("Autenticando…" pra sempre, sem auto-reconnect).
            guard panelPeripheral?.identifier == identifier, state == .discoveringServices else {
                FrameLogger.shared.logEvent("notificação GATT ignorada — tentativa abandonada ou fora de fase (estado \(state))")
                return
            }
            // GATT pronto — daqui em diante quem manda é o cmd 80 (sem watchdog: o painel
            // pode ficar em "autenticando" (-1) o tempo que precisar).
            cancelConnectWatchdog()
            state = .handshaking
            // primeiro frame da sessão real: identificação do cliente.
            // Entrada 34: o phoneType decide que rede o painel monta (ver
            // `ECPHandshake.PhoneType`/`BuildNetStatus`): Android (0, o valor copiado da
            // captura Android desde o início) → o painel pede o hotspot do celular (status
            // 2); iPhone (1) → o painel oferece a REDE DELE (status 1 + credenciais) — é o
            // fluxo do app oficial de iOS. Por isso o modo Rede da moto nunca engatava: o
            // painel nunca oferecia a rede pra um "Android".
            let phoneType: ECPHandshake.PhoneType = hotspotConfig?.bridgeMode == .motoNet ? .ios : .android
            FrameLogger.shared.logEvent(phoneType == .ios
                ? "cmd 48: anunciando phoneType=1 (iPhone) — modo Rede da moto: o painel deve oferecer a rede própria (status 1)"
                : "cmd 48: anunciando phoneType=0 (Android) — modo Hotspot Pessoal: o painel deve pedir o hotspot do celular (status 2)")
            if let info = try? ECPHandshake.buildClientInfo(phoneType: phoneType, phoneID: phoneID) {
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
                    handleBuildNetStatus(status)
                }
                if frame.command == ECPCommand.networkInterfaceReport,
                   let ifaces = ECPWifiBridge.parseNetworkInterfaceReport(frame.payload),
                   let ip = ifaces.first(where: { !$0.ip.isEmpty && $0.ip != "0.0.0.0" })?.ip {
                    // Persiste o IP — ver comentário de `lastKnownPanelIP` — pra permitir
                    // `reconnectMirrorBridge()` recuperar uma queda de mirror sem esperar
                    // um novo cmd 83 do painel.
                    lastKnownPanelIP = ip
                    let motoNet = hotspotConfig?.bridgeMode == .motoNet
                    if motoNet, ip.hasPrefix("172.20.10.") {
                        // Entrada 34: no modo rede da moto o painel entrou no Hotspot
                        // Pessoal (credencial lembrada de sessões antigas) — o espelhamento
                        // sobe mesmo assim, mas pelo caminho frágil.
                        logOnce("panelOnHotspot", "rede da moto: ATENÇÃO o painel entrou no Hotspot Pessoal do iPhone (\(ip)) em vez de oferecer a rede dele — desligue o Hotspot Pessoal e reinicie a conexão pra usar a rede da moto")
                        motoNetHint = "O painel entrou no seu Hotspot Pessoal. Pra usar a rede da moto: desligue o Hotspot Pessoal e toque em Reiniciar conexão."
                    }
                    // Abre 10920/10921/10922 ANTES do identity check terminar — ver
                    // MirrorStreamListener.swift e ESTADO_DO_PROJETO.md seção 7.2.
                    MirrorStreamListener.shared.start()
                    mirrorBridge.connect(toPanelIP: ip, strategy: routeStrategy(forPanelIP: ip))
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

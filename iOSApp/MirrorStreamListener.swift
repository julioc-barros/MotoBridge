import Foundation
import Network
import UIKit

/// Servidores TCP nas portas 10920/10921/10922 — descoberta feita lendo o APK decompilado
/// do app oficial (ver ESTADO_DO_PROJETO.md, seções 7.2-7.4): depois do identity-check
/// (porta 10930, já implementado em `MirrorBridgeClient`) ser aceito, o app oficial NÃO
/// manda mais nada saindo. Em vez disso ele abre esses três servidores LOCAIS e fica
/// esperando o PAINEL conectar de volta neles — canal de controle (`VirtualDisplay`/
/// `ImageReader`) na 10921, canal de dados (`MediaCodec`, vídeo H264 de verdade) na 10920,
/// e um canal de controle/gate ("PxcService") na 10922.
///
/// **Estado atual (2026-09-10, seções 7.5/7.6):** implementa de verdade o handshake de
/// controle da 10922 (dois tipos de conexão — "hello" 65536 e 131072 — e a troca
/// `ECP_C2P_CLIENT_INFO`, tipo 65552→65553, com um JSON de identidade do telefone), o
/// protocolo da 10921 (`ReqConfigCapture` 16→17, `GetVersion` 48→49, heartbeat 64→65, e
/// `REQ_RV_DATA_START` 112→113 — achado do teste de campo de 2026-09-10: sem essa
/// resposta o painel ficava preso num loop de reconectar/tentar de novo a cada ~650ms) e
/// um handler dedicado da 10920 (`REQ_RV_DATA_NEXT`=114, framing RAW diferente do
/// `ReqBase`). **Agora liga vídeo H264 de verdade** (seção 7.6): `cmdType=112` dispara
/// `MirrorVideoPipeline` (ReplayKit captura a UI do app + VideoToolbox codifica H264
/// Annex-B), e `cmdType=114` serve os frames reais da fila quando disponíveis, caindo pra
/// "sem frame pronto" só enquanto o encoder ainda não produziu nada. Ainda não validado em
/// teste de campo — ver seção 7.6 pro status e as lacunas conhecidas (sem negociação de
/// timestamp/cmdType 96, resize por stretch simples sem aspect ratio). Qualquer comando
/// que ainda não implementamos recebe a mesma resposta "não suportado" que o app oficial
/// manda (mantendo a conexão viva quando aplicável), replicando `b1.java`/`om.m0`/
/// `RLY_UN_SUPPORT` do decompilado.
@MainActor
public final class MirrorStreamListener {
    public static let shared = MirrorStreamListener()

    private struct Channel {
        let label: String
        let port: UInt16
    }

    // MARK: - CmdBaseHead (porta 10922 / Pxc)

    /// `CmdBaseHead` (classe `net.easyconn.carman.sdk_communication.i` no APK decompilado):
    /// struct fixo de 16 bytes little-endian. type(0-3) / length(4-7, = 16 + tamanho do
    /// body) / checksum(8-11, = length XOR type) / reserved(12-15). Achado importante da
    /// seção 7.4: o app oficial NUNCA zera `reserved` nas respostas — ele reaproveita a
    /// mesma instância do header recebido, só troca `type`, então `reserved` sempre é
    /// ecoado de volta igual veio (mesmo quando o valor observado até agora sempre foi 0).
    private struct CmdBaseHead {
        let type: UInt32
        let length: UInt32
        let checksum: UInt32
        let reserved: UInt32

        var isValid: Bool { (length ^ type) == checksum }

        /// Decodifica os 16 primeiros bytes SEM validar o checksum (validação é
        /// responsabilidade de quem chama — `isValid` — porque mesmo um header com
        /// checksum errado ainda precisa ser "consumido" corretamente do buffer usando
        /// o `length` declarado, senão perdemos a sincronia do framing).
        static func parseHeader(_ data: Data) -> CmdBaseHead? {
            guard data.count >= 16 else { return nil }
            let bytes = [UInt8](data.prefix(16))
            func le32(_ offset: Int) -> UInt32 {
                UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8) | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
            }
            return CmdBaseHead(type: le32(0), length: le32(4), checksum: le32(8), reserved: le32(12))
        }

        func encoded() -> Data {
            var bytes = [UInt8]()
            bytes.reserveCapacity(16)
            func appendLE32(_ v: UInt32) {
                bytes.append(UInt8(v & 0xFF))
                bytes.append(UInt8((v >> 8) & 0xFF))
                bytes.append(UInt8((v >> 16) & 0xFF))
                bytes.append(UInt8((v >> 24) & 0xFF))
            }
            appendLE32(type)
            appendLE32(length)
            appendLE32(checksum)
            appendLE32(reserved)
            return Data(bytes)
        }

        /// Monta header+body de uma mensagem pra ENVIAR: `length` = 16 + body.count,
        /// `checksum` = length XOR type (mesma regra usada nas mensagens recebidas).
        static func build(type: UInt32, body: Data, reserved: UInt32) -> Data {
            let length = UInt32(16 + body.count)
            let header = CmdBaseHead(type: type, length: length, checksum: length ^ type, reserved: reserved)
            return header.encoded() + body
        }
    }

    // MARK: - ReqBase (portas 10920/10921 — protocolo "RV"/mirror, achado na seção 7.4)

    /// `Protocol.ReqBase` no decompilado: header de 8 bytes little-endian, SEM checksum —
    /// framing diferente do `CmdBaseHead` da 10922. cmdType(0-1, UInt16) / cmdLength(2-3,
    /// UInt16, tamanho do body que segue) / cmdToken(4-7, UInt32 — nas respostas do app
    /// oficial é SEMPRE 0, nunca ecoa o token do pedido, confirmado em `b.java` `q()`).
    private struct ReqBase {
        let cmdType: UInt16
        let cmdLength: UInt16
        let cmdToken: UInt32

        static func parseHeader(_ data: Data) -> ReqBase? {
            guard data.count >= 8 else { return nil }
            let b = [UInt8](data.prefix(8))
            let cmdType = UInt16(b[0]) | (UInt16(b[1]) << 8)
            let cmdLength = UInt16(b[2]) | (UInt16(b[3]) << 8)
            let cmdToken = UInt32(b[4]) | (UInt32(b[5]) << 8) | (UInt32(b[6]) << 16) | (UInt32(b[7]) << 24)
            return ReqBase(cmdType: cmdType, cmdLength: cmdLength, cmdToken: cmdToken)
        }

        /// Monta header+body de uma resposta — `cmdToken` sempre 0 (ver comentário acima).
        static func build(cmdType: UInt16, body: Data) -> Data {
            var bytes = [UInt8]()
            bytes.reserveCapacity(8)
            bytes.append(UInt8(cmdType & 0xFF))
            bytes.append(UInt8((cmdType >> 8) & 0xFF))
            let len = UInt16(body.count)
            bytes.append(UInt8(len & 0xFF))
            bytes.append(UInt8((len >> 8) & 0xFF))
            bytes.append(contentsOf: [0, 0, 0, 0]) // cmdToken
            return Data(bytes) + body
        }
    }

    // MARK: - Constantes de protocolo (ver ESTADO_DO_PROJETO.md seção 7.3/7.4)

    /// Tipos de "hello" na 10922 — cada um inicia uma conexão TCP nova e distinta.
    private static let pxcHelloType: UInt32 = 65536      // 0x10000 — vira thread receptora "b1"/"-C2P"
    private static let p2cHelloType: UInt32 = 131072     // 0x20000 — vira thread emissora "x0" (sinaliza "PXC conectado")
    private static let clientInfoType: UInt32 = 65552    // 0x10010 — ECP_C2P_CLIENT_INFO (painel manda info de si, espera JSON de volta)

    /// Resposta fixa pra qualquer `CmdBaseHead` de tipo PAR que não reconhecemos —
    /// replica `mm.m0`/`z0.sendCmd()` do decompilado byte a byte (type=0x80000010,
    /// length=16, checksum=length^type=0x80000000, reserved=0 — header "fresco", não
    /// reaproveita o recebido). Tipo ÍMPAR não reconhecido: o app oficial derruba a
    /// conexão (`b1.java`), replicado em `handleCmdBaseHead` abaixo.
    private static let unsupportedCmdBaseHeadReply = Data([
        0x10, 0x00, 0x00, 0x80, 0x10, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00,
    ])

    /// `Protocol.RLY_UN_SUPPORT` = 32514 (0x7F02) — resposta padrão nas portas
    /// 10920/10921 pra qualquer `cmdType` que ainda não implementamos. Mantém a conexão
    /// viva (diferente do "tipo ímpar" da 10922).
    private static let reqBaseUnsupportedReply = ReqBase.build(cmdType: 32514, body: Data())

    /// Resposta da porta 10920 (`REQ_RV_DATA_NEXT`=114) quando não há frame de vídeo
    /// pronto pra mandar — 4 bytes zero, framing RAW (sem header `ReqBase`), replica
    /// `Protocol.INT_ZERO` escrito por `q0.java` no decompilado (ver seção 7.5).
    private static let dataChannelNoFrameReply = Data([0x00, 0x00, 0x00, 0x00])

    /// UUID estável por instalação — usado no campo `phoneUUID` do JSON de resposta ao
    /// `ECP_C2P_CLIENT_INFO`. Cosmético: a seção 7.4 confirma que o app oficial também só
    /// usa um `UUID.randomUUID()` persistido localmente aqui, sem validação criptográfica
    /// pelo painel.
    private static let phoneUUID: String = {
        let key = "MotoBridge.mirrorPhoneUUID"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let uuid = UUID().uuidString
        UserDefaults.standard.set(uuid, forKey: key)
        return uuid
    }()

    /// Nomes/portas conforme identificados no decompilado (ver seção 7.2 do
    /// ESTADO_DO_PROJETO.md) — `t0.I0` (ctrl=10921, data=10920) e `h0.y` (10922).
    private static let channels: [Channel] = [
        Channel(label: "data(MediaCodec/H264)", port: 10920),
        Channel(label: "ctrl(VirtualDisplay)", port: 10921),
        Channel(label: "Pxc", port: 10922),
    ]

    /// Queue dedicada pra I/O de rede das 3 portas — 2026-09-10, estabilização do Mirror (ver
    /// ESTADO_DO_PROJETO.md). Antes `listener.start`/`connection.start` usavam `queue: .main`:
    /// isso faz o próprio Network.framework (não só o nosso callback) processar leitura/escrita
    /// na main thread, inclusive o envio de frames de vídeo de até ~76KB. Teste de campo de
    /// 2026-09-10 viu desconexões BLE (Bug B) só durante espelhamento ativo — hipótese principal
    /// é contenção de main thread entre esse I/O + o encode do MirrorVideoPipeline + o keepalive
    /// do BLEManager. Handlers já saltam pra `@MainActor` via `Task` internamente pra mexer no
    /// estado da classe, então mudar só a queue de entrega/I/O não muda nenhuma lógica.
    private static let networkQueue = DispatchQueue(label: "com.motobridge.mirror.net", qos: .userInitiated)

    private var listeners: [NWListener] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var recvBuffers: [ObjectIdentifier: Data] = [:]
    private var started = false

    /// Contador de frames `type=0x80000010` (RLY "unsupported" do PAINEL) recebidos no Pxc —
    /// usado só pra AMOSTRAR o log (19º teste de campo: 2184 linhas desse cmd em loop).
    /// Ver o guard dedicado em `handleCmdBaseHead` pro porquê de não responder a ele.
    private var pxcUnsupportedEchoCount = 0

    // Amostragem do canal de dados (10920) — descoberta do 21º teste: ~18 pedidos/s ×
    // 2 linhas cada (RX cmdType=114 + TX do frame com hex preview) enchiam o ring buffer
    // de 4000 entradas do FrameLogger em ~80s. Resultado: o log exportado só cobria os
    // ÚLTIMOS ~80s da sessão, e as evidências dos eventos que interessavam (bloqueio de
    // tela → QR code; a única queda não recuperada) foram evictadas antes do export.
    // Amostra 1ª + a cada 200 (~1 linha a cada ~11s por tipo); TRANSIÇÕES (frame↔sem
    // frame) sempre logadas — são elas que marcam o instante em que o pipeline parou.
    private static let dataChannelLogSampleEvery = 200
    private var dataChannelRequestCount = 0
    private var dataChannelFrameTxCount = 0
    private var dataChannelNoFrameTxCount = 0
    /// Respostas vazias CONSECUTIVAS. Transição frame↔vazio simples NÃO serve de evento de
    /// log (apontado na revisão independente): em modo sintético o pipeline alimenta 1
    /// frame/s mas o painel puxa ~18/s — a fila alterna frame↔vazio a cada segundo por
    /// DESIGN, e logar cada alternância seria ~2 linhas/s (o problema que viemos resolver).
    /// O evento que interessa é STARVATION: `dataChannelStarvationStreak` (~5s de vazio
    /// contínuo, casando com a janela do `isActivelyDeliveringVideo`) — isso sim marca o
    /// instante em que a captura parou de verdade (ex.: bloqueio de tela sem fallback).
    private var dataChannelEmptyStreak = 0
    private static let dataChannelStarvationStreak = 90 // ≈5s a ~18 pulls/s
    /// `true` = starvation já logada pra streak atual (loga 1× por episódio; a
    /// recuperação — próximo frame servido — também é logada 1×).
    private var dataChannelStarvationLogged = false

    // HISTÓRICO do heartbeat Pxc (reenvio do ack hello a cada 5s por conexão):
    // - Entrada (17): adicionado como experimento.
    // - Entrada (20): REVERTIDO — o painel respondia a cada ack não solicitado com um
    //   "unsupported" (0x80000010) e o nosso handler genérico respondia de volta → loop
    //   de 2184 linhas no 19º teste.
    // - Entrada (21), 20º teste (2026-09-11): REATIVADO. Com o heartbeat removido, o
    //   painel passou a MATAR a própria stack de mirror ~8-10s depois do vídeo começar a
    //   fluir, em 3 sessões seguidas (parou de puxar na 10920 E de mandar heartbeat na
    //   10921, com TCP ainda aberto — imagem congelada até desconexão manual). No 19º
    //   teste, com heartbeat ativo, o painel nunca parou de puxar (~18 req/s) mesmo em
    //   gaps longos de captura. Conclusão: o painel exige tráfego periódico no Pxc pra
    //   manter a sessão de mirror viva, e o heartbeat era o que fornecia isso. O loop
    //   (motivo do revert) já não é possível: o guard de `unsupportedReplyType` em
    //   `handleCmdBaseHead` absorve o 0x80000010 do painel sem responder.
    private static let pxcHeartbeatInterval: TimeInterval = 5.0
    /// Um timer por conexão Pxc que recebeu hello (o painel abre DUAS na 10922: C2P e
    /// P2C). Cancelado em `.failed`/`.cancelled`/`stop()` via `stopPxcHeartbeat(id:)`.
    private var pxcHeartbeatTimers: [ObjectIdentifier: DispatchSourceTimer] = [:]
    /// Payload de cada batida = o MESMO ack de hello (type 65537 ou 131073) que a conexão
    /// recebeu na abertura — idêntico ao comportamento validado no 19º teste.
    private var pxcHeartbeatPayloads: [ObjectIdentifier: Data] = [:]

    /// Ver comentário de `pxcHeartbeatTimers`. O log da batida é AMOSTRADO (1ª + a cada
    /// 12 ≈ 1 linha/min por conexão) pra não inundar o ring buffer; a eventual resposta
    /// "unsupported" do painel é absorvida em silêncio pelo guard de
    /// `unsupportedReplyType` (log amostrado 1/100).
    private func startPxcHeartbeat(for connection: NWConnection, channel: Channel, payload: Data) {
        let id = ObjectIdentifier(connection)
        pxcHeartbeatTimers[id]?.cancel()
        pxcHeartbeatPayloads[id] = payload
        let timer = DispatchSource.makeTimerSource(queue: Self.networkQueue)
        timer.schedule(deadline: .now() + Self.pxcHeartbeatInterval, repeating: Self.pxcHeartbeatInterval)
        timer.setEventHandler { [weak self, weak connection] in
            Task { @MainActor in
                guard let self, let connection else { return }
                let id = ObjectIdentifier(connection)
                // Conexão já saiu do registro (caiu/encerrou): os mesmos caminhos cancelam
                // o timer, mas essa guarda cobre a janela entre os dois eventos.
                guard self.connections[id] != nil, let data = self.pxcHeartbeatPayloads[id] else { return }
                self.pxcHeartbeatBeatCount += 1
                let beat = self.pxcHeartbeatBeatCount
                let shouldLog = beat == 1 || beat % 12 == 0
                connection.send(content: data, completion: .contentProcessed { error in
                    Task { @MainActor in
                        if let error {
                            FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: erro ao mandar heartbeat Pxc — \(error.localizedDescription)")
                        } else if shouldLog {
                            FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: TX heartbeat Pxc (reenvio do ack hello, batida nº \(beat), log amostrado 1/12)")
                        }
                    }
                })
            }
        }
        timer.resume()
        pxcHeartbeatTimers[id] = timer
    }

    /// Contador GLOBAL de batidas (todas as conexões Pxc) — só pra amostrar o log.
    /// Zerado em `stop()`.
    private var pxcHeartbeatBeatCount = 0

    private func stopPxcHeartbeat(id: ObjectIdentifier) {
        pxcHeartbeatTimers[id]?.cancel()
        pxcHeartbeatTimers.removeValue(forKey: id)
        pxcHeartbeatPayloads.removeValue(forKey: id)
    }

    /// 2026-09-11 — reconexão limpa sem refazer o handshake inteiro. O device info do
    /// painel anuncia `supportMirrorReconnect:true` (MotoBridge_ECP_Handoff.md seção 8):
    /// quando uma conexão de mirror cai, o painel é capaz de reconectar SOZINHO nos
    /// nossos listeners (que continuam abertos), sem precisar de um novo "convite"
    /// completo (cmd82/83 + identity-check na 10930 — que reseta a tela do painel pro QR
    /// code). Antes, qualquer `.failed` disparava o re-convite na hora. Agora: ao cair
    /// uma conexão com o pipeline ainda ativo, abrimos uma janela de graça; quando ela
    /// expira, olhamos quais portas estão vivas (`connectionPorts`): se as 3 portas de
    /// mirror estão conectadas de novo, o painel se recuperou sozinho e o re-convite é
    /// dispensado (a tela do painel nem pisca). Reconexão PARCIAL (ex.: só a 10922
    /// voltou) NÃO dispensa a rede de segurança — o re-convite completo dispara mesmo
    /// assim (apontado na revisão independente: cancelar a janela no primeiro accept
    /// deixava o vídeo congelado sem recuperação nesse cenário). O
    /// `reconnectMirrorBridge()` continua com o debounce de 5s dele intacto.
    private static let mirrorReconnectGrace: TimeInterval = 4.0
    private var reconnectGraceTimer: DispatchSourceTimer?
    /// Porta de cada conexão aceita ainda viva — mantido em `accept` e limpo junto com
    /// `connections` (`.failed`/`.cancelled`/`stop()`). Usado só pela janela de graça
    /// acima pra saber se as 3 portas de mirror estão conectadas.
    private var connectionPorts: [ObjectIdentifier: UInt16] = [:]
    private static let requiredMirrorPorts: Set<UInt16> = [10920, 10921, 10922]

    // MARK: - Saúde da sessão de mirror (entrada 26, 25º teste)
    //
    // ACHADO-CHAVE do 25º teste: o BLE cai (CBErrorDomain code=6) minutos depois do
    // bloqueio, mas a sessão de mirror WiFi sobrevive SOZINHA por 10+ min (painel puxando
    // ~21 req/s na 10920, heartbeat na 10921) — e o painel NÃO re-anuncia BLE enquanto a
    // sessão de mirror dele está viva. O scan de reconexão rodou 10 min sem achar nada; a
    // única saída era matar o app (o que fecha os listeners → painel derruba a sessão →
    // volta a anunciar). Estes campos dão ao BLEManager a visão de "a sessão de mirror
    // está viva?" pra: (a) NÃO escanear à toa enquanto ela vive (estado
    // `.connectedMirrorOnly`), e (b) disparar o reset completo (fechar/reabrir listeners,
    // o "matar o app sem matar o app") assim que ela morrer.

    /// Timestamp do último byte RECEBIDO do painel em qualquer porta de mirror — o painel
    /// saudável manda tráfego contínuo (pulls ~21/s na 10920, heartbeat 1/s na 10921),
    /// então silêncio prolongado = sessão morta, mesmo que o TCP ainda não tenha
    /// reportado `.failed` (keepalive TCP leva ~50s no pior caso).
    private var lastPanelRxDate: Date?
    /// `true` = a morte da sessão atual já foi reportada ao BLEManager;
    /// rearmado quando tráfego novo chega OU após `deathReportRearmSeconds` (se a
    /// primeira recuperação — ex.: re-convite via BLE — falhou em silêncio, o watchdog
    /// reporta de novo e a próxima tentativa escala pro reset completo).
    private var sessionDeathReported = false
    /// Momento do último reporte de morte — base do rearme automático acima.
    private var lastDeathReportAt: Date?
    /// Espera entre reportes repetidos da MESMA morte de sessão (dá tempo da tentativa
    /// de recuperação anterior surtir efeito antes de escalar).
    private static let deathReportRearmSeconds: TimeInterval = 30.0
    /// Watchdog da sessão (5 em 5s) — criado em `start()`, cancelado em `stop()`.
    private var sessionWatchdogTimer: DispatchSourceTimer?
    /// Janela de silêncio pra declarar a sessão morta. 12s = ~250 pulls perdidos do
    /// painel — folga sobre qualquer pausa legítima observada em campo.
    private static let sessionSilenceTimeout: TimeInterval = 12.0

    /// Sessão de mirror considerada VIVA: listeners abertos + pelo menos uma conexão do
    /// painel + tráfego recebido há menos de `sessionSilenceTimeout`. Consultado pelo
    /// `BLEManager` quando o BLE cai (25º teste: se isto é true, escanear é inútil).
    var isMirrorSessionAlive: Bool {
        guard started, !connections.isEmpty, let last = lastPanelRxDate else { return false }
        return Date().timeIntervalSince(last) < Self.sessionSilenceTimeout
    }

    /// Listeners abertos? Usado pela escalada do scan no `BLEManager` (se um scan roda
    /// ~20s sem achar o painel E os listeners ainda estão abertos, provavelmente o painel
    /// está preso numa sessão zumbi conosco — o reset completo fecha as portas e o força
    /// a re-anunciar BLE).
    var isStarted: Bool { started }

    private func startSessionWatchdog() {
        sessionWatchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: Self.networkQueue)
        timer.schedule(deadline: .now() + 5.0, repeating: 5.0)
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self, self.started else { return }
                // Só vigia depois que o painel já mandou ALGO nesta sessão de listeners —
                // antes disso, silêncio é o estado normal (esperando o painel conectar).
                guard let last = self.lastPanelRxDate else { return }
                let silence = Date().timeIntervalSince(last)
                guard silence > Self.sessionSilenceTimeout else { return }
                if self.sessionDeathReported {
                    // Já reportamos esta morte — rearma só depois da janela de rearme,
                    // pra não martelar o BLEManager a cada tick de 5s.
                    guard let lastReport = self.lastDeathReportAt,
                          Date().timeIntervalSince(lastReport) > Self.deathReportRearmSeconds else { return }
                }
                self.sessionDeathReported = true
                self.lastDeathReportAt = Date()
                FrameLogger.shared.logEvent(String(format: "MirrorStream: WATCHDOG — sessão de mirror morta (%.0fs sem tráfego do painel em nenhuma porta) — pedindo recuperação ao BLEManager", silence))
                BLEManager.shared?.mirrorSessionRecoveryNeeded(reason: "watchdog: \(Int(silence))s sem tráfego do painel")
            }
        }
        timer.resume()
        sessionWatchdogTimer = timer
    }

    /// Parâmetros negociados no `ReqConfigCapture` (cmdType=16, 10921) — usados pra ligar o
    /// `MirrorVideoPipeline` quando `cmdType=112` chega. Defaults são um chute seguro caso
    /// por algum motivo a 112 chegue antes da 16 (não deveria, mas não custa proteger).
    private var negotiatedWidth: Int = 1024
    private var negotiatedHeight: Int = 480
    private var negotiatedFPS: Int = 20
    private var negotiatedBitRate: Int = 2_000_000

    private init() {}

    /// Abre as três portas. Idempotente — chamar de novo sem `stop()` antes não faz nada.
    /// Chamado assim que sabemos o IP do painel (cmd 83) e vamos tentar o identity check
    /// (ver `BLEManager`) — antes mesmo do identity check terminar, por segurança: não
    /// temos 100% de certeza se o painel só tenta conectar aqui depois do
    /// `{"status":true}` do identity check, ou se pode tentar em paralelo/antes.
    public func start() {
        guard !started else { return }
        started = true
        FrameLogger.shared.logEvent("MirrorStreamListener: abrindo portas 10920/10921/10922")
        for channel in Self.channels {
            startListener(for: channel)
        }
        startSessionWatchdog()
    }

    public func stop() {
        guard started else { return }
        started = false
        MirrorVideoPipeline.shared.stop()
        for listener in listeners { listener.cancel() }
        listeners.removeAll()
        for (_, conn) in connections { conn.cancel() }
        connections.removeAll()
        connectionPorts.removeAll()
        recvBuffers.removeAll()
        pxcUnsupportedEchoCount = 0
        dataChannelRequestCount = 0
        dataChannelFrameTxCount = 0
        dataChannelNoFrameTxCount = 0
        dataChannelEmptyStreak = 0
        dataChannelStarvationLogged = false
        for (_, timer) in pxcHeartbeatTimers { timer.cancel() }
        pxcHeartbeatTimers.removeAll()
        pxcHeartbeatPayloads.removeAll()
        pxcHeartbeatBeatCount = 0
        reconnectGraceTimer?.cancel()
        reconnectGraceTimer = nil
        sessionWatchdogTimer?.cancel()
        sessionWatchdogTimer = nil
        lastPanelRxDate = nil
        sessionDeathReported = false
        lastDeathReportAt = nil
        FrameLogger.shared.logEvent("MirrorStreamListener: portas fechadas")
    }

    private func startListener(for channel: Channel) {
        guard let port = NWEndpoint.Port(rawValue: channel.port) else { return }
        do {
            // 2026-09-10, análise do 15º teste de campo: keepalive TCP habilitado pra detectar
            // socket morto silenciosamente (sem ele, TCP pode ficar "pendurado" por minutos).
            // 2026-09-11, FIX DO ERROR 60 (MotoBridge_ECP_Handoff.md seção 7): os valores
            // originais eram agressivos demais (idle=3s, 3 probes de 1s) pra um protocolo que é
            // PULL — os canais ficam ociosos por design entre pedidos do painel (a 10922 fica
            // muda a sessão inteira depois do handshake). Resultado: 82 ocorrências de
            // `NWError error 60 (ETIMEDOUT)` derrubando sessões SAUDÁVEIS a cada ~15s — o
            // painel nunca rejeitou a sessão, quem a matava era o timeout do nosso lado.
            // Valores relaxados: socket realmente morto ainda é detectado (~50s no pior caso,
            // suficiente pro caso do 15º teste), mas uma sessão ociosa-porém-viva não é mais
            // executada em segundos. A "vida" da conexão é garantida pelo heartbeat de
            // APLICAÇÃO (0x40/0x41 na ctrl), não pela atividade contínua do socket.
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 30
            tcpOptions.keepaliveCount = 4
            tcpOptions.keepaliveInterval = 5
            let params = NWParameters(tls: nil, tcp: tcpOptions)
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params, on: port)
            listeners.append(listener)
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard self != nil else { return }
                    switch state {
                    case .ready:
                        FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: escutando")
                    case .failed(let error):
                        FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: FALHOU ao escutar — \(error.localizedDescription)")
                    default:
                        break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    self?.accept(connection, channel: channel)
                }
            }
            listener.start(queue: Self.networkQueue)
        } catch {
            FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: erro ao criar listener — \(error.localizedDescription)")
        }
    }

    private func accept(_ connection: NWConnection, channel: Channel) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connectionPorts[id] = channel.port
        FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: painel CONECTOU (\(connection.endpoint))")
        // NÃO cancela a janela de graça aqui (ver `mirrorReconnectGrace`): um accept parcial
        // (ex.: só a 10922 voltou) não significa recuperação — a decisão de dispensar ou não
        // o re-convite é tomada no disparo do timer, olhando as 3 portas.
        if reconnectGraceTimer != nil {
            FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: reconexão espontânea do painel durante a janela de graça (supportMirrorReconnect)")
        }
        // Entrada 34: conexão nova no canal de dados = decoder novo no painel — com o
        // pipeline já rodando (reconexão), ele precisa de um IDR na hora, não de P-frames
        // órfãos até o próximo keyframe periódico. No-op se o pipeline ainda não começou.
        if channel.port == 10920 {
            MirrorVideoPipeline.shared.requestKeyframe(reason: "painel (re)conectou o canal de dados 10920")
        }
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .failed(let error):
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: conexão falhou — \(error.localizedDescription)")
                    self?.connections.removeValue(forKey: id)
                    self?.connectionPorts.removeValue(forKey: id)
                    self?.recvBuffers.removeValue(forKey: id)
                    self?.stopPxcHeartbeat(id: id)
                    self?.handleConnectionLost(channel: channel)
                case .cancelled:
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: conexão encerrada")
                    self?.connections.removeValue(forKey: id)
                    self?.connectionPorts.removeValue(forKey: id)
                    self?.recvBuffers.removeValue(forKey: id)
                    self?.stopPxcHeartbeat(id: id)
                default:
                    break
                }
            }
        }
        connection.start(queue: Self.networkQueue)
        receive(on: connection, channel: channel)
    }

    /// Chamado quando o keepalive TCP (ver comentário em `startListener`) detecta que uma
    /// conexão de mirror morreu (`.failed`). Antes disso o app só LOGAVA a queda e ficava
    /// esperando o painel reconectar sozinho — na prática ele nunca reconectava sem um novo
    /// "convite" (cmd 82→83 + identity check na 10930), então o vídeo ficava congelado até o
    /// usuário desconectar/reconectar o BLE manualmente (teste #16: 59.8s parado no ciclo 2).
    /// Só dispara a recuperação se `MirrorVideoPipeline` ainda estava capturando — se o
    /// pipeline já tinha sido parado por outro motivo (ex.: usuário desconectou o BLE, que
    /// já chama `stop()` aqui), a queda de conexão é esperada e não deve gerar reconexão.
    /// `BLEManager.reconnectMirrorBridge()` já tem seu próprio debounce — como as 3 portas
    /// costumam cair quase juntas (mesma causa raiz), só a primeira chamada dispara de fato.
    private func handleConnectionLost(channel: Channel) {
        guard started, MirrorVideoPipeline.shared.isCapturing else { return }
        // Ver comentário de `mirrorReconnectGrace`: em vez de disparar o re-convite completo
        // na hora (que reseta a tela do painel pro QR), dá ao painel uma janela pra
        // reconectar sozinho nos listeners — as 3 portas costumam cair quase juntas, então
        // uma única janela cobre a rajada (guard abaixo evita janelas duplicadas).
        guard reconnectGraceTimer == nil else { return }
        FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: conexão caiu com pipeline ativo — aguardando \(Self.mirrorReconnectGrace)s pelo reconnect espontâneo do painel (supportMirrorReconnect:true) antes do re-convite completo")
        let timer = DispatchSource.makeTimerSource(queue: Self.networkQueue)
        timer.schedule(deadline: .now() + Self.mirrorReconnectGrace)
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.reconnectGraceTimer?.cancel()
                self.reconnectGraceTimer = nil
                guard self.started, MirrorVideoPipeline.shared.isCapturing else { return }
                // Decisão no disparo (não no accept): só dispensa o re-convite se as 3
                // portas de mirror estão conectadas de novo — reconexão parcial ainda
                // dispara a rede de segurança (ver comentário de `mirrorReconnectGrace`).
                let livePorts = Set(self.connectionPorts.values)
                if livePorts.isSuperset(of: Self.requiredMirrorPorts) {
                    FrameLogger.shared.logEvent("MirrorStream: painel reconectou SOZINHO nas 3 portas dentro da janela de graça — re-convite completo dispensado (supportMirrorReconnect)")
                    return
                }
                FrameLogger.shared.logEvent("MirrorStream: janela de graça expirou com portas vivas \(livePorts.sorted()) (precisa \(Self.requiredMirrorPorts.sorted())) — pedindo recuperação ao BLEManager")
                // 25º teste: se o BLE também caiu, `reconnectMirrorBridge()` era um beco sem
                // saída (guard `state == .connected`). Agora a decisão de re-convite vs reset
                // completo é do BLEManager, que sabe o estado do BLE.
                BLEManager.shared?.mirrorSessionRecoveryNeeded(reason: "janela de graça expirou — portas vivas \(livePorts.sorted())")
            }
        }
        timer.resume()
        reconnectGraceTimer = timer
    }

    // MARK: - Leitura com buffer (framing por mensagem, não por chunk de TCP)

    private func receive(on connection: NWConnection, channel: Channel) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self else { return }
                let id = ObjectIdentifier(connection)
                if let data, !data.isEmpty {
                    // Saúde da sessão (25º teste): qualquer byte do painel rearma o watchdog.
                    self.lastPanelRxDate = Date()
                    self.sessionDeathReported = false
                    self.lastDeathReportAt = nil
                    var buffer = self.recvBuffers[id] ?? Data()
                    buffer.append(data)
                    self.recvBuffers[id] = buffer
                    self.drainBuffer(on: connection, channel: channel)
                }
                if let error {
                    // FIX DO ERROR 60 (MotoBridge_ECP_Handoff.md seção 7): o ECP no canal de
                    // dados é request-response (pull) — entre pedidos do painel a conexão fica
                    // ociosa POR DESIGN, e o `receive` pode devolver ETIMEDOUT (POSIX 60) numa
                    // leitura ociosa com a conexão ainda viva. Tratar isso como queda era o que
                    // derrubava a sessão inteira a cada ~15s (82 ocorrências no log de
                    // 2026-09-11, painel nunca rejeitou nada). Read ocioso: só re-arma a
                    // próxima leitura e segue — NÃO descarta o buffer, NÃO derruba nada.
                    // Queda real continua sendo tratada exclusivamente pelo
                    // `stateUpdateHandler` (`.failed`/`.cancelled`).
                    if case .posix(let code) = error, code == .ETIMEDOUT {
                        // Só re-arma se a conexão ainda está viva no nosso registro: quando o
                        // keepalive TCP declara a conexão MORTA de verdade, ela vai pra
                        // `.failed(ETIMEDOUT)` e o `stateUpdateHandler` a remove de
                        // `connections` — re-armar um receive numa conexão failed completaria
                        // imediatamente com o mesmo erro, num spin infinito (apontado na
                        // revisão independente).
                        guard self.connections[id] != nil else { return }
                        FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: read ocioso (ETIMEDOUT/error 60) — conexão segue viva, re-armando leitura")
                        self.receive(on: connection, channel: channel)
                        return
                    }
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: erro na leitura — \(error.localizedDescription)")
                    self.recvBuffers.removeValue(forKey: id)
                    return
                }
                if isComplete {
                    connection.cancel()
                    self.recvBuffers.removeValue(forKey: id)
                    return
                }
                self.receive(on: connection, channel: channel)
            }
        }
    }

    /// Consome do buffer todas as mensagens completas que já chegaram, deixando sobra
    /// (mensagem parcial) pra próxima leitura. A 10922 usa `CmdBaseHead` (16B header); as
    /// 10920/10921 usam `ReqBase` (8B header) — framing diferente por porta.
    private func drainBuffer(on connection: NWConnection, channel: Channel) {
        let id = ObjectIdentifier(connection)
        guard var buffer = recvBuffers[id] else { return }
        defer { recvBuffers[id] = buffer }

        while true {
            if channel.port == 10922 {
                guard buffer.count >= 16, let header = CmdBaseHead.parseHeader(buffer) else { break }
                let total = Int(header.length)
                guard total >= 16, total <= 200_000 else {
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: CmdBaseHead.length=\(header.length) inválido — descartando buffer (\(buffer.count)B) e mantendo conexão")
                    buffer.removeAll()
                    break
                }
                guard buffer.count >= total else { break }
                let body = buffer.subdata(in: 16..<total)
                buffer.removeSubrange(0..<total)
                logAndHandleCmdBaseHead(header, body: body, on: connection, channel: channel)
            } else {
                guard buffer.count >= 8, let header = ReqBase.parseHeader(buffer) else { break }
                let total = 8 + Int(header.cmdLength)
                guard buffer.count >= total else { break }
                let body = buffer.subdata(in: 8..<total)
                buffer.removeSubrange(0..<total)
                logAndHandleReqBase(header, body: body, on: connection, channel: channel)
            }
        }
    }

    /// Mostra o body inteiro como texto se parecer JSON (começa com `{`/`[`) — muito mais
    /// útil no log exportado do que um preview hex truncado, especialmente pro
    /// `ECP_C2P_CLIENT_INFO` (975 bytes de JSON só logávamos 64 bytes antes). Caso
    /// contrário, hex preview (até 96 bytes).
    private static func describePayload(_ data: Data) -> String {
        if let first = data.first, (first == 0x7B || first == 0x5B), let str = String(data: data, encoding: .utf8) {
            return str
        }
        let bytes = [UInt8](data)
        let preview = bytes.prefix(96).map { String(format: "%02X", $0) }.joined(separator: " ")
        let suffix = bytes.count > 96 ? " ...(+\(bytes.count - 96) bytes)" : ""
        return preview + suffix
    }

    /// `logSuccess: false` = TX de alto volume (frames da 10920) cujo sucesso é logado
    /// AMOSTRADO pelo chamador — erro é SEMPRE logado aqui, independente do parâmetro.
    private func send(_ data: Data, on connection: NWConnection, channel: Channel, note: String, logSuccess: Bool = true) {
        connection.send(content: data, completion: .contentProcessed { error in
            Task { @MainActor in
                if let error {
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: erro ao mandar (\(note)) — \(error.localizedDescription)")
                } else if logSuccess {
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: TX \(note) — \(data.count)B: \(Self.describePayload(data))")
                }
            }
        })
    }

    // MARK: - Porta 10922 (Pxc) — CmdBaseHead

    /// Type do RLY "unsupported" (`0x80000010` = 2147483664) — o MESMO que nós mandamos em
    /// `unsupportedCmdBaseHeadReply`. O painel também usa esse type pra dizer "não conheço o
    /// que você mandou". 19º teste de campo (2026-09-11): 2184 linhas dele em loop — o painel
    /// respondia "unsupported" (provavelmente ao heartbeat experimental da entrada (17), já
    /// revertido), e nós, por ele ser PAR, respondíamos "unsupported" de volta → ping-pongue
    /// infinito de unsupported↔unsupported. Ver o guard em `handleCmdBaseHead`.
    private static let unsupportedReplyType: UInt32 = 0x80000010

    private func logAndHandleCmdBaseHead(_ header: CmdBaseHead, body: Data, on connection: NWConnection, channel: Channel) {
        // Log AMOSTRADO pro RLY unsupported do painel (1ª ocorrência + a cada 100) — no 19º
        // teste esse cmd sozinho gerou 2184 linhas e inundou o ring buffer de 4000 entradas.
        if header.type == Self.unsupportedReplyType {
            pxcUnsupportedEchoCount += 1
            if pxcUnsupportedEchoCount == 1 || pxcUnsupportedEchoCount % 100 == 0 {
                FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)] RX CmdBaseHead type=\(header.type) (RLY unsupported do painel) — ocorrência nº \(pxcUnsupportedEchoCount) (log amostrado 1/100)")
            }
            handleCmdBaseHead(header, body: body, on: connection, channel: channel)
            return
        }
        let bodyDesc = body.isEmpty ? "" : ": \(Self.describePayload(body))"
        let validity = header.isValid ? "" : " [checksum INVÁLIDO — respondendo mesmo assim se reconhecido]"
        FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)] RX CmdBaseHead type=\(header.type) length=\(header.length) checksum=\(header.checksum)\(validity)\(bodyDesc)")
        handleCmdBaseHead(header, body: body, on: connection, channel: channel)
    }

    /// Ver ESTADO_DO_PROJETO.md seção 7.3 (hello 65536) e 7.4 (hello 131072,
    /// ECP_C2P_CLIENT_INFO, fallback par/ímpar) pro detalhamento completo, com citação de
    /// arquivo/linha do decompilado.
    private func handleCmdBaseHead(_ header: CmdBaseHead, body: Data, on connection: NWConnection, channel: Channel) {
        switch header.type {
        case Self.pxcHelloType, Self.p2cHelloType:
            // Mesmo idioma nos dois casos no decompilado: reaproveita o header recebido,
            // só incrementa `type` — por isso ecoamos `reserved` em vez de zerar.
            let newType = header.type &+ 1
            let ackData = CmdBaseHead.build(type: newType, body: Data(), reserved: header.reserved)
            let label = header.type == Self.pxcHelloType ? "hello Pxc" : "hello P2C"
            send(ackData, on: connection, channel: channel, note: "ack \(label) (type=\(newType))")
            // Entrada (21): mantém a sessão de mirror viva no painel — ver HISTÓRICO em
            // `pxcHeartbeatInterval`.
            startPxcHeartbeat(for: connection, channel: channel, payload: ackData)

        case Self.clientInfoType:
            let replyBody = Self.buildClientInfoReplyBody()
            let newType = header.type &+ 1
            let replyData = CmdBaseHead.build(type: newType, body: replyBody, reserved: 0)
            send(replyData, on: connection, channel: channel, note: "reply ECP_C2P_CLIENT_INFO (type=\(newType))")

        case Self.unsupportedReplyType:
            // RLY "unsupported" vindo do PAINEL — é uma RESPOSTA, não um request. Responder
            // "unsupported" a ele (como o caso PAR genérico abaixo faria) cria o ping-pongue
            // infinito visto no 19º teste (2184 linhas). Só absorve, sem responder.
            break

        default:
            if header.type % 2 == 0 {
                send(Self.unsupportedCmdBaseHeadReply, on: connection, channel: channel, note: "cmd \(header.type) não implementado — resposta padrão \"unsupported\"")
            } else {
                FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: cmd \(header.type) é ÍMPAR e não reconhecido — encerrando conexão (mesmo comportamento do app oficial, ver seção 7.4)")
                connection.cancel()
            }
        }
    }

    /// Campos do JSON de resposta ao `ECP_C2P_CLIENT_INFO`, baseado no que
    /// `ECP_C2P_CLIENT_INFO.j0(Map)` monta no app oficial (seção 7.4). `token`/`pubkey`/
    /// `encryptedHUID` ficam vazios/zero de propósito — a investigação no decompilado não
    /// achou nenhum lugar onde o PAINEL valida esses campos (são usados só internamente
    /// pelo próprio app Android, numa checagem de UX que não replicamos aqui).
    private static func buildClientInfoReplyBody() -> Data {
        let device = UIDevice.current
        let dict: [String: Any] = [
            "pxcVersion": "1.0.2",
            "phoneUUID": Self.phoneUUID,
            "phoneBrand": "Apple",
            "phoneModel": device.model,
            "phoneOsVersion": device.systemVersion,
            "phoneOs": "iOS",
            "package": Bundle.main.bundleIdentifier ?? "com.jcbarros.motobridge",
            "versionCode": "1",
            "token": 0,
            "pubkey": "",
            "encryptedHUID": "",
            "bluetoothName": device.name,
            "supportH264IFrame": true,
        ]
        return (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
    }

    // MARK: - Portas 10920/10921 (data/ctrl) — ReqBase

    private func logAndHandleReqBase(_ header: ReqBase, body: Data, on connection: NWConnection, channel: Channel) {
        // Pedido de frame (114) na 10920 chega ~18×/s — log amostrado (ver comentário de
        // `dataChannelLogSampleEvery`); tudo que NÃO for 114 na 10920 é anômalo e loga sempre.
        if channel.port == 10920, header.cmdType == 114 {
            dataChannelRequestCount += 1
            if dataChannelRequestCount == 1 || dataChannelRequestCount % Self.dataChannelLogSampleEvery == 0 {
                FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)] RX REQ_RV_DATA_NEXT — pedido nº \(dataChannelRequestCount) (log amostrado 1/\(Self.dataChannelLogSampleEvery))")
            }
            handleReqBase(header, body: body, on: connection, channel: channel)
            return
        }
        let bodyDesc = body.isEmpty ? "" : ": \(Self.describePayload(body))"
        FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)] RX ReqBase cmdType=\(header.cmdType) cmdLength=\(header.cmdLength) cmdToken=\(header.cmdToken)\(bodyDesc)")
        handleReqBase(header, body: body, on: connection, channel: channel)
    }

    /// Ver ESTADO_DO_PROJETO.md seção 7.4/7.5 pro detalhamento (`Protocol.java`/`l0.java`/
    /// `q0.java` no decompilado). A porta 10920 usa um protocolo bem diferente da 10921
    /// (só aceita `cmdType=114` e responde em framing RAW, sem `ReqBase`) — tratada à
    /// parte em `handleDataChannelReqBase`.
    private func handleReqBase(_ header: ReqBase, body: Data, on connection: NWConnection, channel: Channel) {
        if channel.port == 10920 {
            handleDataChannelReqBase(header, body: body, on: connection, channel: channel)
            return
        }
        switch header.cmdType {
        case 16: // REQ_RV_CONFIG_CAPTURE
            guard body.count >= 8 else {
                send(Self.reqBaseUnsupportedReply, on: connection, channel: channel, note: "ReqConfigCapture com body curto demais (\(body.count)B) — unsupported")
                return
            }
            let b = [UInt8](body)
            func u16(_ offset: Int) -> UInt16 { UInt16(b[offset]) | (UInt16(b[offset + 1]) << 8) }
            func u32(_ offset: Int) -> UInt32 {
                UInt32(b[offset]) | (UInt32(b[offset + 1]) << 8) | (UInt32(b[offset + 2]) << 16) | (UInt32(b[offset + 3]) << 24)
            }
            let width = u16(0)
            let height = u16(2)
            let wantEncoder = body.count >= 12 ? u32(8) : 0
            let encoder: UInt32 = wantEncoder == 0 ? 1 : wantEncoder

            // Guardamos pra usar quando `cmdType=112` ligar o MirrorVideoPipeline (seção
            // 7.6) — `wantFps` no offset 4 (u32) e `bitRate` no offset 20 (u32), layout
            // observado no log de campo de 2026-09-10 (1024x480, bitRate≈4.194.304).
            let wantFps = body.count >= 8 ? u32(4) : 0
            let bitRate = body.count >= 24 ? u32(20) : 0
            if width > 0 { negotiatedWidth = Int(width) }
            if height > 0 { negotiatedHeight = Int(height) }
            negotiatedFPS = wantFps > 0 ? Int(wantFps) : 20
            negotiatedBitRate = bitRate > 0 ? Int(bitRate) : 2_000_000

            var replyBytes = [UInt8]()
            func appendU32(_ v: UInt32) {
                replyBytes.append(UInt8(v & 0xFF))
                replyBytes.append(UInt8((v >> 8) & 0xFF))
                replyBytes.append(UInt8((v >> 16) & 0xFF))
                replyBytes.append(UInt8((v >> 24) & 0xFF))
            }
            func appendU16(_ v: UInt16) {
                replyBytes.append(UInt8(v & 0xFF))
                replyBytes.append(UInt8((v >> 8) & 0xFF))
            }
            appendU32(encoder)
            appendU16(width)
            appendU16(height)
            let reply = ReqBase.build(cmdType: 17, body: Data(replyBytes))
            send(reply, on: connection, channel: channel, note: "RlyConfigCapture (encoder=\(encoder) \(width)x\(height))")

        case 48: // REQ_GET_VERSION
            var body2 = [UInt8]()
            func appendU32(_ v: Int32) {
                let u = UInt32(bitPattern: v)
                body2.append(UInt8(u & 0xFF))
                body2.append(UInt8((u >> 8) & 0xFF))
                body2.append(UInt8((u >> 16) & 0xFF))
                body2.append(UInt8((u >> 24) & 0xFF))
            }
            appendU32(5002)
            appendU32(1)
            let reply = ReqBase.build(cmdType: 49, body: Data(body2))
            send(reply, on: connection, channel: channel, note: "RlyGetVersion")

        case 64: // heartbeat
            send(ReqBase.build(cmdType: 65, body: Data()), on: connection, channel: channel, note: "heartbeat ack")

        case 112: // REQ_RV_DATA_START (Protocol.java:52) — achado do teste de campo de
            // 2026-09-10: respondíamos RLY_UN_SUPPORT aqui e o painel entrava num loop de
            // fechar/reconectar a cada ~650ms sem nunca tentar a 10920. No app oficial
            // (l0.java:454-518) esse comando só dispara RLY_RV_DATA_START(113) depois de
            // ligar codificador H264 + VirtualDisplay de verdade; replicamos isso ligando o
            // MirrorVideoPipeline (ReplayKit+VideoToolbox, seção 7.6) ANTES do ack.
            MirrorVideoPipeline.shared.start(width: negotiatedWidth, height: negotiatedHeight, bitRate: negotiatedBitRate, fps: negotiatedFPS)
            send(ReqBase.build(cmdType: 113, body: Data()), on: connection, channel: channel, note: "RLY_RV_DATA_START (ack + pipeline de vídeo real iniciado)")

        default:
            send(Self.reqBaseUnsupportedReply, on: connection, channel: channel, note: "cmdType \(header.cmdType) não implementado — RLY_UN_SUPPORT")
        }
    }

    /// Porta 10920 (`data`/MediaCodec) — protocolo separado do resto (`q0.java` no
    /// decompilado, seção 7.5): o único `cmdType` válido é 114 (`REQ_RV_DATA_NEXT`,
    /// pedido de próximo frame, com corpo opcional `displayId`/`ackFrames`); a resposta
    /// NÃO usa o header `ReqBase` — é RAW: `int32` little-endian com o tamanho do frame
    /// que segue (ou 0 se não tiver frame pronto), seguido dos bytes do H264 (e,
    /// opcionalmente, 8 bytes de timestamp no fim, que não mandamos — ver seção 7.6, a
    /// negociação de timestamp via cmdType=96 não está implementada). Qualquer outro
    /// `cmdType` aqui é erro no protocolo real e a conexão é encerrada (`q0.java:238-247`).
    private func handleDataChannelReqBase(_ header: ReqBase, body: Data, on connection: NWConnection, channel: Channel) {
        guard header.cmdType == 114 else {
            send(Self.reqBaseUnsupportedReply, on: connection, channel: channel, note: "cmdType \(header.cmdType) inesperado na 10920 (só 114/REQ_RV_DATA_NEXT é válido aqui) — RLY_UN_SUPPORT, encerrando conexão")
            connection.cancel()
            return
        }
        // Vídeo H264 real (seção 7.6, MirrorVideoPipeline): se já tiver um frame codificado
        // na fila, manda ele; senão cai no fallback de sempre ("sem frame pronto").
        // TX amostrado + episódios de STARVATION logados 1× cada (ver
        // `dataChannelEmptyStreak` — alternância frame↔vazio a cada pull é normal e NÃO é
        // logada).
        if let frame = MirrorVideoPipeline.shared.nextFrame() {
            dataChannelFrameTxCount += 1
            if dataChannelStarvationLogged {
                dataChannelStarvationLogged = false
                FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: RECUPEROU — voltou a servir frames após streak de \(dataChannelEmptyStreak) respostas vazias (frame \(frame.data.count)B keyframe=\(frame.isKeyframe))")
            } else if dataChannelFrameTxCount == 1 || dataChannelFrameTxCount % Self.dataChannelLogSampleEvery == 0 {
                FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: TX frame real nº \(dataChannelFrameTxCount) — \(frame.data.count)B keyframe=\(frame.isKeyframe) (log amostrado 1/\(Self.dataChannelLogSampleEvery))")
            }
            dataChannelEmptyStreak = 0
            let size = UInt32(frame.data.count)
            var sizeBytes = [UInt8]()
            sizeBytes.append(UInt8(size & 0xFF))
            sizeBytes.append(UInt8((size >> 8) & 0xFF))
            sizeBytes.append(UInt8((size >> 16) & 0xFF))
            sizeBytes.append(UInt8((size >> 24) & 0xFF))
            let message = Data(sizeBytes) + frame.data
            send(message, on: connection, channel: channel, note: "REQ_RV_DATA_NEXT — frame real \(frame.data.count)B (keyframe=\(frame.isKeyframe))", logSuccess: false)
            return
        }
        dataChannelNoFrameTxCount += 1
        dataChannelEmptyStreak += 1
        if dataChannelEmptyStreak == Self.dataChannelStarvationStreak, !dataChannelStarvationLogged {
            dataChannelStarvationLogged = true
            FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: STARVATION — \(Self.dataChannelStarvationStreak) respostas vazias consecutivas (~5s) após \(dataChannelFrameTxCount) frames servidos — a captura parou de produzir (ex.: app em background sem fallback, encoder morto)")
        } else if dataChannelNoFrameTxCount == 1 || dataChannelNoFrameTxCount % Self.dataChannelLogSampleEvery == 0 {
            FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: TX sem frame nº \(dataChannelNoFrameTxCount) (log amostrado 1/\(Self.dataChannelLogSampleEvery))")
        }
        send(Self.dataChannelNoFrameReply, on: connection, channel: channel, note: "REQ_RV_DATA_NEXT — sem frame disponível ainda", logSuccess: false)
    }
}

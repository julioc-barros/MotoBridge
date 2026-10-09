import Foundation
import Network
import MotoBridgeProtocol

/// Cliente TCP do "identity check" da ponte WiFi (mirror), descoberto na captura
/// PCAPdroid de 2026-09-08 (ver ESTADO_DO_PROJETO.md, seção 7.1) — porta 10930 do
/// painel, aberta depois que o cmd 82/83 (ponte WiFi via BLE) já reportou o IP dele.
///
/// Hipótese sendo testada: esse handshake de identidade (spoofando o `packageName`
/// do app oficial) é o passo que falta pro painel sair da tela de pareamento por QR
/// code. Teste de campo em 2026-09-08 confirmou o identity check em si funcionando
/// (painel respondeu `{"status": true}` pro MotoBridge, igual faz com o app oficial) —
/// mas ainda não confirmado se isso tira o painel da tela de QR (ver ESTADO_DO_PROJETO.md).
@MainActor
public final class MirrorBridgeClient: ObservableObject {
    public enum Status: Equatable {
        case idle
        case connecting
        case sentIdentity
        case accepted
        case rejected
        case failed(String)
    }

    /// Entrada 35: como o socket do identity-check chega ao painel. Os logs de 02/10 (Rede da
    /// moto) mostraram `NWError 50 – Network is down` em TODAS as tentativas: com
    /// `requiredInterfaceType = .wifi` e o Wi-Fi da moto sem internet, o `NWPathMonitor`
    /// ficou `unsatisfied` e o Network.framework nem tentou mandar o SYN. As estratégias
    /// abaixo contornam isso por caminhos diferentes; o `BLEManager` gira entre elas e
    /// memoriza a que funcionar.
    public enum RouteStrategy: String, CaseIterable, Sendable {
        /// Sem restrição de interface (Hotspot Pessoal: o painel está na `bridge100`).
        case plain
        /// Qualquer interface menos o celular (4G/5G) — a rota da sub-rede local (en0) vence.
        case avoidCellular
        /// Socket BSD preso ao en0 (`IP_BOUND_IF`), fora do Network.framework e do `NWPath`.
        case rawBoundEn0
        /// Endereço local = IP do en0 (o kernel roteia pela interface dele).
        case localBind
        /// Comportamento da entrada 34 (`requiredInterfaceType = .wifi`).
        case wifiRequired

        public var label: String {
            switch self {
            case .plain: return "sem restrição"
            case .avoidCellular: return "qualquer rede menos celular"
            case .rawBoundEn0: return "socket BSD preso ao en0"
            case .localBind: return "origem = IP do en0"
            case .wifiRequired: return "Wi-Fi obrigatório"
            }
        }
    }

    @Published public private(set) var status: Status = .idle

    /// Estratégia da tentativa atual/última (o `BLEManager` memoriza a que foi aceita).
    public private(set) var currentStrategy: RouteStrategy = .plain
    /// Último motivo de falha em texto (pra dica na UI e diagnóstico).
    public private(set) var lastFailureDetail: String?
    /// Identifica a tentativa de socket BSD em andamento (resultado de tentativa velha é ignorado).
    private var rawAttemptID = 0

    /// Entrada 34: chamado quando o painel aceita a identidade, com o IP dele — o
    /// `BLEManager` usa pra recuperação leve e pra aprender a faixa da rede da moto.
    public var onAccepted: ((String) -> Void)?
    /// IP da tentativa atual (pro `onAccepted`).
    private var currentTargetIP: String?

    private var connection: NWConnection?
    /// Cancela e loga como TIMEOUT se a conexão nunca sair de `.waiting`/`.connecting` —
    /// adicionado em 2026-09-08 porque o log do 7º teste de campo mostrou 6 tentativas de
    /// conectar num IP inalcançável (192.168.13.1) sem NENHUMA linha de log depois de
    /// "conectando": o `default: break` do switch abaixo engolia o estado `.waiting`
    /// silenciosamente, e sem esse timer a NWConnection podia ficar pendurada pra sempre.
    private var timeoutWorkItem: DispatchWorkItem?

    public init() {}

    /// Abre a conexão TCP com o painel na porta 10930 e manda o frame de identidade
    /// assim que conectar. IP vem do cmd 83 (`ECPWifiBridge.NetworkInterface.ip`) ou, no
    /// modo rede da moto, do gateway da rede do painel.
    ///
    /// `requireWiFi` (entrada 34, mantido por compatibilidade): `true` = `.wifiRequired`,
    /// `false` = `.plain`. Preferir `connect(toPanelIP:strategy:)`.
    public func connect(toPanelIP ip: String, requireWiFi: Bool = false) {
        connect(toPanelIP: ip, strategy: requireWiFi ? .wifiRequired : .plain)
    }

    public func connect(toPanelIP ip: String, strategy: RouteStrategy) {
        disconnect()
        status = .connecting
        currentTargetIP = ip
        currentStrategy = strategy
        lastFailureDetail = nil
        FrameLogger.shared.logMirror(direction: .tx, text: "conectando \(ip):\(ECPMirrorBridge.port) (caminho: \(strategy.label))")

        if strategy == .rawBoundEn0 {
            startRawAttempt(ip: ip)
            return
        }

        let params = NWParameters.tcp
        switch strategy {
        case .plain, .rawBoundEn0:
            break
        case .avoidCellular:
            params.prohibitedInterfaceTypes = [.cellular]
        case .localBind:
            params.prohibitedInterfaceTypes = [.cellular]
            if let local = NetworkDiagnostics.currentWiFiIPv4() {
                params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(local), port: .any)
            }
        case .wifiRequired:
            params.requiredInterfaceType = .wifi
        }
        let endpoint = NWEndpoint.Host(ip)
        let port = NWEndpoint.Port(rawValue: ECPMirrorBridge.port)!
        let conn = NWConnection(host: endpoint, port: port, using: params)
        connection = conn

        armTimeout(for: conn, ip: ip, phase: "conectando")

        conn.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor in
                guard let self, self.connection === conn else { return }
                switch newState {
                case .ready:
                    // Entrada 34 (revisão): em vez de só cancelar, rearma um timeout NOVO pra
                    // fase de resposta — antes, depois do `.ready` não havia limite, e se o
                    // WiFi caísse logo após mandar a identidade o status ficava em
                    // `.sentIdentity` pra sempre (o que trava o modo rede da moto).
                    self.armTimeout(for: conn, ip: ip, phase: "esperando a resposta da identidade")
                    self.sendIdentityFrame()
                case .waiting(let error):
                    // Antes não logava nada aqui — a conexão ficava presa nesse estado sem
                    // deixar rastro. Continua esperando (não cancela sozinho); o timeout de
                    // 6s acima cobre o caso de nunca sair daqui.
                    FrameLogger.shared.logMirror(direction: .rx, text: "aguardando (waiting): \(error.localizedDescription)")
                case .failed(let error):
                    self.timeoutWorkItem?.cancel()
                    // Confirmado em 3 capturas reais (app oficial + MotoBridge 2x): o painel
                    // SEMPRE fecha essa conexão com RST logo depois de responder o identity
                    // check — isso é comportamento normal do protocolo, não uma falha. Se já
                    // lemos uma resposta válida (accepted/rejected), não sobrescreve. Se o RST
                    // chegou antes de conseguirmos ler (ECONNRESET logo após mandar a
                    // identidade), trata como aceito — mesmo caso, só que a leitura perdeu a
                    // corrida contra o fechamento da conexão.
                    switch self.status {
                    case .accepted, .rejected:
                        break
                    case .sentIdentity where Self.isConnectionReset(error):
                        self.markAccepted()
                        FrameLogger.shared.logMirror(direction: .rx, text: "conexão fechada pelo painel (esperado após identity check) — tratado como aceito")
                    default:
                        self.status = .failed(error.localizedDescription)
                        self.lastFailureDetail = error.localizedDescription
                        FrameLogger.shared.logMirror(direction: .rx, text: "falhou: \(error.localizedDescription)")
                    }
                case .cancelled:
                    self.timeoutWorkItem?.cancel()
                case .preparing:
                    FrameLogger.shared.logMirror(direction: .tx, text: "preparando conexão (resolvendo rota/DNS)...")
                default:
                    break
                }
            }
        }
        conn.start(queue: .main)
    }

    /// 6s pra cada fase da tentativa (conectar; depois mandar a identidade e ler a
    /// resposta). Só age se a tentativa ainda não decidiu (aceito/recusado/falhou).
    private func armTimeout(for conn: NWConnection, ip: String, phase: String) {
        timeoutWorkItem?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.connection === conn else { return }
                switch self.status {
                case .connecting, .sentIdentity: break
                default: return
                }
                FrameLogger.shared.logMirror(direction: .rx, text: "TIMEOUT: sem resposta de \(ip):\(ECPMirrorBridge.port) em 6s (\(phase); caminho: \(self.currentStrategy.label); status atual: \(self.status))")
                self.status = .failed("timeout (6s) esperando \(ip)")
                self.lastFailureDetail = "timeout em \(ip) (\(phase))"
                conn.cancel()
                self.connection = nil
            }
        }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: timeout)
    }

    /// Status aceito + aviso ao dono (uma vez por tentativa).
    private func markAccepted() {
        guard status != .accepted else { return }
        timeoutWorkItem?.cancel()
        status = .accepted
        if let ip = currentTargetIP {
            onAccepted?(ip)
        }
    }

    public func disconnect() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        rawAttemptID += 1   // entrada 35: resultado de socket BSD em voo deixa de valer
        connection?.cancel()
        connection = nil
        // Entrada 34 (revisão): tentativa interrompida no meio (Desconectar, Reiniciar,
        // troca de modo) não pode deixar o status em `.connecting`/`.sentIdentity` — o
        // `.cancelled` da conexão é ignorado (ela já não é a atual), e o modo rede da moto
        // ficaria esperando essa tentativa terminar pra sempre.
        if status == .connecting || status == .sentIdentity {
            status = .idle
        }
    }

    // MARK: - Socket BSD preso ao en0 (entrada 35)

    /// Identity-check por socket POSIX com `IP_BOUND_IF` no en0: não passa pelo Network.framework,
    /// então o `NWPath` "unsatisfied" da rede da moto (sem internet) não o bloqueia. Roda numa
    /// fila de fundo (poll com timeout, ≤ ~11s) e devolve o resultado pro MainActor.
    private func startRawAttempt(ip: String) {
        rawAttemptID += 1
        let id = rawAttemptID
        let frame = ECPMirrorBridge.buildIdentityFrame()
        FrameLogger.shared.logMirror(
            direction: .tx,
            text: String(decoding: Array(frame.dropFirst(16)), as: UTF8.self)
        )
        let port = ECPMirrorBridge.port
        DispatchQueue.global(qos: .userInitiated).async {
            let result = RawTCP.exchange(host: ip, port: port, payload: frame, interface: "en0",
                                         connectTimeoutMs: 5000, readTimeoutMs: 5000)
            Task { @MainActor [weak self] in
                self?.finishRawAttempt(id: id, ip: ip, result: result)
            }
        }
    }

    private func finishRawAttempt(id: Int, ip: String, result: RawTCP.Result) {
        guard id == rawAttemptID, status == .connecting || status == .sentIdentity else { return }
        if !result.bytes.isEmpty {
            FrameLogger.shared.logMirror(
                direction: .rx,
                text: String(decoding: ECPMirrorBridge.body(of: result.bytes), as: UTF8.self)
            )
            if let accepted = ECPMirrorBridge.parseIdentityResponse(result.bytes) {
                if accepted { markAccepted() } else { status = .rejected }
                return
            }
        }
        if result.bytes.isEmpty, result.stage == "read", result.err == ECONNRESET {
            // Painel fecha (RST) logo depois do identity check — mesma regra do caminho NWConnection.
            markAccepted()
            FrameLogger.shared.logMirror(direction: .rx, text: "socket BSD: conexão resetada pelo painel logo após a identidade — tratado como aceito")
            return
        }
        let detail = result.summary(host: ip)
        lastFailureDetail = detail
        status = .failed(detail)
        FrameLogger.shared.logMirror(direction: .rx, text: "socket BSD falhou: \(detail)")
    }

    /// Detecta ECONNRESET (POSIX -54 / "Connection reset by peer") — o jeito que o
    /// painel fecha a conexão do identity check em toda captura real já vista.
    private static func isConnectionReset(_ error: NWError) -> Bool {
        if case .posix(let code) = error, code == .ECONNRESET { return true }
        return false
    }

    private func sendIdentityFrame() {
        guard let conn = connection else { return }
        let frame = ECPMirrorBridge.buildIdentityFrame()
        FrameLogger.shared.logMirror(
            direction: .tx,
            text: String(decoding: Array(frame.dropFirst(16)), as: UTF8.self)
        )
        conn.send(content: Data(frame), completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                guard let self, self.connection === conn else { return }
                if let error {
                    self.status = .failed(error.localizedDescription)
                    return
                }
                self.status = .sentIdentity
                self.receiveResponse()
            }
        })
    }

    private func receiveResponse() {
        guard let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self, self.connection === conn else { return }
                // Processa dados recebidos ANTES de olhar o erro — a rede às vezes entrega
                // o corpo e o RST juntos (ver comentário no stateUpdateHandler acima).
                if let data, !data.isEmpty {
                    let bytes = [UInt8](data)
                    FrameLogger.shared.logMirror(
                        direction: .rx,
                        text: String(decoding: ECPMirrorBridge.body(of: bytes), as: UTF8.self)
                    )
                    if let accepted = ECPMirrorBridge.parseIdentityResponse(bytes) {
                        if accepted {
                            self.markAccepted()
                        } else {
                            self.status = .rejected
                        }
                    }
                }
                if let error {
                    if self.status != .accepted && self.status != .rejected {
                        if Self.isConnectionReset(error) {
                            self.markAccepted()
                            FrameLogger.shared.logMirror(direction: .rx, text: "conexão fechada pelo painel (esperado após identity check) — tratado como aceito")
                        } else {
                            self.status = .failed(error.localizedDescription)
                        }
                    }
                    return
                }
                if isComplete {
                    // Entrada 34 (revisão): painel fechou (FIN) sem resposta válida — antes o
                    // status ficava em `.sentIdentity` pra sempre (o timeout não age mais
                    // depois que a conexão sai de `connection`).
                    if self.status == .connecting || self.status == .sentIdentity {
                        self.timeoutWorkItem?.cancel()
                        self.status = .failed("painel fechou a conexão sem responder")
                        FrameLogger.shared.logMirror(direction: .rx, text: "conexão fechada pelo painel (FIN) sem resposta ao identity check")
                    }
                    conn.cancel()
                    self.connection = nil
                }
            }
        }
    }
}

/// Entrada 35: TCP mínimo em POSIX (bloqueante com `poll`), preso a uma interface via
/// `IP_BOUND_IF` (Darwin, valor 25). Só serve pro identity-check (um frame de ida, uma resposta).
enum RawTCP {
    struct Result: Sendable {
        /// "ok", "socket", "ifindex", "bind-if", "addr", "connect", "send", "read".
        var stage: String
        var err: Int32
        var bytes: [UInt8]
        var peerClosed: Bool

        func summary(host: String) -> String {
            let reason = err == 0 ? "" : " — \(String(cString: strerror(err))) (errno \(err))"
            switch stage {
            case "connect" where err == ECONNREFUSED:
                return "\(host):10930 recusou a conexão (o host responde, mas a porta está fechada)\(reason)"
            case "connect" where err == ETIMEDOUT:
                return "sem resposta de \(host):10930 em 5s (SYN sem retorno — IP errado ou painel não escuta nesta rede)"
            case "connect" where err == EHOSTUNREACH || err == ENETUNREACH:
                return "sem rota para \(host)\(reason)"
            case "read" where bytes.isEmpty && peerClosed:
                return "painel fechou a conexão sem responder à identidade"
            case "read" where bytes.isEmpty:
                return "painel não respondeu à identidade em 5s"
            case "ok":
                return "resposta inesperada do painel (\(bytes.count) bytes que não são o {status} esperado)"
            default:
                return "etapa \(stage)\(reason)"
            }
        }
    }

    static func exchange(host: String, port: UInt16, payload: [UInt8], interface: String,
                         connectTimeoutMs: Int32, readTimeoutMs: Int32) -> Result {
        #if canImport(Darwin)
        let sockType = SOCK_STREAM
        #else
        let sockType = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_INET, sockType, 0)
        if fd < 0 { return Result(stage: "socket", err: errno, bytes: [], peerClosed: false) }
        defer { close(fd) }

        var one: Int32 = 1
        #if canImport(Darwin)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif

        let ifIndex = if_nametoindex(interface)
        if ifIndex == 0 { return Result(stage: "ifindex", err: errno, bytes: [], peerClosed: false) }
        var boundIndex = Int32(ifIndex)
        // IP_BOUND_IF = 25 em Darwin (IPPROTO_IP = 0).
        if setsockopt(fd, 0, 25, &boundIndex, socklen_t(MemoryLayout<Int32>.size)) != 0 {
            return Result(stage: "bind-if", err: errno, bytes: [], peerClosed: false)
        }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if inet_pton(AF_INET, host, &addr.sin_addr) != 1 {
            return Result(stage: "addr", err: EINVAL, bytes: [], peerClosed: false)
        }
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            if errno != EINPROGRESS { return Result(stage: "connect", err: errno, bytes: [], peerClosed: false) }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var pr = poll(&pfd, 1, connectTimeoutMs)
            while pr < 0, errno == EINTR { pr = poll(&pfd, 1, connectTimeoutMs) }
            if pr == 0 { return Result(stage: "connect", err: ETIMEDOUT, bytes: [], peerClosed: false) }
            if pr < 0 { return Result(stage: "connect", err: errno, bytes: [], peerClosed: false) }
            var soError: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen)
            if soError != 0 { return Result(stage: "connect", err: soError, bytes: [], peerClosed: false) }
        }

        // Envia o frame inteiro.
        var sent = 0
        while sent < payload.count {
            let n = payload.withUnsafeBytes { raw -> Int in
                send(fd, raw.baseAddress!.advanced(by: sent), payload.count - sent, 0)
            }
            if n > 0 { sent += n; continue }
            if n < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                if poll(&pfd, 1, 2000) <= 0 { return Result(stage: "send", err: ETIMEDOUT, bytes: [], peerClosed: false) }
                continue
            }
            return Result(stage: "send", err: errno, bytes: [], peerClosed: false)
        }

        // Lê a resposta (e um pouco mais, pra pegar o corpo inteiro).
        var received: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        var timeout = readTimeoutMs
        while true {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            var pr = poll(&pfd, 1, timeout)
            while pr < 0, errno == EINTR { pr = poll(&pfd, 1, timeout) }
            if pr == 0 { return Result(stage: received.isEmpty ? "read" : "ok", err: 0, bytes: received, peerClosed: false) }
            if pr < 0 { return Result(stage: "read", err: errno, bytes: received, peerClosed: false) }
            let n = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if n > 0 {
                received.append(contentsOf: buffer[0..<n])
                timeout = 300   // já veio algo: só espera um pouco o resto
                continue
            }
            if n == 0 { return Result(stage: received.isEmpty ? "read" : "ok", err: 0, bytes: received, peerClosed: true) }
            if errno == EAGAIN || errno == EWOULDBLOCK { continue }
            return Result(stage: "read", err: errno, bytes: received, peerClosed: true)
        }
    }
}

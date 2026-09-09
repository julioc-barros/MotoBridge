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

    @Published public private(set) var status: Status = .idle

    private var connection: NWConnection?
    /// Cancela e loga como TIMEOUT se a conexão nunca sair de `.waiting`/`.connecting` —
    /// adicionado em 2026-09-08 porque o log do 7º teste de campo mostrou 6 tentativas de
    /// conectar num IP inalcançável (192.168.13.1) sem NENHUMA linha de log depois de
    /// "conectando": o `default: break` do switch abaixo engolia o estado `.waiting`
    /// silenciosamente, e sem esse timer a NWConnection podia ficar pendurada pra sempre.
    private var timeoutWorkItem: DispatchWorkItem?

    public init() {}

    /// Abre a conexão TCP com o painel na porta 10930 e manda o frame de identidade
    /// assim que conectar. IP vem do cmd 83 (`ECPWifiBridge.NetworkInterface.ip`).
    public func connect(toPanelIP ip: String) {
        disconnect()
        status = .connecting
        FrameLogger.shared.logMirror(direction: .tx, text: "conectando \(ip):\(ECPMirrorBridge.port)")

        let params = NWParameters.tcp
        let endpoint = NWEndpoint.Host(ip)
        let port = NWEndpoint.Port(rawValue: ECPMirrorBridge.port)!
        let conn = NWConnection(host: endpoint, port: port, using: params)
        connection = conn

        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.connection === conn else { return }
                FrameLogger.shared.logMirror(direction: .rx, text: "TIMEOUT: sem resposta de \(ip):\(ECPMirrorBridge.port) em 6s (status atual: \(self.status))")
                self.status = .failed("timeout (6s) esperando \(ip)")
                conn.cancel()
                self.connection = nil
            }
        }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: timeout)

        conn.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor in
                guard let self, self.connection === conn else { return }
                switch newState {
                case .ready:
                    self.timeoutWorkItem?.cancel()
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
                        self.status = .accepted
                        FrameLogger.shared.logMirror(direction: .rx, text: "conexão fechada pelo painel (esperado após identity check) — tratado como aceito")
                    default:
                        self.status = .failed(error.localizedDescription)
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

    public func disconnect() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        connection?.cancel()
        connection = nil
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
                        self.status = accepted ? .accepted : .rejected
                    }
                }
                if let error {
                    if self.status != .accepted && self.status != .rejected {
                        if Self.isConnectionReset(error) {
                            self.status = .accepted
                            FrameLogger.shared.logMirror(direction: .rx, text: "conexão fechada pelo painel (esperado após identity check) — tratado como aceito")
                        } else {
                            self.status = .failed(error.localizedDescription)
                        }
                    }
                    return
                }
                if isComplete {
                    self.connection = nil
                }
            }
        }
    }
}

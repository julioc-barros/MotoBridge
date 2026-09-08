import Foundation
import Network
import MotoBridgeProtocol

/// Cliente TCP do "identity check" da ponte WiFi (mirror), descoberto na captura
/// PCAPdroid de 2026-09-08 (ver ESTADO_DO_PROJETO.md, seção 7.1) — porta 10930 do
/// painel, aberta depois que o cmd 82/83 (ponte WiFi via BLE) já reportou o IP dele.
///
/// Hipótese sendo testada: esse handshake de identidade (spoofando o `packageName`
/// do app oficial) é o passo que falta pro painel sair da tela de pareamento por QR
/// code. Ainda não confirmado na moto — depende do teste de campo do usuário.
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

        conn.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor in
                guard let self, self.connection === conn else { return }
                switch newState {
                case .ready:
                    self.sendIdentityFrame()
                case .failed(let error):
                    self.status = .failed(error.localizedDescription)
                    FrameLogger.shared.logMirror(direction: .rx, text: "falhou: \(error.localizedDescription)")
                case .cancelled:
                    break
                default:
                    break
                }
            }
        }
        conn.start(queue: .main)
    }

    public func disconnect() {
        connection?.cancel()
        connection = nil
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
                if let error {
                    self.status = .failed(error.localizedDescription)
                    return
                }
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
                if isComplete {
                    self.connection = nil
                }
            }
        }
    }
}

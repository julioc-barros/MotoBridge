import Foundation
import Network

/// Servidores TCP de observação nas portas 10920/10921/10922 — descoberta feita lendo
/// o APK decompilado do app oficial (ver ESTADO_DO_PROJETO.md, seção 7.2): depois do
/// identity-check (porta 10930, já implementado em `MirrorBridgeClient`) ser aceito, o
/// app oficial NÃO manda mais nada saindo. Em vez disso ele abre esses três servidores
/// LOCAIS e fica esperando o PAINEL conectar de volta nele — canal de controle
/// (`VirtualDisplay`/`ImageReader`) na 10921, canal de dados (`MediaCodec`, ou seja,
/// vídeo H264 de verdade) na 10920, e um serviço adicional ainda não identificado
/// ("PxcService") na 10922.
///
/// **Isso ainda NÃO implementa o mirror de vídeo em si** — faltaria capturar/codificar a
/// tela do iPhone em H264 e entender o protocolo de controle dos canais 10921/10922
/// (nenhum dos dois foi mapeado byte a byte ainda). Este componente é só o teste mais
/// barato possível antes de investir nisso: abre as três portas, aceita qualquer conexão
/// e loga tudo que chega (tamanho + hex dos primeiros bytes), sem responder nada — pra
/// confirmar na moto se o painel sequer TENTA conectar nelas, e se esse simples "alguém
/// conectou" já muda a tela de QR do painel.
@MainActor
public final class MirrorStreamListener {
    public static let shared = MirrorStreamListener()

    private struct Channel {
        let label: String
        let port: UInt16
    }

    /// Nomes/portas conforme identificados no decompilado (ver seção 7.2 do
    /// ESTADO_DO_PROJETO.md) — `t0.I0` (ctrl=10921, data=10920) e `h0.y` (10922).
    private static let channels: [Channel] = [
        Channel(label: "data(MediaCodec/H264)", port: 10920),
        Channel(label: "ctrl(VirtualDisplay)", port: 10921),
        Channel(label: "Pxc", port: 10922),
    ]

    private var listeners: [NWListener] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var started = false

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
    }

    public func stop() {
        guard started else { return }
        started = false
        for listener in listeners { listener.cancel() }
        listeners.removeAll()
        for (_, conn) in connections { conn.cancel() }
        connections.removeAll()
        FrameLogger.shared.logEvent("MirrorStreamListener: portas fechadas")
    }

    private func startListener(for channel: Channel) {
        guard let port = NWEndpoint.Port(rawValue: channel.port) else { return }
        do {
            let params = NWParameters.tcp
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
            listener.start(queue: .main)
        } catch {
            FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: erro ao criar listener — \(error.localizedDescription)")
        }
    }

    private func accept(_ connection: NWConnection, channel: Channel) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: painel CONECTOU (\(connection.endpoint))")
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .failed(let error):
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: conexão falhou — \(error.localizedDescription)")
                    self?.connections.removeValue(forKey: id)
                case .cancelled:
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: conexão encerrada")
                    self?.connections.removeValue(forKey: id)
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
        receive(on: connection, channel: channel)
    }

    private func receive(on connection: NWConnection, channel: Channel) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self else { return }
                if let data, !data.isEmpty {
                    let bytes = [UInt8](data)
                    let preview = bytes.prefix(64).map { String(format: "%02X", $0) }.joined(separator: " ")
                    let suffix = bytes.count > 64 ? " ...(+\(bytes.count - 64) bytes)" : ""
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)] RX \(bytes.count) bytes: \(preview)\(suffix)")
                }
                if let error {
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: erro na leitura — \(error.localizedDescription)")
                    return
                }
                if isComplete {
                    connection.cancel()
                    return
                }
                self.receive(on: connection, channel: channel)
            }
        }
    }
}

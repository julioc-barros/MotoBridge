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

    /// `CmdBaseHead` (classe `net.easyconn.carman.sdk_communication.i` no APK decompilado):
    /// struct fixo de 16 bytes little-endian usado na porta 10922 (Pxc) — e, pelo que o
    /// decompilado sugere, também nas 10920/10921 depois que viram canal de dados.
    /// type(0-3) / length(4-7, = 16 + tamanho do body) / checksum(8-11, = length XOR type) /
    /// reserved(12-15, não usado). O painel manda um "hello" com type=65536 (0x10000) e
    /// length=16 (sem body); a resposta esperada (achado no método `h0.c.a()`) é o MESMO
    /// header com `type` incrementado em 1 — é isso que libera a thread `b1` ("-C2P") do
    /// lado do painel pra seguir mandando comandos no mesmo socket.
    private struct CmdBaseHead {
        let type: UInt32
        let length: UInt32
        let checksum: UInt32
        let reserved: UInt32

        /// Só decodifica os 16 primeiros bytes — sobra (se houver) é responsabilidade de quem chamar.
        static func parse(_ data: Data) -> CmdBaseHead? {
            guard data.count >= 16 else { return nil }
            let bytes = [UInt8](data.prefix(16))
            func le32(_ offset: Int) -> UInt32 {
                UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8) | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
            }
            let type = le32(0)
            let length = le32(4)
            let checksum = le32(8)
            let reserved = le32(12)
            guard (length ^ type) == checksum else { return nil }
            return CmdBaseHead(type: type, length: length, checksum: checksum, reserved: reserved)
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

        /// Monta o ack do "hello": mesmo header, `type` + 1, checksum recalculado.
        static func ack(for hello: CmdBaseHead) -> CmdBaseHead {
            let newType = hello.type &+ 1
            return CmdBaseHead(type: newType, length: hello.length, checksum: hello.length ^ newType, reserved: 0)
        }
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
                    self.handlePayload(data, on: connection, channel: channel)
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

    /// Trata o `CmdBaseHead` de 16 bytes recebido (hoje só visto na 10922/Pxc, mas o
    /// parsing é genérico caso 10920/10921 comecem a mandar algo no mesmo formato).
    /// Se for o "hello" (type=65536, sem body), responde com o ack (type+1) — ver
    /// comentário do `CmdBaseHead` acima e ESTADO_DO_PROJETO.md seção 7.2/7.3.
    /// Qualquer outra coisa só é logada por enquanto (ainda não sabemos decodificar os
    /// comandos de negócio que viriam depois, na thread `b1`/"-C2P" do app oficial).
    private func handlePayload(_ data: Data, on connection: NWConnection, channel: Channel) {
        guard let header = CmdBaseHead.parse(data) else {
            FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: payload não bate com CmdBaseHead (16B, checksum=length^type) — ignorando")
            return
        }
        FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: CmdBaseHead type=\(header.type) length=\(header.length) checksum=\(header.checksum)")
        guard header.type == 65536, header.length == 16 else {
            FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: header reconhecido mas não é o hello esperado (type=65536) — não respondendo")
            return
        }
        let ack = CmdBaseHead.ack(for: header)
        let ackData = ack.encoded()
        connection.send(content: ackData, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                guard self != nil else { return }
                if let error {
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: erro ao mandar ack — \(error.localizedDescription)")
                } else {
                    let hex = [UInt8](ackData).map { String(format: "%02X", $0) }.joined(separator: " ")
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: ack enviado (type=\(ack.type)) — \(hex)")
                }
            }
        })
    }
}

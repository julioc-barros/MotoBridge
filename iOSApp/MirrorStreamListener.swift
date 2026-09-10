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
/// **Estado atual (2026-09-10, seção 7.4):** implementa de verdade o handshake de
/// controle da 10922 (dois tipos de conexão — "hello" 65536 e 131072 — e a troca
/// `ECP_C2P_CLIENT_INFO`, tipo 65552→65553, com um JSON de identidade do telefone) e o
/// início do protocolo da 10921 (`ReqConfigCapture` 16→17, `GetVersion` 48→49,
/// heartbeat 64→65). **Ainda NÃO implementa vídeo H264 de verdade na 10920** — faltaria
/// capturar/codificar a tela do iPhone (ReplayKit + VideoToolbox) e o protocolo de
/// pull-de-frame (`REQ_RV_DATA_NEXT`=114), que é o próximo passo se este round não for
/// suficiente pra tirar o painel da tela de QR. Qualquer comando que ainda não
/// implementamos recebe a mesma resposta "não suportado" que o app oficial manda
/// (mantendo a conexão viva), replicando `b1.java`/`om.m0`/`RLY_UN_SUPPORT` do decompilado
/// — isso evita que o painel apenas desista e reconecte do zero a cada ~9s como
/// acontecia antes.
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

    private var listeners: [NWListener] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var recvBuffers: [ObjectIdentifier: Data] = [:]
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
        recvBuffers.removeAll()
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
                    self?.recvBuffers.removeValue(forKey: id)
                case .cancelled:
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: conexão encerrada")
                    self?.connections.removeValue(forKey: id)
                    self?.recvBuffers.removeValue(forKey: id)
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
        receive(on: connection, channel: channel)
    }

    // MARK: - Leitura com buffer (framing por mensagem, não por chunk de TCP)

    private func receive(on connection: NWConnection, channel: Channel) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self else { return }
                let id = ObjectIdentifier(connection)
                if let data, !data.isEmpty {
                    var buffer = self.recvBuffers[id] ?? Data()
                    buffer.append(data)
                    self.recvBuffers[id] = buffer
                    self.drainBuffer(on: connection, channel: channel)
                }
                if let error {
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

    private func send(_ data: Data, on connection: NWConnection, channel: Channel, note: String) {
        connection.send(content: data, completion: .contentProcessed { error in
            Task { @MainActor in
                if let error {
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: erro ao mandar (\(note)) — \(error.localizedDescription)")
                } else {
                    FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)]: TX \(note) — \(data.count)B: \(Self.describePayload(data))")
                }
            }
        })
    }

    // MARK: - Porta 10922 (Pxc) — CmdBaseHead

    private func logAndHandleCmdBaseHead(_ header: CmdBaseHead, body: Data, on connection: NWConnection, channel: Channel) {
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

        case Self.clientInfoType:
            let replyBody = Self.buildClientInfoReplyBody()
            let newType = header.type &+ 1
            let replyData = CmdBaseHead.build(type: newType, body: replyBody, reserved: 0)
            send(replyData, on: connection, channel: channel, note: "reply ECP_C2P_CLIENT_INFO (type=\(newType))")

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
        let bodyDesc = body.isEmpty ? "" : ": \(Self.describePayload(body))"
        FrameLogger.shared.logEvent("MirrorStream[\(channel.label):\(channel.port)] RX ReqBase cmdType=\(header.cmdType) cmdLength=\(header.cmdLength) cmdToken=\(header.cmdToken)\(bodyDesc)")
        handleReqBase(header, body: body, on: connection, channel: channel)
    }

    /// Ver ESTADO_DO_PROJETO.md seção 7.4 pro detalhamento (`Protocol.java`/`l0.java` no
    /// decompilado) — `ReqConfigCapture` (16→17), `GetVersion` (48→49), heartbeat
    /// (64→65). Qualquer outro `cmdType` recebe `RLY_UN_SUPPORT` (32514) e a conexão
    /// continua aberta — real na 10920 ainda não implementado (precisa de H264 de
    /// verdade), então comandos de vídeo (ex. `REQ_RV_DATA_NEXT`=114) caem nesse fallback.
    private func handleReqBase(_ header: ReqBase, body: Data, on connection: NWConnection, channel: Channel) {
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

        default:
            send(Self.reqBaseUnsupportedReply, on: connection, channel: channel, note: "cmdType \(header.cmdType) não implementado — RLY_UN_SUPPORT")
        }
    }
}

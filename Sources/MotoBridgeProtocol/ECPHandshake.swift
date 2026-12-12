import Foundation

/// Comandos de handshake/identificação — VALIDADOS contra a captura real (seção 7 do relatório).
public enum ECPHandshake {

    /// Tipo de celular anunciado no cmd 48 — enum do protocolo
    /// (`ECTinyPlus.ClientInfoRly.PhoneType` no APK oficial decompilado: ANDROID=0,
    /// IOS=1). O app Android oficial nunca chama `setPhoneType`, então manda sempre 0 —
    /// foi esse o valor capturado e copiado desde o início do projeto.
    ///
    /// Entrada 34: o valor MUDA o tipo de rede que o painel monta (ver `BuildNetStatus`):
    /// pra Android ele pede o hotspot do celular (status 2); um iPhone não consegue subir
    /// hotspot por API, então o fluxo iOS é o painel oferecer a rede própria (status 1 +
    /// `carNetDeviceInfo`) — o "Deseja conectar à rede AP630_EEFF?" do app oficial.
    public enum PhoneType: Int {
        case android = 0
        case ios = 1
    }

    /// Monta o frame COMMAND_EC_BTP_CLIENT_INFO (48).
    /// Payload real capturado: `{"phoneType":0,"phoneID":"<uuid>"}`
    public static func buildClientInfo(phoneType: Int = 0, phoneID: String) throws -> [UInt8] {
        let json = "{\"phoneType\":\(phoneType),\"phoneID\":\"\(phoneID)\"}"
        return try ECPFrame.build(command: ECPCommand.ecBtpClientInfo, payload: Array(json.utf8))
    }

    /// Variante tipada (entrada 34).
    public static func buildClientInfo(phoneType: PhoneType, phoneID: String) throws -> [UInt8] {
        try buildClientInfo(phoneType: phoneType.rawValue, phoneID: phoneID)
    }

    /// Semântica REAL do `status` na resposta ao cmd 80 (entrada 34), lida no dispatcher
    /// do app oficial decompilado (`rl/p.u(BuildNetStatusInfo)` → callbacks
    /// `BleProtocolBridge.onBuildNet*`). O cmd 80 é o "pedido de montar a rede" (build net),
    /// não um simples ping — e o status 2 NÃO quer dizer "conectado", quer dizer "me
    /// manda o hotspot do celular":
    ///
    /// | status | callback oficial          | significado                                        |
    /// |--------|---------------------------|----------------------------------------------------|
    /// | -2     | onBuildNetAuthFail        | autenticação recusada                              |
    /// | -1     | onBuildNetAuthPending     | autenticação pendente                              |
    /// |  0     | onBuildNetSucceed         | rede montada                                       |
    /// |  1     | onBuildNetNeedPhoneBuild  | painel oferece a REDE DELE (`carNetDeviceInfo`)    |
    /// |  2     | onBuildNetUsePhoneAp      | painel quer o AP do CELULAR (resposta: cmd 82)     |
    ///
    /// Qualquer status >= 0 implica autenticação aceita (o BLE está de pé).
    public enum BuildNetStatus: Int {
        case authFail = -2
        case authPending = -1
        case succeed = 0
        case carProvidesNetwork = 1
        case usePhoneAP = 2
    }

    /// Monta o frame de ping/keepalive COMMAND_CONN_HANDSHAKE (80) — payload vazio.
    /// É exatamente o que o app oficial manda periodicamente pra checar status da conexão.
    public static func buildHandshakePing() throws -> [UInt8] {
        try ECPFrame.build(command: ECPCommand.connHandshake, payload: [])
    }

    /// Credenciais do AP que o PRÓPRIO painel sobe (descoberto em 2026-09-08, teste de
    /// campo com foto do app oficial pedindo pra conectar em "AP630_EEFF"). Vem dentro da
    /// resposta do cmd 80 quando `status == 1` — variante nunca documentada antes (só
    /// conhecíamos -1 e 2). Isso inverte a hipótese anterior: não é o celular que sobe um
    /// hotspot e manda credencial pro painel (cmd 82) — é o painel que já tem seu próprio
    /// AP, e é o CELULAR que precisa entrar nele. Ver ESTADO_DO_PROJETO.md.
    public struct CarNetDeviceInfo {
        public let ssid: String
        public let pwd: String
        public let auth: String?
    }

    public struct HandshakeStatus {
        public let status: Int
        public let carNetDeviceInfo: CarNetDeviceInfo?

        /// Entrada 34 — ver `BuildNetStatus`. `nil` pra valor desconhecido.
        public var buildNet: BuildNetStatus? { BuildNetStatus(rawValue: status) }
        /// Entrada 34: autenticação BLE aceita (status 0, 1 ou 2). Antes o app só tratava
        /// o 2 como "conectado" — no fluxo da rede da moto o painel responde 1 (e depois 0).
        public var isAuthenticated: Bool { status >= 0 }
    }

    /// Faz o parse da resposta do painel ao ping (comando 80, payload JSON `{"status": N}`,
    /// ou `{"status":1,"carNetDeviceInfo":{"ssid":...,"pwd":...}}` quando o painel está
    /// oferecendo o AP próprio dele). Significado de cada valor: ver `BuildNetStatus`.
    public static func parseHandshakeStatus(_ payload: [UInt8]) -> HandshakeStatus? {
        let text = String(decoding: payload, as: UTF8.self)
        guard let data = text.data(using: .utf8) else { return nil }
        struct WireCarNetInfo: Decodable { let ssid: String; let pwd: String; let auth: String? }
        struct Wire: Decodable { let status: Int; let carNetDeviceInfo: WireCarNetInfo? }
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data) else { return nil }
        let info = wire.carNetDeviceInfo.map { CarNetDeviceInfo(ssid: $0.ssid, pwd: $0.pwd, auth: $0.auth) }
        return HandshakeStatus(status: wire.status, carNetDeviceInfo: info)
    }
}

/// Comandos 82/83, descobertos na captura real — a ponte WiFi usada pelo modo mirror.
/// Um cliente focado só em navegação/telemetria pode ignorar esses dois comandos por completo.
public enum ECPWifiBridge {
    public struct APInfo {
        public let auth: String
        public let ssid: String
        public let pwd: String
        public let ip: String?

        public init(auth: String, ssid: String, pwd: String, ip: String? = nil) {
            self.auth = auth
            self.ssid = ssid
            self.pwd = pwd
            self.ip = ip
        }
    }

    /// Comando 82, P2C: credenciais do hotspot que o celular sobe pra moto conectar.
    public static func buildAPInfo(_ info: APInfo) throws -> [UInt8] {
        var fields = ["\"auth\":\"\(info.auth)\""]
        if let ip = info.ip { fields.append("\"ip\":\"\(ip)\"") }
        fields.append("\"mac\":\"\"")
        fields.append("\"pwd\":\"\(info.pwd)\"")
        fields.append("\"ssid\":\"\(info.ssid)\"")
        let json = "{" + fields.joined(separator: ",") + "}"
        return try ECPFrame.build(command: ECPCommand.wifiBridgeInfo, payload: Array(json.utf8))
    }

    public struct NetworkInterface {
        public let name: String
        public let ip: String
        public let mask: String
    }

    /// Comando 83, C2P: a moto reporta a interface de rede que conseguiu configurar no AP do celular.
    public static func parseNetworkInterfaceReport(_ payload: [UInt8]) -> [NetworkInterface]? {
        let text = String(decoding: payload, as: UTF8.self)
        guard let data = text.data(using: .utf8) else { return nil }
        struct WireIface: Decodable { let name: String; let ip: String; let mask: String }
        struct Wire: Decodable { let cnt: Int; let data: [WireIface] }
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data) else { return nil }
        return wire.data.map { NetworkInterface(name: $0.name, ip: $0.ip, mask: $0.mask) }
    }
}

/// Comando 89 (`deviceAuthAnnounce`), não documentado — ver ECPCommand.swift e
/// ESTADO_DO_PROJETO.md pra contexto completo da hipótese.
public enum ECPDeviceAuth {
    /// HIPÓTESE experimental (2026-09-08, motivada pela descoberta do link do QR code —
    /// que se mostrou ser só uma landing page estática de app-link, sem troca de segredo
    /// via servidor): já que nenhuma captura real (app oficial incluído) jamais mostrou
    /// resposta ao cmd 89, e a tela de pareamento nunca sai mesmo com BLE+ponte WiFi
    /// completos, testar ecoar o payload de volta como cmd 89 — pode ser o "aperto de mão"
    /// que falta pro painel confiar no cliente. Teste de campo decide.
    public static func buildEchoResponse(payload: [UInt8]) throws -> [UInt8] {
        try ECPFrame.build(command: ECPCommand.deviceAuthAnnounce, payload: payload)
    }

    /// Campos do payload do cmd 89 (`BleHandShakeInnerResponse`), confirmados byte a byte
    /// contra captura real em ESTADO_DO_PROJETO.md seção 7.2: offsets `channel`(0-3, UInt32
    /// little-endian — payload real começa com `67 AF 00 00`) / `uuid`(4-35, ASCII padded
    /// com zeros) / `pwd`(36-67, ASCII padded com zeros) / `supportFunction`(68-71, UInt32
    /// little-endian, bitmask) / `blesdk`(72, UInt8). `supportFunction` nunca foi lido até
    /// 2026-09-10 — é a principal hipótese pra explicar por que os comandos do roadmap
    /// (clima/altitude/GPS/genericMessage/guide) não produzem reação no painel: se o bit
    /// correspondente não estiver setado, o painel pode estar ignorando esses comandos por
    /// não anunciar suporte a eles (ver seção 7.9).
    public struct BleHandShakeInnerResponse {
        public let channel: UInt32
        public let uuid: String
        public let pwd: String
        public let supportFunction: UInt32
        public let blesdk: UInt8?
    }

    /// Extrai uma string ASCII de um range fixo do payload, cortando no primeiro byte nulo
    /// (campos são C-strings dentro de um buffer padded de tamanho fixo).
    private static func fixedString(_ payload: [UInt8], _ range: Range<Int>) -> String {
        let trimmed = payload[range].prefix(while: { $0 != 0 })
        return String(decoding: trimmed, as: UTF8.self)
    }

    private static func readUInt32LE(_ payload: [UInt8], at offset: Int) -> UInt32 {
        UInt32(payload[offset])
            | (UInt32(payload[offset + 1]) << 8)
            | (UInt32(payload[offset + 2]) << 16)
            | (UInt32(payload[offset + 3]) << 24)
    }

    /// Faz o parse do payload do cmd 89. Retorna nil se o payload for menor que o mínimo
    /// necessário pra ler `supportFunction` (precisa de pelo menos 72 bytes, offsets 0-71);
    /// `blesdk` (byte 72) é lido só se o payload tiver esse byte a mais.
    public static func parseInnerResponse(_ payload: [UInt8]) -> BleHandShakeInnerResponse? {
        guard payload.count >= 72 else { return nil }
        let channel = readUInt32LE(payload, at: 0)
        let uuid = fixedString(payload, 4..<36)
        let pwd = fixedString(payload, 36..<68)
        let supportFunction = readUInt32LE(payload, at: 68)
        let blesdk: UInt8? = payload.count > 72 ? payload[72] : nil
        return BleHandShakeInnerResponse(
            channel: channel,
            uuid: uuid,
            pwd: pwd,
            supportFunction: supportFunction,
            blesdk: blesdk
        )
    }
}

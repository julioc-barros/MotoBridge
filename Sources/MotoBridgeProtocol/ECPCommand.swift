import Foundation

/// Tabela de comandos ECP, porta de `PacketCommand.java`.
/// P2C = Phone -> Car (celular manda pra moto), C2P = Car -> Phone (moto manda pro celular).
public enum ECPCommand {
    public static let syncTime: UInt8 = 1              // P2C — sincronizar hora
    public static let weather: UInt8 = 2                // P2C — clima
    public static let location: UInt8 = 3                // P2C — GPS
    public static let theme: UInt8 = 4                   // P2C — tema visual
    public static let guide: UInt8 = 5
    /// P2C — nunca declarado em `PacketCommand.java`; usado direto por número mágico em
    /// `PacketBuilder_rl_d.a(int)`. Payload = 1 inteiro mascarado (mesmo encoding de
    /// crossDestDis/speed no NAVIGATE). Semântica ("altitude") inferida só pela posição no
    /// arquivo (entre client-info e GPS) — não confirmada contra o painel real. Ver
    /// ESTADO_DO_PROJETO.md seção 9.
    public static let altitude: UInt8 = 7
    public static let compass: UInt8 = 8                 // P2C — bússola
    public static let navigate: UInt8 = 20                // P2C — navegação turn-by-turn (0x14)
    public static let phoneRing: UInt8 = 32               // P2C — chamada recebida
    public static let phoneEnd: UInt8 = 33                 // P2C — fim de chamada
    public static let appMessage: UInt8 = 34               // P2C — notificação (WhatsApp/SMS/etc.)
    public static let keyboard: UInt8 = 35                  // C2P — entrada de teclado
    public static let ecBtpClientInfo: UInt8 = 48            // P2C — info do cliente (celular). Validado.
    public static let vanHandshake: UInt8 = 49                 // handshake de dados do veículo
    public static let vanRealtime: UInt8 = 50                   // C2P — telemetria em tempo real. Layout NÃO confirmado.
    public static let vanNonRealtime: UInt8 = 51                 // C2P — telemetria não crítica
    public static let vanCustomize: UInt8 = 52                    // C2P — telemetria customizada (PacketCommand.java:28)
    public static let connHandshake: UInt8 = 80                   // ambos sentidos — handshake/keepalive (0x50). Validado.
    public static let connAck: UInt8 = 81                          // ack do handshake (0x51)
    // Descobertos na captura real (não estavam documentados nas classes decompiladas):
    public static let wifiBridgeInfo: UInt8 = 82                    // P2C — credenciais do hotspot WiFi pra ponte de mirror. Validado.
    public static let networkInterfaceReport: UInt8 = 83              // C2P — a moto reporta seu IP na rede WiFi. Validado.
    /// C2P (0x59) — descoberto em 2026-09-08 na 1ª captura com o painel de verdade
    /// (`fotos/motobridge_log_2026-09-08T17-38-02Z.txt`), mandado automaticamente pelo
    /// painel logo após a conexão, ANTES de qualquer resposta nossa. NÃO existe no APK
    /// decompilado (confirmado — não é um comando documentado pelo app oficial nesta
    /// versão). Payload observado (142 bytes): 2 bytes de prefixo (`67 AF`) + 2 bytes zero,
    /// depois a string ASCII "CARBITDC0D3003BDB5" (o mesmo ID exibido no QR code de
    /// pareamento do painel) padded com zeros, depois a string ASCII "ASDF!@#$asdf1234"
    /// (parece uma chave/senha padrão de fábrica do chip BLE) padded com zeros, e por fim
    /// alguns bytes de flag/status (`00 02 00 00 00 00 01 00...`) só com zeros depois.
    /// HIPÓTESE não confirmada: pode ser um desafio de autenticação/pareamento que o app
    /// oficial responde de algum jeito (ecoando a chave?) antes do painel "confiar" no
    /// cliente e mudar de tela — nosso app hoje só loga isso, não responde nada. Ver
    /// ESTADO_DO_PROJETO.md, changelog 2026-09-08, pra mais contexto e o que falta validar.
    public static let deviceAuthAnnounce: UInt8 = 89

    // Descobertos em 2026-09-10 lendo `PacketBuilder_rl_d.java` inteiro (não estavam no
    // enum `PacketCommand.java` original — são usados direto por número mágico nos
    // builders). Payload de cada um está byte-exato decodificado; NENHUM foi testado
    // contra o painel real ainda. Ver ESTADO_DO_PROJETO.md seção 9 (roadmap de features).
    public static let networkExtendedClientInfo: UInt8 = 84   // P2C — variante estendida de client info (provavelmente supersedida por 82/83, já validados)
    public static let genericMessage: UInt8 = 85               // P2C — string simples (até 120 bytes), semântica desconhecida ("toast"?)
    public static let weatherUpdate: UInt8 = 86                 // P2C — mesmo layout do cmd 2 (weather), comando irmão — talvez "update" vs "set" inicial
    /// P2C — posição GPS (lat/lng/altitude/nome do local, como strings). O enum antigo
    /// marcava `COMMAND_LOCATION=3` como o comando de GPS, mas o builder real
    /// (`PacketBuilder_rl_d.e()`) manda por AQUI, cmd 87 — 3 nunca é referenciado em
    /// nenhum builder do arquivo. Ou seja: 3 provavelmente não é usado pelo app oficial
    /// nesta versão (vestigial, como o `COMMAND_GUIDE`), e o cmd real é este.
    public static let gpsPosition: UInt8 = 87
    public static let licenseVerifyResult: UInt8 = 96            // P2C — resultado de verificação de licença/autenticação, fora de escopo
    public static let appMessageExtended: UInt8 = 99              // P2C — variante "rica" de notificação (appName + title + message), ver cmd 34
    public static let rawPassthrough: UInt8 = 100                  // P2C — bytes crus sem estrutura conhecida
}

/// Erros de validação/campo usados pelos encoders.
public enum ECPFieldError: Error {
    case stringTooLong(max: Int)
}

/// Encoders de campo, porta de `vl.f` (`FieldEncoder_vl_f.java`).
public enum ECPField {

    /// Codifica um Int em 4 bytes little-endian, com uma peculiaridade do código
    /// original: os 3 primeiros bytes são mascarados com `& 0x7F`. Reproduzido
    /// literalmente — não simplificar, mesmo parecendo bug, pra manter compatibilidade
    /// byte a byte com o app oficial.
    public static func encodeInt32Masked(_ value: Int) -> [UInt8] {
        let v = UInt32(bitPattern: Int32(truncatingIfNeeded: value))
        var b0 = UInt8(truncatingIfNeeded: v)
        var b1 = UInt8(truncatingIfNeeded: v >> 8)
        var b2 = UInt8(truncatingIfNeeded: v >> 16)
        let b3 = UInt8(truncatingIfNeeded: v >> 24)
        b0 &= 0x7F
        b1 &= 0x7F
        b2 &= 0x7F
        return [b0, b1, b2, b3]
    }

    /// Codifica uma string em UTF-8, truncada em `maxLength` bytes, sem terminador nulo.
    public static func encodeString(_ s: String, maxLength: Int) -> [UInt8] {
        var bytes = Array(s.utf8)
        if bytes.count > maxLength {
            bytes = Array(bytes.prefix(maxLength))
        }
        return bytes
    }

    /// Lê uma string length-prefixed (1 byte de tamanho + N bytes UTF-8) a partir de um offset.
    /// Retorna a string e o novo offset (logo após os dados lidos).
    public static func readLengthPrefixedString(_ bytes: [UInt8], at offset: Int) -> (value: String, next: Int)? {
        guard offset < bytes.count else { return nil }
        let len = Int(bytes[offset])
        let start = offset + 1
        let end = start + len
        guard end <= bytes.count else { return nil }
        let value = String(decoding: bytes[start..<end], as: UTF8.self)
        return (value, end)
    }
}

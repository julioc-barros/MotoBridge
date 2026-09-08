import Foundation

/// Protocolo TCP da ponte WiFi (mirror), descoberto em 2026-09-08 numa captura PCAPdroid
/// real (ver ESTADO_DO_PROJETO.md, seção 7.1) — não existe em NENHUM lugar do APK
/// decompilado (esse só documenta o lado BLE). Roda na porta 10930 do painel, no IP
/// reportado pelo cmd 83 (`ECPWifiBridge.NetworkInterface.ip`), depois que a ponte WiFi
/// (cmd 82/83) já subiu.
///
/// Framing observado (só 2 exemplos reais — o suficiente pra replicar byte a byte, não
/// pra confirmar 100% o significado de cada campo): header fixo de 16 bytes, seguido do
/// corpo (JSON puro, sem terminador). Cada um dos 4 blocos de 4 bytes do header tem o
/// valor no primeiro byte (valores observados sempre < 256) e um marcador `0x70` no
/// último byte dos blocos 1 e 3 — reproduzido literalmente, igual outras peculiaridades
/// do protocolo BLE (`ECPField.encodeInt32Masked`), mesmo sem confirmar o que esse
/// marcador significa.
public enum ECPMirrorBridge {
    public static let port: UInt16 = 10930

    /// Monta o frame de identificação mandado assim que a conexão TCP abre. Payload real
    /// capturado: `{"phoneType":"Android","packageName":"net.easyconn.easyride.wws"}`,
    /// respondido pelo painel com um JSON de 19 bytes equivalente a `{"status": true}`
    /// (formatado com tab/quebra de linha, igual outras respostas desse painel — ver
    /// `ECPMirrorBridgeTests.swift`) antes de fechar a conexão.
    ///
    /// `packageName` default é o do app oficial DE PROPÓSITO: é só uma string comparada
    /// pelo painel (sem assinatura/criptografia visível na captura), e mandar o valor que
    /// ele espera é o teste mais direto pra ver se essa checagem é o passo que falta pro
    /// painel sair da tela de pareamento. Hipótese ainda não confirmada na moto.
    public static func buildIdentityFrame(
        phoneType: String = "Android",
        packageName: String = "net.easyconn.easyride.wws"
    ) -> [UInt8] {
        let json = "{\"phoneType\":\"\(phoneType)\",\"packageName\":\"\(packageName)\"}"
        return frame(body: Array(json.utf8))
    }

    /// Monta header de 16 bytes + corpo, replicando o padrão de bytes observado na captura.
    static func frame(body: [UInt8]) -> [UInt8] {
        let headerLen = 16
        let totalLen = headerLen + body.count
        var header = [UInt8](repeating: 0, count: headerLen)
        header[0] = UInt8(truncatingIfNeeded: headerLen)
        header[3] = 0x70
        header[4] = UInt8(truncatingIfNeeded: totalLen)
        header[8] = UInt8(truncatingIfNeeded: body.count)
        header[11] = 0x70
        return header + body
    }

    /// Extrai o corpo (depois dos 16 bytes de header) de uma resposta nesse framing.
    public static func body(of bytes: [UInt8]) -> [UInt8] {
        bytes.count > 16 ? Array(bytes[16...]) : []
    }

    /// Faz o parse da resposta `{"status": true/false}` do painel.
    public static func parseIdentityResponse(_ bytes: [UInt8]) -> Bool? {
        let text = String(decoding: body(of: bytes), as: UTF8.self)
        guard let data = text.data(using: .utf8) else { return nil }
        struct Wire: Decodable { let status: Bool }
        return (try? JSONDecoder().decode(Wire.self, from: data))?.status
    }
}

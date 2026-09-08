import Foundation

/// Framing do protocolo ECP (protocolo binário do painel BLE).
///
/// Porta direta e literal de `rl.a` (renomeada `PacketFramer_rl_a.java` no relatório
/// de engenharia reversa). Validada byte a byte contra uma captura BLE real feita
/// numa Shineray Urban 150 (ver RELATORIO_PROTOCOLO.md, seção 7) — os 7 frames de
/// exemplo em `ECPFrameTests.swift` são os mesmos capturados no btsnoop_hci.log real.
///
/// Formato do frame:
/// ```
/// Byte 0:      0x24  ('$')     -> marcador de início
/// Byte 1:      CMD             -> id do comando (ver ECPCommand)
/// Byte 2:      LEN             -> payload.count + 4
/// Bytes 3..N:  PAYLOAD
/// Byte N:      CHECKSUM        -> XOR de ($, CMD, LEN, cada byte do payload)
/// Byte N+1:    0x0A ('\n')     -> marcador de fim
/// ```
public enum ECPFrame {

    public static let startMarker: UInt8 = 0x24 // '$'
    public static let endMarker: UInt8 = 0x0A   // '\n'

    public enum FrameError: Error, Equatable {
        case tooShort
        case badStartMarker
        case badEndMarker
        case lengthMismatch
        case checksumMismatch
        case payloadTooLarge
    }

    /// Monta um frame ECP completo pronto pra escrever na característica BLE.
    /// - Parameters:
    ///   - command: id do comando (ver `ECPCommand`)
    ///   - payload: bytes do payload já serializado (ver `ECPCommands`)
    public static func build(command: UInt8, payload: [UInt8]) throws -> [UInt8] {
        // No app original o campo LEN é um único byte (payload.count + 4),
        // então o payload não pode passar de 251 bytes (255 - 4).
        guard payload.count <= 251 else { throw FrameError.payloadTooLarge }

        let length = UInt8(payload.count + 4)
        var frame = [UInt8]()
        frame.reserveCapacity(Int(length) + 1)
        frame.append(startMarker)
        frame.append(command)
        frame.append(length)
        frame.append(contentsOf: payload)
        frame.append(checksum(start: startMarker, command: command, length: length, payload: payload))
        frame.append(endMarker)
        return frame
    }

    /// XOR de ($, CMD, LEN, cada byte do payload) — idêntico ao método `e()` de `rl.a`.
    public static func checksum(start: UInt8, command: UInt8, length: UInt8, payload: [UInt8]) -> UInt8 {
        var result = start ^ command ^ length
        for b in payload {
            result ^= b
        }
        return result
    }

    /// Um frame ECP já decodificado.
    public struct Parsed {
        public let command: UInt8
        public let payload: [UInt8]
    }

    /// Faz o parse de um frame ECP completo (do '$' ao '\n'), validando checksum.
    public static func parse(_ bytes: [UInt8]) throws -> Parsed {
        guard bytes.count >= 5 else { throw FrameError.tooShort } // $ + CMD + LEN + CHECKSUM + \n (payload vazio)
        guard bytes[0] == startMarker else { throw FrameError.badStartMarker }
        guard bytes[bytes.count - 1] == endMarker else { throw FrameError.badEndMarker }

        let command = bytes[1]
        let length = bytes[2]
        // total do frame = length + 1 (ver PacketFramer_rl_a.b(): new byte[iA + 1])
        guard bytes.count == Int(length) + 1 else { throw FrameError.lengthMismatch }

        let payload = Array(bytes[3..<(bytes.count - 2)])
        let capturedChecksum = bytes[bytes.count - 2]
        let calc = checksum(start: startMarker, command: command, length: length, payload: payload)
        guard calc == capturedChecksum else { throw FrameError.checksumMismatch }

        return Parsed(command: command, payload: payload)
    }
}

/// Buffer incremental pra reassemblar frames ECP a partir de notificações BLE fragmentadas.
///
/// Na captura real, o MTU efetivo era baixo (~10-20 bytes por notificação), então um
/// único frame ECP chega em várias notificações `Handle Value Notification` seguidas.
/// Basta acumular os bytes recebidos e ir tentando extrair frames completos (do '$' ao
/// primeiro '\n' seguinte) conforme chegam.
public final class ECPFrameAssembler {
    private var buffer: [UInt8] = []

    public init() {}

    /// Alimenta o assembler com bytes recém-recebidos de uma notificação BLE.
    /// Retorna todos os frames completos e válidos que puderam ser extraídos.
    /// Frames com checksum inválido são descartados silenciosamente (poderiam
    /// futuramente ser reportados via um closure de erro, se necessário).
    @discardableResult
    public func feed(_ bytes: [UInt8]) -> [ECPFrame.Parsed] {
        buffer.append(contentsOf: bytes)
        var results: [ECPFrame.Parsed] = []

        while true {
            // descarta lixo antes do primeiro '$'
            guard let startIdx = buffer.firstIndex(of: ECPFrame.startMarker) else {
                buffer.removeAll()
                break
            }
            if startIdx > 0 {
                buffer.removeFirst(startIdx)
            }
            // precisa de pelo menos $ CMD LEN pra saber o tamanho total
            guard buffer.count >= 3 else { break }
            let length = buffer[2]
            let totalSize = Int(length) + 1
            guard buffer.count >= totalSize else { break } // ainda não chegou tudo

            let frameBytes = Array(buffer.prefix(totalSize))
            buffer.removeFirst(totalSize)

            if let parsed = try? ECPFrame.parse(frameBytes) {
                results.append(parsed)
            }
            // se der erro de parse, só descarta esse trecho e continua procurando o próximo '$'
        }
        return results
    }
}

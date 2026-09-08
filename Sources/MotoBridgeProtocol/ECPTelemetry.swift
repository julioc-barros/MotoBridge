import Foundation

/// Telemetria do veículo (COMMAND_VAN_REALTIME = 50, sentido moto -> celular).
///
/// STATUS: **layout de bytes não confirmado**. Diferente do handshake/client-info,
/// não conseguimos localizar o método serializador exato nos 8 arquivos `classes*.dex`
/// do APK (os nomes dos campos são constantes `static final` do Java, que o compilador
/// "inlina" como literais em todo lugar que são usados — então não sobra nenhuma string
/// tipo "VAN_SPEED" pra buscar fora da própria declaração da constante). Decompilar os
/// ~9MB de bytecode restantes byte a byte pra achar o método certo não valia o custo
/// agora; o caminho mais rápido e confiável é capturar uma sessão real com o painel
/// mostrando telemetria (BLE HCI snoop, igual fizemos pro handshake) e comparar os
/// valores exibidos no painel/app com os bytes capturados nesse comando.
///
/// O que já sabemos com certeza (de `PacketConst.java`): os IDs de campo abaixo. O
/// padrão mais provável, dado como os outros comandos do protocolo são montados
/// (ex.: AppMessage = code + length + bytes), é um formato TLV: sequência de
/// [fieldID: 1 byte][valor: N bytes], um atrás do outro, só com os campos que a moto
/// tem disponíveis naquele instante. Mas a largura exata de cada campo (1, 2 ou 4
/// bytes) ainda não está confirmada — os valores abaixo são um palpite razoável, não
/// fato validado. Trate esse arquivo como um ponto de partida pra instrumentar, não
/// como parser pronto pra produção.
public enum ECPTelemetryField: UInt8 {
    case speed = 1              // km/h — palpite: 1 ou 2 bytes
    case rpm = 2                 // palpite: 2 bytes
    case light = 3
    case status = 4               // bitmask STATUS_* (ABS/ACC/BREAK/DOOR/IGNITE/LOCK)
    case warning = 5               // bitmask WARN_* (ENGINE/BATTERY_LOW/TIRE/etc — WARN_TIRE sozinho já usa valores >255, então esse campo é pelo menos 2 bytes)
    case oil = 6                    // nível de combustível
    case waterTemp = 7
    case gear = 8
    case oilTemp = 9
    case tirePressure = 10
    case tireTemp = 11
    case mileageSub = 13              // provavelmente 4 bytes (odômetro parcial)
    case mileage = 14                  // provavelmente 4 bytes (odômetro total)
    case consumeOil = 15
    case consumeElec = 16
    case batteryVoltage = 17
    case bmsVoltage = 18
    case bmsCurrent = 19
    case bmsTemp = 20
    case bmsRemains = 21
    case bms2Voltage = 22
    case bms2Current = 23
    case bms2Temp = 24
    case bms2Remains = 25
    case maxSpeed = 28
    case fault = 31
    case surplusMaintain = 30
    case chargeRemains = 32
    case mode = 33
}

public struct ECPTelemetrySample {
    public let fieldID: UInt8
    public let rawValue: [UInt8]
}

public enum ECPTelemetry {
    /// Parser best-effort: só quebra o payload em blocos [fieldID][1 byte de valor],
    /// assumindo (sem confirmação) que cada campo ocupa exatamente 1 byte de valor.
    /// Use isso pra INSPECIONAR os bytes crus durante uma sessão de calibração — não
    /// pra exibir valores confiáveis ao usuário ainda. Ver comentário no topo do arquivo.
    public static func parseNaive1ByteFields(_ payload: [UInt8]) -> [ECPTelemetrySample] {
        var result: [ECPTelemetrySample] = []
        var i = 0
        while i + 1 < payload.count {
            let fieldID = payload[i]
            let value = payload[i + 1]
            result.append(ECPTelemetrySample(fieldID: fieldID, rawValue: [value]))
            i += 2
        }
        return result
    }
}

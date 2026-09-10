import Foundation

/// Comandos "extras" catalogados lendo `PacketBuilder_rl_d.java` inteiro (ver
/// ESTADO_DO_PROJETO.md seção 9 — roadmap de features). Diferente do handshake/client-info
/// (validados contra captura real) e do NAVIGATE (payload fiel ao decompilado mas nunca
/// testado), estes três têm payload byte-exato — os métodos originais só fazem cast/concat
/// direto de campos primitivos, sem lógica condicional — mas **nenhum foi testado contra o
/// painel real ainda**. Marcados como alta confiança no roadmap por isso: baixo risco de
/// erro de layout, risco desconhecido de o painel simplesmente ignorar/ficar sem reação
/// (mesma situação do NAVIGATE antes de testar).
public enum ECPWeather {
    public struct WeatherInfo {
        public var name: String        // até 60 bytes UTF-8
        public var typeCode: Int       // ícone/condição — mapeamento exato desconhecido
        public var windLevel: Int
        public var windDirection: Int
        public var temperature: Int
        public var humidity: Int

        public init(name: String, typeCode: Int, windLevel: Int, windDirection: Int,
                    temperature: Int, humidity: Int) {
            self.name = name
            self.typeCode = typeCode
            self.windLevel = windLevel
            self.windDirection = windDirection
            self.temperature = temperature
            self.humidity = humidity
        }
    }

    /// Porta de `PacketBuilder_rl_d.l()`: 1 byte de tamanho do nome + nome (até 60 bytes) +
    /// 5 bytes (typeCode, windLevel, windDirection, temperature, humidity — cast direto pra
    /// byte, sem masking de 4 bytes como no NAVIGATE).
    private static func payload(_ info: WeatherInfo) -> [UInt8] {
        let nameBytes = ECPField.encodeString(info.name, maxLength: 60)
        var payload = [UInt8]()
        payload.append(UInt8(nameBytes.count))
        payload.append(contentsOf: nameBytes)
        payload.append(UInt8(truncatingIfNeeded: info.typeCode))
        payload.append(UInt8(truncatingIfNeeded: info.windLevel))
        payload.append(UInt8(truncatingIfNeeded: info.windDirection))
        payload.append(UInt8(truncatingIfNeeded: info.temperature))
        payload.append(UInt8(truncatingIfNeeded: info.humidity))
        return payload
    }

    /// Cmd 2 (`COMMAND_WEATHER`, `rl.d.l()`).
    public static func buildFrame(_ info: WeatherInfo) throws -> [UInt8] {
        try ECPFrame.build(command: ECPCommand.weather, payload: payload(info))
    }

    /// Cmd 86 (`weatherUpdate`, `rl.d.m()`) — mesmo layout do cmd 2; comando "irmão",
    /// semântica exata (update vs set inicial) desconhecida.
    public static func buildUpdateFrame(_ info: WeatherInfo) throws -> [UInt8] {
        try ECPFrame.build(command: ECPCommand.weatherUpdate, payload: payload(info))
    }
}

/// Cmd 7, porta de `PacketBuilder_rl_d.a(int)`. Nunca foi declarado em `PacketCommand.java`
/// nem tem nenhum bean próprio no decompilado — só um inteiro cru mascarado (mesmo encoding
/// de `crossDestDis`/`speed` no NAVIGATE). Semântica ("altitude" — nome inferido pela posição
/// no arquivo, entre GPS e outros) e unidade (metros? já multiplicado?) não confirmadas.
public enum ECPAltitude {
    public static func buildFrame(meters: Int) throws -> [UInt8] {
        try ECPFrame.build(command: ECPCommand.altitude, payload: ECPField.encodeInt32Masked(meters))
    }
}

/// Cmd 87, porta de `PacketBuilder_rl_d.e(GpsInfo)`. Layout: 3 campos fixos de 12 bytes cada
/// (longitude, latitude, altitude — como TEXTO ASCII decimal, não binário, zero-padded à
/// direita, sem terminador), seguidos de 1 byte de tamanho + nome do local (até 64 bytes
/// UTF-8). Ver seção 3.6/9 do ESTADO_DO_PROJETO.md — corrige o enum antigo que apontava
/// `COMMAND_LOCATION=3` como o comando de GPS (3 é vestigial, não referenciado por
/// nenhum builder real).
public enum ECPGps {
    public struct Position {
        public var longitude: Double
        public var latitude: Double
        public var altitude: Double
        public var locationName: String   // até 64 bytes UTF-8

        public init(longitude: Double, latitude: Double, altitude: Double, locationName: String) {
            self.longitude = longitude
            self.latitude = latitude
            self.altitude = altitude
            self.locationName = locationName
        }
    }

    /// Codifica um Double como texto decimal (`String.valueOf` no original) truncado a 12
    /// bytes, zero-padded pelo `ECPFrame`/array já zerado (não precisamos padronizar
    /// manualmente — só não escrever mais que 12 bytes).
    private static func encodeFixedDecimal(_ value: Double, length: Int) -> [UInt8] {
        var bytes = ECPField.encodeString(String(value), maxLength: length)
        if bytes.count < length {
            bytes.append(contentsOf: repeatElement(0, count: length - bytes.count))
        }
        return bytes
    }

    public static func buildFrame(_ position: Position) throws -> [UInt8] {
        let nameBytes = ECPField.encodeString(position.locationName, maxLength: 64)
        var payload = [UInt8]()
        payload.append(contentsOf: encodeFixedDecimal(position.longitude, length: 12))
        payload.append(contentsOf: encodeFixedDecimal(position.latitude, length: 12))
        payload.append(contentsOf: encodeFixedDecimal(position.altitude, length: 12))
        payload.append(UInt8(nameBytes.count))
        payload.append(contentsOf: nameBytes)
        return try ECPFrame.build(command: ECPCommand.gpsPosition, payload: payload)
    }
}

/// Cmd 85, porta de `PacketBuilder_rl_d.i(String)`: payload = string UTF-8 crua (sem
/// prefixo de tamanho), truncada a 120 bytes. Semântica desconhecida — confiança "média"
/// no roadmap porque o layout é trivial mas não há pista do que o painel faz com isso
/// (candidato: algum tipo de "toast"/aviso na tela).
public enum ECPGenericMessage {
    public static func buildFrame(_ text: String) throws -> [UInt8] {
        try ECPFrame.build(command: ECPCommand.genericMessage, payload: ECPField.encodeString(text, maxLength: 120))
    }
}

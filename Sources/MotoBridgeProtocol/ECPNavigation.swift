import Foundation

/// Payload de navegação (COMMAND_NAVIGATE = 20).
///
/// ATENÇÃO: diferente do handshake/client-info, este layout **não foi validado**
/// contra tráfego real — o app nunca chegou a mandar um pacote de navegação durante
/// a captura (o mapa nativo não funciona no aparelho testado, então esse fluxo nunca
/// disparou). Isso é uma porta fiel do método `rl.d.h()` (`PacketBuilder_rl_d.java`),
/// mas a interpretação exata de alguns campos (principalmente `crossCode`, o código do
/// ícone de manobra) só pode ser confirmada comparando com o painel real depois.
///
/// O código original tem duas variantes de serialização dependendo de uma flag de
/// suporte reportada no handshake (`z` no decompilado). Aqui implementamos só a
/// variante "antiga" (mais simples, totalmente determinística/fixed-width) — a
/// variante "nova" tem um campo de string sem prefixo de tamanho que não dá pra
/// reproduzir com segurança sem um exemplo real de payload pra calibrar os offsets.
public enum ECPNavigation {

    public enum Status: UInt8 {
        case navigating = 51 // NAVI_ING
        case ended = 53      // NAVI_END
    }

    public struct NaviInfo {
        public var status: Status
        public var crossCode: Int          // código do ícone de manobra — mapeamento exato ainda não confirmado
        public var crossDestDis: Int       // distância até a próxima manobra (metros, supostamente)
        public var roadName: String        // até 60 bytes UTF-8
        public var speedKmh: Int
        public var remainDis: Int          // distância restante até o destino
        public var remainTimeSeconds: Int  // usado só pra calcular o horário de chegada (HH:mm)

        public init(status: Status, crossCode: Int, crossDestDis: Int, roadName: String,
                    speedKmh: Int, remainDis: Int, remainTimeSeconds: Int) {
            self.status = status
            self.crossCode = crossCode
            self.crossDestDis = crossDestDis
            self.roadName = roadName
            self.speedKmh = speedKmh
            self.remainDis = remainDis
            self.remainTimeSeconds = remainTimeSeconds
        }
    }

    /// Monta o payload + frame completo do comando 20 (variante fixa/antiga).
    public static func buildFrame(_ info: NaviInfo) throws -> [UInt8] {
        let roadNameBytes = ECPField.encodeString(info.roadName, maxLength: 60)
        let crossDestDisBytes = ECPField.encodeInt32Masked(info.crossDestDis)
        let speedBytes = ECPField.encodeInt32Masked(info.speedKmh)
        let remainDisBytes = ECPField.encodeInt32Masked(info.remainDis)
        let (hour, minute) = arrivalHourMinute(remainTimeSeconds: info.remainTimeSeconds)

        var payload = [UInt8]()
        payload.append(info.status.rawValue)
        payload.append(UInt8(truncatingIfNeeded: info.crossCode))
        payload.append(contentsOf: crossDestDisBytes)
        payload.append(UInt8(roadNameBytes.count))
        payload.append(contentsOf: roadNameBytes)
        payload.append(contentsOf: speedBytes)
        payload.append(contentsOf: remainDisBytes)
        payload.append(hour)
        payload.append(minute)

        return try ECPFrame.build(command: ECPCommand.navigate, payload: payload)
    }

    /// Pacote curto de "fim de navegação" (`rl.d.g()` no original): cmd 20, payload = [53].
    public static func buildEndNavigationFrame() throws -> [UInt8] {
        try ECPFrame.build(command: ECPCommand.navigate, payload: [Status.ended.rawValue])
    }

    /// EXPERIMENTAL — cmd 5 (`COMMAND_GUIDE`), 2026-09-10.
    ///
    /// Achado no teste de campo: o painel manda o cmd 20 (turn-by-turn) sem erro, mas fica
    /// preso na tela de QR o tempo todo — nenhuma mudança visual. `COMMAND_GUIDE=5` existe em
    /// `PacketCommand.java` mas NÃO tem nenhum call site no subconjunto decompilado disponível
    /// (15 arquivos trimados — falta a classe orquestradora que decide quando chamar cada
    /// builder). Ou seja: **payload e até a própria existência de uso real são um palpite**,
    /// baseado só no nome do comando (entre WEATHER/LOCATION/THEME e o próprio NAVIGATE) e na
    /// hipótese de que o cmd 20 é só um FEED de dados pra uma tela de guia que precisa ser
    /// aberta por outro comando antes. Payload escolhido (1 byte, 1=liga/0=desliga) por analogia
    /// com o padrão de status de 1 byte já confirmado no NAVI_END. Ver ESTADO_DO_PROJETO.md
    /// seção 7.9 antes de mexer — isso é uma tentativa a ser validada em campo, não um fato.
    public static func buildGuideFrame(active: Bool) throws -> [UInt8] {
        try ECPFrame.build(command: ECPCommand.guide, payload: [active ? 1 : 0])
    }

    /// Réplica de `PacketBuilder_rl_d.n()`: converte segundos restantes num horário de
    /// chegada (hora local atual + segundos), retornando (hora, minuto) do relógio.
    /// Retorna (0, 0) se `remainTimeSeconds == 0` (equivalente ao `iArrN == null` do original).
    static func arrivalHourMinute(remainTimeSeconds: Int, now: Date = Date(), calendar: Calendar = .current) -> (UInt8, UInt8) {
        guard remainTimeSeconds != 0 else { return (0, 0) }
        let arrival = now.addingTimeInterval(TimeInterval(remainTimeSeconds))
        let comps = calendar.dateComponents([.hour, .minute], from: arrival)
        return (UInt8(comps.hour ?? 0), UInt8(comps.minute ?? 0))
    }
}

import Foundation
import Combine
import MotoBridgeProtocol

/// Logger de diagnóstico: guarda um histórico dos frames ECP trocados com o painel
/// (TX = celular→painel, RX = painel→celular já reassemblado, RX-raw = notificação BLE
/// crua antes de reassemblar) com timestamp, pra exportar/compartilhar direto do iPhone
/// sem precisar de Mac/Xcode conectado.
///
/// Pensado pra uma única sessão de teste na moto: liga o app, conecta, deixa rolar
/// navegação + telemetria, e no fim exporta esse log (aba Debug → ⋯ → Exportar) — é o
/// que dá pra usar depois, com calma, pra calibrar `NavigationManager`/`TelemetryStore`
/// sem precisar de uma segunda ida até a moto.
@MainActor
public final class FrameLogger: ObservableObject {
    public static let shared = FrameLogger()

    public enum Direction: String {
        case tx = "TX"
        case rx = "RX"
        case rxRaw = "RX-raw"
        case scan = "SCAN"
        case mirror = "MIRROR"
        /// Eventos de ciclo de vida BLE (mudança de estado, conectou/desconectou, erro) —
        /// adicionado em 2026-09-08 pra teste de campo mais rico: antes, uma desconexão ou
        /// falha de conexão só mudava a propriedade `state`, sem deixar rastro no log
        /// exportado. Agora todo evento relevante vira uma linha timestamped.
        case event = "EVENT"
        /// Marcação manual feita pelo usuário durante o teste (ex.: "tela ainda QR", "tela
        /// mudou!") — pra correlacionar o que ele está vendo fisicamente no painel com o
        /// timestamp exato dos frames, sem precisar sincronizar foto/vídeo separado depois.
        case marker = "MARCA"
    }

    public struct Entry: Identifiable {
        public let id = UUID()
        public let timestamp: Date
        public let direction: Direction
        public let command: UInt8?
        public let commandName: String
        public let hex: String
    }

    /// Limite de entradas em memória — uma sessão de teste não deve chegar perto disso;
    /// se chegar, descarta as mais antigas pra não crescer sem limite ao longo do trajeto.
    private let maxEntries = 4000

    @Published public private(set) var entries: [Entry] = []

    private let startedAt = Date()
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private init() {}

    /// Loga um frame ECP já reassemblado/parseado (TX que acabamos de montar, ou RX que
    /// o `ECPFrameAssembler` acabou de fechar).
    public func log(direction: Direction, command: UInt8, payload: [UInt8]) {
        append(Entry(
            timestamp: Date(),
            direction: direction,
            command: command,
            commandName: Self.name(for: command),
            hex: payload.map { String(format: "%02X", $0) }.joined(separator: " ")
        ))
    }

    /// Loga um chunk cru de notificação BLE, antes de passar pelo assembler — útil pra
    /// ver o tamanho real do MTU e depurar se algum frame nunca fecha (nunca acha o '\n').
    public func logRaw(direction: Direction, bytes: [UInt8]) {
        append(Entry(
            timestamp: Date(),
            direction: direction,
            command: nil,
            commandName: "-",
            hex: bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        ))
    }

    /// Loga um periférico BLE achado durante o scan (advertisement), antes de qualquer
    /// conexão — adicionado depois do bug de 2026-09-08 em que o filtro do scan usava um
    /// UUID que só existe pós-conexão, e por isso nada nunca aparecia aqui. Ajuda a ver,
    /// numa próxima sessão de teste, exatamente o que o painel está anunciando (nome +
    /// UUIDs), mesmo se a conexão automática ainda falhar.
    public func logDiscovery(name: String?, rssi: Int, matchedFilter: Bool) {
        let label = matchedFilter ? "match" : "sem match"
        append(Entry(
            timestamp: Date(),
            direction: .scan,
            command: nil,
            commandName: "-",
            hex: "nome=\(name ?? "(sem nome)") rssi=\(rssi) [\(label)]"
        ))
    }

    /// Loga uma etapa do handshake TCP da ponte WiFi/mirror (porta 10930, ver
    /// ESTADO_DO_PROJETO.md seção 7.1) — não é um frame ECP, então guarda o texto puro
    /// (JSON ou mensagem de status) em vez de tentar casar com `ECPCommand`.
    public func logMirror(direction: Direction, text: String) {
        append(Entry(
            timestamp: Date(),
            direction: direction,
            command: nil,
            commandName: "mirror-bridge",
            hex: text
        ))
    }

    /// Loga um evento de ciclo de vida BLE (mudança de estado do CBCentralManager,
    /// conectou/desconectou/falhou, com o motivo/erro quando tiver). Ver comentário do
    /// caso `.event` acima — existe pra nenhuma desconexão/falha passar em branco no log
    /// exportado.
    public func logEvent(_ text: String) {
        append(Entry(timestamp: Date(), direction: .event, command: nil, commandName: "-", hex: text))
    }

    /// Loga uma marcação manual (usuário observando o painel fisicamente durante o
    /// teste). Ver comentário do caso `.marker` acima.
    public func logMarker(_ text: String) {
        append(Entry(timestamp: Date(), direction: .marker, command: nil, commandName: "-", hex: text))
    }

    public func clear() {
        entries.removeAll()
    }

    /// Texto pronto pra exportar — uma linha por frame, mais crua/completa que a lista da UI.
    public var exportText: String {
        var lines = [
            "MotoBridge — log de frames ECP",
            "Sessão iniciada: \(startedAt)",
            "Exportado: \(Date())",
            "Total de entradas: \(entries.count)",
            "",
        ]
        for entry in entries {
            // Corrigido em 2026-09-08: antes caía sempre em "raw" quando `command` era nil,
            // o que escondia o `commandName` real (ex.: "mirror-bridge") — linhas do
            // identity-check TCP saíam idênticas a bytes crus da BLE ("TX raw"/"RX raw"),
            // impossível de distinguir numa análise do log exportado.
            let cmdPart = entry.command.map { String(format: "cmd=%d(0x%02X) %@", $0, $0, entry.commandName) } ?? entry.commandName
            lines.append("[\(formatter.string(from: entry.timestamp))] \(entry.direction.rawValue) \(cmdPart): \(entry.hex)")
        }
        return lines.joined(separator: "\n")
    }

    /// Escreve o log atual num arquivo em Documents (visível no app Arquivos, já que
    /// UIFileSharingEnabled/LSSupportsOpeningDocumentsInPlace estão ligados no
    /// Info.plist via project.yml) e devolve a URL, pronta pra compartilhar.
    public func writeToDocuments() -> URL? {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = dir.appendingPathComponent("motobridge_log_\(stamp).txt")
        do {
            try exportText.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    /// A cada quantas entradas regrava o autosave em disco — pensado pra sobreviver a um
    /// crash/fechamento do app no meio do teste na moto (custa uma ida a pé cara demais
    /// pra arriscar perder o log todo por isso). Overwrite do mesmo arquivo, não acumula.
    private let autosaveEvery = 15
    private var entriesSinceAutosave = 0

    private func append(_ entry: Entry) {
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        entriesSinceAutosave += 1
        if entriesSinceAutosave >= autosaveEvery {
            entriesSinceAutosave = 0
            writeAutosave()
        }
    }

    /// Sobrescreve sempre o mesmo arquivo (`motobridge_autosave.txt`), diferente de
    /// `writeToDocuments()` que cria um novo arquivo timestamped por chamada explícita do
    /// usuário. Silencioso de propósito — não deve interromper o teste se falhar.
    private func writeAutosave() {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("motobridge_autosave.txt")
        try? exportText.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func name(for command: UInt8) -> String {
        switch command {
        case ECPCommand.syncTime: return "syncTime"
        case ECPCommand.weather: return "weather"
        case ECPCommand.location: return "location"
        case ECPCommand.theme: return "theme"
        case ECPCommand.guide: return "guide"
        case ECPCommand.altitude: return "altitude"
        case ECPCommand.compass: return "compass"
        case ECPCommand.navigate: return "navigate"
        case ECPCommand.phoneRing: return "phoneRing"
        case ECPCommand.phoneEnd: return "phoneEnd"
        case ECPCommand.appMessage: return "appMessage"
        case ECPCommand.keyboard: return "keyboard"
        case ECPCommand.ecBtpClientInfo: return "ecBtpClientInfo"
        case ECPCommand.vanHandshake: return "vanHandshake"
        case ECPCommand.vanRealtime: return "vanRealtime"
        case ECPCommand.vanNonRealtime: return "vanNonRealtime"
        case ECPCommand.connHandshake: return "connHandshake"
        case ECPCommand.connAck: return "connAck"
        case ECPCommand.wifiBridgeInfo: return "wifiBridgeInfo"
        case ECPCommand.networkInterfaceReport: return "networkInterfaceReport"
        case ECPCommand.deviceAuthAnnounce: return "deviceAuthAnnounce (não documentado — ver ESTADO_DO_PROJETO.md)"
        case ECPCommand.networkExtendedClientInfo: return "networkExtendedClientInfo"
        case ECPCommand.genericMessage: return "genericMessage"
        case ECPCommand.weatherUpdate: return "weatherUpdate"
        case ECPCommand.gpsPosition: return "gpsPosition"
        case ECPCommand.licenseVerifyResult: return "licenseVerifyResult"
        case ECPCommand.appMessageExtended: return "appMessageExtended"
        case ECPCommand.rawPassthrough: return "rawPassthrough"
        default: return "desconhecido"
        }
    }
}

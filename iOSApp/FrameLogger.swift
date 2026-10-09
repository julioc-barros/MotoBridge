import Foundation
import Combine
import UIKit
import MotoBridgeProtocol

/// Logger de diagnóstico: guarda um histórico dos frames ECP trocados com o painel
/// (TX = celular→painel, RX = painel→celular já reassemblado, RX-raw = notificação BLE
/// crua antes de reassemblar) com timestamp, pra exportar/compartilhar direto do iPhone
/// sem precisar de Mac/Xcode conectado.
///
/// Pensado pra uma única sessão de teste na moto: liga o app, conecta, deixa rolar
/// a navegação, e no fim exporta esse log (aba Debug → ⋯ → Exportar) — é o
/// que dá pra usar depois, com calma, pra calibrar o `NavigationManager`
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

    /// Limite de entradas EM MEMÓRIA (lista da aba Debug) — entrada 31: isso agora é SÓ
    /// da UI. O ARQUIVO da sessão é contínuo, sem cap: os 9 logs de campo de 12–15/09
    /// vieram truncados em 4098/4100 linhas porque o export era gerado da memória — as
    /// primeiras horas de sessões longas simplesmente sumiam.
    private let maxEntries = 4000

    @Published public private(set) var entries: [Entry] = []

    private let startedAt = Date()
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    // Log contínuo em arquivo (entrada 31): um arquivo por sessão de app, criado no
    // init, com append incremental via FileHandle — sem regravar o arquivo inteiro a
    // cada autosave (o overwrite antigo era O(n) e limitado ao que sobrava na memória).
    /// Arquivo da sessão atual em Documents (visível no app Arquivos) — completo desde
    /// a 1ª linha, é o que o botão Exportar compartilha.
    public private(set) var sessionFileURL: URL?
    private var fileHandle: FileHandle?
    /// Linhas formatadas ainda não gravadas — flush a cada `flushEvery` entradas
    /// (mesma cadência do autosave antigo; ~1 write pequeno a cada poucos segundos).
    private var pendingLines: [String] = []
    private let flushEvery = 15

    private init() {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let stamp = ISO8601DateFormatter().string(from: startedAt).replacingOccurrences(of: ":", with: "-")
        let url = dir.appendingPathComponent("motobridge_log_\(stamp).txt")
        // Entrada 34: build + versão + iOS no cabeçalho — no log de 29/09 não dava pra
        // saber se o celular rodava a 0.33 (modo "Rede da moto") ou um build anterior.
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        let device = UIDevice.current
        let header = "MotoBridge — log de frames ECP (contínuo, sem cap)\nSessão iniciada: \(startedAt)\nBuild: \(AppBuildInfo.label) (versão \(version)) · \(device.model) iOS \(device.systemVersion)\n\(ProvisioningInfo.summary())\n\n"
        if FileManager.default.createFile(atPath: url.path, contents: header.data(using: .utf8)),
           let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            fileHandle = handle
            sessionFileURL = url
        }
    }

    /// Loga um frame ECP já reassemblado/parseado (TX que acabamos de montar, ou RX que
    /// o `ECPFrameAssembler` acabou de fechar).
    public func log(direction: Direction, command: UInt8, payload: [UInt8]) {
        append(Entry(
            timestamp: Date(),
            direction: direction,
            command: command,
            commandName: Self.name(for: command),
            hex: Self.maskedPayload(payload).map { String(format: "%02X", $0) }.joined(separator: " ")
        ))
    }

    /// Entrada 35: o log é exportado/compartilhado — payload JSON com `"pwd":"…"` (cmd 82 com a
    /// senha do Hotspot, cmd 80 com a do AP do painel) sai com a senha trocada por `***`.
    static func maskedPayload(_ payload: [UInt8]) -> [UInt8] {
        guard let text = String(data: Data(payload), encoding: .utf8), text.contains("\"pwd\"") else { return payload }
        let masked = text.replacingOccurrences(of: "\"pwd\"\\s*:\\s*\"[^\"]*\"", with: "\"pwd\":\"***\"", options: .regularExpression)
        return Array(masked.utf8)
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

    /// Limpa só a LISTA da UI — o arquivo contínuo da sessão fica intacto (entrada 31).
    public func clear() {
        entries.removeAll()
    }

    /// Uma linha do log exportado. Corrigido em 2026-09-08: antes caía sempre em "raw"
    /// quando `command` era nil, escondendo o `commandName` real (ex.: "mirror-bridge").
    private func formatLine(_ entry: Entry) -> String {
        let cmdPart = entry.command.map { String(format: "cmd=%d(0x%02X) %@", $0, $0, entry.commandName) } ?? entry.commandName
        return "[\(formatter.string(from: entry.timestamp))] \(entry.direction.rawValue) \(cmdPart): \(entry.hex)"
    }

    /// Garante que o arquivo da sessão está completo em disco e devolve a URL dele —
    /// entrada 31: o export compartilha o ARQUIVO CONTÍNUO (sem cap), não mais um
    /// snapshot da memória (que truncava sessões longas em ~4000 linhas).
    public func writeToDocuments() -> URL? {
        flushPendingLines()
        return sessionFileURL
    }

    private func append(_ entry: Entry) {
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        pendingLines.append(formatLine(entry))
        if pendingLines.count >= flushEvery {
            flushPendingLines()
        }
    }

    /// Append incremental das linhas pendentes no arquivo da sessão. Silencioso de
    /// propósito — não deve interromper o teste se o disco falhar.
    private func flushPendingLines() {
        guard let fileHandle, !pendingLines.isEmpty else { return }
        let chunk = pendingLines.joined(separator: "\n") + "\n"
        pendingLines.removeAll()
        if let data = chunk.data(using: .utf8) {
            try? fileHandle.write(contentsOf: data)
        }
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

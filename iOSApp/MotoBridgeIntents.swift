import AppIntents
import Foundation

/// Entrada 37 — atalhos da Siri / app Atalhos (iOS 16+). Sem entitlement novo. Aparecem
/// sozinhos no app Atalhos (e dá pra ligar ao botão de ação/Voltar ao Toque); a frase falada
/// depende do idioma da Siri — se ela não reconhecer, rode pelo nome no app Atalhos.

struct ReconnectPanelIntent: AppIntent {
    static var title: LocalizedStringResource = "Reconectar ao painel"
    static var description = IntentDescription("Reinicia a conexão do MotoBridge com o painel da moto.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let ble = BLEManager.shared else {
            return .result(dialog: "O MotoBridge ainda não está pronto. Abra o aplicativo.")
        }
        FrameLogger.shared.logEvent("Siri/Atalhos: Reconectar ao painel")
        ble.userRequestedFullRestart()
        return .result(dialog: "Reiniciando a conexão com o painel.")
    }
}

struct SpeakStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "Status da conexão"
    static var description = IntentDescription("Diz como está a conexão e a navegação do MotoBridge.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = StatusSummary.spoken()
        FrameLogger.shared.logEvent("Siri/Atalhos: Status da conexão — \(text)")
        return .result(dialog: IntentDialog(stringLiteral: text))
    }
}

struct StopNavigationIntent: AppIntent {
    static var title: LocalizedStringResource = "Parar navegação"
    static var description = IntentDescription("Encerra a navegação atual do MotoBridge.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let navigation = NavigationManager.shared, navigation.state == .navigating else {
            return .result(dialog: "Não há navegação ativa.")
        }
        FrameLogger.shared.logEvent("Siri/Atalhos: Parar navegação")
        navigation.stopNavigation()
        return .result(dialog: "Navegação encerrada.")
    }
}

struct MotoBridgeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SpeakStatusIntent(),
            phrases: ["Status do \(.applicationName)", "Como está o \(.applicationName)"],
            shortTitle: "Status da conexão",
            systemImageName: "antenna.radiowaves.left.and.right"
        )
        AppShortcut(
            intent: ReconnectPanelIntent(),
            phrases: ["Reconectar painel no \(.applicationName)", "Reiniciar conexão do \(.applicationName)"],
            shortTitle: "Reconectar ao painel",
            systemImageName: "arrow.clockwise.circle"
        )
        AppShortcut(
            intent: StopNavigationIntent(),
            phrases: ["Parar navegação no \(.applicationName)"],
            shortTitle: "Parar navegação",
            systemImageName: "stop.circle"
        )
    }
}

/// Texto curto do estado atual (Siri, botão "Falar status" da aba Ajustes).
@MainActor
enum StatusSummary {
    static func spoken() -> String {
        var parts: [String] = []
        let health = SessionHealth.shared
        if let since = health.mirrorUpSince {
            parts.append("Espelhamento ativo há \(duration(Date().timeIntervalSince(since)))")
        } else if health.apDeaf {
            parts.append("O Wi-Fi do painel travou")
        } else {
            parts.append("Espelhamento desligado")
        }
        if health.drops > 0 { parts.append("\(health.drops) \(health.drops == 1 ? "queda" : "quedas") nesta sessão") }
        if let navigation = NavigationManager.shared, navigation.state == .navigating {
            let dest = navigation.destinationName.map { " para \($0)" } ?? ""
            parts.append("Navegando\(dest)")
            if let info = navigation.lastSentInfo {
                parts.append("faltam \(distance(Double(info.remainDis)))")
            }
        }
        return parts.joined(separator: ". ") + "."
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes < 1 { return "menos de um minuto" }
        if minutes < 60 { return "\(minutes) \(minutes == 1 ? "minuto" : "minutos")" }
        let h = minutes / 60, m = minutes % 60
        return "\(h) \(h == 1 ? "hora" : "horas")" + (m > 0 ? " e \(m) minutos" : "")
    }

    static func distance(_ meters: Double) -> String {
        if meters < 1000 { return "\(Int((meters / 10).rounded()) * 10) metros" }
        return String(format: "%.1f quilômetros", meters / 1000).replacingOccurrences(of: ".", with: ",")
    }
}

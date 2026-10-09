import Foundation

/// Entrada 37 — resumo da saúde da sessão pra aba Ajustes: há quanto tempo o espelhamento
/// está de pé, quantas quedas houve, o motivo da última e o caminho de rede que funcionou.
/// Serve pra ler a situação na rua sem exportar o log.
@MainActor
public final class SessionHealth: ObservableObject {
    public static let shared = SessionHealth()

    public struct Event: Identifiable {
        public let id = UUID()
        public let at: Date
        public let text: String
    }

    @Published public private(set) var mirrorUpSince: Date?
    @Published public private(set) var drops = 0
    @Published public private(set) var recoveries = 0
    @Published public private(set) var lastDropReason: String?
    @Published public private(set) var lastDropAt: Date?
    @Published public private(set) var lastRoute: String?
    @Published public private(set) var lastPanelIP: String?
    @Published public private(set) var apDeaf = false
    @Published public private(set) var events: [Event] = []

    private init() {}

    public func mirrorUp(route: String, panelIP: String) {
        if lastDropAt != nil, mirrorUpSince == nil { recoveries += 1 }
        if mirrorUpSince == nil { mirrorUpSince = Date() }
        lastRoute = route
        lastPanelIP = panelIP
        apDeaf = false
        add("Espelhamento de pé em \(panelIP) (caminho: \(route))")
    }

    public func mirrorDown(reason: String) {
        // Vários gatilhos (watchdog, janela de graça, escalada) reportam a MESMA queda.
        if mirrorUpSince != nil {
            drops += 1
            lastDropAt = Date()
            lastDropReason = reason
        } else if lastDropAt == nil {
            lastDropAt = Date()
            lastDropReason = reason
        }
        mirrorUpSince = nil
        add("Espelhamento caiu: \(reason)")
    }

    public func panelDeaf() {
        apDeaf = true
        add("Wi-Fi do painel não responde (iPhone com IP, painel mudo)")
    }

    public func note(_ text: String) { add(text) }

    private func add(_ text: String) {
        events.insert(Event(at: Date(), text: text), at: 0)
        if events.count > 40 { events.removeLast(events.count - 40) }
    }
}

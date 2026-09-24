import Foundation
import Network

/// Diagnóstico de rede WiFi sem precisar de nenhuma entitlement especial — adicionado em
/// 2026-09-08 a pedido do usuário, antes do próximo teste de campo, pra responder uma
/// pergunta que os logs anteriores não conseguem responder sozinhos: "o celular REALMENTE
/// entrou no AP630_BDB5 (seja pela `NEHotspotConfigurationManager`, seja manualmente pelo
/// usuário em Ajustes), ou só acha que entrou?".
///
/// `NEHotspotConfigurationManager.apply()` reporta sucesso/falha da CHAMADA em si, não
/// necessariamente do estado real da interface WiFi depois. E ler o SSID atual (pra
/// confirmar que é AP630_BDB5 mesmo) exigiria a entitlement `com.apple.developer.
/// networking.wifi-info` — a mesma que é suspeita de estar faltando no provisionamento
/// via sideload (ver MotoBridge.entitlements). Mas o ENDEREÇO IP atribuído à interface
/// `en0` (WiFi) NÃO exige entitlement nenhuma: é só `getifaddrs()`, POSIX puro. Se o IP
/// mudar pra uma faixa nova bem na hora do join manual/automático, é evidência forte (ainda
/// que indireta) de que a conexão WiFi realmente aconteceu — mesmo sem poder confirmar o
/// SSID diretamente.
///
/// Também loga toda mudança de `NWPathMonitor` (WiFi disponível/indisponível, caro,
/// restrito por baixo consumo de dados) — outra fonte de log que não existia antes e pode
/// explicar silêncios estranhos (ex.: iOS decidindo não usar a rede por "Modo de Dados
/// Baixo").
@MainActor
public final class NetworkDiagnostics {
    public static let shared = NetworkDiagnostics()

    private var monitor: NWPathMonitor?
    private var lastIPv4: String?
    private var pollTimer: Timer?
    private var started = false

    private init() {}

    /// Chamar uma única vez (feito em `BLEManager.init`). Idempotente.
    public func start() {
        guard !started else { return }
        started = true

        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let status: String
                switch path.status {
                case .satisfied: status = "satisfied"
                case .unsatisfied: status = "unsatisfied"
                case .requiresConnection: status = "requiresConnection"
                @unknown default: status = "desconhecido"
                }
                FrameLogger.shared.logEvent("NWPathMonitor (WiFi): \(status) caro=\(path.isExpensive) modoDadosBaixo=\(path.isConstrained)")
                self.checkIPv4(reason: "path update")
            }
        }
        monitor.start(queue: .main)

        // Poll extra a cada 2s: NWPathMonitor às vezes não dispara pra troca de SSID
        // dentro do MESMO tipo de interface (WiFi -> WiFi de outro AP) — só pra
        // conectar/desconectar. O polling cobre esse caso (ex.: sair da rede de casa e
        // entrar no AP630_BDB5, ambas WiFi).
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIPv4(reason: "poll") }
        }

        checkIPv4(reason: "start")
    }

    private func checkIPv4(reason: String) {
        let current = Self.currentWiFiIPv4()
        guard current != lastIPv4 else { return }
        let old = lastIPv4 ?? "(nenhum)"
        lastIPv4 = current
        FrameLogger.shared.logEvent("IP WiFi (en0) mudou [\(reason)]: \(old) -> \(current ?? "(nenhum)")")
    }

    /// Lê o IPv4 da interface `en0` (WiFi no iPhone) via `getifaddrs()` — não exige
    /// nenhuma entitlement, diferente de ler o SSID. Público desde a entrada 32: o
    /// `BLEManager` usa isso no modo "rede da moto" pra descobrir o IP do celular no
    /// AP do painel e anunciá-lo no cmd 82 (campo `"ip"` — é assim que o app oficial
    /// diz ao painel onde está o servidor TCP do celular).
    public static func currentWiFiIPv4() -> String? {
        var address: String?
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else { return nil }
        defer { freeifaddrs(ifaddrPtr) }

        var pointer: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let interface = current.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            guard addrFamily == UInt8(AF_INET) else { continue }
            guard let name = String(validatingUTF8: interface.ifa_name), name == "en0" else { continue }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(
                interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                &hostname, socklen_t(hostname.count), nil, socklen_t(0), NI_NUMERICHOST
            )
            address = String(cString: hostname)
        }
        return address
    }
}

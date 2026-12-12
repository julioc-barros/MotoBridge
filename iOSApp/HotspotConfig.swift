import Foundation

/// Modo da ponte WiFi do mirror — entrada 32.
///
/// `motoNet` (padrão): o CELULAR entra na rede do PAINEL (AP próprio tipo
/// `AP630_EEFF`/`88888888`, anunciado no cmd 80 status==1 via `carNetDeviceInfo`).
/// É o fluxo "connectByAp" do app oficial (`WifiNetworkOwner.tryConnectToServer` →
/// IP do painel, porta 10930). Vantagem decisiva: a rede do painel não depende de
/// internet — diferente do Hotspot Pessoal, que o iOS derruba sozinho sem rede
/// celular (NWError 49 nos logs de campo de 12–15/09, entrada 57 da análise).
///
/// `hotspot`: fluxo antigo (entradas 28–31) — o painel entra no Hotspot Pessoal do
/// iPhone. Mantido como alternativa pra teste A/B em campo.
public enum WifiBridgeMode: String, CaseIterable, Identifiable {
    case motoNet = "motoNet"
    case hotspot = "hotspot"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .motoNet: return "Rede da moto"
        case .hotspot: return "Hotspot Pessoal"
        }
    }
}

/// Configuração da ponte WiFi do mirror, persistida em UserDefaults.
///
/// Além das credenciais do Hotspot Pessoal (modo `hotspot`, digitadas uma vez pelo
/// usuário — iOS não tem API pública pra hospedar hotspot programaticamente, ver
/// ESTADO_DO_PROJETO.md seção 7), agora guarda também o modo da ponte e as últimas
/// credenciais do AP do painel vistas no cmd 80 (pro usuário conectar manualmente em
/// Ajustes → Wi-Fi quando o NEHotspotConfiguration falhar com code 8, como acontece
/// no sideload com Apple ID grátis).
@MainActor
public final class HotspotConfig: ObservableObject {
    private enum Keys {
        static let ssid = "motobridge.hotspot.ssid"
        static let password = "motobridge.hotspot.password"
        static let bridgeMode = "motobridge.bridge.mode"
        static let panelSSID = "motobridge.panel.ssid"
        static let panelPassword = "motobridge.panel.password"
        static let panelSubnetPrefix = "motobridge.panel.subnetPrefix"
    }

    @Published public var ssid: String {
        didSet { UserDefaults.standard.set(ssid, forKey: Keys.ssid) }
    }

    @Published public var password: String {
        didSet { UserDefaults.standard.set(password, forKey: Keys.password) }
    }

    /// Modo da ponte WiFi — padrão `motoNet` (entrada 32: estabilidade é prioridade,
    /// e a rede do painel não morre sem internet como o Hotspot Pessoal).
    @Published public var bridgeMode: WifiBridgeMode {
        didSet { UserDefaults.standard.set(bridgeMode.rawValue, forKey: Keys.bridgeMode) }
    }

    /// Último SSID do AP do painel visto no cmd 80 status==1 (`carNetDeviceInfo`) —
    /// persistido pra UI mostrar a dica de conexão manual mesmo antes do próximo
    /// handshake (ex.: `AP630_EEFF`).
    @Published public private(set) var panelSSID: String {
        didSet { UserDefaults.standard.set(panelSSID, forKey: Keys.panelSSID) }
    }

    /// Última senha do AP do painel (ex.: `88888888`). Ver `panelSSID`.
    @Published public private(set) var panelPassword: String {
        didSet { UserDefaults.standard.set(panelPassword, forKey: Keys.panelPassword) }
    }

    /// Entrada 34: faixa da rede do painel (ex.: "192.168.13.") aprendida no primeiro
    /// identity-check aceito pela rede da moto — é como o app reconhece, nas próximas
    /// sessões, que o iPhone já está na rede do painel (SSID não é legível sem a
    /// entitlement de Wi-Fi info). `nil` = ainda não aprendida (usa o padrão do BLEManager).
    @Published public private(set) var panelSubnetPrefix: String? {
        didSet { UserDefaults.standard.set(panelSubnetPrefix, forKey: Keys.panelSubnetPrefix) }
    }

    public var isConfigured: Bool {
        !ssid.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Já vimos o AP do painel em algum handshake (nesta ou em sessão anterior)?
    public var hasPanelNetwork: Bool {
        !panelSSID.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Chamado pelo `BLEManager` quando o cmd 80 status==1 traz `carNetDeviceInfo`.
    public func rememberPanelNetwork(ssid: String, password: String) {
        if panelSSID != ssid { panelSSID = ssid }
        if panelPassword != password { panelPassword = password }
    }

    /// Entrada 34: "192.168.13.1" → guarda "192.168.13.".
    public func rememberPanelSubnet(fromPanelIP ip: String) {
        let octets = ip.split(separator: ".")
        guard octets.count == 4 else { return }
        let prefix = octets.prefix(3).joined(separator: ".") + "."
        if panelSubnetPrefix != prefix { panelSubnetPrefix = prefix }
    }

    public init() {
        self.ssid = UserDefaults.standard.string(forKey: Keys.ssid) ?? ""
        self.password = UserDefaults.standard.string(forKey: Keys.password) ?? ""
        self.bridgeMode = UserDefaults.standard.string(forKey: Keys.bridgeMode)
            .flatMap(WifiBridgeMode.init(rawValue:)) ?? .motoNet
        self.panelSSID = UserDefaults.standard.string(forKey: Keys.panelSSID) ?? ""
        self.panelPassword = UserDefaults.standard.string(forKey: Keys.panelPassword) ?? ""
        self.panelSubnetPrefix = UserDefaults.standard.string(forKey: Keys.panelSubnetPrefix)
    }
}

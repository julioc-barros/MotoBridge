import Foundation

/// Credenciais do Hotspot Pessoal do iPhone, digitadas uma vez pelo usuário.
///
/// iOS não tem API pública pra um app de terceiro criar/hospedar um hotspot
/// programaticamente (diferente do `WifiManager.startLocalOnlyHotspot()` do Android —
/// ver ESTADO_DO_PROJETO.md, seção 7). Por isso o fluxo real é: o usuário liga o
/// Hotspot Pessoal manualmente em Ajustes (SSID/senha fixos), e digita esses mesmos
/// valores aqui uma única vez — persistidos em UserDefaults — pra mandarmos pro painel
/// via cmd 82 (`ECPWifiBridge.buildAPInfo`) sem precisar gerar/ler credenciais.
@MainActor
public final class HotspotConfig: ObservableObject {
    private enum Keys {
        static let ssid = "motobridge.hotspot.ssid"
        static let password = "motobridge.hotspot.password"
    }

    @Published public var ssid: String {
        didSet { UserDefaults.standard.set(ssid, forKey: Keys.ssid) }
    }

    @Published public var password: String {
        didSet { UserDefaults.standard.set(password, forKey: Keys.password) }
    }

    public var isConfigured: Bool {
        !ssid.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.trimmingCharacters(in: .whitespaces).isEmpty
    }

    public init() {
        self.ssid = UserDefaults.standard.string(forKey: Keys.ssid) ?? ""
        self.password = UserDefaults.standard.string(forKey: Keys.password) ?? ""
    }
}

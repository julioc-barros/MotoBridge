import Foundation

/// Entrada 34 — diagnóstico do perfil de assinatura que o Sideloadly embutiu no app.
///
/// Todas as tentativas de entrar na rede da moto por `NEHotspotConfiguration` em setembro
/// falharam com code 8 ("internal error"), o sintoma clássico de app SEM a entitlement
/// `com.apple.developer.networking.HotspotConfiguration` na assinatura — e o IPA do CI
/// saía sem assinatura nenhuma, então o Sideloadly não tinha como saber dessa entitlement.
/// A partir da 0.34 o CI embute as entitlements (assinatura ad-hoc); esta linha no
/// cabeçalho do log mostra se elas chegaram ao perfil instalado no iPhone, sem Mac:
/// SIM → o aviso "Deseja conectar?" deve aparecer; NÃO → caminho manual (Ajustes → Wi-Fi).
enum ProvisioningInfo {
    static let hotspotKey = "com.apple.developer.networking.HotspotConfiguration"
    static let wifiInfoKey = "com.apple.developer.networking.wifi-info"

    /// O `embedded.mobileprovision` é um envelope CMS com um plist XML em texto claro no
    /// meio — dá pra ler sem nenhuma API de segurança.
    static func summary() -> String {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else {
            return "Perfil: sem embedded.mobileprovision (build não assinado ou de simulador)"
        }
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else {
            return "Perfil: embedded.mobileprovision ilegível"
        }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] else {
            return "Perfil: plist do embedded.mobileprovision inválido"
        }
        let entitlements = plist["Entitlements"] as? [String: Any] ?? [:]
        let hotspot = entitlements[hotspotKey] != nil ? "SIM" : "NÃO"
        let wifiInfo = entitlements[wifiInfoKey] != nil ? "SIM" : "NÃO"
        var expiry = "?"
        if let date = plist["ExpirationDate"] as? Date {
            let formatter = DateFormatter()
            formatter.dateFormat = "dd/MM/yyyy HH:mm"
            expiry = formatter.string(from: date)
        }
        return "Perfil: HotspotConfiguration=\(hotspot) wifi-info=\(wifiInfo) · expira \(expiry)"
    }
}

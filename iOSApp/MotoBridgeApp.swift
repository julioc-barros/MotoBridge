import SwiftUI
import UIKit

/// Existe por UM motivo: travar o app INTEIRO em retrato. Entrada 23: a máscara dinâmica
/// (retrato ↔ paisagem pro modo painel) foi removida — a rotação forçada via
/// `requestGeometryUpdate` falhou em campo nos testes 21 e 22 (o container do
/// fullScreenCover avalia o pedido contra o conjunto antigo e recusa SEMPRE, mesmo com a
/// ordem corrigida + retry). O modo painel agora renderiza PRÉ-DISTORCIDO em retrato (ver
/// PanelView.swift) — o app nunca precisa girar, e retrato fixo é justamente a premissa
/// da pré-distorção (garante que o buffer capturado é sempre o retrato esperado).
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        .portrait
    }
}

@main
@MainActor
struct MotoBridgeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// Identificador estável do celular (COMMAND_EC_BTP_CLIENT_INFO). Gerado uma vez e
    /// persistido em UserDefaults — se recriado a cada sessão, o painel pode tratar como
    /// um cliente novo a cada conexão.
    @StateObject private var ble: BLEManager
    @StateObject private var navigation: NavigationManager
    @StateObject private var hotspotConfig: HotspotConfig

    init() {
        let phoneID = MotoBridgeApp.loadOrCreatePhoneID()
        let bleManager = BLEManager(phoneID: phoneID)
        let hotspot = HotspotConfig()
        bleManager.hotspotConfig = hotspot
        let navManager = NavigationManager(bleManager: bleManager)
        _ble = StateObject(wrappedValue: bleManager)
        _navigation = StateObject(wrappedValue: navManager)
        _hotspotConfig = StateObject(wrappedValue: hotspot)
        // Injeta o NavigationManager no fallback de mapa sintético (celular bloqueado) —
        // ver MapFrameSource.swift. Precisa da instância já criada acima.
        MapFrameSource.shared.configure(navigation: navManager)
        // Entrada 39: visual único (tema escuro + barras) e bateria monitorada desde o início.
        Theme.applyAppearance()
        _ = DeviceStatus.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
                .environmentObject(ble)
                .environmentObject(navigation)
                .environmentObject(hotspotConfig)
                .environmentObject(ble.mirrorBridge)
        }
    }

    private static func loadOrCreatePhoneID() -> String {
        let key = "motobridge.phoneID"
        if let existing = UserDefaults.standard.string(forKey: key) {
            return existing
        }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }
}

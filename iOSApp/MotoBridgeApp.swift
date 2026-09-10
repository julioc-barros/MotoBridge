import SwiftUI

@main
struct MotoBridgeApp: App {
    /// Identificador estável do celular (COMMAND_EC_BTP_CLIENT_INFO). Gerado uma vez e
    /// persistido em UserDefaults — se recriado a cada sessão, o painel pode tratar como
    /// um cliente novo a cada conexão.
    @StateObject private var ble: BLEManager
    @StateObject private var navigation: NavigationManager
    @StateObject private var telemetry: TelemetryStore
    @StateObject private var hotspotConfig: HotspotConfig

    init() {
        let phoneID = MotoBridgeApp.loadOrCreatePhoneID()
        let bleManager = BLEManager(phoneID: phoneID)
        let hotspot = HotspotConfig()
        bleManager.hotspotConfig = hotspot
        let navManager = NavigationManager(bleManager: bleManager)
        _ble = StateObject(wrappedValue: bleManager)
        _navigation = StateObject(wrappedValue: navManager)
        _telemetry = StateObject(wrappedValue: TelemetryStore(bleManager: bleManager))
        _hotspotConfig = StateObject(wrappedValue: hotspot)
        // Injeta o NavigationManager no fallback de mapa sintético (celular bloqueado) —
        // ver MapFrameSource.swift. Precisa da instância já criada acima.
        MapFrameSource.shared.configure(navigation: navManager)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(ble)
                .environmentObject(navigation)
                .environmentObject(telemetry)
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

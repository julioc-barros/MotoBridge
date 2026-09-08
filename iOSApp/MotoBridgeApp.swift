import SwiftUI

@main
struct MotoBridgeApp: App {
    /// Identificador estável do celular (COMMAND_EC_BTP_CLIENT_INFO). Gerado uma vez e
    /// persistido em UserDefaults — se recriado a cada sessão, o painel pode tratar como
    /// um cliente novo a cada conexão.
    @StateObject private var ble: BLEManager
    @StateObject private var navigation: NavigationManager
    @StateObject private var telemetry: TelemetryStore

    init() {
        let phoneID = MotoBridgeApp.loadOrCreatePhoneID()
        let bleManager = BLEManager(phoneID: phoneID)
        _ble = StateObject(wrappedValue: bleManager)
        _navigation = StateObject(wrappedValue: NavigationManager(bleManager: bleManager))
        _telemetry = StateObject(wrappedValue: TelemetryStore(bleManager: bleManager))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(ble)
                .environmentObject(navigation)
                .environmentObject(telemetry)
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

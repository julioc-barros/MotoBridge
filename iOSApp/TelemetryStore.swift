import Foundation
import Combine
import MotoBridgeProtocol

/// Escuta os frames C2P vindos do `BLEManager` e separa os de telemetria
/// (COMMAND_VAN_REALTIME = 50) num dicionário fácil de consumir pela UI.
///
/// AVISO: o layout exato do payload de telemetria não foi validado contra tráfego real
/// (ver `ECPTelemetry.swift`). Os valores aqui usam o parser "ingênuo" 1-byte-por-campo,
/// que serve pra INSPECIONAR os bytes crus durante uma calibração — não são garantidos
/// como valores corretos (km/h, RPM etc.) até confirmarmos com uma captura real do
/// painel mostrando telemetria. A UI deve deixar isso visualmente claro (ver ContentView).
@MainActor
public final class TelemetryStore: ObservableObject {

    @Published public private(set) var rawFields: [UInt8: UInt8] = [:]
    @Published public private(set) var lastUpdate: Date?
    @Published public private(set) var frameCount: Int = 0

    private var cancellable: AnyCancellable?

    public init(bleManager: BLEManager) {
        cancellable = bleManager.incomingFrames.sink { [weak self] frame in
            // Entrada 30: aceita também cmd 51 (VAN_NON_REALTIME) e 52 (VAN_CUSTOMIZE) —
            // se o experimento do cmd 49 destravar o push, qualquer um dos três pode ser
            // o primeiro a chegar, e todos aparecem na aba pra inspeção.
            guard frame.command == ECPCommand.vanRealtime
                || frame.command == ECPCommand.vanNonRealtime
                || frame.command == ECPCommand.vanCustomize else { return }
            self?.ingest(frame.payload)
        }
    }

    private func ingest(_ payload: [UInt8]) {
        let samples = ECPTelemetry.parseNaive1ByteFields(payload)
        for sample in samples {
            rawFields[sample.fieldID] = sample.rawValue.first
        }
        lastUpdate = Date()
        frameCount += 1
    }

    /// Nome amigável pro id de campo, quando reconhecido (ver `ECPTelemetryField`).
    public func label(for fieldID: UInt8) -> String {
        guard let field = ECPTelemetryField(rawValue: fieldID) else {
            return "campo #\(fieldID)"
        }
        return String(describing: field)
    }
}

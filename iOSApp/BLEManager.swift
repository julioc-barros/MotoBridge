import Foundation
import CoreBluetooth
import Combine
import MotoBridgeProtocol

/// Gerencia a conexão BLE com o painel da Urban 150, usando o serviço/característica
/// reais confirmados na captura (RELATORIO_PROTOCOLO.md, seção 7.1):
///
///   Serviço:        0000b360-d6d8-c7ec-bdf0-eab1bfc6bcbc
///   Característica: 0000b362-d6d8-c7ec-bdf0-eab1bfc6bcbc  (write + writeWithoutResponse + notify)
///
/// Nota: esse é o UUID confirmado no Redmi Note 7 usado pra captura. Se um dia o painel
/// se revelar de um chip diferente (esse tipo de painel BLE suporta várias variantes de chip — ver
/// BleUUIDs_jj_a.swift), dá pra escanear todos os serviços do periférico e cair no
/// primeiro que bater com qualquer uma das variantes listadas ali.
@MainActor
public final class BLEManager: NSObject, ObservableObject {

    public enum ConnectionState: Equatable {
        case idle
        case scanning
        case connecting
        case discoveringServices
        case handshaking
        case connected
        case disconnected(reason: String?)
    }

    // UUIDs confirmados na captura real
    static let serviceUUID = CBUUID(string: "0000b360-d6d8-c7ec-bdf0-eab1bfc6bcbc")
    static let characteristicUUID = CBUUID(string: "0000b362-d6d8-c7ec-bdf0-eab1bfc6bcbc")

    @Published public private(set) var state: ConnectionState = .idle
    @Published public private(set) var handshakeStatus: Int? = nil

    /// Frames C2P (moto -> celular) já reassemblados e prontos pra quem quiser consumir
    /// (ex.: a camada de telemetria). Publicado via Combine pra não travar o BLE thread.
    public let incomingFrames = PassthroughSubject<ECPFrame.Parsed, Never>()

    private var centralManager: CBCentralManager!
    private var panelPeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private let assembler = ECPFrameAssembler()
    private var handshakeTimer: Timer?

    /// Identificador estável do celular, mandado no COMMAND_EC_BTP_CLIENT_INFO (48).
    /// Gerar uma vez e persistir (ex.: UserDefaults) em vez de recriar a cada sessão.
    public var phoneID: String

    public init(phoneID: String) {
        self.phoneID = phoneID
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }

    public func startScan() {
        guard centralManager.state == .poweredOn else { return }
        state = .scanning
        centralManager.scanForPeripherals(withServices: [Self.serviceUUID], options: nil)
    }

    public func disconnect() {
        handshakeTimer?.invalidate()
        handshakeTimer = nil
        if let peripheral = panelPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
    }

    /// Manda um frame ECP já pronto (ver `ECPFrame.build` / helpers em `ECPNavigation`,
    /// `ECPHandshake` etc.) pra característica de escrita.
    public func send(_ frame: [UInt8]) {
        guard let peripheral = panelPeripheral, let characteristic = writeCharacteristic else { return }
        if let parsed = try? ECPFrame.parse(frame) {
            FrameLogger.shared.log(direction: .tx, command: parsed.command, payload: parsed.payload)
        }
        let data = Data(frame)
        // writeWithoutResponse é o mesmo tipo usado pelo app oficial na captura (ATT
        // opcode 0x52 "Write Command") — mais rápido, sem confirmação por pacote.
        peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
    }

    private func startHandshakeLoop() {
        // Réplica do comportamento observado na captura: um ping (cmd 80) a cada ~poucos
        // segundos até receber status=2; continuar mandando como keepalive depois disso.
        handshakeTimer?.invalidate()
        handshakeTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                if let ping = try? ECPHandshake.buildHandshakePing() {
                    self.send(ping)
                }
            }
        }
        handshakeTimer?.fire()
    }
}

extension BLEManager: CBCentralManagerDelegate {
    public nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if central.state == .poweredOn {
                // pronto pra escanear quando a UI chamar startScan()
            } else {
                state = .disconnected(reason: "Bluetooth indisponível (\(central.state.rawValue))")
            }
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                            advertisementData: [String: Any], rssi RSSI: NSNumber) {
        Task { @MainActor in
            centralManager.stopScan()
            panelPeripheral = peripheral
            peripheral.delegate = self
            state = .connecting
            centralManager.connect(peripheral, options: nil)
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            state = .discoveringServices
            peripheral.discoverServices([Self.serviceUUID])
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            handshakeTimer?.invalidate()
            handshakeTimer = nil
            writeCharacteristic = nil
            state = .disconnected(reason: error?.localizedDescription)
        }
    }
}

extension BLEManager: CBPeripheralDelegate {
    public nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for service in services where service.uuid == Self.serviceUUID {
            peripheral.discoverCharacteristics([Self.characteristicUUID], for: service)
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let characteristics = service.characteristics else { return }
        for characteristic in characteristics where characteristic.uuid == Self.characteristicUUID {
            Task { @MainActor in
                writeCharacteristic = characteristic
            }
            peripheral.setNotifyValue(true, for: characteristic)
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.isNotifying else { return }
        Task { @MainActor in
            state = .handshaking
            // primeiro frame da sessão real: identificação do cliente
            if let info = try? ECPHandshake.buildClientInfo(phoneID: phoneID) {
                send(info)
            }
            startHandshakeLoop()
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.characteristicUUID, let data = characteristic.value else { return }
        let bytes = [UInt8](data)
        Task { @MainActor in
            FrameLogger.shared.logRaw(direction: .rxRaw, bytes: bytes)
            let frames = assembler.feed(bytes)
            for frame in frames {
                FrameLogger.shared.log(direction: .rx, command: frame.command, payload: frame.payload)
                incomingFrames.send(frame)
                if frame.command == ECPCommand.connHandshake,
                   let status = ECPHandshake.parseHandshakeStatus(frame.payload) {
                    handshakeStatus = status.status
                    if status.status == 2 {
                        state = .connected
                    }
                }
            }
        }
    }
}

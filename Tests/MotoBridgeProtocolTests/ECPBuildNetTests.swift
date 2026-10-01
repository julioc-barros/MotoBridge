import XCTest
@testable import MotoBridgeProtocol

/// Entrada 34: semântica do status do cmd 80 ("build net") e do phoneType do cmd 48, lidas
/// no APK oficial decompilado (`rl/p.u` e `ECTinyPlus.ClientInfoRly.PhoneType`). Os
/// payloads de status vêm de logs de campo reais (formato com tab/quebra de linha do
/// painel) e do 7º teste (status 1 com `carNetDeviceInfo`).
final class ECPBuildNetTests: XCTestCase {

    func testClientInfo_iosPhoneType() throws {
        let frame = try ECPHandshake.buildClientInfo(phoneType: .ios, phoneID: "ABC")
        let parsed = try ECPFrame.parse(frame)
        XCTAssertEqual(parsed.command, ECPCommand.ecBtpClientInfo)
        XCTAssertEqual(String(decoding: parsed.payload, as: UTF8.self), "{\"phoneType\":1,\"phoneID\":\"ABC\"}")
    }

    func testClientInfo_androidDefaultUnchanged() throws {
        // O valor validado em campo desde o início (Android = 0) não pode mudar.
        let typed = try ECPHandshake.buildClientInfo(phoneType: .android, phoneID: "ABC")
        let legacy = try ECPHandshake.buildClientInfo(phoneID: "ABC")
        XCTAssertEqual(typed, legacy)
    }

    func testStatusUsePhoneAP_isAuthenticated() {
        // Payload real (logs de 17–29/09): {\n\t"status":\t2\n}
        let payload = Array("{\n\t\"status\":\t2\n}".utf8)
        let status = ECPHandshake.parseHandshakeStatus(payload)
        XCTAssertEqual(status?.buildNet, .usePhoneAP)
        XCTAssertEqual(status?.isAuthenticated, true)
        XCTAssertNil(status?.carNetDeviceInfo)
    }

    func testStatusAuthPending_notAuthenticated() {
        let payload = Array("{\n\t\"status\":\t-1\n}".utf8)
        let status = ECPHandshake.parseHandshakeStatus(payload)
        XCTAssertEqual(status?.buildNet, .authPending)
        XCTAssertEqual(status?.isAuthenticated, false)
    }

    func testStatusCarProvidesNetwork_withCredentials() {
        // Payload do 7º teste de campo (2026-09-08), incluindo o "WAP2" com typo do firmware.
        let json = "{\"status\":1,\"carNetDeviceInfo\":{\"ssid\":\"AP630_BDB5\",\"pwd\":\"88888888\",\"auth\":\"WAP2\",\"mac\":\"\",\"name\":\"\",\"mode\":0}}"
        let status = ECPHandshake.parseHandshakeStatus(Array(json.utf8))
        XCTAssertEqual(status?.buildNet, .carProvidesNetwork)
        XCTAssertEqual(status?.isAuthenticated, true)
        XCTAssertEqual(status?.carNetDeviceInfo?.ssid, "AP630_BDB5")
        XCTAssertEqual(status?.carNetDeviceInfo?.pwd, "88888888")
    }

    func testStatusSucceed() {
        let payload = Array("{\n\t\"status\":\t0\n}".utf8)
        let status = ECPHandshake.parseHandshakeStatus(payload)
        XCTAssertEqual(status?.buildNet, .succeed)
        XCTAssertEqual(status?.isAuthenticated, true)
    }

    func testStatusAuthFail_andUnknown() {
        XCTAssertEqual(ECPHandshake.parseHandshakeStatus(Array("{\"status\":-2}".utf8))?.buildNet, .authFail)
        XCTAssertEqual(ECPHandshake.parseHandshakeStatus(Array("{\"status\":-2}".utf8))?.isAuthenticated, false)
        let unknown = ECPHandshake.parseHandshakeStatus(Array("{\"status\":7}".utf8))
        XCTAssertNil(unknown?.buildNet)
        XCTAssertEqual(unknown?.status, 7)
    }
}

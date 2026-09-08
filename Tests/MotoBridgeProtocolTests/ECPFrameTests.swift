import XCTest
@testable import MotoBridgeProtocol

/// Estes 7 frames são os mesmos capturados de verdade no btsnoop_hci.log da Urban 150
/// (ver RELATORIO_PROTOCOLO.md, seção 7.2 — cada checksum já foi validado em Python
/// contra o log real antes de virar teste aqui). Servem como vetores de regressão:
/// se algum dia mexer no framing/checksum, esses testes têm que continuar passando.
final class ECPFrameTests: XCTestCase {

    func hex(_ s: String) -> [UInt8] {
        var bytes = [UInt8]()
        var idx = s.startIndex
        while idx < s.endIndex {
            let next = s.index(idx, offsetBy: 2)
            bytes.append(UInt8(s[idx..<next], radix: 16)!)
            idx = next
        }
        return bytes
    }

    func testClientInfoFrame_exactBytes() throws {
        let raw = hex(
            "2430447b2270686f6e6554797065223a302c2270" +
            "686f6e654944223a2232373261313237352d3138" +
            "63342d346661662d616439652d37343463386338" +
            "6562333334227d7e0a"
        )
        let parsed = try ECPFrame.parse(raw)
        XCTAssertEqual(parsed.command, ECPCommand.ecBtpClientInfo)
        let json = String(decoding: parsed.payload, as: UTF8.self)
        XCTAssertEqual(json, "{\"phoneType\":0,\"phoneID\":\"272a1275-18c4-4faf-ad9e-744c8c8eb334\"}")
    }

    func testHandshakePing_cmd80() throws {
        let raw = hex("245004700a")
        let parsed = try ECPFrame.parse(raw)
        XCTAssertEqual(parsed.command, ECPCommand.connHandshake)
        XCTAssertTrue(parsed.payload.isEmpty)

        // e o builder tem que reproduzir o mesmo frame byte a byte
        let built = try ECPHandshake.buildHandshakePing()
        XCTAssertEqual(built, raw)
    }

    func testHandshakeStatusMinus1() throws {
        let raw = hex("2450157b0a0922737461" + "747573223a092d310a7d" + "550a")
        let parsed = try ECPFrame.parse(raw)
        XCTAssertEqual(parsed.command, ECPCommand.connHandshake)
        let status = ECPHandshake.parseHandshakeStatus(parsed.payload)
        XCTAssertEqual(status?.status, -1)
    }

    func testHandshakeStatus2() throws {
        let raw = hex("2450147b0a0922737461" + "747573223a09320a7d7a" + "0a")
        let parsed = try ECPFrame.parse(raw)
        let status = ECPHandshake.parseHandshakeStatus(parsed.payload)
        XCTAssertEqual(status?.status, 2)
    }

    func testWifiApInfo_noIp() throws {
        let raw = hex(
            "24524b7b2261757468223a2257504132222c226d" +
            "6163223a22222c22707764223a2270636d6d6261" +
            "767278366d39222c2273736964223a2245617379" +
            "636f6e6e5f41502d32363937227d2f0a"
        )
        let parsed = try ECPFrame.parse(raw)
        XCTAssertEqual(parsed.command, ECPCommand.wifiBridgeInfo)
        let json = String(decoding: parsed.payload, as: UTF8.self)
        XCTAssertEqual(json, "{\"auth\":\"WPA2\",\"mac\":\"\",\"pwd\":\"pcmmbavrx6m9\",\"ssid\":\"Easyconn_AP-2697\"}")
    }

    func testWifiApInfo_withIp() throws {
        let raw = hex(
            "24525f7b2261757468223a2257504132222c2269" +
            "70223a223139322e3136382e34392e31222c226d" +
            "6163223a22222c22707764223a2270636d6d6261" +
            "767278366d39222c2273736964223a2245617379" +
            "636f6e6e5f41502d32363937227d230a"
        )
        let parsed = try ECPFrame.parse(raw)
        let json = String(decoding: parsed.payload, as: UTF8.self)
        XCTAssertEqual(json, "{\"auth\":\"WPA2\",\"ip\":\"192.168.49.1\",\"mac\":\"\",\"pwd\":\"pcmmbavrx6m9\",\"ssid\":\"Easyconn_AP-2697\"}")
    }

    func testNetworkInterfaceReport_cmd83() throws {
        let raw = hex(
            "24536c7b0a0922636e74" +
            "223a09312c0a09226461" +
            "7461223a095b7b0a0909" +
            "09226e616d65223a0922" +
            "776c616e30222c0a0909" +
            "09226970223a09223139" +
            "322e3136382e34392e34" +
            "38222c0a090909226d61" +
            "736b223a09223235352e" +
            "3235352e3235352e3022" +
            "0a09097d5d0a7d710a"
        )
        let parsed = try ECPFrame.parse(raw)
        XCTAssertEqual(parsed.command, ECPCommand.networkInterfaceReport)
        let ifaces = ECPWifiBridge.parseNetworkInterfaceReport(parsed.payload)
        XCTAssertEqual(ifaces?.count, 1)
        XCTAssertEqual(ifaces?.first?.name, "wlan0")
        XCTAssertEqual(ifaces?.first?.ip, "192.168.49.48")
        XCTAssertEqual(ifaces?.first?.mask, "255.255.255.0")
    }

    func testChecksumMismatchIsRejected() {
        var raw = hex("245004700a")
        raw[3] = 0xFF // corrompe o checksum
        XCTAssertThrowsError(try ECPFrame.parse(raw)) { error in
            XCTAssertEqual(error as? ECPFrame.FrameError, .checksumMismatch)
        }
    }

    func testAssemblerReassemblesFragmentedNotifications() {
        // Simula exatamente como a característica BLE entregou o frame do client info:
        // em 4 notificações fragmentadas de até 20 bytes.
        let chunks = [
            "2430447b2270686f6e6554797065223a302c2270",
            "686f6e654944223a2232373261313237352d3138",
            "63342d346661662d616439652d37343463386338",
            "6562333334227d7e0a"
        ].map { hex($0) }

        let assembler = ECPFrameAssembler()
        var results: [ECPFrame.Parsed] = []
        for chunk in chunks {
            results.append(contentsOf: assembler.feed(chunk))
        }
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.command, ECPCommand.ecBtpClientInfo)
    }
}

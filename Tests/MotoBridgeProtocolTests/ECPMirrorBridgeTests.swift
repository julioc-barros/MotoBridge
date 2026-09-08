import XCTest
@testable import MotoBridgeProtocol

/// Vetores de regressão pro handshake TCP da ponte WiFi/mirror (porta 10930), capturado
/// de verdade em `PCAPdroid_08_set_15_36_05.pcap` (ver ESTADO_DO_PROJETO.md, seção 7.1).
/// Só 2 pacotes de dados reais existem (pedido do celular + resposta do painel) — o
/// suficiente pra travar o framing byte a byte, não pra confirmar 100% a semântica de
/// cada campo do header (ver comentário em `ECPMirrorBridge.swift`).
final class ECPMirrorBridgeTests: XCTestCase {

    /// Header de 16 bytes exatamente como capturado no pedido do celular (81 bytes total,
    /// 65 de corpo).
    let realRequestHeader: [UInt8] = [
        0x10, 0x00, 0x00, 0x70, 0x51, 0x00, 0x00, 0x00,
        0x41, 0x00, 0x00, 0x70, 0x00, 0x00, 0x00, 0x00,
    ]

    /// Header de 16 bytes exatamente como capturado na resposta do painel (35 bytes
    /// total). O byte[8] aqui (0x32) NÃO bate com o tamanho real do corpo (19 bytes,
    /// 0x13) — inconsistência já registrada em ESTADO_DO_PROJETO.md, seção 7.1, e por
    /// isso `body(of:)`/`parseIdentityResponse(_:)` não dependem desse campo pra extrair
    /// o corpo, só do tamanho real do array recebido.
    let realResponseHeader: [UInt8] = [
        0x11, 0x00, 0x00, 0x70, 0x23, 0x00, 0x00, 0x00,
        0x32, 0x00, 0x00, 0x70, 0x00, 0x00, 0x00, 0x00,
    ]

    func testBuildIdentityFrame_matchesRealCapture() {
        let expectedBody = Array(
            "{\"phoneType\":\"Android\",\"packageName\":\"net.easyconn.easyride.wws\"}".utf8
        )
        XCTAssertEqual(realRequestHeader.count + expectedBody.count, 81)
        XCTAssertEqual(expectedBody.count, 65)

        let built = ECPMirrorBridge.buildIdentityFrame()
        XCTAssertEqual(built, realRequestHeader + expectedBody)
    }

    func testBuildIdentityFrame_customValues() {
        let built = ECPMirrorBridge.buildIdentityFrame(phoneType: "iOS", packageName: "com.example.app")
        let body = ECPMirrorBridge.body(of: built)
        let json = String(decoding: body, as: UTF8.self)
        XCTAssertEqual(json, "{\"phoneType\":\"iOS\",\"packageName\":\"com.example.app\"}")
        // header[4]/header[8] têm que refletir o tamanho real desse frame, não o da captura.
        XCTAssertEqual(built[4], UInt8(truncatingIfNeeded: built.count))
        XCTAssertEqual(built[8], UInt8(truncatingIfNeeded: body.count))
    }

    func testParseIdentityResponse_realCapture() {
        // Corpo real tem 19 bytes (bate com totalLen=35 do header) — formatado com
        // tab/quebra de linha, igual outras respostas JSON desse painel (ver
        // `ECPFrameTests.testHandshakeStatus2`), não em JSON compacto.
        let responseBody = Array("{\n\t\"status\":\ttrue\n}".utf8)
        XCTAssertEqual(responseBody.count, 19)
        let raw = realResponseHeader + responseBody
        XCTAssertEqual(raw.count, 35)

        XCTAssertEqual(ECPMirrorBridge.body(of: raw), responseBody)
        XCTAssertEqual(ECPMirrorBridge.parseIdentityResponse(raw), true)
    }

    func testParseIdentityResponse_rejected() {
        let raw = realResponseHeader + Array("{\n\t\"status\":\tfalse\n}".utf8)
        XCTAssertEqual(ECPMirrorBridge.parseIdentityResponse(raw), false)
    }

    func testBody_shortInputReturnsEmpty() {
        XCTAssertEqual(ECPMirrorBridge.body(of: [0x01, 0x02]), [])
    }
}

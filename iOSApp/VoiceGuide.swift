import AVFoundation
import Foundation

/// Entrada 37 — guia por VOZ. Fala as instruções da navegação e os avisos de conexão pelo
/// áudio do iPhone; com o capacete pareado por Bluetooth (A2DP) o som sai nele, sem nenhum
/// código extra: a categoria `.playback` segue a rota de saída atual do iOS.
///
/// Decisões:
/// - `AVAudioSession` `.playback` + modo `.voicePrompt` + `duckOthers`: a música/podcast baixa
///   enquanto a frase toca e volta ao normal depois (`notifyOthersOnDeactivation`).
/// - `UIBackgroundModes` ganhou `audio` (project.yml): com a tela bloqueada o app só consegue
///   falar se a sessão de áudio estiver ativa.
/// - Sem dependência externa: `AVSpeechSynthesizer`, voz pt-BR do sistema.
@MainActor
public final class VoiceGuide: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    public static let shared = VoiceGuide()

    private static let soundKey = "motobridge.sound.master"
    private static let enabledKey = "motobridge.voice.enabled"
    private static let alertsKey = "motobridge.voice.alerts"
    private static let volumeKey = "motobridge.voice.volume"

    /// Entrada 38 — CHAVE MESTRE DE SOM (padrão: DESLIGADA, pedido do Julio em 09/10: nenhum
    /// som por enquanto, com fone pareado ou não). Desligada: não fala, não ativa a sessão de
    /// áudio e as notificações saem sem som. Ligue em Ajustes.
    @Published public var soundEnabled: Bool {
        didSet {
            UserDefaults.standard.set(soundEnabled, forKey: Self.soundKey)
            if !soundEnabled { stop() }
        }
    }
    /// Fala as instruções da rota (vire à direita…).
    @Published public var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.enabledKey) }
    }
    /// Fala os avisos de conexão ("espelhamento caiu", "voltou").
    @Published public var alertsEnabled: Bool {
        didSet { UserDefaults.standard.set(alertsEnabled, forKey: Self.alertsKey) }
    }
    @Published public var volume: Double {
        didSet { UserDefaults.standard.set(volume, forKey: Self.volumeKey) }
    }
    @Published public private(set) var isSpeaking = false
    @Published public private(set) var lastSpoken: String?

    private let synthesizer = AVSpeechSynthesizer()
    private var pending = 0
    private var lastSpokenAt: [String: Date] = [:]

    private override init() {
        let defaults = UserDefaults.standard
        soundEnabled = defaults.object(forKey: Self.soundKey) as? Bool ?? false
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        alertsEnabled = defaults.object(forKey: Self.alertsKey) as? Bool ?? true
        let savedVolume = defaults.object(forKey: Self.volumeKey) as? Double ?? 1.0
        volume = min(1.0, max(0.2, savedVolume))
        super.init()
        synthesizer.delegate = self
    }

    /// Fala `text`. `force` ignora o interruptor (botão "Testar voz"); `interrupt` corta o que
    /// estiver tocando (instrução de curva imediata). A mesma frase não repete em `repeatGap`
    /// segundos (o tick de navegação roda a cada 3s).
    public func speak(_ text: String, force: Bool = false, interrupt: Bool = false,
                      repeatGap: TimeInterval = 8) {
        guard soundEnabled else { return }
        guard force || enabled else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if let last = lastSpokenAt[clean], Date().timeIntervalSince(last) < repeatGap { return }
        lastSpokenAt[clean] = Date()
        if lastSpokenAt.count > 40 {
            let cutoff = Date().addingTimeInterval(-120)
            lastSpokenAt = lastSpokenAt.filter { $0.value > cutoff }
        }
        activateSession()
        if interrupt, synthesizer.isSpeaking {
            // Os `didCancel` das frases cortadas decrementam `pending` (não zerar aqui).
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: clean)
        utterance.voice = AVSpeechSynthesisVoice(language: "pt-BR")
            ?? AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.volume = Float(volume)
        utterance.preUtteranceDelay = 0.15
        pending += 1
        lastSpoken = clean
        isSpeaking = true
        FrameLogger.shared.logEvent("VoiceGuide: falando \"\(clean)\" (rota de áudio: \(Self.currentRouteDescription()))")
        synthesizer.speak(utterance)
    }

    /// Aviso de conexão (queda/volta). Respeita o interruptor próprio.
    public func speakAlert(_ text: String) {
        guard alertsEnabled else { return }
        speak(text, force: true, interrupt: false, repeatGap: 20)
    }

    public func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
        deactivateSession()
    }

    // MARK: - Sessão de áudio

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .voicePrompt,
                                    options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
            try session.setActive(true)
        } catch {
            FrameLogger.shared.logEvent("VoiceGuide: falha ao ativar a sessão de áudio — \(error.localizedDescription)")
        }
    }

    private func deactivateSession(retry: Bool = true) {
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            // Costuma falhar com "busy" se chamado dentro do didFinish — tenta mais uma vez.
            guard retry else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 600_000_000)
                if self.pending == 0, !self.synthesizer.isSpeaking { self.deactivateSession(retry: false) }
            }
        }
    }

    /// Para o log: pra onde o iOS está mandando o áudio agora (alto-falante, capacete BT…).
    public static func currentRouteDescription() -> String {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        if outputs.isEmpty { return "nenhuma" }
        return outputs.map { "\($0.portName) [\($0.portType.rawValue)]" }.joined(separator: ", ")
    }

    // MARK: - AVSpeechSynthesizerDelegate

    private func utteranceEnded() {
        pending = max(0, pending - 1)
        if pending == 0 || !synthesizer.isSpeaking {
            pending = synthesizer.isSpeaking ? pending : 0
            isSpeaking = false
            deactivateSession()
        }
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                              didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.utteranceEnded() }
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                              didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.utteranceEnded() }
    }
}

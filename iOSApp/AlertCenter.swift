import Foundation
import UIKit
import UserNotifications

/// Entrada 37 — avisos de conexão que chegam até com o celular no bolso: notificação local +
/// vibração (app aberto) + voz (capacete). Antes a queda do espelhamento só era percebida
/// olhando o painel.
///
/// Sem entitlement novo: notificação local comum (nível "ativo"), que a conta Apple gratuita
/// aceita. Cada tipo de aviso tem intervalo mínimo próprio pra não virar spam nas quedas em
/// rajada do log de 29/09.
@MainActor
public final class AlertCenter: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = AlertCenter()

    private static let enabledKey = "motobridge.alerts.enabled"
    private var lastSent: [String: Date] = [:]
    /// Só avisa "voltou" se houve um aviso de queda antes.
    private var droppedAlertPending = false

    /// Interruptor das notificações/vibração (a voz tem o dela em `VoiceGuide`).
    public var enabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledKey) }
    }

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    public func requestAuthorizationIfNeeded() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                Task { @MainActor in
                    FrameLogger.shared.logEvent("AlertCenter: permissão de notificação \(granted ? "concedida" : "negada")")
                }
            }
        }
    }

    // MARK: - Avisos

    public func mirrorDropped() {
        droppedAlertPending = true
        post(key: "drop", minInterval: 60, title: "Espelhamento caiu",
             body: "Tentando reconectar sozinho. Abra o MotoBridge se a imagem não voltar.",
             spoken: "Espelhamento caiu. Reconectando.", haptic: .warning)
    }

    public func mirrorRecovered() {
        guard droppedAlertPending else { return }
        droppedAlertPending = false
        post(key: "back", minInterval: 20, title: "Conexão restabelecida",
             body: "O painel aceitou a conexão; a imagem deve voltar em instantes.",
             spoken: "Conexão restabelecida.", haptic: .success)
    }

    public func panelNetworkDeaf() {
        droppedAlertPending = true
        post(key: "deaf", minInterval: 180, title: "Wi-Fi do painel travou",
             body: "Desligue e ligue o Wi-Fi do iPhone. Se não voltar, reinicie a moto.",
             spoken: "O Wi-Fi do painel travou. Desligue e ligue o Wi-Fi do iPhone.", haptic: .error)
    }

    /// Botão "Testar aviso" da aba Ajustes.
    public func sendTest() {
        requestAuthorizationIfNeeded()
        post(key: "test", minInterval: 0, title: "Teste do MotoBridge",
             body: "Se você leu isto com o celular bloqueado, os avisos funcionam.",
             spoken: "Teste de aviso do MotoBridge.", haptic: .success, force: true)
    }

    private func post(key: String, minInterval: TimeInterval, title: String, body: String,
                      spoken: String, haptic: UINotificationFeedbackGenerator.FeedbackType,
                      force: Bool = false) {
        if !force {
            guard enabled || VoiceGuide.shared.alertsEnabled else { return }
            if let last = lastSent[key], Date().timeIntervalSince(last) < minInterval { return }
        }
        lastSent[key] = Date()
        FrameLogger.shared.logEvent("AlertCenter: aviso \"\(title)\"")
        if enabled || force {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = VoiceGuide.shared.soundEnabled ? .default : nil
            let request = UNNotificationRequest(identifier: "motobridge.\(key)",
                                                content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request) { error in
                if let error {
                    Task { @MainActor in
                        FrameLogger.shared.logEvent("AlertCenter: falha ao postar notificação — \(error.localizedDescription)")
                    }
                }
            }
            if UIApplication.shared.applicationState == .active {
                UINotificationFeedbackGenerator().notificationOccurred(haptic)
            }
        }
        if force {
            VoiceGuide.shared.speak(spoken, force: true, interrupt: true, repeatGap: 0)
        } else {
            VoiceGuide.shared.speakAlert(spoken)
        }
    }

    // Mostra o banner também com o app aberto.
    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                                   willPresent notification: UNNotification,
                                                   withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Entrada 38: sem som por padrão (chave mestra em Ajustes); a notificação já define o som.
        completionHandler([.banner])
    }
}

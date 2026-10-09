import SwiftUI
import UIKit

/// Entrada 37 — aba "Ajustes": voz, avisos, saúde da sessão e diário de viagem.
@MainActor
struct SettingsTab: View {
    @EnvironmentObject private var ble: BLEManager
    @EnvironmentObject private var navigation: NavigationManager
    @ObservedObject private var voice = VoiceGuide.shared
    @ObservedObject private var health = SessionHealth.shared
    @ObservedObject private var trips = TripRecorder.shared
    @State private var alertsOn = AlertCenter.shared.enabled
    @State private var independent = PanelMode.independent
    @State private var sharedFile: SharedFile?

    private struct SharedFile: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        NavigationView {
            List {
                panelSection
                voiceSection
                alertsSection
                healthSection
                tripsSection
            }
            .themedList()
            .navigationTitle("Ajustes")
            .onAppear { trips.refreshTrips() }
            .sheet(item: $sharedFile) { file in
                SettingsActivityView(items: [file.url])
            }
        }
    }

    // MARK: - Painel (entrada 40)

    private var panelSection: some View {
        Section {
            Toggle("Painel independente do app", isOn: $independent)
                .onChange(of: independent) { newValue in
                    PanelMode.independent = newValue
                    navigation.startPassiveUpdates()
                    // O modo vale pra sessão de vídeo que sobe: se já há uma de pé, reconecta.
                    if health.mirrorUpSince != nil { ble.userRequestedFullRestart() }
                }
        } header: {
            Text("Painel da moto")
        } footer: {
            Text(independent
                 ? "Ligado (recomendado): o app desenha a página inicial e o mapa direto pro painel. Você pode usar outros apps, trocar de aba ou bloquear o celular. O mapa fica plano (sem a visão 3D). Não aparece o aviso de gravação de tela."
                 : "Desligado: o painel espelha a tela do app (como nas versões anteriores) — só funciona com o app aberto em primeiro plano. Mexer na troca reconecta o painel.")
        }
    }

    // MARK: - Voz

    private var voiceSection: some View {
        Section {
            Toggle("Som ligado (voz e avisos sonoros)", isOn: $voice.soundEnabled)
            Toggle("Falar as instruções da rota", isOn: $voice.enabled)
                .disabled(!voice.soundEnabled)
            Toggle("Falar avisos de conexão", isOn: $voice.alertsEnabled)
                .disabled(!voice.soundEnabled)
            VStack(alignment: .leading) {
                Text("Volume da voz")
                Slider(value: $voice.volume, in: 0.2...1.0)
            }
            Button {
                voice.speak("Em duzentos metros, vire à direita na Rua Principal.", force: true, interrupt: true, repeatGap: 0)
            } label: {
                Label("Testar voz", systemImage: "speaker.wave.2")
            }
            .disabled(!voice.soundEnabled)
            Button {
                voice.speak(StatusSummary.spoken(), force: true, interrupt: true, repeatGap: 0)
            } label: {
                Label("Falar o status agora", systemImage: "text.bubble")
            }
            .disabled(!voice.soundEnabled)
            if let last = voice.lastSpoken {
                Text("Última frase: \(last)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Voz (capacete / alto-falante)")
        } footer: {
            Text("Som DESLIGADO por padrão: nada é falado nem toca. Ligue a chave acima para testar. O áudio sai pela saída que o iPhone estiver usando. Pareie o interfone do capacete em Ajustes → Bluetooth e confira a \"rota de áudio\" no log depois de tocar em Testar voz. A música baixa enquanto a frase toca.")
        }
    }

    // MARK: - Avisos

    private var alertsSection: some View {
        Section {
            Toggle("Notificação e vibração nas quedas", isOn: $alertsOn)
                .onChange(of: alertsOn) { newValue in
                    AlertCenter.shared.enabled = newValue
                    if newValue { AlertCenter.shared.requestAuthorizationIfNeeded() }
                }
            Button {
                AlertCenter.shared.sendTest()
            } label: {
                Label("Testar aviso (bloqueie a tela em seguida)", systemImage: "bell.badge")
            }
        } header: {
            Text("Avisos")
        } footer: {
            Text("Avisa quando o espelhamento cai, volta, ou quando o Wi-Fi do painel trava. Permita as notificações quando o iOS pedir.")
        }
    }

    // MARK: - Saúde da sessão

    private var healthSection: some View {
        Section("Saúde da sessão") {
            LabeledContent("Espelhamento") {
                if let since = health.mirrorUpSince {
                    Text("de pé há \(StatusSummary.duration(Date().timeIntervalSince(since)))")
                        .foregroundStyle(.green)
                } else if health.apDeaf {
                    Text("Wi-Fi do painel travou").foregroundStyle(.red)
                } else {
                    Text("desligado").foregroundStyle(.secondary)
                }
            }
            LabeledContent("Quedas / recuperações", value: "\(health.drops) / \(health.recoveries)")
            if let route = health.lastRoute {
                LabeledContent("Caminho de rede", value: route)
            }
            if let ip = health.lastPanelIP {
                LabeledContent("Painel", value: ip)
            }
            if let reason = health.lastDropReason, let at = health.lastDropAt {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Última queda \(Self.timeFormatter.string(from: at))").font(.caption.bold())
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                }
            }
            DisclosureGroup("Últimos eventos (\(health.events.count))") {
                ForEach(health.events) { event in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(Self.timeFormatter.string(from: event.at)).font(.caption2.bold())
                        Text(event.text).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - Diário de viagem

    private var tripsSection: some View {
        Section {
            if trips.isRecording {
                LabeledContent("Gravando agora", value: String(format: "%d pontos · %.1f km", trips.pointCount, trips.distanceMeters / 1000))
                    .foregroundStyle(.green)
            }
            if trips.trips.isEmpty {
                Text("Nenhuma viagem gravada ainda. A gravação começa sozinha quando você inicia uma navegação.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(trips.trips) { trip in
                Button {
                    sharedFile = SharedFile(url: trip.url)
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(trip.name)
                            Text("\(Self.dateFormatter.string(from: trip.date)) · \(trip.sizeBytes / 1024) KB")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                .swipeActions {
                    Button(role: .destructive) { trips.delete(trip) } label: { Label("Apagar", systemImage: "trash") }
                }
            }
        } header: {
            Text("Diário de viagem (GPX)")
        } footer: {
            Text("Os arquivos .gpx também ficam no app Arquivos → MotoBridge → Viagens.")
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()
}

private struct SettingsActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

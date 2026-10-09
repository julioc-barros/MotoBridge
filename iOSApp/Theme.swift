import SwiftUI
import UIKit

/// Entrada 39 — identidade visual única do app: fundo escuro em degradê, cartões de vidro,
/// acento ciano/azul (o mesmo da logo). Tudo em SwiftUI puro (iOS 16), sem imagens.
enum Theme {
    static let accent = Color(red: 0.30, green: 0.85, blue: 1.0)
    static let blue = Color(red: 0.05, green: 0.35, blue: 0.90)
    static let deepBlue = Color(red: 0.0, green: 0.12, blue: 0.40)
    static let ink = Color(red: 0.04, green: 0.06, blue: 0.11)
    static let card = Color(red: 0.09, green: 0.12, blue: 0.20)
    static let cardStroke = Color.white.opacity(0.08)
    static let good = Color(red: 0.25, green: 0.88, blue: 0.55)
    static let warn = Color(red: 1.0, green: 0.70, blue: 0.20)
    static let bad = Color(red: 1.0, green: 0.38, blue: 0.38)
    static let sunset = Color(red: 1.0, green: 0.45, blue: 0.30)

    static var background: some View {
        LinearGradient(colors: [Color(red: 0.03, green: 0.05, blue: 0.12),
                                Color(red: 0.05, green: 0.10, blue: 0.22),
                                Color(red: 0.03, green: 0.05, blue: 0.12)],
                       startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea()
    }

    /// Aparência global das barras (chamada uma vez, no init do app).
    static func applyAppearance() {
        let tab = UITabBarAppearance()
        tab.configureWithOpaqueBackground()
        tab.backgroundColor = UIColor(red: 0.04, green: 0.06, blue: 0.12, alpha: 0.96)
        UITabBar.appearance().standardAppearance = tab
        UITabBar.appearance().scrollEdgeAppearance = tab
        let nav = UINavigationBarAppearance()
        nav.configureWithTransparentBackground()
        nav.titleTextAttributes = [.foregroundColor: UIColor.white]
        nav.largeTitleTextAttributes = [.foregroundColor: UIColor.white]
        UINavigationBar.appearance().standardAppearance = nav
        UINavigationBar.appearance().scrollEdgeAppearance = nav
    }
}

// MARK: - Cartão

struct Card<Content: View>: View {
    var title: String?
    var systemImage: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                HStack(spacing: 8) {
                    if let systemImage {
                        Image(systemName: systemImage).foregroundStyle(Theme.accent)
                    }
                    Text(title.uppercased())
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .tracking(1.1)
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Theme.card)
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Theme.cardStroke, lineWidth: 1))
        )
    }
}

/// Tela rolável padrão das abas: fundo em degradê + pilha de cartões.
struct ThemedScroll<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        ZStack {
            Theme.background
            ScrollView {
                VStack(spacing: 14) { content() }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }
        }
    }
}

// MARK: - Componentes

struct StatusPill: View {
    let text: String
    let color: Color
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.system(size: 13, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().fill(color.opacity(0.22)))
        .overlay(Capsule().stroke(color.opacity(0.5), lineWidth: 1))
    }
}

struct StatTile: View {
    let value: String
    let label: String
    var color: Color = .white
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 24, weight: .heavy, design: .rounded))
                .foregroundStyle(color)
                .minimumScaleFactor(0.6)
                .lineLimit(1)
            Text(label)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.55))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    var color: Color = Theme.blue
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LinearGradient(colors: [color, color.opacity(0.7)], startPoint: .top, endPoint: .bottom))
            )
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    var color: Color = Theme.accent
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .foregroundStyle(color)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(color.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(color.opacity(0.35), lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Linha "rótulo à esquerda, valor à direita" para dentro dos cartões.
struct InfoRow: View {
    let label: String
    let value: String
    var valueColor: Color = .white
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.white.opacity(0.6))
            Spacer(minLength: 12)
            Text(value).foregroundStyle(valueColor).multilineTextAlignment(.trailing)
        }
        .font(.system(size: 15, weight: .medium, design: .rounded))
    }
}

extension View {
    /// Lista (`List`) com o visual escuro do app: fundo em degradê no lugar do cinza do sistema.
    /// As linhas seguem o cinza-escuro padrão do iOS no modo escuro (consistente em todo o app).
    func themedList() -> some View {
        self
            .scrollContentBackground(.hidden)
            .background(Theme.background)
    }

    /// Campo de texto no tom dos cartões (usado dentro de `Card`).
    func cardField() -> some View {
        self
            .padding(12)
            .foregroundStyle(.white)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.08)))
    }
}

// MARK: - Abertura

/// Tela de abertura dentro do app (o launch screen do iOS é só uma cor): ilustração + logo.
struct SplashView: View {
    var body: some View {
        ZStack {
            MotoHeroArt().equatable().ignoresSafeArea()
            LinearGradient(colors: [Color.black.opacity(0.55), Color.clear, Color.black.opacity(0.35)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 16) {
                Spacer()
                MotoBridgeLogo(size: 110)
                    .shadow(color: Theme.accent.opacity(0.5), radius: 24)
                Text("MotoBridge")
                    .font(.system(size: 38, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                Text("a navegação no painel da sua moto")
                    .font(.system(size: 16, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
                Spacer()
            }
        }
    }
}

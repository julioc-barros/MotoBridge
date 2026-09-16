import SwiftUI
import MapKit

/// Escolha de destino por PIN no mapa (entrada 31, lote B): toque LONGO marca o ponto,
/// geocodificação reversa dá um nome legível, e "Navegar até aqui" traça a rota — cobre
/// os destinos que a busca por texto não resolve bem (trilha, portão de trás, "aquela
/// esquina"). Aberto como sheet a partir da aba Navegação.
///
/// UIViewRepresentable em vez do Map do SwiftUI de propósito: no iOS 16 o Map não expõe
/// conversão toque→coordenada (só chegou com MapReader/MapProxy no iOS 17) — sem
/// UIKit aqui, o toque longo não teria como virar coordenada.
struct MapPinPicker: View {
    @EnvironmentObject private var navigation: NavigationManager
    @Environment(\.dismiss) private var dismiss

    @State private var pinCoordinate: CLLocationCoordinate2D?
    @State private var pinName: String?
    @State private var isResolvingName = false

    var body: some View {
        NavigationView {
            ZStack(alignment: .bottom) {
                PinMapView(initialCenter: navigation.currentCoordinate) { coordinate in
                    pinCoordinate = coordinate
                    pinName = nil
                    isResolvingName = true
                    Task {
                        let name = await navigation.placeName(for: coordinate)
                        // Descarta resposta atrasada se o usuário já marcou OUTRO ponto.
                        guard pinCoordinate?.latitude == coordinate.latitude,
                              pinCoordinate?.longitude == coordinate.longitude else { return }
                        pinName = name
                        isResolvingName = false
                    }
                }
                .ignoresSafeArea(edges: .bottom)

                bottomBar
            }
            .navigationTitle("Destino no mapa")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        if let coordinate = pinCoordinate {
            VStack(spacing: 10) {
                Text(pinName ?? (isResolvingName ? "Buscando endereço…" : "Local marcado"))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Button {
                    let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
                    item.name = pinName ?? "Destino no mapa"
                    navigation.requestAuthorization()
                    // Fecha o sheet ANTES de navegar: quando o estado virar `.navigating`,
                    // a ContentView apresenta o fullScreenCover da PanelView — apresentar
                    // por cima de um sheet ainda aberto é receita de apresentação perdida.
                    dismiss()
                    Task {
                        await navigation.startNavigation(to: item)
                    }
                } label: {
                    Label("Navegar até aqui", systemImage: "location.north.line.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding()
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding()
        } else {
            Text("Toque e SEGURE no mapa pra marcar o destino")
                .font(.footnote)
                .padding(10)
                .background(.thinMaterial, in: Capsule())
                .padding(.bottom, 20)
        }
    }
}

/// MKMapView com gesto de toque longo → coordenada. Mapa padrão da Apple (não os tiles
/// OSM do painel): aqui é UI de escolha em foreground, com zoom/rotação livres — o
/// MapKit nativo faz isso melhor e sem gastar o cache de tiles da navegação.
private struct PinMapView: UIViewRepresentable {
    let initialCenter: CLLocationCoordinate2D?
    let onPin: (CLLocationCoordinate2D) -> Void

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.showsUserLocation = true
        if let center = initialCenter {
            map.region = MKCoordinateRegion(center: center,
                                            latitudinalMeters: 2_000,
                                            longitudinalMeters: 2_000)
        }
        let press = UILongPressGestureRecognizer(target: context.coordinator,
                                                 action: #selector(Coordinator.handleLongPress(_:)))
        press.minimumPressDuration = 0.4
        map.addGestureRecognizer(press)
        context.coordinator.map = map
        return map
    }

    func updateUIView(_ uiView: MKMapView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPin: onPin) }

    final class Coordinator: NSObject {
        weak var map: MKMapView?
        private let onPin: (CLLocationCoordinate2D) -> Void

        init(onPin: @escaping (CLLocationCoordinate2D) -> Void) {
            self.onPin = onPin
        }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            // Só no `.began` — o gesto dispara de novo em `.changed`/`.ended` se o dedo
            // arrastar, e cada disparo criaria um pin + uma geocodificação nova.
            guard gesture.state == .began, let map else { return }
            let point = gesture.location(in: map)
            let coordinate = map.convert(point, toCoordinateFrom: map)
            map.removeAnnotations(map.annotations.filter { !($0 is MKUserLocation) })
            let pin = MKPointAnnotation()
            pin.coordinate = coordinate
            map.addAnnotation(pin)
            onPin(coordinate)
        }
    }
}

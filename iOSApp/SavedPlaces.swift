import Foundation
import MapKit

/// Locais salvos (entrada 30): favoritos com nome + coordenada, persistidos em
/// UserDefaults como JSON. Guardar a COORDENADA (não o texto da busca) é o ponto:
/// navegar pra um favorito não depende do MKLocalSearch acertar a mesma resolução
/// de novo — vira um `MKMapItem` direto, com uma chamada de rede a menos.
///
/// Como salvar: botão "Salvar destino" na tela de navegação ativa (o momento em que
/// o destino já está resolvido e comprovadamente certo). Como usar: a lista aparece
/// na aba Navegação quando a busca está vazia; um toque já traça a rota.
///
/// Fora da classe de propósito: aninhada numa classe `@MainActor`, a struct herdaria o
/// isolamento do actor e a síntese de `Codable` quebraria no Swift 5.9 ("main
/// actor-isolated initializer 'init(from:)' cannot be used to satisfy nonisolated
/// protocol requirement" — só resolvido no Swift 6/SE-0434). Achado da revisão
/// independente da entrada 30.
struct SavedPlace: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var latitude: Double
    var longitude: Double

    var mapItem: MKMapItem {
        let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        item.name = name
        return item
    }
}

@MainActor
final class SavedPlacesStore: ObservableObject {

    @Published private(set) var places: [SavedPlace] = []

    /// Versionada ("v1") pra permitir migrar o formato no futuro sem quebrar o parse
    /// dos dados antigos silenciosamente.
    private static let storageKey = "motobridge.savedPlaces.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([SavedPlace].self, from: data) {
            places = decoded
        }
    }

    func contains(name: String) -> Bool {
        places.contains { $0.name == name }
    }

    func add(name: String, coordinate: CLLocationCoordinate2D) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !contains(name: trimmed) else { return }
        places.append(SavedPlace(name: trimmed, latitude: coordinate.latitude, longitude: coordinate.longitude))
        persist()
    }

    func remove(atOffsets offsets: IndexSet) {
        places.remove(atOffsets: offsets)
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(places) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

import Foundation

/// Improvements to how the person looks. Every amount is from 0 to 1, warmth from -1 to 1.
struct TouchUp: Codable, Equatable {
    var isOn = false
    var skin = 0.5
    var light = 0.35
    var warmth = 0.15
    var color = 0.25
    var sharpness = 0.3

    static func saved(in defaults: UserDefaults) -> TouchUp {
        defaults.data(forKey: "touchUp").flatMap { try? JSONDecoder().decode(TouchUp.self, from: $0) } ?? TouchUp()
    }

    func save(in defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(self), forKey: "touchUp")
    }
}

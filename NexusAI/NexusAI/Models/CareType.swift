import Foundation

enum CareType: String, Codable, CaseIterable, Identifiable, Sendable {
    case water, food, bathroom, `break`, meds

    var id: String { rawValue }

    var label: String {
        switch self {
        case .water: "Water"
        case .food: "Food"
        case .bathroom: "Bathroom"
        case .break: "Break"
        case .meds: "Meds"
        }
    }

    var systemImage: String {
        switch self {
        case .water: "drop.fill"
        case .food: "fork.knife"
        case .bathroom: "figure.walk"
        case .break: "leaf.fill"
        case .meds: "pills.fill"
        }
    }

    func intervalMinutes(settings: AppSettings) -> Int {
        switch self {
        case .water: settings.waterIntervalMin
        case .food: settings.foodIntervalMin
        case .bathroom: settings.bathroomIntervalMin
        case .break: settings.breakIntervalMin
        case .meds: settings.breakIntervalMin
        }
    }

    static func from(_ raw: String) -> CareType? {
        CareType(rawValue: raw.lowercased())
    }
}
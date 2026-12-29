import Foundation

struct Identity: Hashable, Codable, Sendable {
    let pid: Int32
    let uid: UInt32
    let start: String
    let path: String
}

struct Row: Identifiable, Sendable {
    let id: Identity
    let name: String
    let cpu: Double
    let average: Double
    let system: Bool
    let important: Bool
    let summary: String
    let eligible: Bool
}

struct Sample: Sendable {
    let busy: Double?
    let rows: [Row]
}

enum Mode: String, CaseIterable, Codable, Sendable {
    case off = "Off", always = "Always", auto = "Auto"
}

struct Settings: Codable, Equatable, Sendable {
    var mode = Mode.off
    var high = 95
    var low = 30
    var window = 30
    var cooldown = 30
    var paths: Set<String> = []
}

struct Service: Hashable, Codable, Sendable {
    let target: String
    let path: String
}

struct Report: Sendable {
    var active = false
    var average: Double?
    var applied: Set<Identity> = []
    var disabled: Set<Service> = []
    var errors: [String] = []
}

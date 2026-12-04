import Foundation

struct AppFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

struct Credentials: Codable, Equatable {
    var baseURL: String
    var token: String
    var refreshToken: String
    var sessionId: String
    var name: String
}

enum WallpaperLayout: String, Codable, CaseIterable {
    case dynamic, cover, contain, center, tile

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        if value == "stretch" {
            self = .dynamic
        } else if let layout = Self(rawValue: value) {
            self = layout
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown wallpaper layout: \(value)")
        }
    }

    var label: String {
        switch self {
        case .dynamic: return "Dynamic"
        case .cover: return "Fill (Cover)"
        case .contain: return "Fit (Contain)"
        case .center: return "Center"
        case .tile: return "Tile"
        }
    }
}

struct Profile: Codable, Equatable {
    private var displayLayout: WallpaperLayout?

    var layout: WallpaperLayout {
        get { displayLayout ?? .cover }
        set { displayLayout = newValue == .cover ? nil : newValue }
    }

    var minutes = 20
    var maxDownloadMB = 120
    var bucket = 0
    var sort = "random"
    var minimumRating = 0
    var path = ""
    var directory = ""
    var dateFrom = ""
    var dateTo = ""
    var favoritesOnly = false
    var tag = 0
    var category = 0
    var seed = "mediavault"
    var extraJSON = "{}"

    static let managedKeys: Set<String> = [
        "type", "trash", "max_bytes", "position", "after_id", "limit", "cursor",
        "bucket", "sort", "rating", "path", "directory", "date_from", "date_to",
        "favorite", "tag", "category", "seed"
    ]

    func filters() throws -> [String: Any] {
        guard (1...10080).contains(minutes) else {
            throw AppFailure("Choose an interval between 1 minute and 7 days.")
        }
        guard (1...1024).contains(maxDownloadMB), (0...5).contains(minimumRating) else {
            throw AppFailure("Choose a download limit from 1–1024 MiB and a rating from 0–5.")
        }
        guard !seed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, seed.count <= 64 else {
            throw AppFailure("Enter a shuffle seed of 1–64 characters.")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        for date in [dateFrom, dateTo] where !date.isEmpty {
            guard let value = formatter.date(from: date), formatter.string(from: value) == date else {
                throw AppFailure("Enter dates in YYYY-MM-DD format.")
            }
        }
        guard dateFrom.isEmpty || dateTo.isEmpty || dateFrom <= dateTo else {
            throw AppFailure("The maximum date must be on or after the minimum date.")
        }
        guard let data = extraJSON.data(using: .utf8),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppFailure("Additional filters must be a JSON object.")
        }
        if let key = json.keys.sorted().first(where: Self.managedKeys.contains) {
            throw AppFailure("Set \(key) using its configuration control.")
        }
        json["type"] = "image"
        json["trash"] = false
        json["max_bytes"] = maxDownloadMB * 1024 * 1024
        json["sort"] = sort
        json["seed"] = seed
        if bucket > 0 { json["bucket"] = bucket }
        if tag > 0 { json["tag"] = tag }
        if category > 0 { json["category"] = category }
        if minimumRating > 0 { json["rating"] = Array(minimumRating...5) }
        if favoritesOnly { json["favorite"] = true }
        for (key, value) in [("path", path), ("directory", directory), ("date_from", dateFrom), ("date_to", dateTo)] {
            if !value.isEmpty { json[key] = value }
        }
        return json
    }

    func selectionFilters(current: CurrentMedia?) throws -> [String: Any] {
        var json = try filters()
        json["position"] = current?.nextPosition ?? 0
        json["after_id"] = current?.sequenceId ?? current?.id ?? 0
        return json
    }
}

struct CurrentMedia: Codable {
    var id: Int64
    var name: String
    var file: String
    var changedAt: Date
    var nextPosition: Int
    var sequenceId: Int64?
}

struct SavedState: Codable {
    var profile = Profile()
    var enabled = false
    var nextAt: Date?
    var current: CurrentMedia?
}

struct VaultOption: Codable, Identifiable {
    var id: Int
    var name: String
}

struct VaultOptions: Decodable {
    var buckets: [VaultOption]
    var tags: [VaultOption]
    var categories: [VaultOption]
    var sorts: [String]
}

struct Selection: Decodable {
    var id: Int64
    var name: String
    var type: String
    var downloadUrl: URL
    var nextPosition: Int
    var seed: String?
}

struct DeviceSession: Decodable, Identifiable {
    var id: String
    var deviceName: String
    var current: Bool
    var lastUsedAt: String?
}

struct SessionList: Decodable {
    var name: String
    var email: String
    var sessions: [DeviceSession]
}

func validatedOrigin(_ value: String) throws -> URL {
    guard let parts = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
          parts.scheme == "https", let host = parts.host, !host.isEmpty,
          parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
          parts.path.isEmpty || parts.path == "/", var origin = parts.url else {
        throw AppFailure("Enter an HTTPS server address, such as https://mediavault.emduah.xyz.")
    }
    if origin.path == "/" { origin.deleteLastPathComponent() }
    return origin
}

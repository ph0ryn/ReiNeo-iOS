import Foundation

struct WeatherForecast: Sendable {
    struct Hour: Sendable {
        let start: Date
        let temperature: Int
        let icon: Int
        let text: String
    }

    let language: String
    private let hourly: [Hour]

    init(_ data: [String: Any], language: String) throws {
        guard let entries = data["hourly"] as? [[String: Any]], !entries.isEmpty else {
            throw CloudError.invalidResponse
        }
        self.language = language
        // fxTime can omit seconds. Both forms carry the forecast location's UTC offset.
        let minutes = DateFormatter()
        minutes.locale = Locale(identifier: "en_US_POSIX")
        minutes.dateFormat = "yyyy-MM-dd'T'HH:mmZZZZZ"
        hourly = try entries.map { entry in
            func number(_ key: String) -> Int? {
                entry.integer(key) ?? (entry[key] as? String).flatMap(Int.init)
            }
            guard let time = entry["fxTime"] as? String,
                let start = minutes.date(from: time) ?? (try? Date(time, strategy: .iso8601)),
                let temperature = number("temp"), let icon = number("icon"),
                let text = entry["text"] as? String, !text.isEmpty
            else { throw CloudError.invalidResponse }
            return Hour(start: start, temperature: temperature, icon: icon, text: text)
        }.sorted { $0.start < $1.start }
    }

    func current(at date: Date) -> Hour {
        hourly.last { $0.start <= date } ?? hourly[0]
    }
}

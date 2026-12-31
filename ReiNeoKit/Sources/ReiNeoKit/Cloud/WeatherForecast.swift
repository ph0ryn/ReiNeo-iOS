import Foundation

struct WeatherForecast: Sendable {
    struct Hour: Sendable {
        let start: Date
        let temperature: Int
        let icon: Int
        let text: String
    }

    let language: String
    let high: Int
    let low: Int
    private let hourly: [Hour]

    init(_ data: [String: Any], language: String) throws {
        guard let entries = data["hourly"] as? [[String: Any]] else { throw CloudError.invalidResponse }
        func number(_ entry: [String: Any], _ key: String) -> Int? {
            entry.integer(key) ?? (entry[key] as? String).flatMap(Int.init)
        }
        self.language = language
        // fxTime can omit seconds. Both forms carry the forecast location's UTC offset.
        let minutes = DateFormatter()
        minutes.locale = Locale(identifier: "en_US_POSIX")
        minutes.dateFormat = "yyyy-MM-dd'T'HH:mmZZZZZ"
        hourly = try entries.map { entry in
            guard let time = entry["fxTime"] as? String,
                let start = minutes.date(from: time) ?? (try? Date(time, strategy: .iso8601)),
                let temperature = number(entry, "temp"), let icon = number(entry, "icon"),
                let text = entry["text"] as? String, !text.isEmpty
            else { throw CloudError.invalidResponse }
            return Hour(start: start, temperature: temperature, icon: icon, text: text)
        }.sorted { $0.start < $1.start }
        let temperatures = hourly.map(\.temperature)
        guard let maximum = temperatures.max(), let minimum = temperatures.min() else {
            throw CloudError.invalidResponse
        }
        high = number(data, "tempMax") ?? maximum
        low = number(data, "tempMin") ?? minimum
    }

    func current(at date: Date) -> Hour {
        hourly.last { $0.start <= date } ?? hourly[0]
    }
}

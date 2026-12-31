import Foundation
import Testing

@testable import ReiNeoKit

struct WeatherTests {
    let hour: [String: Any] = ["fxTime": "2026-01-01T01:00+00:00", "temp": "0", "icon": "100", "text": "Clear"]

    @Test func invalidWeatherNeverTurnsIntoAZeroDegreeReading() throws {
        #expect(throws: CloudError.invalidResponse) { try WeatherForecast(["hourly": []], language: "en") }
        for (key, bad): (String, Any) in [
            ("fxTime", "2026-01-01T01:00"), ("fxTime", "not a date"), ("temp", false), ("temp", ""),
            ("icon", "unknown"), ("text", NSNull()),
        ] {
            var entry = hour
            entry[key] = bad
            #expect(throws: CloudError.invalidResponse) {
                try WeatherForecast(["hourly": [entry]], language: "en")
            }
        }
    }

    @Test func cachedLocationsExpireAfterHalfAnHourAndForecastsAfterAnHour() throws {
        let start = Date(timeIntervalSince1970: 1_767_229_200)
        let point = try GeoPoint(latitude: 35, longitude: 139)
        let other = try GeoPoint(latitude: 36, longitude: 140)
        let location = WeatherLocation(point: point, time: start)
        #expect(location.isCurrent(at: start.addingTimeInterval(1799)))
        #expect(!location.isCurrent(at: start.addingTimeInterval(1800)))
        let forecast = try WeatherForecast(["hourly": [hour]], language: "en")
        let cache = WeatherCache(location: location, forecast: (point, forecast, start))
        #expect(cache.forecast(for: point, language: "en", at: start)?.current(at: start).temperature == 0)
        #expect(cache.forecast(for: other, language: "en", at: start) == nil)
        #expect(cache.forecast(for: point, language: "ja", at: start) == nil)
        #expect(cache.forecast(for: nil, language: "en", at: start.addingTimeInterval(3599)) != nil)
        #expect(cache.forecast(for: nil, language: "en", at: start.addingTimeInterval(3600)) == nil)
    }

    @Test func currentWeatherUsesTheSignedInRegionAndReturnsOneLocalForecast() async throws {
        let cloud = RayNeoCloud(client: CloudTests().credentials) { request in
            switch request.url?.path {
            case "/route/account":
                return Data(#"{"data":{"domain":"https://xr-api-sg-p.rayneo.com","region":"sg"}}"#.utf8)
            case "/identify/login":
                return Data(#"{"data":{"accountId":42,"token":"access","refreshToken":"refresh","expiresIn":3600}}"#.utf8)
            case "/profileapi/weather/getWeatherInfo":
                #expect(request.httpMethod == "GET")
                #expect(request.url?.host == "xr-api-sg-p.rayneo.com")
                #expect(request.url?.query == "location=139.767125,35.681236&lang=ja")
                #expect(request.value(forHTTPHeaderField: "xtcl-access-token") == "access")
                #expect(request.value(forHTTPHeaderField: "xtcl-authorization") != nil)
                return Data("""
                    {"code":0,"data":{"hourly":[
                      {"fxTime":"2026-01-01T09:00+09:00","temp":"-5","icon":"150","text":"晴れ"},
                      {"fxTime":"2026-01-01T10:00+09:00","temp":-3,"icon":400,"text":"雪"},
                      {"fxTime":"2026-01-01T11:00:00+09:00","temp":"0","icon":"101","text":"曇り"}
                    ]}}
                    """.utf8)
            default: throw URLError(.badURL)
            }
        }
        try await cloud.login(email: "weather@example.net", password: "test")
        let point = try GeoPoint(latitude: 35.681236, longitude: 139.767125)
        let forecast = try await cloud.weather(at: point, language: "ja")
        let now = try Date("2026-01-01T01:00:00Z", strategy: .iso8601)
        let message = try DashboardWire.currentWeather(forecast, date: now)
        #expect(message.type == 18)
        let root = try message.object()
        #expect(root["cmd"] as? String == "current_weather_update")
        let payload = try #require(try root.nested("payload"))
        #expect(payload.integer("mode") == 0 && payload.integer("value") == 0)
        #expect(payload["ts"] as? String == "1767229200000")
        let data = try #require(payload["data"] as? String)
        let weather = try Message.jsonObject(data)
        #expect(weather["location"] as? String == "私の位置情報")
        #expect(weather.integer("temp") == -3)
        #expect(weather.integer("icon") == 400)
        #expect(weather["des"] as? String == "雪")
        #expect(weather.integer("temp_high") == 0)
        #expect(weather.integer("temp_low") == -5)
        #expect(Set(weather.keys) == ["location", "temp", "icon", "des", "temp_high", "temp_low"])

        for (seconds, expected): (TimeInterval, Int) in [(-7200, -5), (-1, -5), (3599, -3), (3600, 0)] {
            let next = try DashboardWire.currentWeather(forecast, date: now.addingTimeInterval(seconds))
            #expect(try next.object().nested("payload")?.nested("data")?.integer("temp") == expected)
        }
    }

    @Test func currentWeatherPrefersReportedHighAndLowToTheHourlyRange() throws {
        let forecast = try WeatherForecast(["hourly": [hour], "tempMax": "9", "tempMin": -2], language: "en")
        let message = try DashboardWire.currentWeather(forecast)
        let weather = try #require(try message.object().nested("payload")?.nested("data"))
        #expect(weather.integer("temp") == 0)
        #expect(weather.integer("temp_high") == 9)
        #expect(weather.integer("temp_low") == -2)
    }

    @Test func aWeatherServiceRejectionInTheJSONEnvelopeUsesTheExistingTokenRefresh() async throws {
        let cloud = RayNeoCloud(client: CloudTests().credentials) { request in
            switch request.url?.path {
            case "/route/account":
                return Data(#"{"data":{"domain":"https://xr-api-sg-p.rayneo.com"}}"#.utf8)
            case "/identify/login":
                return Data(#"{"data":{"accountId":42,"token":"old","refreshToken":"r","expiresIn":3600}}"#.utf8)
            case "/authapi/token/refresh":
                return Data(#"{"code":0,"data":{"token":"new","expiresIn":3600}}"#.utf8)
            case "/profileapi/weather/getWeatherInfo":
                if request.value(forHTTPHeaderField: "xtcl-access-token") == "old" {
                    return Data(#"{"code":401,"msg":"Unauthorized"}"#.utf8)
                }
                #expect(request.value(forHTTPHeaderField: "xtcl-access-token") == "new")
                return Data("""
                    {"code":0,"data":{"hourly":[{"fxTime":"2026-01-01T01:00Z","temp":4,"icon":100,"text":"Clear"}]}}
                    """.utf8)
            default: throw URLError(.badURL)
            }
        }
        try await cloud.login(email: "test@example.net", password: "test")
        let result = try await cloud.weather(at: GeoPoint(latitude: 1, longitude: 2), language: "en")
        #expect(result.current(at: .now).temperature == 4)
    }

    @Test func malformedWeatherAndRepeatedBodyRejectionStayDistinct() async throws {
        for malformed in [true, false] {
            let cloud = RayNeoCloud(client: CloudTests().credentials) { request in
                switch request.url?.lastPathComponent {
                case "account": return Data(#"{"data":{"domain":"https://xr-api-sg-p.rayneo.com"}}"#.utf8)
                case "login":
                    return Data(#"{"data":{"accountId":42,"token":"old","refreshToken":"r","expiresIn":900}}"#.utf8)
                case "refresh":
                    #expect(!malformed)
                    return Data(#"{"code":0,"data":{"token":"new","expiresIn":900}}"#.utf8)
                case "getWeatherInfo": return Data((malformed ? "broken" : #"{"code":401}"#).utf8)
                default: throw URLError(.badURL)
                }
            }
            try await cloud.login(email: "test@example.net", password: "test")
            await #expect(throws: malformed ? CloudError.invalidResponse : CloudError.rejectedRequest) {
                try await cloud.weather(at: GeoPoint(latitude: 1, longitude: 2), language: "en")
            }
        }
    }
}

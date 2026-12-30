import Foundation

struct WeatherLocation: Sendable {
    let point: GeoPoint
    let time: Date

    func isCurrent(at date: Date) -> Bool {
        (0..<1800).contains(date.timeIntervalSince(time))
    }
}

enum WeatherLocationEvent: Sendable {
    case fix(WeatherLocation)
    case needsPermission
    case unavailable
    case denied
}

struct WeatherCache {
    var location: WeatherLocation?
    var forecast: (point: GeoPoint, data: WeatherForecast, fetched: Date)?

    func forecast(for point: GeoPoint?, language: String, at date: Date) -> WeatherForecast? {
        guard let forecast, forecast.data.language == language,
            point == nil || point == forecast.point,
            (0..<3600).contains(date.timeIntervalSince(forecast.fetched))
        else { return nil }
        return forecast.data
    }
}

final class WeatherRequest {
    let id = UUID()
    let connection: UUID
    var links: Set<Link>
    var waitingForAccount = false
    let deadline = SessionDeadline()
    var fetch: Task<Void, Never>?

    init(connection: UUID, link: Link) {
        self.connection = connection
        links = [link]
    }

    deinit { fetch?.cancel() }
}

extension GlassesRuntime {
    func requestCurrentWeather(on link: Link) {
        guard let device, device.isReady else { return }
        if let weatherRequest {
            weatherRequest.links.insert(link)
            return
        }
        let operation = WeatherRequest(connection: device.id, link: link)
        weatherRequest = operation
        operation.deadline.arm(after: .seconds(60)) { [weak self, id = operation.id] in
            await self?.weatherTimedOut(id)
        }
        if state.account.email == nil, restoringAccount {
            operation.waitingForAccount = true
        } else {
            locateForWeather(operation)
        }
    }

    func resumeWeatherAfterRestore() {
        guard let weatherRequest, weatherRequest.waitingForAccount else { return }
        weatherRequest.waitingForAccount = false
        locateForWeather(weatherRequest)
    }

    private func locateForWeather(_ operation: WeatherRequest) {
        guard state.account.email != nil else {
            stopWeatherRequest("Sign in to RayNeo for local weather.")
            return
        }
        guard let deadline = operation.deadline.end, .now < deadline else {
            weatherUnavailable()
            return
        }
        if weatherCache.location?.isCurrent(at: .now) != true { weatherCache.location = nil }
        // Check iOS authorization even when we can reuse a recent fix.
        request(.weatherLocation(operation.id, weatherCache.location, deadline: deadline))
    }

    private var weatherLanguage: String {
        let locale = state.info.language.map { Locale(identifier: $0) } ?? Locale.current
        return locale.language.languageCode?.identifier ?? "en"
    }

    func receiveWeatherLocation(_ update: WeatherLocationEvent, id: UUID) {
        guard let operation = weatherRequest, operation.id == id, operation.connection == device?.id else { return }
        if case .needsPermission = update {
            // A previous Allow Once grant may have expired.
            weatherCache = WeatherCache()
            return
        }
        if case .denied = update {
            weatherCache = WeatherCache()
            stopWeatherRequest("Allow location access in Settings to get local weather.")
            return
        }
        guard let end = operation.deadline.end else { return }
        let now = Date.now
        guard ContinuousClock.now < end, case .fix(let fix) = update, fix.isCurrent(at: now) else {
            weatherUnavailable()
            return
        }
        operation.deadline.cancel()
        weatherCache.location = fix
        let language = weatherLanguage
        if let cached = weatherCache.forecast(for: fix.point, language: language, at: now) {
            sendWeather(cached)
            return
        }
        weatherCache.forecast = nil
        operation.fetch = Task { [weak self, cloud] in
            do {
                try Task.checkCancellation()
                let data = try await cloud.weather(at: fix.point, language: language)
                await self?.receivedWeather(data, point: fix.point, id: id)
            } catch {
                guard !Task.isCancelled else { return }
                if await self?.handleAccountExpiry(error) == true { return }
                await self?.weatherFailed(error, id: id)
            }
        }
    }

    private func receivedWeather(_ data: WeatherForecast, point: GeoPoint, id: UUID) {
        guard weatherRequest?.id == id, weatherRequest?.connection == device?.id else { return }
        weatherCache.forecast = (point, data, .now)
        sendWeather(data)
        publish()
    }

    private func weatherFailed(_ error: Error, id: UUID) {
        guard weatherRequest?.id == id else { return }
        let detail = (error as? CloudError).map { " " + $0.localizedDescription } ?? ""
        stopWeatherRequest("Couldn’t get local weather." + detail)
        publish()
    }

    private func weatherTimedOut(_ id: UUID) {
        guard !Task.isCancelled, weatherRequest?.id == id else { return }
        weatherUnavailable()
        publish()
    }

    private func weatherUnavailable() {
        if let cached = weatherCache.forecast(for: nil, language: weatherLanguage, at: .now) {
            sendWeather(cached)
        } else {
            stopWeatherRequest("Couldn’t get local weather. Open ReiNeo and check Location Services.")
        }
    }

    private func sendWeather(_ data: WeatherForecast) {
        guard let operation = weatherRequest else { return }
        do {
            let message = try DashboardWire.currentWeather(data)
            for link in operation.links {
                guard send(15, message.encoded, on: link) != nil else { throw WireError.unsupported }
            }
            stopWeatherRequest()
        } catch {
            stopWeatherRequest("Couldn’t send local weather to your glasses.")
        }
    }

    func stopWeatherRequest(_ issue: String? = nil) {
        if let weatherRequest { request(.stopWeatherLocation(weatherRequest.id)) }
        weatherRequest = nil
        state.dashboard.weatherIssue = issue
    }

    func resetWeather() {
        stopWeatherRequest()
        weatherCache = WeatherCache()
    }
}

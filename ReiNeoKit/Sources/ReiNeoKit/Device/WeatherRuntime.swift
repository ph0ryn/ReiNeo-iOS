import Foundation

struct WeatherLocation: Sendable {
    let point: GeoPoint
    let time: Date

    func isCurrent(at date: Date) -> Bool {
        (0..<1800).contains(date.timeIntervalSince(time))
    }
}

enum WeatherLocationEvent: Sendable {
    case locating
    case fix(WeatherLocation)
    case needsPermission
    case unavailable
    case denied
}

struct WeatherCache {
    static let lifetime: TimeInterval = 3600
    var location: WeatherLocation?
    var needsLocationRefresh = false
    var forecast: (point: GeoPoint, data: WeatherForecast, fetched: Date)?

    func forecast(for point: GeoPoint?, language: String, at date: Date) -> WeatherForecast? {
        guard let forecast, forecast.data.language == language,
            point == nil || point == forecast.point,
            (0..<Self.lifetime).contains(date.timeIntervalSince(forecast.fetched))
        else { return nil }
        return forecast.data
    }
}

final class WeatherRequest {
    let id = UUID()
    let connection: UUID
    var links: Set<Link>
    var waitingForAccount = false
    var locating = false
    let deadline = SessionDeadline()
    var fetch: Task<Void, Never>?

    init(connection: UUID, link: Link) {
        self.connection = connection
        links = [link]
    }

    deinit { fetch?.cancel() }
}

extension GlassesRuntime {
    var weatherOnline: Bool { networkOnline != false }

    func startWeatherSync() {
        guard state.connection.ready, state.account.email != nil else { return }
        syncingWeather = true
        updateNetworkMonitoring()
        if state.dashboard.layout == nil { refreshDashboard() }
        pushCurrentWeather()
    }

    func pushCurrentWeather() {
        guard state.account.email != nil, !state.unlinking, weatherOnline else { return }
        requestCurrentWeather(on: .ble)
    }

    func refreshWeatherIfNeeded(at date: Date = .now) {
        guard !Task.isCancelled else { return }
        if state.dashboard.weatherIssue == nil, !weatherCache.needsLocationRefresh,
            weatherCache.forecast(for: nil, language: weatherLanguage, at: date) != nil
        {
            return
        }
        pushCurrentWeather()
    }

    private func scheduleWeatherRefresh() {
        weatherRefresh.arm(after: .seconds(WeatherCache.lifetime)) { [weak self] in
            await self?.refreshWeatherIfNeeded()
        }
    }

    func weatherNetworkChanged(_ online: Bool) {
        if online {
            pushCurrentWeather()
        } else if weatherRequest?.fetch != nil {
            stopWeatherRequest("Connect to the internet to get local weather.")
        }
    }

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
        startWeatherSync()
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
            weatherTimedOut(operation.id)
            return
        }
        let recent = weatherCache.location.flatMap { $0.isCurrent(at: .now) ? $0 : nil }
        request(.weatherLocation(operation.id, recent, deadline: deadline))
    }

    private var weatherLanguage: String {
        let locale = state.info.language.map { Locale(identifier: $0) } ?? Locale.current
        return locale.language.languageCode?.identifier ?? "en"
    }

    func receiveWeatherLocation(_ update: WeatherLocationEvent, id: UUID) {
        guard let operation = weatherRequest, operation.id == id, operation.connection == device?.id else { return }
        switch update {
        case .needsPermission:
            // A previous Allow Once grant may have expired.
            weatherCache = WeatherCache()
        case .denied:
            weatherCache = WeatherCache()
            stopWeatherRequest("Allow location access in Settings to get local weather.")
        case .locating:
            operation.locating = true
        case .fix(let fix):
            updateWeather(operation, fix: fix)
        case .unavailable:
            updateWeather(operation, fix: nil)
        }
    }

    private func updateWeather(_ operation: WeatherRequest, fix: WeatherLocation?) {
        guard let end = operation.deadline.end else { return }
        operation.deadline.cancel()
        let now = Date.now
        let point: GeoPoint
        if let fix, ContinuousClock.now < end, fix.isCurrent(at: now) {
            weatherCache.location = fix
            weatherCache.needsLocationRefresh = false
            point = fix.point
        } else if let previous = weatherCache.location, previous.time <= now {
            weatherCache.needsLocationRefresh = true
            point = previous.point
            log("Weather is using the last known location because a new fix was unavailable.")
        } else {
            stopWeatherRequest("Couldn’t get local weather. Open ReiNeo and check Location Services.")
            return
        }
        let language = weatherLanguage
        if let cached = weatherCache.forecast(for: point, language: language, at: now) {
            sendWeather(cached)
            return
        }
        weatherCache.forecast = nil
        guard weatherOnline else {
            stopWeatherRequest("Connect to the internet to get local weather.")
            return
        }
        operation.fetch = Task { [weak self, cloud, id = operation.id] in
            do {
                try Task.checkCancellation()
                let data = try await cloud.weather(at: point, language: language)
                await self?.receivedWeather(data, point: point, id: id)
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
        scheduleWeatherRefresh()
        sendWeather(data)
        publish()
    }

    private func weatherFailed(_ error: Error, id: UUID) {
        guard weatherRequest?.id == id else { return }
        let detail = (error as? CloudError).map { " " + $0.localizedDescription } ?? ""
        stopWeatherRequest("Couldn’t get local weather." + detail)
        publish()
    }

    func weatherTimedOut(_ id: UUID) {
        guard !Task.isCancelled, let operation = weatherRequest, operation.id == id else { return }
        if operation.locating {
            updateWeather(operation, fix: nil)
        } else {
            stopWeatherRequest("Couldn’t confirm location access. Open ReiNeo to update local weather.")
        }
        publish()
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
        if let issue {
            log(issue)
            if weatherOnline, state.account.email != nil { scheduleWeatherRefresh() }
        }
    }

    func resetWeather() {
        syncingWeather = false
        updateNetworkMonitoring()
        stopWeatherRequest()
        weatherRefresh.cancel()
        weatherCache = WeatherCache()
    }
}

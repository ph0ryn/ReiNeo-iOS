import Foundation

public struct DashboardState: Sendable, Equatable {
    public enum Phase: Sendable, Equatable { case idle, loading, saving }
    public internal(set) var phase: Phase = .idle
    public internal(set) var layout: DashboardLayout?
    public internal(set) var issue: String?
    public internal(set) var clockIssue: String?
    public internal(set) var weatherIssue: String?
}

final class DashboardRequest {
    enum Step {
        case reading
        case checking(DashboardLayout)
        case writing(DashboardLayout)
        case verifying(DashboardLayout)
    }

    let step: Step
    var deadline: Task<Void, Never>?

    init(_ step: Step) { self.step = step }
    deinit { deadline?.cancel() }
}

extension GlassesRuntime {
    public func refreshDashboard() {
        guard state.connection.ready, dashboardRequest == nil else { return }
        requestDashboard(.reading)
        publish()
    }

    public func saveDashboard(_ changes: DashboardLayout, replacing original: DashboardLayout) {
        guard dashboardRequest == nil, state.connection.ready else { return }
        defer { publish() }
        guard state.dashboard.layout == original else {
            state.dashboard.issue = "The dashboard changed. Review the current layout before saving."
            return
        }
        var layout = original
        layout.style = changes.style
        layout.enabled = changes.enabled
        layout.widgets = changes.widgets
        guard !original.matches(layout) else { return }
        do { _ = try DashboardWire.update(layout) } catch {
            state.dashboard.issue = "This widget layout isn’t supported. Review your clocks and widgets."
            return
        }
        requestDashboard(.checking(layout))
    }

    private func requestDashboard(_ step: DashboardRequest.Step) {
        let operation = DashboardRequest(step)
        dashboardRequest = operation
        state.dashboard.issue = nil
        state.dashboard.phase = .saving
        do {
            let message: Message
            if case .writing(let draft) = step {
                message = try DashboardWire.update(draft)
            } else {
                if case .reading = step { state.dashboard.phase = .loading }
                message = try DashboardWire.query()
            }
            guard send(15, message.encoded) != nil else { throw WireError.unsupported }
        } catch {
            completeDashboard("Couldn’t send the dashboard request to your glasses.")
            return
        }
        operation.deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            await self?.dashboardTimedOut()
        }
    }

    private func dashboardTimedOut() {
        guard !Task.isCancelled, let dashboardRequest else { return }
        if case .writing(let draft) = dashboardRequest.step {
            // A missing response is ambiguous. Only re-read, never retransmit a write.
            requestDashboard(.verifying(draft))
        } else {
            completeDashboard("Your glasses didn’t confirm the dashboard. Refresh to check the current layout.")
        }
        publish()
    }

    func receiveDashboard(_ message: Message, on link: Link) throws {
        let body = try message.object()
        switch body["cmd"] as? String {
        case "dashboard_config":
            let layout: DashboardLayout
            do { layout = try DashboardLayout(message) } catch {
                if dashboardRequest != nil {
                    completeDashboard("Couldn’t read the full dashboard from your glasses.")
                }
                throw error
            }
            let previous = state.dashboard.layout
            switch dashboardRequest?.step {
            case .checking(let draft):
                guard layout == previous else {
                    state.dashboard.layout = layout
                    completeDashboard("The dashboard changed on your glasses. Review it before saving.")
                    return
                }
                requestDashboard(.writing(draft))
            case .writing:
                // A report can precede the response to the write. Verify with a fresh read.
                return
            case .verifying(let draft):
                state.dashboard.layout = layout
                guard layout.matches(draft) else {
                    completeDashboard("Your glasses reported a different layout. Check the current dashboard.")
                    return
                }
                if layout.enabled, layout.widgets.contains(where: { $0.zone != nil }) {
                    pendingClock = pendingClock ?? link
                }
                completeDashboard()
            case .reading, nil:
                state.dashboard.layout = layout
                completeDashboard()
            }
        case "dashboard_update":
            guard case .writing(let draft) = dashboardRequest?.step else { return }
            guard let payload = try body.nested("payload") else { throw WireError.malformed }
            let result = try payload.dashboardCode()
            if result == 0 {
                requestDashboard(.verifying(draft))
            } else {
                completeDashboard("Your glasses declined this layout (code \(result)).")
            }
        case "current_weather_request":
            requestCurrentWeather(on: link)
        case "current_weather_update":
            guard let payload = try body.nested("payload") else { throw WireError.malformed }
            let result = try payload.dashboardCode()
            state.dashboard.weatherIssue =
                result == 0 ? nil : "Your glasses declined the weather update (code \(result))."
        case "clock_request":
            pendingClock = link
            guard dashboardRequest == nil else { return }
            if state.dashboard.layout == nil { requestDashboard(.reading) } else { sendClocksIfRequested() }
        case "clock_update":
            guard let payload = try body.nested("payload") else { throw WireError.malformed }
            let result = try payload.dashboardCode()
            state.dashboard.clockIssue =
                result == 0 ? nil : "Your glasses declined the clock update (code \(result))."
        default: break
        }
    }

    private func sendClocksIfRequested() {
        guard let link = pendingClock else { return }
        pendingClock = nil
        guard let layout = state.dashboard.layout, layout.enabled, layout.canEditClocks,
            layout.widgets.contains(where: { $0.zone != nil })
        else { return }
        do {
            let clocks = try DashboardWire.clocks(layout)
            guard send(15, clocks.encoded, on: link) != nil else { throw WireError.unsupported }
            state.dashboard.clockIssue = nil
        } catch {
            state.dashboard.clockIssue = "Couldn’t update World Clock."
        }
    }

    private func completeDashboard(_ issue: String? = nil) {
        dashboardRequest = nil
        state.dashboard.phase = .idle
        state.dashboard.issue = issue
        if issue == nil {
            sendClocksIfRequested()
            pushCurrentWeather()
        } else {
            pendingClock = nil
        }
    }

    func disconnectDashboard() {
        dashboardRequest = nil
        pendingClock = nil
        resetWeather()
        state.dashboard = DashboardState()
    }
}

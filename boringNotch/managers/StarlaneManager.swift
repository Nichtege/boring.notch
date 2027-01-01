//
//  StarlaneManager.swift
//  boringNotch
//
//  Reads the status of the Starlane dashboard (GET /api/notch) over Tailscale.
//  This status is read-only; the one thing the notch sends is what you type into the Atlas line (AtlasPrompt.swift).
//

import AppKit
import Combine
import Defaults
import Security
import SwiftUI

struct StarlaneSummary: Decodable, Equatable {
    struct Terminal: Decodable, Equatable {
        let id: String?
        let name: String
        let state: String

        /// Names can repeat: the server's numbering starts over with it, while restored terminals keep theirs.
        var identity: String {
            id ?? name
        }
    }

    struct LimitWindow: Decodable, Equatable {
        let window: String
        let usedPercent: Double
        let resetsAt: Double

        enum CodingKeys: String, CodingKey {
            case window
            case usedPercent = "used_percent"
            case resetsAt = "resets_at"
        }

        var shortName: String {
            if window.contains("five") { return "5 h" }
            if window.contains("seven") { return "7 d" }
            return window
        }
    }

    struct Deadline: Decodable, Equatable {
        let title: String
        let date: String
    }

    let busy: Int
    let needs: Int
    let paused: Int
    let limited: Int
    let terminals: [Terminal]
    let nextDeadline: Deadline?
    let limit: [LimitWindow]?
    /// Server warnings. Older servers don't send them.
    let alerts: [StarlaneAlert]

    enum CodingKeys: String, CodingKey {
        case busy, needs, paused, limited, terminals, limit, alerts
        case nextDeadline = "next_deadline"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        busy = try container.decode(Int.self, forKey: .busy)
        needs = try container.decode(Int.self, forKey: .needs)
        paused = try container.decode(Int.self, forKey: .paused)
        limited = try container.decode(Int.self, forKey: .limited)
        terminals = try container.decode([Terminal].self, forKey: .terminals)
        nextDeadline = try container.decodeIfPresent(Deadline.self, forKey: .nextDeadline)
        // A limit that can't be read shouldn't cost the whole tab
        limit = try? container.decode([LimitWindow].self, forKey: .limit)
        alerts = ((try? container.decode([LossyAlert].self, forKey: .alerts)) ?? []).compactMap(\.alert)
    }

    var needing: [Terminal] {
        terminals.filter { $0.state == "needs" }
    }
}

enum StarlaneStatus: Equatable {
    case notConfigured
    case paused
    case connecting
    case connected
    case unreachable
    case rejected
    case serverOutdated
}

/// The server address and phone key, kept only in the macOS keychain.
enum StarlaneKeychain {
    private static let service = "com.nichtege.boringnotch.starlane"

    static func read(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func write(_ value: String, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let data = Data(value.utf8)
        let updated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard updated == errSecItemNotFound else { return updated == errSecSuccess }

        var newItem = query
        newItem[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        newItem[kSecValueData as String] = data
        return SecItemAdd(newItem as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

@MainActor
final class StarlaneManager: NSObject, ObservableObject, URLSessionTaskDelegate {
    static let shared = StarlaneManager()

    @Published private(set) var summary: StarlaneSummary?
    @Published private(set) var status: StarlaneStatus = .notConfigured
    @Published private(set) var newlyNeedingName: String = ""

    private let pollInterval: Duration = .seconds(30)
    // One failed request (a moment without network) shouldn't make the tab flicker
    private let failuresBeforeHiding = 3
    private var failures = 0
    private var pollTask: Task<Void, Never>?
    private var enabledCancellable: AnyCancellable?
    private var knownNeeds: Set<String>?
    private var shownAlertKeys = StarlaneAlertKeys.load()
    private var silence = ServerSilenceTracker()
    private var lastWake: Date?
    private var wakeObserver: NSObjectProtocol?

    private lazy var session = makeSession(requestTimeout: 10, resourceTimeout: 15)

    /// No disk cache, no cookies, and (see below) no redirects: this session carries the key and the token.
    func makeSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    var hasCredentials: Bool {
        StarlaneKeychain.read("address") != nil && StarlaneKeychain.read("key") != nil
    }

    var savedAddress: String {
        StarlaneKeychain.read("address") ?? ""
    }

    private override init() {
        super.init()
        enabledCancellable = Defaults.publisher(.starlaneEnabled, options: [])
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.restart() }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.lastWake = Date() }
        }
        restart()
    }

    // MARK: - Settings
    /// Accepts the bare name, an https address or the whole phone link (then the key comes with it).
    static func parse(address: String, key: String) -> (host: String, key: String)? {
        let original = address.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = original.lowercased()
        var key = key.trimmingCharacters(in: .whitespacesAndNewlines)

        if let components = URLComponents(string: original), components.scheme != nil {
            guard components.scheme?.lowercased() == "https", components.port == nil,
                  let host = components.host else { return nil }
            text = host.lowercased()
            if key.isEmpty, let fromLink = components.queryItems?.first(where: { $0.name == "k" })?.value {
                key = fromLink
            }
        }

        let hostPattern = #"^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+\.ts\.net\z"#
        let keyPattern = #"^[A-Za-z0-9_-]{32,64}\z"#
        guard text.range(of: hostPattern, options: .regularExpression) != nil,
              key.range(of: keyPattern, options: .regularExpression) != nil else { return nil }
        return (text, key)
    }

    func save(host: String, key: String) -> Bool {
        guard StarlaneKeychain.write(host, account: "address"),
              StarlaneKeychain.write(key, account: "key") else { return false }
        AtlasChat.shared.forgetServer()
        restart()
        return true
    }

    func removeCredentials() {
        StarlaneKeychain.delete("address")
        StarlaneKeychain.delete("key")
        AtlasChat.shared.forgetServer()
        restart()
    }

    /// With a terminal's id, the dashboard opens right at that terminal.
    func openDashboard(terminal: String? = nil) {
        guard let host = StarlaneKeychain.read("address"), let key = StarlaneKeychain.read("key"),
              var components = URLComponents(string: "https://\(host)/") else { return }
        components.queryItems = [URLQueryItem(name: "k", value: key)]
        if let terminal, terminal.range(of: #"^[a-f0-9]{8}\z"#, options: .regularExpression) != nil {
            components.fragment = "terminals:\(terminal)"
        }
        if let url = components.url {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Polling
    private func restart() {
        pollTask?.cancel()
        pollTask = nil
        silence.reset()
        clear()

        guard hasCredentials else {
            status = .notConfigured
            return
        }
        guard Defaults[.starlaneEnabled] else {
            status = .paused
            return
        }

        status = .connecting
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.fetch()
                guard let interval = self?.pollInterval else { return }
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func clear() {
        failures = 0
        knownNeeds = nil
        summary = nil
        if BoringViewCoordinator.shared.currentView == .starlane {
            BoringViewCoordinator.shared.currentView = .home
        }
    }

    func url(_ path: String) -> URL? {
        StarlaneKeychain.read("address").flatMap { URL(string: "https://\($0)\(path)") }
    }

    private func fetch() async {
        guard let key = StarlaneKeychain.read("key"), let url = url("/api/notch") else {
            clear()
            status = .notConfigured
            return
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(key, forHTTPHeaderField: "X-AOS-Key")

        do {
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled else { return }
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200:
                apply(try JSONDecoder().decode(StarlaneSummary.self, from: data))
            case 401, 403:
                silence.reset()
                clear()
                status = .rejected
            case 404:
                silence.reset()
                clear()
                status = .serverOutdated
            default:
                failed(.silent)
            }
        } catch {
            guard !Task.isCancelled else { return }
            failed(ServerSilenceTracker.outcome(for: error))
        }
    }

    private func apply(_ newSummary: StarlaneSummary) {
        failures = 0
        _ = silence.record(.success, now: Date(), lastWake: lastWake)
        showNewAlerts(newSummary.alerts)
        if status != .connected {
            status = .connected
        }

        // Known means it had its banner. So one held by a focus session, or a second new one in this poll, comes with a later poll
        let needs = Set(newSummary.needing.map(\.identity))
        var known = (knownNeeds ?? needs).intersection(needs)
        if !FocusTimer.shared.holdsBanners, let new = newSummary.needing.first(where: { !known.contains($0.identity) }) {
            known.insert(new.identity)
            newlyNeedingName = new.name
            if Defaults[.starlaneBanner] {
                BoringViewCoordinator.shared.toggleExpandingView(status: true, type: .starlane)
            }
        }
        knownNeeds = known

        if summary != newSummary {
            withAnimation(.smooth) {
                summary = newSummary
            }
        }
    }

    /// Each new alert key gets one card. Only keys are remembered, never the text.
    private func showNewAlerts(_ alerts: [StarlaneAlert]) {
        // A focus session holds the cards back, so they come with a later poll
        let held = FocusTimer.shared.holdsBanners
        let (fresh, remembered) = StarlaneAlertKeys.diff(current: alerts, shown: shownAlertKeys)
        var shown = remembered
        if !held {
            for alert in fresh {
                shown.insert(alert.key)
                SystemNotificationManager.shared.showLocalCard(title: alert.text, warning: alert.isWarning)
            }
        }
        if shown != shownAlertKeys {
            shownAlertKeys = shown
            StarlaneAlertKeys.save(shown)
        }
    }

    private func failed(_ outcome: ServerSilenceTracker.Outcome) {
        if silence.record(outcome, now: Date(), lastWake: lastWake) {
            SystemNotificationManager.shared.showLocalCard(
                title: String(localized: "Starlane-Server antwortet seit 15 min nicht"), warning: true
            )
        }
        failures += 1
        if status != .unreachable {
            status = .unreachable
        }
        if failures >= failuresBeforeHiding {
            clear()
        }
    }

    // The key travels in a header, so never follow a redirect to another address
    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

// MARK: - Server alerts
// The pure parts: which alert keys are new, and when the server has been silent too long. No text is kept or logged.

struct StarlaneAlert: Decodable, Equatable, Identifiable {
    let level: String
    let key: String
    let text: String
    let since: String?

    var id: String { key }
    var isWarning: Bool { level == "warn" }
}

/// Decodes one entry or nothing, so a single odd alert doesn't cost the others.
struct LossyAlert: Decodable {
    let alert: StarlaneAlert?
    init(from decoder: Decoder) throws {
        alert = try? StarlaneAlert(from: decoder)
    }
}

enum StarlaneAlertKeys {
    private static let defaultsKey = "starlaneShownAlertKeys"

    static func load() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
    }

    static func save(_ keys: Set<String>) {
        UserDefaults.standard.set(Array(keys).sorted(), forKey: defaultsKey)
    }

    /// `fresh` are the alerts that haven't had their card yet; `stillShown` is what to remember.
    /// A key that was gone from one poll is forgotten, so it gets a card again when it comes back.
    static func diff(current: [StarlaneAlert], shown: Set<String>) -> (fresh: [StarlaneAlert], stillShown: Set<String>) {
        let currentKeys = Set(current.map(\.key))
        return (current.filter { !shown.contains($0.key) }, shown.intersection(currentKeys))
    }
}

/// Counts how long the server has been unreachable while the tailnet was probably up.
struct ServerSilenceTracker {
    enum Outcome {
        case success
        /// The server or the path to it didn't answer (timeout, refused, a server error).
        case silent
        /// No tailnet, no name for the host, no network: stay quiet.
        case tailscaleOff
    }

    static let limit: TimeInterval = 15 * 60

    private(set) var silentSince: Date?
    private(set) var hasWarned = false

    mutating func reset() {
        silentSince = nil
        hasWarned = false
    }

    /// True once per outage, when the card should show.
    mutating func record(_ outcome: Outcome, now: Date, lastWake: Date?) -> Bool {
        switch outcome {
        case .success, .tailscaleOff:
            reset()
            return false
        case .silent:
            // After a wake the clock starts again, as the network needs a while to come back
            if silentSince == nil { silentSince = now }
            if let lastWake, let start = silentSince, lastWake > start { silentSince = lastWake }
            guard !hasWarned, let silentSince, now.timeIntervalSince(silentSince) >= Self.limit else { return false }
            hasWarned = true
            return true
        }
    }

    static func outcome(for error: Error) -> Outcome {
        guard let code = (error as? URLError)?.code else { return .silent }
        switch code {
        case .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet, .internationalRoamingOff,
             .dataNotAllowed, .networkConnectionLost:
            return .tailscaleOff
        default:
            return .silent
        }
    }
}

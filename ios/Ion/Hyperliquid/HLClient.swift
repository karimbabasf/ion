import Foundation
import OSLog

enum HLClientError: Error, LocalizedError {
    case notConnected
    /// The frame never went out (the socket was already closed). Nothing reached the venue.
    case sendFailed
    /// No answer in time. The action may still have reached the venue.
    case noAnswer
    /// The socket dropped with the action in flight. It may still have reached the venue.
    case connectionLost
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .notConnected, .sendFailed: "Not connected to Hyperliquid."
        case .noAnswer: "No answer from Hyperliquid in 5 seconds. Check Positions before you retry."
        case .connectionLost: "The connection dropped mid-order. Check Positions before you retry."
        case .http(let code): "Hyperliquid answered HTTP \(code)."
        }
    }

    var isAmbiguous: Bool {
        switch self {
        case .noAnswer, .connectionLost: true
        case .notConnected, .sendFailed, .http: false
        }
    }
}

let hlLog = Logger(subsystem: "com.karimbabasf.ion", category: "hyperliquid")

/// HTTPS for info requests, and for actions when the socket is down.
enum HLHTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.waitsForConnectivity = false
        config.httpAdditionalHeaders = ["Content-Type": "application/json"]
        return URLSession(configuration: config)
    }()

    private static func post(_ url: URL, _ body: MsgValue) async throws -> Any {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body.json
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        guard (200..<300).contains(code) else {
            if let text = parsed as? String { return ["status": "err", "response": text] }
            throw HLClientError.http(code)
        }
        return parsed as Any
    }

    static func exchange(_ payload: MsgValue) async throws -> ExchangeOutcome {
        do {
            return HLParse.exchange(try await post(HLNetwork.current.exchangeURL, payload))
        } catch let error as URLError where error.code == .timedOut {
            throw HLClientError.noAnswer
        }
    }

    static func marketsAndPrevDay() async throws -> (markets: [Market], prevDay: [String: Decimal]) {
        HLParse.previousDayPrices(try await post(HLNetwork.current.infoURL, .object(["type": .string("metaAndAssetCtxs")])))
    }

    static func clearinghouse(user: String) async throws -> (AccountSummary, [Position])? {
        HLParse.clearinghouse(try await post(HLNetwork.current.infoURL, .object(["type": .string("clearinghouseState"), "user": .string(user)])))
    }

    static func openOrders(user: String) async throws -> [OpenOrder] {
        HLParse.openOrders(try await post(HLNetwork.current.infoURL, .object(["type": .string("openOrders"), "user": .string(user)])))
    }

    static func leverage(user: String, coin: String) async throws -> LeverageSetting? {
        HLParse.leverage(try await post(HLNetwork.current.infoURL, .object(["type": .string("activeAssetData"), "user": .string(user), "coin": .string(coin)])))
    }

    /// Candles for the chart; read only. `interval` is the venue's name ("1m", "15m", "1d").
    static func candles(coin: String, interval: String, from start: Date, to end: Date) async throws -> [Candle] {
        let req = MsgValue.object(["coin": .string(coin), "interval": .string(interval),
                                   "startTime": .int(Int64(start.timeIntervalSince1970 * 1000)),
                                   "endTime": .int(Int64(end.timeIntervalSince1970 * 1000))])
        return HLParse.candles(try await post(HLNetwork.current.infoURL, .object(["type": .string("candleSnapshot"), "req": req])))
    }

    static func approvedAgents(user: String) async throws -> [String] {
        HLParse.agentAddresses(try await post(HLNetwork.current.infoURL, .object(["type": .string("extraAgents"), "user": .string(user)])))
    }
}

/// The one WebSocket: live mids, the account's positions and orders, and signed actions posted over
/// the same warm connection. Posting here skips a TLS handshake and an HTTP request per order, which
/// is most of what separates a fast tap from a slow one.
actor HLSocket {
    enum Event: Sendable {
        case connected(Bool)
        case mids([String: Decimal])
        case account(AccountSummary, [Position])
        case openOrders([OpenOrder])
        case assetContext(String, AssetContext)
    }

    private let session = URLSession(configuration: .default)
    private var task: URLSessionWebSocketTask?
    private var generation = 0
    private var isOpen = false
    private var running = false
    private var backoff: Duration = .milliseconds(500)
    private var user: String?
    private var coins: Set<String> = []
    private var coinsVersion = 0
    private var onEvent: @Sendable (Event) -> Void = { _ in }
    private var pending: [Int: CheckedContinuation<ExchangeOutcome, Error>] = [:]
    private var timeouts: [Int: Task<Void, Never>] = [:]
    private var nextId = 1
    private var heartbeat: Task<Void, Never>?

    func start(user: String?, coin: String?, onEvent: @escaping @Sendable (Event) -> Void) {
        self.onEvent = onEvent
        self.user = user
        self.coins = coin.map { [$0] } ?? []
        running = true
        connect()
    }

    func setUser(_ address: String?) {
        guard address != user else { return }
        if let old = user { for sub in Self.userSubscriptions(old) { send(["method": "unsubscribe", "subscription": sub]) } }
        user = address
        if let address { for sub in Self.userSubscriptions(address) { send(["method": "subscribe", "subscription": sub]) } }
    }

    /// Live mark, funding and open interest for every coin the app watches: the one on screen and
    /// every coin with a position or a hidden stop (security review I6). `version` drops a call that
    /// arrives after a newer one.
    func setCoins(_ next: Set<String>, version: Int) {
        guard version > coinsVersion else { return }
        coinsVersion = version
        let change = Self.subscriptionChanges(from: coins, to: next)
        for c in change.remove { send(["method": "unsubscribe", "subscription": Self.coinSubscription(c)]) }
        for c in change.add { send(["method": "subscribe", "subscription": Self.coinSubscription(c)]) }
        coins = next
    }

    nonisolated static func subscriptionChanges(from old: Set<String>, to new: Set<String>) -> (add: [String], remove: [String]) {
        (new.subtracting(old).sorted(), old.subtracting(new).sorted())
    }

    /// Closes the socket for good (a network switch): no reconnect, and any action still waiting
    /// fails as possibly sent, never retried.
    func stop() {
        running = false
        generation += 1
        heartbeat?.cancel()
        heartbeat = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        isOpen = false
        for id in Array(pending.keys) { finish(id, .failure(HLClientError.connectionLost)) }
    }

    /// Reconnects if the socket died while the app was in the background.
    func ensureConnected() {
        guard running, !isOpen else { return }
        connect()
    }

    var connected: Bool { isOpen }

    /// Posts a signed action and waits for the venue's answer.
    func post(_ payload: MsgValue, timeout: Duration = .seconds(5)) async throws -> ExchangeOutcome {
        guard isOpen, let task else { throw HLClientError.notConnected }
        let id = nextId
        nextId += 1
        let text = MsgValue.object([
            "method": .string("post"), "id": .int(Int64(id)),
            "request": .object(["type": .string("action"), "payload": payload]),
        ]).jsonString
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            // The completion-handler send puts the frame on the wire without another actor hop.
            task.send(.string(text)) { [weak self] error in
                guard error != nil else { return }
                Task { await self?.finish(id, .failure(HLClientError.sendFailed)) }
            }
            timeouts[id] = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.finish(id, .failure(HLClientError.noAnswer))
            }
        }
    }

    // MARK: connection

    private static func userSubscriptions(_ user: String) -> [MsgValue] {
        [
            .object(["type": .string("clearinghouseState"), "user": .string(user)]),
            .object(["type": .string("openOrders"), "user": .string(user)]),
        ]
    }

    private static func coinSubscription(_ coin: String) -> MsgValue {
        .object(["type": .string("activeAssetCtx"), "coin": .string(coin)])
    }

    private func connect() {
        generation += 1
        let current = generation
        task?.cancel(with: .goingAway, reason: nil)
        let task = session.webSocketTask(with: HLNetwork.current.webSocketURL)
        self.task = task
        task.resume()
        send(["method": "subscribe", "subscription": .object(["type": .string("allMids")])])
        if let user { for sub in Self.userSubscriptions(user) { send(["method": "subscribe", "subscription": sub]) } }
        for coin in coins.sorted() { send(["method": "subscribe", "subscription": Self.coinSubscription(coin)]) }
        Task { await receiveLoop(task, generation: current) }
        heartbeat?.cancel()
        // The venue closes a socket that sends nothing for 60 seconds.
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                await self?.send(["method": "ping"])
            }
        }
    }

    private func send(_ message: KeyValuePairs<String, MsgValue>) {
        task?.send(.string(MsgValue.object(message).jsonString)) { _ in }
    }

    private func receiveLoop(_ task: URLSessionWebSocketTask, generation current: Int) async {
        while current == generation {
            do {
                let message = try await task.receive()
                guard current == generation else { return }
                if !isOpen {
                    isOpen = true
                    backoff = .milliseconds(500)
                    onEvent(.connected(true))
                }
                if case .string(let text) = message { handle(text) }
            } catch {
                guard current == generation else { return }
                dropped(error)
                return
            }
        }
    }

    private func dropped(_ error: Error) {
        hlLog.error("socket dropped: \(error.localizedDescription, privacy: .public)")
        isOpen = false
        onEvent(.connected(false))
        for id in Array(pending.keys) { finish(id, .failure(HLClientError.connectionLost)) }
        guard running else { return }
        let wait = backoff
        backoff = min(backoff * 2, .seconds(8))
        let current = generation
        Task { [weak self] in
            try? await Task.sleep(for: wait)
            await self?.reconnectIfStill(current)
        }
    }

    private func reconnectIfStill(_ current: Int) {
        guard current == generation, !isOpen, running else { return }
        connect()
    }

    private func finish(_ id: Int, _ result: Result<ExchangeOutcome, Error>) {
        timeouts.removeValue(forKey: id)?.cancel()
        guard let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(with: result)
    }

    // MARK: messages

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let channel = obj["channel"] as? String else { return }
        let payload = obj["data"]
        switch channel {
        case "post":
            guard let body = payload as? [String: Any], let id = HLParse.int64(body["id"]),
                  let response = body["response"] as? [String: Any] else { return }
            if response["type"] as? String == "error" {
                finish(Int(id), .success(.rejected(response["payload"] as? String ?? "Hyperliquid refused the request.")))
            } else {
                finish(Int(id), .success(HLParse.exchange(response["payload"])))
            }
        case "allMids":
            guard let mids = (payload as? [String: Any])?["mids"] as? [String: String] else { return }
            var out: [String: Decimal] = [:]
            out.reserveCapacity(mids.count)
            // Spot pairs ("@107") and outcome markets ("#1021") share the feed; perps have plain names.
            for (coin, px) in mids where !coin.hasPrefix("@") && !coin.hasPrefix("#") {
                if let value = Decimal(string: px, locale: HLWire.posix) { out[coin] = value }
            }
            onEvent(.mids(out))
        case "clearinghouseState":
            guard let body = payload as? [String: Any], body["user"] as? String == user?.lowercased() || user == nil,
                  let parsed = HLParse.clearinghouse(body["clearinghouseState"]) else { return }
            onEvent(.account(parsed.0, parsed.1))
        case "openOrders":
            onEvent(.openOrders(HLParse.openOrders(payload)))
        case "activeAssetCtx":
            guard let body = payload as? [String: Any], let name = body["coin"] as? String,
                  let ctx = HLParse.assetContext(body["ctx"]) else { return }
            onEvent(.assetContext(name, ctx))
        default:
            break
        }
    }
}

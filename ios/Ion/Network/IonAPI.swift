import Foundation

struct APIError: Error, LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// JSON over HTTP to Ion's own servers. A 4xx/5xx body `{error}` becomes the thrown message.
enum JSONHTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 330
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    static func get(_ base: URL, _ path: String) async throws -> [String: Any] {
        try await call(URLRequest(url: base.appending(path: path)))
    }

    static func post(_ base: URL, _ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: base.appending(path: path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await call(req)
    }

    private static func call(_ req: URLRequest) async throws -> [String: Any] {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw APIError(message: "Ion's server is not reachable (\(req.url?.host() ?? "")).")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) ?? [:]
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let text = (json as? [String: Any])?["error"] as? String ?? "HTTP \(code)"
            throw APIError(message: text)
        }
        if let object = json as? [String: Any] { return object }
        if let list = json as? [Any] { return ["list": list] }
        return [:]
    }
}

/// The G2 relayer: it submits stops, proxies the enclave and streams heartbeats. It never sees a
/// plaintext stop, and nothing it says about the watcher is trusted without the attestation.
enum RelayerAPI {
    static var base: URL { IonConfig.relayerURL }

    static func attest(nonce: Data) async throws -> Data {
        let r = try await JSONHTTP.post(base, "attest", ["nonce": nonce.hexString])
        guard let b64 = r["doc"] as? String, let doc = Data(base64Encoded: b64) else { throw APIError(message: "The watcher sent no attestation.") }
        return doc
    }

    static func tradeKey(_ req: TradeKeyRequest) async throws -> (address: String, doc: Data) {
        let r = try await JSONHTTP.post(base, "trade-key", [
            "client_pub": req.clientPublicKey.hexString, "box_nonce": req.boxNonce.hexString, "box": req.box.hexString,
        ])
        guard let address = r["address"] as? String, let b64 = r["doc"] as? String, let doc = Data(base64Encoded: b64) else {
            throw APIError(message: "The watcher sent no trading key.")
        }
        return (address, doc)
    }

    struct Placed { let sealed: Bool; let addSig: String?; let sealSig: String? }

    static func addStop(id: Data, ciphertext: ArciumCiphertext) async throws -> Placed {
        let r = try await JSONHTTP.post(base, "stops", [
            "id": id.hexString, "pubkey": ciphertext.publicKey.hexString, "nonce": String(ciphertext.nonce),
            "cts": ciphertext.ciphertexts.map(\.hexString),
        ])
        return Placed(sealed: r["sealed"] as? Bool ?? false, addSig: r["add_sig"] as? String, sealSig: r["seal_sig"] as? String)
    }

    static func cancelStop(id: Data, ciphertext: ArciumCiphertext) async throws -> Bool {
        let r = try await JSONHTTP.post(base, "stops/\(id.hexString)/cancel", [
            "pubkey": ciphertext.publicKey.hexString, "nonce": String(ciphertext.nonce), "ct": ciphertext.ciphertexts[0].hexString,
        ])
        return r["cancelled"] as? Bool ?? false
    }

    /// The retry when `POST /stops` stored the stop but its seal failed (relayer/API.md).
    static func seal(id: Data) async throws -> Bool {
        try await JSONHTTP.post(base, "stops/\(id.hexString)/seal", [:])["sealed"] as? Bool ?? false
    }

    /// Status of one stop account on chain as the relayer lists it ("pending", "live", "fired"), or nil.
    static func status(id: Data) async throws -> String? {
        let list = try await JSONHTTP.get(base, "stops")["list"] as? [[String: Any]] ?? []
        return list.first { ($0["id"] as? String) == id.hexString }?["status"] as? String
    }

    static func retire(id: Data) async throws {
        _ = try await JSONHTTP.post(base, "stops/\(id.hexString)/retire", [:])
    }

    enum Event: Sendable {
        case heartbeat(armed: Set<String>, watcherKey: String?)
        case fired(id: String, ok: Bool)
        case backstop(on: Bool)
        case backstopFired(ids: [String])
        case retired(id: String)
        /// The stream (re)connected; events sent while it was down are lost.
        case connected
    }

    /// The relayer's server-sent events, reconnecting until the task is cancelled.
    static func events() -> AsyncStream<Event> {
        AsyncStream { continuation in
            let task = Task {
                while !Task.isCancelled {
                    do {
                        let (bytes, _) = try await JSONHTTP.session.bytes(from: base.appending(path: "events"))
                        continuation.yield(.connected)
                        var name = "message"
                        for try await line in bytes.lines {
                            if line.hasPrefix("event:") { name = line.dropFirst(6).trimmingCharacters(in: .whitespaces); continue }
                            guard line.hasPrefix("data:"), let data = line.dropFirst(5).data(using: .utf8),
                                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                            if let event = parse(name, obj) { continuation.yield(event) }
                        }
                    } catch {}
                    try? await Task.sleep(for: .seconds(2))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func parse(_ name: String, _ d: [String: Any]) -> Event? {
        switch name {
        case "hb": return .heartbeat(armed: Set((d["stops"] as? [String]) ?? []), watcherKey: d["x25519"] as? String)
        case "fired": return (d["id"] as? String).map { .fired(id: $0, ok: d["ok"] as? Bool ?? false) }
        case "backstop": return .backstop(on: d["on"] as? Bool ?? false)
        case "backstop_fired": return .backstopFired(ids: d["ids"] as? [String] ?? [])
        case "retired": return (d["id"] as? String).map { .retired(id: $0) }
        default: return nil
        }
    }
}

/// The Shield bridge (test stand-in for the Shield relayer's API). It builds and fee-pays
/// transactions; the phone checks and signs them.
enum ShieldAPI {
    /// This network's bridge; a network without one has no Shield, so every call fails before it
    /// leaves the phone.
    static func base() throws -> URL {
        guard let url = IonConfig.shieldBridgeURL else { throw APIError(message: ShieldModel.offMessage) }
        return url
    }

    struct Prepared: Sendable { let txId: String; let message: Data }

    static func info() async throws -> [String: Any] { try await JSONHTTP.get(try base(), "info") }
    static func faucet(_ owner: Data) async throws { _ = try await JSONHTTP.post(try base(), "faucet", ["owner": owner.hexString]) }

    static func prepare(_ kind: String, _ body: [String: Any]) async throws -> Prepared {
        let r = try await JSONHTTP.post(try base(), "prepare/\(kind)", body)
        guard let id = r["tx_id"] as? String, let hex = r["message"] as? String, let message = try? Data(hex: hex) else {
            throw APIError(message: "The Shield relayer sent no transaction.")
        }
        return Prepared(txId: id, message: message)
    }

    static func submit(_ prepared: Prepared, signature: Data) async throws -> [String: Any] {
        try await JSONHTTP.post(try base(), "submit", ["tx_id": prepared.txId, "signature": signature.hexString])
    }

    static func closeCredit(_ body: [String: Any]) async throws -> [String: Any] {
        try await JSONHTTP.post(try base(), "close_credit", body)
    }
}

/// Reads accounts straight from this network's Solana cluster, for facts the relayer must not be
/// trusted to report.
enum SolanaRPC {
    static func account(_ address: String) async throws -> Data? {
        try await accountInfo(address)?.data
    }

    /// The account's data (or `slice` of it) and its owner program; nil when the account does not exist.
    static func accountInfo(_ address: String, slice: Range<Int>? = nil) async throws -> (data: Data, owner: String)? {
        var config: [String: Any] = ["encoding": "base64", "commitment": "confirmed"]
        if let slice { config["dataSlice"] = ["offset": slice.lowerBound, "length": slice.count] }
        var req = URLRequest(url: IonConfig.solanaRPC)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "getAccountInfo", "params": [address, config],
        ])
        let (data, _) = try await JSONHTTP.session.data(for: req)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = obj["result"] as? [String: Any] else { throw APIError(message: "Solana \(NetworkProfile.current.solanaCluster) did not answer.") }
        guard let value = result["value"] as? [String: Any] else { return nil }
        guard let pair = value["data"] as? [Any], let b64 = pair.first as? String, let raw = Data(base64Encoded: b64),
              let owner = value["owner"] as? String else {
            throw APIError(message: "Solana \(NetworkProfile.current.solanaCluster) sent an unreadable account.")
        }
        return (raw, owner)
    }

    /// Balance of an SPL token account in base units; 0 when the account does not exist yet.
    static func tokenAmount(_ address: String) async throws -> UInt64 {
        guard let info = try await accountInfo(address) else { return 0 }
        guard info.owner == IonConfig.Solana.tokenProgram, info.data.count >= 72 else {
            throw APIError(message: "That is not a token account on Solana.")
        }
        return info.data.subdata(in: 64..<72).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
    }
}

import Foundation

/// The network this process runs on, fixed at launch.
///
/// Testnet (Hyperliquid testnet, Solana devnet) is the default; mainnet trades real money. The
/// value is read once per process, from the launch argument `-ionNetwork` (UI tests) or the stored
/// choice, and never changes while the process runs. Switching saves the choice for the next launch
/// and asks the person to reopen Ion, so no process can sign for one network with another's keys,
/// hosts or chain values.
enum IonNetwork: String, CaseIterable, Sendable {
    case testnet, mainnet

    /// The stored choice. The one setting that is not kept per network.
    static let preferenceKey = "ion.network"
    static let launchArgument = "-ionNetwork"

    static let current = resolve(arguments: ProcessInfo.processInfo.arguments,
                                 stored: UserDefaults.standard.string(forKey: preferenceKey))

    /// The launch argument wins over the stored choice. Anything unknown reads as testnet, the
    /// network without money.
    static func resolve(arguments: [String], stored: String?) -> IonNetwork {
        if let i = arguments.firstIndex(of: launchArgument), i + 1 < arguments.count {
            return IonNetwork(rawValue: arguments[i + 1]) ?? .testnet
        }
        return stored.flatMap(IonNetwork.init(rawValue:)) ?? .testnet
    }

    /// Saves the network the next launch opens on. `current` keeps its value for this process.
    static func choose(_ network: IonNetwork) {
        UserDefaults.standard.set(network.rawValue, forKey: preferenceKey)
    }

    var profile: NetworkProfile { self == .mainnet ? .mainnet : .testnet }
    var storage: IonStorage { IonStorage(network: self) }
    var isMainnet: Bool { self == .mainnet }
    /// For people.
    var name: String { self == .mainnet ? "Mainnet" : "Testnet" }
}

/// Where a network keeps its state. Testnet uses the names Ion always used, so existing installs and
/// the end-to-end test keep working. Mainnet gets its own Keychain service (vault key and its Secure
/// Enclave handle, fast key, Shield secrets, position keys, stop records) and a `mainnet.` prefix on
/// every UserDefaults key and Documents file. All storage goes through here (a test checks the
/// sources), so no mainnet store can resolve to a testnet one.
struct IonStorage: Sendable, Equatable {
    let network: IonNetwork

    static var current: IonStorage { IonNetwork.current.storage }

    var keychainService: String {
        network == .testnet ? "com.karimbabasf.ion" : "com.karimbabasf.ion.mainnet"
    }

    func defaultsKey(_ name: String) -> String { scoped(name) }

    func documentsFile(_ name: String) -> URL { URL.documentsDirectory.appending(path: scoped(name)) }

    func string(_ name: String) -> String? { UserDefaults.standard.string(forKey: defaultsKey(name)) }

    func set(_ value: String?, for name: String) {
        if let value { UserDefaults.standard.set(value, forKey: defaultsKey(name)) } else { remove(name) }
    }

    func remove(_ name: String) { UserDefaults.standard.removeObject(forKey: defaultsKey(name)) }

    private func scoped(_ name: String) -> String { network == .testnet ? name : "mainnet." + name }
}

/// Every value that differs between networks, in one place. This is the only Swift file that names
/// the mainnet Hyperliquid host (a test enforces it). Values match G6's config/networks.json
/// (`devnet` is the app's testnet; the enclave-only `staging` profile is never used here).
struct NetworkProfile: Sendable {
    let network: IonNetwork
    let hyperliquid: HLNetwork
    let solanaCluster: String
    /// Public RPC for chain state the relayers must not be trusted to report.
    let solanaRPC: URL
    let stops: StopsDeployment
    let shield: ShieldDeployment

    static var current: NetworkProfile { IonNetwork.current.profile }

    static let testnet = NetworkProfile(
        network: .testnet,
        hyperliquid: HLNetwork(
            api: URL(string: "https://api.hyperliquid-testnet.xyz")!,
            app: URL(string: "https://app.hyperliquid-testnet.xyz")!,
            source: "b", chain: "Testnet", signatureChainId: 0x66eee),
        solanaCluster: "devnet",
        solanaRPC: URL(string: "https://api.devnet.solana.com")!,
        stops: StopsDeployment(
            programId: "BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU",
            mxeX25519: "d22d581b2b17fa2108f0a24b158610e79b0e29e2a13db9bda3c4e060d9d3587e",
            watcherPCRs: .production,
            relayer: URL(string: "http://127.0.0.1:8787")!),
        shield: ShieldDeployment(
            programId: "CGARbtNupMSdeCGT1qvULvRcaxmRqZPikhY9H6y6MHDY",
            mint: "6xrXy8HFMpp4ELfUidCjEASNcbGxLDBu5EBeBAUedLSR",
            pool: "BABEvc6k9nAGmKdfbSLk4kbajaCTnZKDd4n9GetcwLvf",
            inbox: "D1gPfBfGYgEgY6NAfmHxbGK1LDQieePHGR73YyCrxz6d",
            // `getMXEPublicKey` for the Shield program on cluster 456, read 2026-12-13.
            mxeX25519: "b6a40611f51244451cc40368d6c2bcbc4a8101f73a8f0105e5a53e72f9626f06",
            // The stand-in pool treasury on Hyperliquid testnet (shield/NOTES.md), pinned so the
            // bridge cannot redirect a return.
            treasury: "0x4d5f8dbf6fbe16b701f4580350a40d36fff8a5cc",
            bridge: URL(string: "http://127.0.0.1:8788")!,
            sizes: [100, 1_000, 10_000]))

    /// Hyperliquid mainnet is live. Hidden stops and Shield are wired to mainnet's program ids and
    /// stay off: networks.json has no MXE key for either, no watcher image is published for mainnet,
    /// and mainnet Shield runs the CCTP route, which has no stand-in treasury or bridge.
    static let mainnet = NetworkProfile(
        network: .mainnet,
        hyperliquid: HLNetwork(
            api: URL(string: "https://api.hyperliquid.xyz")!,
            app: URL(string: "https://app.hyperliquid.xyz")!,
            source: "a", chain: "Mainnet", signatureChainId: 0xa4b1),
        solanaCluster: "mainnet-beta",
        solanaRPC: URL(string: "https://api.mainnet-beta.solana.com")!,
        stops: StopsDeployment(
            programId: "ASBMKAvf1TUFLTGYreLryBrcr2irVg582y2hqNy2xGtn",
            mxeX25519: nil,
            watcherPCRs: nil,
            relayer: URL(string: "http://127.0.0.1:8791")!),
        shield: ShieldDeployment(
            programId: "8e3gX4foSEe8nz3N3TCPU5h6dU2RqDZUyr9yhoPWpooc",
            mint: "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v",
            pool: nil, inbox: nil, mxeX25519: nil, treasury: nil, bridge: nil,
            sizes: [100, 1_000, 10_000]))
}

/// The hidden-stop program on one network. Off until its MXE key and a published watcher image
/// are both pinned: without them a stop could only be encrypted to nothing or sealed to an enclave
/// the phone cannot check.
struct StopsDeployment: Sendable {
    let programId: String
    let mxeX25519: String?
    /// The watcher image's measurements, as shipped in the app. Nil until one is published.
    let watcherPCRs: WatcherPCRs?
    /// The relayer API (an ssh tunnel to the host in tests; port from networks.json).
    let relayer: URL

    var isLive: Bool { mxeX25519 != nil && watcherPCRs.map { !$0.isPlaceholder } == true }

    /// The Config account: PDA("config") of the program.
    func configAddress() throws -> String {
        Base58.encode(try SolanaPDA.find(seeds: [Data("config".utf8)], programId: try Base58.decode(programId)).address)
    }
}

/// Ion Shield on one network. `live` is nil while any piece the phone needs is missing.
struct ShieldDeployment: Sendable {
    let programId: String
    let mint: String
    let pool: String?
    let inbox: String?
    let mxeX25519: String?
    let treasury: String?
    /// The Shield bridge (`ios/bridge/run.sh`, test only).
    let bridge: URL?
    /// Funding set sizes in USDC (Pool.sizes).
    let sizes: [Decimal]

    var live: ShieldConfig? {
        guard let pool, let inbox, let mxeX25519, let treasury, bridge != nil else { return nil }
        return ShieldConfig(programId: programId, mint: mint, pool: pool, inbox: inbox, mxeX25519: mxeX25519, treasury: treasury)
    }
}

/// The Shield values a live deployment pins. The phone encrypts only to `mxeX25519`, signs only
/// slot instructions naming `pool`, and returns funds only to `treasury`.
struct ShieldConfig: Sendable, Equatable {
    let programId: String
    let mint: String
    let pool: String
    let inbox: String
    let mxeX25519: String
    let treasury: String
}

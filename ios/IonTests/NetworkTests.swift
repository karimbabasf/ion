import Foundation
import Testing
@testable import Ion

/// The network setting: testnet by default, one network per process, every per-network value from
/// NetworkProfile and equal to G6's config/networks.json, and no store or value shared across.
struct NetworkTests {
    private let testnet = NetworkProfile.testnet
    private let mainnet = NetworkProfile.mainnet

    // MARK: choosing the network

    @Test func defaultIsTestnet() {
        #expect(IonNetwork.resolve(arguments: [], stored: nil) == .testnet)
        #expect(IonNetwork.resolve(arguments: ["Ion"], stored: "something else") == .testnet)
        #expect(IonNetwork.resolve(arguments: ["Ion"], stored: "Mainnet") == .testnet, "names are exact")
        #expect(IonNetwork.resolve(arguments: [], stored: "mainnet") == .mainnet)
        #expect(IonNetwork.resolve(arguments: [], stored: "testnet") == .testnet)
    }

    @Test func launchArgumentWinsOverTheStoredChoice() {
        #expect(IonNetwork.resolve(arguments: ["Ion", "-ionNetwork", "mainnet"], stored: nil) == .mainnet)
        #expect(IonNetwork.resolve(arguments: ["Ion", "-ionNetwork", "testnet"], stored: "mainnet") == .testnet)
        #expect(IonNetwork.resolve(arguments: ["Ion", "-ionNetwork", "main"], stored: "mainnet") == .testnet, "an unknown value is testnet")
        #expect(IonNetwork.resolve(arguments: ["Ion", "-ionNetwork"], stored: "mainnet") == .mainnet, "no value: the stored choice")
    }

    /// `current` is read once: a stored choice made now applies to the next launch only.
    @Test func fixedForTheProcess() {
        let before = IonNetwork.current
        let stored = UserDefaults.standard.string(forKey: IonNetwork.preferenceKey)
        defer { UserDefaults.standard.set(stored, forKey: IonNetwork.preferenceKey) }
        for next in IonNetwork.allCases {
            IonNetwork.choose(next)
            #expect(UserDefaults.standard.string(forKey: IonNetwork.preferenceKey) == next.rawValue)
            #expect(IonNetwork.current == before)
            #expect(NetworkProfile.current.network == before)
            #expect(HLNetwork.current == before.profile.hyperliquid)
            #expect(IonStorage.current == before.storage)
        }
    }

    // MARK: endpoints and signing inputs

    @Test func testnetEndpointsAndSigningInputs() {
        let hl = testnet.hyperliquid
        #expect(hl.infoURL.absoluteString == "https://api.hyperliquid-testnet.xyz/info")
        #expect(hl.exchangeURL.absoluteString == "https://api.hyperliquid-testnet.xyz/exchange")
        #expect(hl.webSocketURL.absoluteString == "wss://api.hyperliquid-testnet.xyz/ws")
        #expect(hl.app.absoluteString == "https://app.hyperliquid-testnet.xyz")
        #expect(hl.source == "b" && hl.chain == "Testnet")
        #expect(hl.signatureChainId == 421_614 && hl.signatureChainIdHex == "0x66eee")
        #expect(testnet.solanaRPC.absoluteString == "https://api.devnet.solana.com")
    }

    @Test func mainnetEndpointsAndSigningInputs() {
        let hl = mainnet.hyperliquid
        #expect(hl.infoURL.absoluteString == "https://api.hyperliquid.xyz/info")
        #expect(hl.exchangeURL.absoluteString == "https://api.hyperliquid.xyz/exchange")
        #expect(hl.webSocketURL.absoluteString == "wss://api.hyperliquid.xyz/ws")
        #expect(hl.app.absoluteString == "https://app.hyperliquid.xyz")
        #expect(hl.source == "a" && hl.chain == "Mainnet")
        #expect(hl.signatureChainId == 42_161 && hl.signatureChainIdHex == "0xa4b1")
        #expect(mainnet.solanaRPC.absoluteString == "https://api.mainnet-beta.solana.com")
    }

    /// The mainnet Hyperliquid host is written down in exactly one Swift file.
    @Test func mainnetHostLivesInOneFile() throws {
        let files = try Self.appSources().filter { try String(contentsOf: $0, encoding: .utf8).contains("hyperliquid.xyz") }
        #expect(files.map(\.lastPathComponent) == ["IonNetwork.swift"])
    }

    // MARK: G6's config/networks.json (Vectors/networks-from-g6-mainnet-chain.json)

    @Test(arguments: [("devnet", IonNetwork.testnet), ("mainnet", IonNetwork.mainnet)])
    func profileMatchesNetworksJSON(_ name: String, _ network: IonNetwork) throws {
        let all = try VectorFiles.json("networks-from-g6-mainnet-chain")
        let j = try #require(all[name] as? [String: Any])
        let p = network.profile
        #expect(p.solanaCluster == j["solana_cluster"] as? String)
        #expect(p.solanaRPC.host() == j["solana_rpc_host"] as? String)
        #expect(p.stops.programId == j["program_id"] as? String)
        #expect(p.stops.mxeX25519 == j["mxe_x25519"] as? String, "null in the file must be nil here")
        #expect(p.shield.programId == j["shield_program_id"] as? String)
        #expect(p.shield.mxeX25519 == j["shield_mxe_x25519"] as? String)
        #expect(p.hyperliquid.api.absoluteString == j["hl_api"] as? String)
        #expect(p.hyperliquid.chain == j["hl_chain"] as? String)
        #expect(p.hyperliquid.signatureChainIdHex == j["hl_signature_chain_id"] as? String)
        #expect((j["hl_network"] as? String) == (network == .mainnet ? "mainnet" : "testnet"))
        let relayer = try #require(j["relayer"] as? [String: Any])
        #expect(p.stops.relayer.port == (relayer["api_port"] as? NSNumber)?.intValue)
        let shield = try #require(j["shield"] as? [String: Any])
        #expect(p.shield.mint == shield["pool_mint"] as? String)
        #expect(p.shield.sizes == (shield["sizes_usdc"] as? [NSNumber])?.map { $0.decimalValue })
        let coins = try #require(j["coins"] as? [[String: Any]])
        let byIndex = Dictionary(uniqueKeysWithValues: coins.map { (($0["name"] as! String), UInt8(($0["index"] as! NSNumber).intValue)) })
        #expect(IonConfig.Stops.coinIndex == byIndex)
    }

    /// Testnet pins equal watcher/pcrs.json, which also names the program and MXE key they belong to.
    @Test func testnetPinsAreTheWatcherFile() throws {
        let file = try VectorFiles.json("pcrs")
        let m = try #require(file["measurements"] as? [String: String])
        let pins = try #require(testnet.stops.watcherPCRs)
        #expect(pins == WatcherPCRs(pcr0: m["PCR0"]!, pcr1: m["PCR1"]!, pcr2: m["PCR2"]!))
        #expect(!pins.isPlaceholder)
        #expect(testnet.stops.programId == file["program_id"] as? String)
        #expect(testnet.stops.mxeX25519 == file["mxe_x25519"] as? String)
    }

    @Test func configAddressIsDerivedFromTheProgram() throws {
        #expect(try testnet.stops.configAddress() == "TQimkgykA2z8Z2VvZnQ5Z28KTzDna48bdwcb1ybcP4m")
        #expect(try mainnet.stops.configAddress() != testnet.stops.configAddress())
    }

    // MARK: mainnet never borrows a devnet value

    @Test func mainnetHasNoDevnetValue() throws {
        #expect(mainnet.hyperliquid != testnet.hyperliquid)
        #expect(mainnet.hyperliquid.source != testnet.hyperliquid.source)
        #expect(mainnet.hyperliquid.chain != testnet.hyperliquid.chain)
        #expect(mainnet.hyperliquid.signatureChainId != testnet.hyperliquid.signatureChainId)
        #expect(mainnet.hyperliquid.api.host() != testnet.hyperliquid.api.host())
        #expect(mainnet.solanaRPC != testnet.solanaRPC)
        #expect(mainnet.stops.programId != testnet.stops.programId)
        #expect(mainnet.stops.relayer != testnet.stops.relayer)
        #expect(mainnet.shield.programId != testnet.shield.programId)
        #expect(mainnet.shield.mint != testnet.shield.mint)
        // Every pinned key and address of the testnet deployments is absent on mainnet, not copied.
        let testnetValues: Set<String> = [testnet.stops.mxeX25519!, testnet.shield.mxeX25519!, testnet.shield.pool!, testnet.shield.inbox!,
                                          testnet.shield.treasury!, testnet.stops.programId, testnet.shield.programId, testnet.shield.mint]
        let mainnetValues = [mainnet.stops.mxeX25519, mainnet.shield.mxeX25519, mainnet.shield.pool, mainnet.shield.inbox,
                             mainnet.shield.treasury, mainnet.stops.programId, mainnet.shield.programId, mainnet.shield.mint].compactMap { $0 }
        #expect(testnetValues.isDisjoint(with: mainnetValues))
        #expect(mainnet.shield.bridge == nil)
        #expect(mainnet.stops.watcherPCRs != testnet.stops.watcherPCRs)
    }

    /// Hidden stops and Shield are off on mainnet until their MXE keys and a real watcher image exist.
    @Test func mainnetStopsAndShieldAreOff() {
        #expect(testnet.stops.isLive && testnet.shield.live != nil)
        #expect(!mainnet.stops.isLive)
        #expect(mainnet.shield.live == nil)
        // A placeholder image keeps stops off even with an MXE key.
        let placeholder = WatcherPCRs(pcr0: String(repeating: "11", count: 48), pcr1: String(repeating: "22", count: 48),
                                      pcr2: String(repeating: "33", count: 48), isPlaceholder: true)
        let withKey = StopsDeployment(programId: mainnet.stops.programId, mxeX25519: String(repeating: "ab", count: 32),
                                      watcherPCRs: placeholder, relayer: mainnet.stops.relayer)
        #expect(!withKey.isLive)
    }

    /// With placeholder pins no attestation passes, not even the real production document.
    @Test func placeholderPinsFailClosed() throws {
        let fx = try NitroAttestationTests.fixture()
        let p = WatcherPCRs.production
        let placeholder = WatcherPCRs(pcr0: p.pcr0, pcr1: p.pcr1, pcr2: p.pcr2, isPlaceholder: true)
        #expect(throws: AttestationError.noPublishedImage) {
            try NitroAttestation.verify(document: fx.doc, pcrs: placeholder, nonce: fx.nonce, publicKey: fx.x25519, userData: nil, maxAge: nil)
        }
    }

    // MARK: storage

    /// Every name the app stores under, by kind.
    private static let keychainAccounts = ["vault.enclave-key", "vault.wrapped", "vault.address", "fast.key", "fast.address",
                                           "shield.secrets", "shield.secrets.open", "shield.positions", "shield.pos.0xabc",
                                           "stops.list", "stops.approved.main", "stops.keyid.main"]
    private static let defaultsKeys = ["selectedCoin", "disasterDistance", "fast.approved"]
    private static let documents = ["latency.csv"]

    @Test func testnetKeepsTodaysNames() {
        let t = IonNetwork.testnet.storage
        #expect(t.keychainService == "com.karimbabasf.ion")
        for name in Self.defaultsKeys { #expect(t.defaultsKey(name) == name) }
        for name in Self.documents { #expect(t.documentsFile(name).lastPathComponent == name) }
    }

    @Test func noMainnetStoreResolvesToATestnetName() {
        let t = IonNetwork.testnet.storage, m = IonNetwork.mainnet.storage
        #expect(m.keychainService != t.keychainService)
        // Keychain items are (service, account): with the service apart, every account is apart.
        for account in Self.keychainAccounts { #expect("\(m.keychainService)/\(account)" != "\(t.keychainService)/\(account)") }
        let testnetDefaults = Set(Self.defaultsKeys.map(t.defaultsKey))
        for name in Self.defaultsKeys {
            #expect(!testnetDefaults.contains(m.defaultsKey(name)), "\(name)")
            #expect(m.defaultsKey(name) != IonNetwork.preferenceKey)
        }
        let testnetFiles = Set(Self.documents.map { t.documentsFile($0) })
        for name in Self.documents { #expect(!testnetFiles.contains(m.documentsFile(name)), "\(name)") }
    }

    /// The same account under the other network's service is another item.
    @Test func keychainServicesDoNotSeeEachOther() throws {
        let t = IonNetwork.testnet.storage.keychainService, m = IonNetwork.mainnet.storage.keychainService
        let account = "g7.isolation.\(UUID().uuidString)"
        defer { Keychain.delete(account, service: t); Keychain.delete(account, service: m) }
        try Keychain.set(Data("testnet".utf8), account: account, service: t)
        #expect(try Keychain.get(account, service: m) == nil)
        try Keychain.set(Data("mainnet".utf8), account: account, service: m)
        #expect(try Keychain.get(account, service: t) == Data("testnet".utf8))
        #expect(try Keychain.get(account, service: m) == Data("mainnet".utf8))
    }

    /// No code stores anything around IonStorage: UserDefaults and Documents appear only in
    /// IonNetwork.swift, and the Keychain service only through IonStorage.
    @Test func allStorageGoesThroughIonStorage() throws {
        for file in try Self.appSources() {
            let text = try String(contentsOf: file, encoding: .utf8)
            let name = file.lastPathComponent
            if name != "IonNetwork.swift" {
                #expect(!text.contains("UserDefaults.standard"), "\(name) uses UserDefaults directly")
                #expect(!text.contains("documentsDirectory"), "\(name) writes to Documents directly")
            }
            if name != "Keychain.swift" {
                #expect(!text.contains("kSecAttrService"), "\(name) picks its own Keychain service")
            }
        }
    }

    // MARK: venue answers on screen

    private let vault = "0x14791697260e4c9a71f18484c9f997b308e59325"
    private let fast = "0x5e9ee1089755c3435139848e47e6635505d5a13a"

    @Test func depositCopyOnlyWhenTheVenueNamesThisVault() {
        let mine = "Must deposit before performing actions. User: \(vault)"
        #expect(AppModel.approveRejection(mine, vault: vault, network: .mainnet) == "Deposit USDC to this wallet first, then approve.")
        #expect(AppModel.approveRejection(mine.uppercased().replacingOccurrences(of: "MUST DEPOSIT", with: "Must deposit"), vault: vault, network: .mainnet)
                == "Deposit USDC to this wallet first, then approve.", "address case does not matter")
        #expect(AppModel.approveRejection(mine, vault: vault, network: .testnet) == "Fund this wallet with testnet USDC first, then approve.")
        let other = "Must deposit before performing actions. User: 0x0000000000000000000000000000000000000001"
        #expect(AppModel.approveRejection(other, vault: vault, network: .mainnet) == other, "another address: the venue's own words")
        let longer = "Must deposit before performing actions. User: \(vault)ab"
        #expect(AppModel.approveRejection(longer, vault: vault, network: .mainnet) == longer, "a prefix match is not a match")
        #expect(AppModel.approveRejection(mine, vault: nil, network: .mainnet) == mine)
    }

    @Test func rejectionCopyFollowsTheNetworkAndTheNamedKey() {
        let unknown = "User or API Wallet \(fast) does not exist."
        for network in IonNetwork.allCases {
            #expect(AppModel.friendly(unknown, fast: fast, vault: vault, network: network) == "Rejected. Approve your trading key on the Wallet tab first.")
            #expect(AppModel.friendly("User or API Wallet 0x0000000000000000000000000000000000000002 does not exist.", fast: fast, vault: vault, network: network)
                    .hasPrefix("User or API Wallet 0x00"), "another signer: the venue's own words")
        }
        let deposit = "Must deposit before performing actions. User: \(vault)"
        #expect(AppModel.friendly(deposit, fast: fast, vault: vault, network: .mainnet) == "Rejected. Deposit USDC to this wallet first.")
        #expect(AppModel.friendly(deposit, fast: fast, vault: vault, network: .testnet) == "Rejected. Send testnet USDC to this wallet first.")
        #expect(!AppModel.friendly(deposit, fast: fast, vault: vault, network: .mainnet).contains("testnet"))
    }

    // MARK: helpers

    static func appSources() throws -> [URL] {
        let iosDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        // The Mac app's own sources live in IonMac and follow the same rules.
        let files = ["Ion", "IonMac"].flatMap { dir in
            FileManager.default.enumerator(at: iosDir.appending(path: dir), includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        }
        #expect(files.count > 30, "found the app sources")
        return files
    }
}

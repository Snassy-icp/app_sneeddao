import Principal "mo:base/Principal";
import HashMap "mo:base/HashMap";
import Iter "mo:base/Iter";
import Array "mo:base/Array";
import Time "mo:base/Time";
import Blob "mo:base/Blob";
import Nat8 "mo:base/Nat8";
import Nat32 "mo:base/Nat32";
import Nat64 "mo:base/Nat64";
import Nat "mo:base/Nat";
import Buffer "mo:base/Buffer";
import Error "mo:base/Error";
import Cycles "mo:base/ExperimentalCycles";
import Text "mo:base/Text";
import Debug "mo:base/Debug";
import Int "mo:base/Int";
import Sha256 "mo:sha2/Sha256";

import Icrc3Log "../icrc3/Log";
import Icrc3Sns "../icrc3/SnsRegister";
import T3 "../icrc3/Types";

import T "../sneed_bots/sneed_icp_staking_bot/Types";
import PremiumClient "../PremiumClient";
import IngressGuard "../IngressGuard";
import ApiDoc "ApiDoc";
import SpecialPrices "../SpecialPrices";
import Map "mo:map/Map";

shared (deployer) persistent actor class IcpNeuronManagerFactory() = this {

    // ============================================
    // CONSTANTS
    // ============================================

    // CMC memo for top-up: "TPUP" in little-endian
    transient let TOP_UP_MEMO: Blob = "\54\50\55\50\00\00\00\00";
    
    // Cycles to allocate when creating new canisters (configurable)
    var canisterCreationCycles: Nat = 1_000_000_000_000; // 1T cycles default

    // ============================================
    // STATE
    // ============================================

    // Admins who can manage the factory
    var admins: [Principal] = [deployer.caller];
    
    // Sneed governance canister (can also modify settings)
    var sneedGovernance: ?Principal = null;
    
    // DEPRECATED: Old mapping of canister ID -> manager canister info
    // Kept for migration purposes - will be migrated to userRegistrations on upgrade
    var managersStable: [(Principal, T.ManagerInfo)] = [];
    transient var _managers = HashMap.HashMap<Principal, T.ManagerInfo>(10, Principal.equal, Principal.hash);
    
    // NEW: User registrations - maps owner to list of canister IDs (like bookmarks)
    // Multiple users can register the same canister
    var userRegistrationsStable: [(Principal, [Principal])] = [];
    transient var userRegistrations = HashMap.HashMap<Principal, [Principal]>(10, Principal.equal, Principal.hash);
    // Set once the legacy userRegistrations have been merged into the wallet.
    // Before 2026-10-20 the merge ran on every upgrade, so a bookmark a user had
    // removed (or moved with transferManager) came back after the next upgrade.
    // The legacy data itself is kept (for a rollback); it is just not merged again.
    var legacyRegistrationsMerged: Bool = false;

    // The ICP staking bot's slug in the app catalogue. The legacy createNeuronManager
    // flow and the wallet migrations filed its canisters under LEGACY_STAKING_BOT_APP_ID
    // until 2026-10-20; postupgrade relabels those wallet and mint-log entries.
    transient let STAKING_BOT_APP_ID = "sneed-icp-staking-bot";
    transient let LEGACY_STAKING_BOT_APP_ID = "icp-staking-bot";
    
    // Authorized callers for "for" methods (e.g., Sneedex)
    var authorizedForCallersStable: [Principal] = [];
    transient var authorizedForCallers = HashMap.HashMap<Principal, Bool>(10, Principal.equal, Principal.hash);

    // In-flight guard for a caller's payment subaccount (transient — intentionally
    // reset on upgrade). Every await is a commit point and concurrent ingress
    // messages interleave, so without this a caller could race withdrawUserPayment
    // against a mint (draining the subaccount after the balance check but before
    // the fee/publisher transfers settle) or run two mints at once and double-spend
    // the same deposit. Any operation that reads-then-transfers from the caller's
    // subaccount (mintCanister, createNeuronManager, withdrawUserPayment) holds
    // this lock for the duration of its payment phase.
    transient var paymentLocks = HashMap.HashMap<Principal, ()>(10, Principal.equal, Principal.hash);

    func isPaymentLocked(p: Principal): Bool {
        switch (paymentLocks.get(p)) { case (?_) { true }; case null { false } };
    };
    func lockPayment(p: Principal) { paymentLocks.put(p, ()) };
    func unlockPayment(p: Principal) { paymentLocks.delete(p) };

    // A mint's publisher share sits in the revenue subaccount while the mint runs (it is moved
    // back if the mint fails): until the mint ends it is reserved there, and withdrawals take
    // only what is above the reserves. Transient like paymentLocks: no mint survives an upgrade.
    transient var revenueReserved = HashMap.HashMap<Blob, Nat>(10, Blob.equal, Blob.hash);
    func reservedIn(sub: Blob): Nat { switch (revenueReserved.get(sub)) { case (?n) { n }; case null { 0 } } };
    func reserveRevenue(sub: Blob, amount: Nat) { revenueReserved.put(sub, reservedIn(sub) + amount) };
    func releaseRevenue(sub: Blob, amount: Nat) {
        let left = reservedIn(sub) - Nat.min(amount, reservedIn(sub));
        if (left == 0) { revenueReserved.delete(sub) } else { revenueReserved.put(sub, left) };
    };
    /// A revenue subaccount's balance less what running mints reserve in it.
    func withdrawable(sub: Blob, balance: Nat): Nat { balance - Nat.min(reservedIn(sub), balance) };
    
    // Current manager version (set by admin when uploading WASM)
    var currentVersion: T.Version = { major = 0; minor = 0; patch = 0 };
    
    // Official versions registry (list of known verified WASM versions)
    var officialVersions: [T.OfficialVersion] = [];
    
    // Manager WASM module (uploaded by admin, used for creating new managers)
    var managerWasm: ?Blob = null;
    
    // Creation log (audit trail of all created managers)
    var creationLog: [T.CreationLogEntry] = [];
    var creationLogNextIndex: Nat = 0;
    
    // Financial log (correlates with creationLog via canisterId, tracks ICP and cycles)
    var financialLog: [T.FinancialLogEntry] = [];
    var financialLogNextIndex: Nat = 0;
    
    // Aggregate statistics for all creations
    var totalIcpPaidE8s: Nat = 0;
    var totalIcpForCyclesE8s: Nat = 0;
    var totalIcpProfitE8s: Nat = 0;
    var totalIcpTransferFeesE8s: Nat = 0;
    var totalCyclesReceivedFromCmc: Nat = 0;
    var totalCyclesSpentOnCreation: Nat = 0;
    
    // Payment configuration
    var creationFeeE8s: Nat64 = 100_000_000; // 1 ICP default
    var icpForCyclesE8s: Nat64 = 2_000_000;  // 0.02 ICP default (~2T cycles) DEPRECATED
    var minIcpForCyclesE8s: Nat64 = 1_000_000;  // 0.01 ICP minimum DEPRECATED
    var maxIcpForCyclesE8s: Nat64 = 10_000_000; // 0.1 ICP maximum DEPRECATED
    var targetCyclesAmount: Nat = 2_000_000_000_000; // 2T cycles target (to cover ~1T creation cost + margin)
    
    var feeDestination: T.Account = { owner = deployer.caller; subaccount = null }; // Default to deployer
    var paymentRequired: Bool = true;
    
    // Premium membership discount pricing
    var premiumCreationFeeE8s: Nat64 = 50_000_000; // 0.5 ICP default for premium members
    var sneedPremiumCanisterId: ?Principal = null; // Sneed Premium canister ID
    
    // Premium membership cache (stable Map - no preupgrade/postupgrade needed)
    var premiumCache = PremiumClient.emptyCache();

    // Special prices (spec/special_prices.md): an admin price and partner prices for the mint fee
    // of Sneed DAO apps (publisher 0, and the legacy createNeuronManager). Third-party publishers'
    // app prices are theirs and are never overridden. Unset = no effect.
    type SpecialMintPrices = { mint_fee_e8s: ?Nat };
    type PartnerMintPrices = SpecialPrices.Partner<SpecialMintPrices>;
    var specialAdminPrices: SpecialMintPrices = { mint_fee_e8s = null };
    var specialPartners: Map.Map<Principal, PartnerMintPrices> = Map.new<Principal, PartnerMintPrices>();

    // ============================================
    // MULTI-APP TYPES
    // ============================================

    type AppInfo = {
        appId: Text;                    // Unique string slug (e.g., "icp-staking-bot")
        numericAppId: Nat;              // Auto-incrementing numeric ID
        publisherId: Nat;               // Publisher that owns this app
        name: Text;
        description: Text;
        iconUrl: ?Text;
        mintPriceE8s: Nat64;
        premiumMintPriceE8s: Nat64;
        viewUrl: ?Text;
        manageUrl: ?Text;
        mintUrl: ?Text;
        families: [Text];               // Capability tags (subset of publisher's families)
        paymentAccount: ?T.Account;     // Override publisher's default payment destination
        daoCutBasisPoints: ?Nat;        // Override publisher's default DAO cut (admin-only)
        createdAt: Int;
        enabled: Bool;
    };

    type AppVersion = {
        major: Nat;
        minor: Nat;
        patch: Nat;
        wasmHash: Text;       // SHA256 hex hash (set by admin)
        wasmUrl: ?Text;       // External download URL
        sourceUrl: ?Text;     // Source code URL
        releaseNotes: Text;   // Markdown release notes
        releaseDate: Int;     // Timestamp
        wasmSize: Nat;        // Size of WASM blob (0 if not uploaded)
    };

    type AppVersionInfo = {
        major: Nat;
        minor: Nat;
        patch: Nat;
        wasmHash: Text;
        wasmUrl: ?Text;
        sourceUrl: ?Text;
        releaseNotes: Text;
        releaseDate: Int;
        wasmSize: Nat;
        hasWasm: Bool;
    };

    type AppVersionInput = {
        major: Nat;
        minor: Nat;
        patch: Nat;
        wasmHash: Text;       // Admin-provided hash
        wasmUrl: ?Text;
        sourceUrl: ?Text;
        releaseNotes: Text;
        releaseDate: Int;
    };

    type MintLogEntry = {
        index: Nat;
        canisterId: Principal;
        minter: Principal;
        appId: Text;
        numericAppId: Nat;
        publisherId: Nat;
        versionMajor: Nat;
        versionMinor: Nat;
        versionPatch: Nat;
        mintedAt: Int;
        icpPaidE8s: Nat64;
        wasPremium: Bool;
        daoCutE8s: Nat64;
        publisherRevenueE8s: Nat64;
    };

    type MintLogQuery = {
        startIndex: ?Nat;
        limit: ?Nat;
        appIdFilter: ?Text;
        minterFilter: ?Principal;
        fromTime: ?Int;
        toTime: ?Int;
    };

    type MintLogResult = {
        entries: [MintLogEntry];
        totalCount: Nat;
        hasMore: Bool;
    };

    type UserCanisterEntry = {
        canisterId: Principal;
        appId: Text;          // "" for legacy/unknown
    };

    type MintResult = {
        #Ok: { canisterId: Principal; accountId: T.AccountIdentifier };
        #Err: MintError;
    };

    type MintError = {
        #AppNotFound;
        #AppDisabled;
        #VersionNotFound;
        #NoWasmForVersion;
        #InsufficientPayment: { required: Nat64; provided: Nat64 };
        #InsufficientCycles;
        #CanisterCreationFailed: Text;
        #TransferFailed: Text;
        #PublisherNotFound;
        #PublisherNotVerified;
    };

    // ============================================
    // PUBLISHER TYPES
    // ============================================

    type PublisherInfo = {
        publisherId: Nat;
        name: Text;
        description: Text;
        websiteUrl: ?Text;
        logoUrl: ?Text;
        links: [(Text, Text)];          // (label, url) pairs
        owners: [Principal];
        verified: Bool;                 // Admin-editable only
        families: [Text];               // Family tags available for this publisher's apps
        defaultPaymentAccount: T.Account;
        daoCutBasisPoints: Nat;         // Default 1000 = 10%, admin-editable only
        createdAt: Int;
    };

    type CreatePublisherInput = {
        name: Text;
        description: Text;
        websiteUrl: ?Text;
        logoUrl: ?Text;
        links: [(Text, Text)];
        defaultPaymentAccount: T.Account;
    };

    type UpdatePublisherInput = {
        name: Text;
        description: Text;
        websiteUrl: ?Text;
        logoUrl: ?Text;
        links: [(Text, Text)];
        defaultPaymentAccount: T.Account;
    };

    type AddAppInput = {
        appId: Text;
        name: Text;
        description: Text;
        iconUrl: ?Text;
        mintPriceE8s: Nat64;
        premiumMintPriceE8s: Nat64;
        viewUrl: ?Text;
        manageUrl: ?Text;
        mintUrl: ?Text;
        families: [Text];
    };

    type UpdateAppInput = {
        name: Text;
        description: Text;
        iconUrl: ?Text;
        mintPriceE8s: Nat64;
        premiumMintPriceE8s: Nat64;
        viewUrl: ?Text;
        manageUrl: ?Text;
        mintUrl: ?Text;
        families: [Text];
    };

    type PublisherStats = {
        publisherId: Nat;
        totalRevenueE8s: Nat;
        totalWithdrawnE8s: Nat;
        totalDaoCutE8s: Nat;
        totalMintCount: Nat;
    };

    type AppRevenueStats = {
        numericAppId: Nat;
        publisherId: Nat;
        totalRevenueE8s: Nat;
        totalWithdrawnE8s: Nat;
        totalDaoCutE8s: Nat;
        mintCount: Nat;
    };

    type DaoRevenueStats = {
        totalDaoCutReceivedE8s: Nat;
        totalDirectRevenueE8s: Nat;
        totalRevenueE8s: Nat;
    };

    // ============================================
    // MULTI-APP STATE
    // ============================================

    // App Registry
    var apps: [AppInfo] = [];

    // App Versions (metadata only - WASM blobs stored separately)
    var appVersions: [(Text, [AppVersion])] = [];

    // WASM blobs for app versions, keyed by "appId:major.minor.patch"
    var appVersionWasmsStable: [(Text, Blob)] = [];
    transient var appVersionWasmsMap = HashMap.HashMap<Text, Blob>(10, Text.equal, Text.hash);

    // Immutable Mint Log
    var mintLog: [MintLogEntry] = [];
    var mintLogNextIndex: Nat = 0;
    var mintLogIndexStable: [(Principal, Nat)] = [];
    transient var mintLogIndexMap = HashMap.HashMap<Principal, Nat>(10, Principal.equal, Principal.hash);

    // Enhanced User Wallet (replaces userRegistrations)
    var userWalletStable: [(Principal, [UserCanisterEntry])] = [];
    transient var userWalletMap = HashMap.HashMap<Principal, [UserCanisterEntry]>(10, Principal.equal, Principal.hash);

    // Canisters the factory created for a mint that did not complete and could
    // not clean up (stop + delete failed, or the hand-over to the minter
    // failed). The factory is their only controller; admins see them through
    // getOrphanCanisters and settle them by hand.
    type OrphanCanister = {
        canisterId: Principal;
        minter: Principal;
        appId: Text;
        recordedAt: Int;
        reason: Text;
    };
    var orphanCanisters: [OrphanCanister] = [];

    // Recovery (spec/support_audit.md, sneedapp). New stable fields (additive).
    //
    // A mint whose hand-over failed: everything needed to record the mint once the canister
    // reaches its minter (retry_handover, adminSettleOrphan). Keyed by canister id; removed
    // when the hand-over succeeds. Only the recorded minter ever receives the canister.
    type PendingMint = {
        canisterId: Principal;
        minter: Principal;
        appId: Text;
        numericAppId: Nat;
        publisherId: Nat;
        legacy: Bool; // createNeuronManager (no publisher revenue stats; its block names the method)
        verMajor: Nat;
        verMinor: Nat;
        verPatch: Nat;
        wasmSha256: Text;
        wasmSize: Nat;
        paid: Bool;
        icpPaidE8s: Nat64;
        icpForCyclesE8s: Nat64; // in the factory's main account until the cycles are bought
        icpProfitE8s: Nat64;
        icpTransferFeesE8s: Nat64;
        daoCutE8s: Nat64;
        publisherRevenueE8s: Nat64;
        premium: Bool;
        priceTier: Text;
        payFields: [(Text, T3.Value)]; // the sneedapp_mint block's payment fields
        cyclesBalanceBefore: Nat;
        recordedAt: Int;
    };
    var pendingMints: Map.Map<Principal, PendingMint> = Map.new<Principal, PendingMint>();

    // A paid mint's cycles purchase that did not complete: the ICP for cycles is either still
    // in the factory's main account (block = null) or at the CMC unnotified (block = the ICP
    // ledger block of the transfer; notify_top_up with it is idempotent at the CMC). Retried
    // by retry_top_up (the payer or an admin). It buys cycles for the factory only.
    type PendingTopUp = {
        id: Nat;
        canisterId: Principal; // the mint it belongs to
        payer: Principal;
        icpE8s: Nat64;
        block: ?Nat;
        recordedAt: Int;
        reason: Text;
    };
    var pendingTopUps: Map.Map<Nat, PendingTopUp> = Map.new<Nat, PendingTopUp>();
    var nextPendingTopUpId: Nat = 0;

    // ICP of an aborted mint that could not be returned to the payer's payment subaccount at
    // the time (the return transfer failed). It is still inside this canister's own accounts;
    // the payer (or an admin, for the payer) claims it back to the payer's payment
    // subaccount with claim_refund_credit. Only ever paid to that payer.
    type RefundLeg = { fromSubaccount: ?Blob; amountE8s: Nat64 }; // null = the main account
    type RefundCredit = {
        id: Nat;
        payer: Principal;
        appId: Text;
        legs: [RefundLeg];
        canisterId: ?Principal;
        recordedAt: Int;
        reason: Text;
    };
    var refundCredits: Map.Map<Nat, RefundCredit> = Map.new<Nat, RefundCredit>();
    var nextRefundCreditId: Nat = 0;

    // In-flight guards for the recovery methods (transient: reset on upgrade)
    transient var settlingCanisters = Map.new<Principal, ()>();
    transient var topUpsInFlight = Map.new<Nat, ()>();

    // ICRC-3 activity log: a hash-chained, certified block per catalogue, version and Wasm
    // change (the supply chain), mint and ICP movement, privileged wallet write and config
    // change, with archive canisters for old blocks. Library src/icrc3; design and block
    // catalogue: spec/sneedapp_icrc3.md. New stable fields (additive); the runtimes are transient.
    var icrc3 : Icrc3Log.State = Icrc3Log.init();
    transient let icrc3_rt : Icrc3Log.Runtime = Icrc3Log.runtime();
    // SNS registration of archives (skipped until a hotkeyed neuron is configured)
    var icrc3_sns : Icrc3Sns.State = Icrc3Sns.init();
    transient let icrc3_sns_rt : Icrc3Sns.Runtime = Icrc3Sns.runtime();
    transient let SNEED_SNS_ROOT : Principal = Principal.fromText("fp274-iaaaa-aaaaq-aacha-cai");
    transient let SNEED_SNS_GOVERNANCE : Principal = Principal.fromText("fi3zi-fyaaa-aaaaq-aachq-cai");
    transient var icrc3_next_cid : Nat = 0; // groups the canister-log lines of one spill run

    // ============================================
    // PUBLISHER STATE
    // ============================================

    func natEqual(a: Nat, b: Nat): Bool { a == b };
    func natHash(n: Nat): Nat32 { Text.hash(Nat.toText(n)) };

    var publishers: [(Nat, PublisherInfo)] = [];
    var nextPublisherId: Nat = 1; // 0 is reserved for Sneed DAO
    transient var publisherMap = HashMap.HashMap<Nat, PublisherInfo>(10, natEqual, natHash);

    // App numeric ID tracking
    var nextAppId: Nat = 0;
    transient var appByNumericId = HashMap.HashMap<Nat, AppInfo>(10, natEqual, natHash);
    transient var appByStringId = HashMap.HashMap<Text, Nat>(10, Text.equal, Text.hash);

    // Revenue stats
    var publisherStatsStable: [(Nat, PublisherStats)] = [];
    var appRevenueStatsStable: [(Nat, AppRevenueStats)] = [];
    var totalDaoCutReceivedE8s: Nat = 0;
    var totalDirectRevenueE8s: Nat = 0;
    transient var publisherStatsMap = HashMap.HashMap<Nat, PublisherStats>(10, natEqual, natHash);
    transient var appRevenueStatsMap = HashMap.HashMap<Nat, AppRevenueStats>(10, natEqual, natHash);

    // IC Management canister (for updating controllers after spawning)
    transient let ic: T.ManagementCanister = actor("aaaaa-aa");
    // The same management canister, for discarding a canister whose mint failed
    transient let icLifecycle: actor {
        stop_canister: shared { canister_id: Principal } -> async ();
        delete_canister: shared { canister_id: Principal } -> async ();
    } = actor("aaaaa-aa");
    
    // ICP Ledger canister
    transient let ledger: T.LedgerActor = actor(T.LEDGER_CANISTER_ID);
    
    // CMC canister
    transient let cmc: T.CmcActor = actor(T.CMC_CANISTER_ID);

    // ============================================
    // SYSTEM FUNCTIONS
    // ============================================

    system func preupgrade() {
        // Save old userRegistrations (kept for safety/rollback)
        userRegistrationsStable := Iter.toArray(userRegistrations.entries());
        // Save authorized callers
        authorizedForCallersStable := Iter.toArray(authorizedForCallers.keys());
        // Save multi-app state
        appVersionWasmsStable := Iter.toArray(appVersionWasmsMap.entries());
        mintLogIndexStable := Iter.toArray(mintLogIndexMap.entries());
        userWalletStable := Iter.toArray(userWalletMap.entries());
        // Save publisher state
        publishers := Iter.toArray(publisherMap.entries());
        publisherStatsStable := Iter.toArray(publisherStatsMap.entries());
        appRevenueStatsStable := Iter.toArray(appRevenueStatsMap.entries());
    };

    system func postupgrade() {
        // Restore old userRegistrations from stable storage (if any)
        userRegistrations := HashMap.fromIter(userRegistrationsStable.vals(), userRegistrationsStable.size(), Principal.equal, Principal.hash);
        userRegistrationsStable := [];
        
        // Restore authorized callers
        for (caller in authorizedForCallersStable.vals()) {
            authorizedForCallers.put(caller, true);
        };
        authorizedForCallersStable := [];
        
        // Restore multi-app state
        appVersionWasmsMap := HashMap.fromIter(appVersionWasmsStable.vals(), appVersionWasmsStable.size(), Text.equal, Text.hash);
        appVersionWasmsStable := [];
        mintLogIndexMap := HashMap.fromIter(mintLogIndexStable.vals(), mintLogIndexStable.size(), Principal.equal, Principal.hash);
        mintLogIndexStable := [];
        userWalletMap := HashMap.fromIter(userWalletStable.vals(), userWalletStable.size(), Principal.equal, Principal.hash);
        userWalletStable := [];

        // Restore publisher state
        publisherMap := HashMap.fromIter<Nat, PublisherInfo>(publishers.vals(), publishers.size(), natEqual, natHash);
        publishers := [];
        publisherStatsMap := HashMap.fromIter<Nat, PublisherStats>(publisherStatsStable.vals(), publisherStatsStable.size(), natEqual, natHash);
        publisherStatsStable := [];
        appRevenueStatsMap := HashMap.fromIter<Nat, AppRevenueStats>(appRevenueStatsStable.vals(), appRevenueStatsStable.size(), natEqual, natHash);
        appRevenueStatsStable := [];

        // Rebuild app lookup indexes from apps array
        rebuildAppIndexes();

        // Ensure publisher 0 (Sneed DAO) exists
        ensurePublisher0Exists();
        
        // Clean expired entries from premium cache (stable Map persists automatically)
        PremiumClient.cleanCache(premiumCache);
        
        // Migration: If there's data in old managersStable, migrate it to userWalletMap
        if (managersStable.size() > 0) {
            for ((canisterId, info) in managersStable.vals()) {
                walletAdd(info.owner, canisterId, STAKING_BOT_APP_ID);
            };
            managersStable := [];
        };
        
        // Migration: merge the old userRegistrations into userWalletMap, once.
        // Nothing writes to userRegistrations any more, so merging again on a later
        // upgrade would only bring back bookmarks their users have since removed.
        if (not legacyRegistrationsMerged) {
            for ((owner, canisterIds) in userRegistrations.entries()) {
                for (canisterId in canisterIds.vals()) {
                    walletAdd(owner, canisterId, STAKING_BOT_APP_ID);
                };
            };
            legacyRegistrationsMerged := true;
        };

        // Migration (idempotent): staking bots filed under the legacy slug move to the catalogue slug
        relabelLegacyStakingBotEntries();

        // ICRC-3: republish the certified tip (certified data does not survive an upgrade);
        // the spill timer is started by the actor body
        Icrc3Log.certify(icrc3);
    };

    // Wallet and mint-log entries filed under "icp-staking-bot" (the legacy flow's
    // slug, which no catalogue app has) are relabelled "sneed-icp-staking-bot", so
    // getMyWalletForApp, getMintLog(appIdFilter) and getMintLogCountForApp find them.
    // Only the label changes; the entries keep their place, index and every other field.
    func relabelLegacyStakingBotEntries() {
        for ((user, entries) in Iter.toArray(userWalletMap.entries()).vals()) {
            if (Array.find<UserCanisterEntry>(entries, func(e) { e.appId == LEGACY_STAKING_BOT_APP_ID }) != null) {
                userWalletMap.put(user, Array.map<UserCanisterEntry, UserCanisterEntry>(entries, func(e) {
                    if (e.appId == LEGACY_STAKING_BOT_APP_ID) { { canisterId = e.canisterId; appId = STAKING_BOT_APP_ID } } else { e };
                }));
            };
        };
        if (Array.find<MintLogEntry>(mintLog, func(e) { e.appId == LEGACY_STAKING_BOT_APP_ID }) != null) {
            mintLog := Array.map<MintLogEntry, MintLogEntry>(mintLog, func(e) {
                if (e.appId == LEGACY_STAKING_BOT_APP_ID) { { e with appId = STAKING_BOT_APP_ID } } else { e };
            });
        };
    };

    // ============================================
    // MULTI-APP HELPER FUNCTIONS
    // ============================================

    // -- Wallet Helpers --

    func walletAdd(user: Principal, canisterId: Principal, appIdIn: Text) {
        let appId = if (appIdIn == LEGACY_STAKING_BOT_APP_ID) { STAKING_BOT_APP_ID } else { appIdIn };
        let entry: UserCanisterEntry = { canisterId = canisterId; appId = appId };
        switch (userWalletMap.get(user)) {
            case null {
                userWalletMap.put(user, [entry]);
            };
            case (?existing) {
                let found = Array.find<UserCanisterEntry>(existing, func(e) { Principal.equal(e.canisterId, canisterId) });
                switch (found) {
                    case null {
                        userWalletMap.put(user, Array.append(existing, [entry]));
                    };
                    case (?f) {
                        // Update appId if the existing entry has an empty one and a non-empty one is provided
                        if (f.appId == "" and appId != "") {
                            let updated = Array.map<UserCanisterEntry, UserCanisterEntry>(existing, func(e) {
                                if (Principal.equal(e.canisterId, canisterId)) { { canisterId = canisterId; appId = appId } } else { e }
                            });
                            userWalletMap.put(user, updated);
                        };
                    };
                };
            };
        };
    };

    func walletRemove(user: Principal, canisterId: Principal): Bool {
        switch (userWalletMap.get(user)) {
            case null { false };
            case (?existing) {
                let newList = Array.filter<UserCanisterEntry>(existing, func(e) { not Principal.equal(e.canisterId, canisterId) });
                if (newList.size() == existing.size()) { return false };
                if (newList.size() == 0) {
                    userWalletMap.delete(user);
                } else {
                    userWalletMap.put(user, newList);
                };
                true;
            };
        };
    };

    func walletGetEntries(user: Principal): [UserCanisterEntry] {
        switch (userWalletMap.get(user)) {
            case null { [] };
            case (?list) { list };
        };
    };

    func walletGetCanisterIds(user: Principal): [Principal] {
        Array.map<UserCanisterEntry, Principal>(walletGetEntries(user), func(e) { e.canisterId });
    };

    // walletAdd / walletRemove, telling whether the user's list changed
    func walletAddChanged(user: Principal, canisterId: Principal, appId: Text): Bool {
        let before = walletGetEntries(user);
        walletAdd(user, canisterId, appId);
        walletGetEntries(user) != before;
    };

    // -- ICRC-3 block helpers (spec/sneedapp_icrc3.md) --

    /// Append one block for a change that has just been committed to local state.
    func icrc3_add<system>(btype: Text, tx: [(Text, T3.Value)]) {
        let id = Icrc3Log.append(icrc3, btype, Int.abs(Time.now()), tx);
        Icrc3Log.armIfNeeded<system>(icrc3, icrc3_rt);
        if (icpTxIndexedTo == id) {
            indexIcpTxs(id, btype, tx);
            icpTxIndexedTo := id + 1;
        };
    };

    // ICP ledger block -> the ICRC-3 blocks that name it (lookupLedgerTx). Every field of a
    // block's tx that holds an ICP ledger block (ICP_TX_FIELDS) is indexed when the block is
    // appended; blocks from before this index were indexed once on the upgrade that added it,
    // as far as they were still in this canister (icpTxIndexFrom). New stable fields (additive).
    type LedgerTxRef = { block_id: Nat; btype: Text; field: Text };
    var icpTxIndex: Map.Map<Nat, [LedgerTxRef]> = Map.new<Nat, [LedgerTxRef]>();
    var icpTxIndexedTo: Nat = 0;  // ICRC-3 blocks below this index are indexed
    var icpTxIndexFrom: ?Nat = null; // the lowest ICRC-3 block index the index covers
    transient let ICP_TX_FIELDS: [Text] = ["icp_tx", "cycles_tx", "publisher_share_tx", "dao_cut_tx", "top_up_tx", "payment_txs", "refund_txs"];

    func indexIcpTxs(id: Nat, btype: Text, tx: [(Text, T3.Value)]) {
        for ((key, v) in tx.vals()) {
            if (Array.find<Text>(ICP_TX_FIELDS, func(f) { f == key }) != null) {
                let blocks: [T3.Value] = switch (v) { case (#Nat(_)) [v]; case (#Array(xs)) xs; case _ [] };
                for (b in blocks.vals()) {
                    switch (b) {
                        case (#Nat(n)) {
                            let prev = switch (Map.get(icpTxIndex, Map.nhash, n)) { case (?xs) xs; case null [] };
                            Map.set(icpTxIndex, Map.nhash, n, Array.append(prev, [{ block_id = id; btype = btype; field = key }]));
                        };
                        case _ {};
                    };
                };
            };
        };
    };

    // Index the ICRC-3 blocks still held here that the index does not cover yet (once, on the
    // upgrade that adds the index; a no-op afterwards and on a fresh install)
    func backfillIcpTxIndex() {
        let len = icrc3.log_length;
        if (icpTxIndexedTo >= len) {
            if (icpTxIndexFrom == null) { icpTxIndexFrom := ?icpTxIndexedTo };
            return;
        };
        let first = Nat.max(icpTxIndexedTo, icrc3.live.first_index);
        if (icpTxIndexFrom == null) { icpTxIndexFrom := ?first };
        var i = first;
        while (i < len) {
            let blocks = Icrc3Log.getBlocks(icrc3, [{ start = i; length = Nat.min(len - i, 500) }]).blocks;
            if (blocks.size() == 0) { i := len } else {
                for (b in blocks.vals()) {
                    switch (b.block) {
                        case (#Map(fields)) {
                            var bt = "";
                            var tx: [(Text, T3.Value)] = [];
                            for ((k, v) in fields.vals()) {
                                switch (k, v) {
                                    case ("btype", #Text(t)) { bt := t };
                                    case ("tx", #Map(m)) { tx := m };
                                    case _ {};
                                };
                            };
                            indexIcpTxs(b.id, bt, tx);
                        };
                        case _ {};
                    };
                    i := b.id + 1;
                };
            };
        };
        icpTxIndexedTo := len;
    };
    func pv(p: Principal): T3.Value { Icrc3Log.principal(p) };
    func av(a: T.Account): T3.Value { Icrc3Log.account(a.owner, a.subaccount) };
    func n64(n: Nat64): T3.Value { Icrc3Log.nat64(n) };
    func tv(t: Int): T3.Value { if (t >= 0) #Nat(Int.abs(t)) else #Int(t) };
    func flag(b: Bool): T3.Value { #Nat(if b 1 else 0) };
    func optPv(p: ?Principal): T3.Value { switch (p) { case (?x) pv(x); case null #Text("none") } };
    func txts(ts: [Text]): T3.Value { #Array(Array.map<Text, T3.Value>(ts, func(t) { #Text(t) })) };
    func nats(ns: [Nat]): T3.Value { #Array(Array.map<Nat, T3.Value>(ns, func(n) { #Nat(n) })) };
    /// Optional fields: present when `?v`, omitted when null.
    func opt(key: Text, v: ?T3.Value): [(Text, T3.Value)] { switch (v) { case (?x) [(key, x)]; case null [] } };
    func optText(t: ?Text): ?T3.Value { switch (t) { case (?x) ?#Text(x); case null null } };

    func appValue(a: AppInfo): T3.Value {
        #Map(Array.flatten<(Text, T3.Value)>([
            [("app_id", #Text(a.appId)), ("numeric_app_id", #Nat(a.numericAppId)), ("publisher_id", #Nat(a.publisherId)),
             ("name", #Text(a.name)), ("mint_price_e8s", n64(a.mintPriceE8s)), ("premium_mint_price_e8s", n64(a.premiumMintPriceE8s)),
             ("families", txts(a.families)), ("enabled", flag(a.enabled))],
            opt("view_url", optText(a.viewUrl)), opt("manage_url", optText(a.manageUrl)), opt("mint_url", optText(a.mintUrl)),
            opt("payment_account", switch (a.paymentAccount) { case (?acc) ?av(acc); case null null }),
            opt("dao_cut_bps", switch (a.daoCutBasisPoints) { case (?b) ?#Nat(b); case null null }),
        ]));
    };
    func publisherValue(p: PublisherInfo): T3.Value {
        #Map(Array.flatten<(Text, T3.Value)>([
            [("publisher_id", #Nat(p.publisherId)), ("name", #Text(p.name))],
            opt("website_url", optText(p.websiteUrl)),
            [("owners", #Array(Array.map<Principal, T3.Value>(p.owners, pv))), ("verified", flag(p.verified)), ("families", txts(p.families)),
             ("default_payment_account", av(p.defaultPaymentAccount)), ("dao_cut_bps", #Nat(p.daoCutBasisPoints))],
        ]));
    };
    func versionValue(v: AppVersion): T3.Value {
        #Map(Array.flatten<(Text, T3.Value)>([
            [("major", #Nat(v.major)), ("minor", #Nat(v.minor)), ("patch", #Nat(v.patch))],
            if (v.wasmHash == "") [] else [("wasm_hash", #Text(v.wasmHash))],
            [("wasm_size", #Nat(v.wasmSize)), ("release_date", tv(v.releaseDate))],
            opt("wasm_url", optText(v.wasmUrl)), opt("source_url", optText(v.sourceUrl)),
        ]));
    };
    func verValue(major: Nat, minor: Nat, patch: Nat): T3.Value {
        #Map([("major", #Nat(major)), ("minor", #Nat(minor)), ("patch", #Nat(patch))]);
    };
    func officialValue(v: T.OfficialVersion): T3.Value {
        #Map([("major", #Nat(v.major)), ("minor", #Nat(v.minor)), ("patch", #Nat(v.patch)),
              ("wasm_hash", #Text(v.wasmHash)), ("wasm_url", #Text(v.wasmUrl)), ("source_url", #Text(v.sourceUrl))]);
    };

    func icrc3_config<system>(caller: Principal, key: Text, value: T3.Value, old_value: ?T3.Value) {
        let base: [(Text, T3.Value)] = [("caller", pv(caller)), ("key", #Text(key)), ("value", value)];
        icrc3_add<system>("sneedapp_config_update", switch (old_value) { case (?o) Array.append(base, [("old_value", o)]); case null base });
    };
    /// A config-update block when the value changed.
    func icrc3_config_change<system>(caller: Principal, key: Text, value: T3.Value, old_value: T3.Value) {
        if (value != old_value) { icrc3_config<system>(caller, key, value, ?old_value) };
    };
    // update blocks only when a logged field changed (a description-only edit appends nothing)
    func icrc3_app_update<system>(caller: Principal, method: Text, old: AppInfo, new: AppInfo) {
        if (appValue(old) != appValue(new)) {
            icrc3_add<system>("sneedapp_app_update", [("caller", pv(caller)), ("method", #Text(method)), ("app", appValue(new)), ("old_app", appValue(old))]);
        };
    };
    /// After an app was written: its update block, when a logged field changed.
    func icrc3_app_written<system>(caller: Principal, method: Text, old: AppInfo) {
        switch (appByNumericId.get(old.numericAppId)) {
            case (?now) { icrc3_app_update<system>(caller, method, old, now) };
            case null {};
        };
    };
    func icrc3_publisher_update<system>(caller: Principal, method: Text, old: PublisherInfo, new: PublisherInfo) {
        if (publisherValue(old) != publisherValue(new)) {
            icrc3_add<system>("sneedapp_publisher_update", [("caller", pv(caller)), ("method", #Text(method)), ("publisher", publisherValue(new)), ("old_publisher", publisherValue(old))]);
        };
    };
    /// After a publisher was written: its update block, when it changed.
    func icrc3_publisher_written<system>(caller: Principal, method: Text, old: PublisherInfo) {
        switch (publisherMap.get(old.publisherId)) {
            case (?now) { icrc3_publisher_update<system>(caller, method, old, now) };
            case null {};
        };
    };
    /// One block per official version (keyed by lowercase hash) that the change added, replaced or dropped.
    func icrc3_official_changes<system>(caller: Principal, method: Text, old: [T.OfficialVersion], new: [T.OfficialVersion]) {
        let find = func(list: [T.OfficialVersion], hash: Text): ?T.OfficialVersion {
            Array.find<T.OfficialVersion>(list, func(v) { Text.toLowercase(v.wasmHash) == hash });
        };
        for (v in old.vals()) {
            if (find(new, Text.toLowercase(v.wasmHash)) == null) {
                icrc3_add<system>("sneedapp_official_version_remove", [("caller", pv(caller)), ("method", #Text(method)), ("old_official", officialValue(v))]);
            };
        };
        for (v in new.vals()) {
            let base: [(Text, T3.Value)] = [("caller", pv(caller)), ("method", #Text(method)), ("official", officialValue(v))];
            switch (find(old, Text.toLowercase(v.wasmHash))) {
                case null { icrc3_add<system>("sneedapp_official_version_set", base) };
                case (?o) { if (o != v) { icrc3_add<system>("sneedapp_official_version_set", Array.append(base, [("old_official", officialValue(o))])) } };
            };
        };
    };
    func icrc3_wallet_register<system>(caller: Principal, user: Principal, canisterId: Principal, appId: Text) {
        icrc3_add<system>("sneedapp_wallet_register", Array.append<(Text, T3.Value)>(
            [("caller", pv(caller)), ("user", pv(user)), ("canister_id", pv(canisterId))],
            if (appId == "") [] else [("app_id", #Text(appId))]));
    };

    // -- App Version Helpers --

    func makeVersionKey(appId: Text, major: Nat, minor: Nat, patch: Nat): Text {
        appId # ":" # Nat.toText(major) # "." # Nat.toText(minor) # "." # Nat.toText(patch);
    };

    func getAppById(appId: Text): ?AppInfo {
        Array.find<AppInfo>(apps, func(a) { a.appId == appId });
    };

    func getVersionsForApp(appId: Text): [AppVersion] {
        for (pair in appVersions.vals()) {
            if (pair.0 == appId) return pair.1;
        };
        [];
    };

    func setVersionsForApp(appId: Text, versions: [AppVersion]) {
        var found = false;
        appVersions := Array.map<(Text, [AppVersion]), (Text, [AppVersion])>(
            appVersions,
            func(pair) {
                if (pair.0 == appId) {
                    found := true;
                    (pair.0, versions);
                } else {
                    pair;
                };
            }
        );
        if (not found and versions.size() > 0) {
            appVersions := Array.append(appVersions, [(appId, versions)]);
        };
    };

    func versionToInfo(v: AppVersion, appId: Text): AppVersionInfo {
        {
            major = v.major;
            minor = v.minor;
            patch = v.patch;
            wasmHash = v.wasmHash;
            wasmUrl = v.wasmUrl;
            sourceUrl = v.sourceUrl;
            releaseNotes = v.releaseNotes;
            releaseDate = v.releaseDate;
            wasmSize = v.wasmSize;
            hasWasm = appVersionWasmsMap.get(makeVersionKey(appId, v.major, v.minor, v.patch)) != null;
        };
    };

    func findVersion(appId: Text, major: Nat, minor: Nat, patch: Nat): ?AppVersion {
        let versions = getVersionsForApp(appId);
        Array.find<AppVersion>(versions, func(v) { v.major == major and v.minor == minor and v.patch == patch });
    };

    // True when version a is higher than version b (major, then minor, then patch)
    func versionGreater(a: AppVersion, b: AppVersion): Bool {
        if (a.major != b.major) { return a.major > b.major };
        if (a.minor != b.minor) { return a.minor > b.minor };
        a.patch > b.patch;
    };

    // The highest version (semantic order) that has a WASM blob
    func getLatestVersionWithWasm(appId: Text): ?AppVersion {
        let versions = getVersionsForApp(appId);
        var best: ?AppVersion = null;
        for (v in versions.vals()) {
            let key = makeVersionKey(appId, v.major, v.minor, v.patch);
            if (appVersionWasmsMap.get(key) != null) {
                switch (best) {
                    case null { best := ?v };
                    case (?b) { if (versionGreater(v, b)) { best := ?v } };
                };
            };
        };
        best;
    };

    // -- WASM checks --

    // A WASM module ("\00asm") or a gzipped one (1f 8b), as install_code accepts
    func looksLikeWasm(wasm: Blob): Bool {
        let b = Blob.toArray(wasm);
        if (b.size() >= 4 and b[0] == 0x00 and b[1] == 0x61 and b[2] == 0x73 and b[3] == 0x6d) { return true };
        b.size() >= 2 and b[0] == 0x1f and b[1] == 0x8b;
    };

    func hexOf(b: Blob): Text {
        let digits = Iter.toArray("0123456789abcdef".chars());
        var out = "";
        for (byte in b.vals()) {
            let n = Nat8.toNat(byte);
            out #= Text.fromChar(digits[n / 16]) # Text.fromChar(digits[n % 16]);
        };
        out;
    };

    func wasmSha256Hex(wasm: Blob): Text { hexOf(Sha256.fromBlob(#sha256, wasm)) };

    // The hash to store for a version given its declared hash and the actual
    // blob: an empty declaration takes the actual sha256; any other declaration
    // must equal it (hex, case-insensitive), otherwise the call traps.
    func checkedWasmHash(declared: Text, wasm: Blob): Text {
        let actual = wasmSha256Hex(wasm);
        let d = Text.toLowercase(Text.trim(declared, #char ' '));
        if (d == "") { return actual };
        if (d != actual) {
            Debug.trap("wasmHash mismatch: declared " # declared # " but the uploaded wasm has sha256 " # actual);
        };
        actual;
    };

    // -- Mint Log Helpers --

    func addMintLogEntry(
        canisterId: Principal, minter: Principal,
        appId: Text, numAppId: Nat, pubId: Nat,
        major: Nat, minor: Nat, patch: Nat,
        icpPaidE8s: Nat64, wasPremium: Bool,
        daoCutE8s: Nat64, publisherRevenueE8s: Nat64
    ) {
        let entry: MintLogEntry = {
            index = mintLogNextIndex;
            canisterId = canisterId;
            minter = minter;
            appId = appId;
            numericAppId = numAppId;
            publisherId = pubId;
            versionMajor = major;
            versionMinor = minor;
            versionPatch = patch;
            mintedAt = Time.now();
            icpPaidE8s = icpPaidE8s;
            wasPremium = wasPremium;
            daoCutE8s = daoCutE8s;
            publisherRevenueE8s = publisherRevenueE8s;
        };
        mintLog := Array.append(mintLog, [entry]);
        mintLogIndexMap.put(canisterId, mintLogNextIndex);
        mintLogNextIndex += 1;
    };

    // -- Publisher Helpers --

    func getPublisherById(publisherId: Nat): ?PublisherInfo {
        publisherMap.get(publisherId);
    };

    func isPublisherOwner(caller: Principal, publisherId: Nat): Bool {
        switch (publisherMap.get(publisherId)) {
            case null { false };
            case (?pub) {
                for (owner in pub.owners.vals()) {
                    if (Principal.equal(owner, caller)) { return true };
                };
                false;
            };
        };
    };

    func isPublisherOwnerOrAdmin(caller: Principal, publisherId: Nat): Bool {
        isAdmin(caller) or isPublisherOwner(caller, publisherId);
    };

    func isAppManagerAuthorized(caller: Principal, app: AppInfo): Bool {
        isPublisherOwnerOrAdmin(caller, app.publisherId);
    };

    func getEffectiveDaoCutBps(app: AppInfo): Nat {
        switch (app.daoCutBasisPoints) {
            case (?bps) { bps };
            case null {
                switch (publisherMap.get(app.publisherId)) {
                    case (?pub) { pub.daoCutBasisPoints };
                    case null { 1000 }; // 10% fallback
                };
            };
        };
    };

    func getAppByNumericIdHelper(numericAppId: Nat): ?AppInfo {
        appByNumericId.get(numericAppId);
    };

    // Rebuild the app lookup indexes from the apps array
    func rebuildAppIndexes() {
        appByNumericId := HashMap.HashMap<Nat, AppInfo>(apps.size(), natEqual, natHash);
        appByStringId := HashMap.HashMap<Text, Nat>(apps.size(), Text.equal, Text.hash);
        for (app in apps.vals()) {
            appByNumericId.put(app.numericAppId, app);
            appByStringId.put(app.appId, app.numericAppId);
        };
    };

    // Update app in the apps array and indexes
    func updateAppInStorage(updatedApp: AppInfo) {
        apps := Array.map<AppInfo, AppInfo>(apps, func(a) {
            if (a.numericAppId == updatedApp.numericAppId) { updatedApp } else { a };
        });
        appByNumericId.put(updatedApp.numericAppId, updatedApp);
        appByStringId.put(updatedApp.appId, updatedApp.numericAppId);
    };

    // -- Stats Update Helpers --

    func getOrInitPublisherStats(publisherId: Nat): PublisherStats {
        switch (publisherStatsMap.get(publisherId)) {
            case (?s) { s };
            case null { { publisherId = publisherId; totalRevenueE8s = 0; totalWithdrawnE8s = 0; totalDaoCutE8s = 0; totalMintCount = 0 } };
        };
    };

    func getOrInitAppRevenueStats(numericAppId: Nat, publisherId: Nat): AppRevenueStats {
        switch (appRevenueStatsMap.get(numericAppId)) {
            case (?s) { s };
            case null { { numericAppId = numericAppId; publisherId = publisherId; totalRevenueE8s = 0; totalWithdrawnE8s = 0; totalDaoCutE8s = 0; mintCount = 0 } };
        };
    };

    func updateStatsOnMint(publisherId: Nat, numericAppId: Nat, publisherRevenueE8s: Nat, daoCutE8s: Nat) {
        let ps = getOrInitPublisherStats(publisherId);
        publisherStatsMap.put(publisherId, {
            publisherId = ps.publisherId;
            totalRevenueE8s = ps.totalRevenueE8s + publisherRevenueE8s;
            totalWithdrawnE8s = ps.totalWithdrawnE8s;
            totalDaoCutE8s = ps.totalDaoCutE8s + daoCutE8s;
            totalMintCount = ps.totalMintCount + 1;
        });

        let ars = getOrInitAppRevenueStats(numericAppId, publisherId);
        appRevenueStatsMap.put(numericAppId, {
            numericAppId = ars.numericAppId;
            publisherId = ars.publisherId;
            totalRevenueE8s = ars.totalRevenueE8s + publisherRevenueE8s;
            totalWithdrawnE8s = ars.totalWithdrawnE8s;
            totalDaoCutE8s = ars.totalDaoCutE8s + daoCutE8s;
            mintCount = ars.mintCount + 1;
        });
    };

    func updateStatsOnWithdrawal(publisherId: Nat, numericAppId: ?Nat, amount: Nat) {
        let ps = getOrInitPublisherStats(publisherId);
        publisherStatsMap.put(publisherId, {
            publisherId = ps.publisherId;
            totalRevenueE8s = ps.totalRevenueE8s;
            totalWithdrawnE8s = ps.totalWithdrawnE8s + amount;
            totalDaoCutE8s = ps.totalDaoCutE8s;
            totalMintCount = ps.totalMintCount;
        });
        switch (numericAppId) {
            case (?appId) {
                let ars = getOrInitAppRevenueStats(appId, publisherId);
                appRevenueStatsMap.put(appId, {
                    numericAppId = ars.numericAppId;
                    publisherId = ars.publisherId;
                    totalRevenueE8s = ars.totalRevenueE8s;
                    totalWithdrawnE8s = ars.totalWithdrawnE8s + amount;
                    totalDaoCutE8s = ars.totalDaoCutE8s;
                    mintCount = ars.mintCount;
                });
            };
            case null {};
        };
    };

    // Initialize publisher 0 (Sneed DAO) if it doesn't exist
    func ensurePublisher0Exists() {
        switch (publisherMap.get(0)) {
            case (?_) {}; // already exists
            case null {
                let pub0: PublisherInfo = {
                    publisherId = 0;
                    name = "Sneed DAO";
                    description = "Official Sneed DAO apps";
                    websiteUrl = ?"https://sneed.xyz";
                    logoUrl = null;
                    links = [];
                    owners = admins;
                    verified = true;
                    families = ["sneed-bots"];
                    defaultPaymentAccount = feeDestination;
                    daoCutBasisPoints = 10000; // 100%
                    createdAt = Time.now();
                };
                publisherMap.put(0, pub0);
            };
        };
    };

    // Run on initial install (postupgrade handles upgrades)
    ensurePublisher0Exists();

    // ============================================
    // ADMIN MANAGEMENT
    // ============================================

    func isAdmin(principal: Principal): Bool {
        for (admin in admins.vals()) {
            if (Principal.equal(admin, principal)) {
                return true;
            };
        };
        false;
    };

    func isAdminOrGovernance(principal: Principal): Bool {
        if (isAdmin(principal)) { return true };
        switch (sneedGovernance) {
            case (?gov) { Principal.equal(principal, gov) };
            case null { false };
        };
    };

    public shared ({ caller }) func addAdmin(newAdmin: Principal): async () {
        assert(isAdmin(caller));
        if (not isAdmin(newAdmin)) {
            admins := Array.append(admins, [newAdmin]);
            icrc3_config<system>(caller, "admin_added", pv(newAdmin), null);
        };
    };

    public shared ({ caller }) func removeAdmin(adminToRemove: Principal): async () {
        assert(isAdmin(caller));
        assert(admins.size() > 1); // Keep at least one admin
        let wasAdmin = isAdmin(adminToRemove);
        admins := Array.filter<Principal>(admins, func(a) { not Principal.equal(a, adminToRemove) });
        if (wasAdmin) { icrc3_config<system>(caller, "admin_removed", pv(adminToRemove), null) };
    };

    public query func getAdmins(): async [Principal] {
        admins;
    };

    public shared ({ caller }) func setSneedGovernance(governance: ?Principal): async () {
        assert(isAdmin(caller));
        let old = sneedGovernance;
        sneedGovernance := governance;
        icrc3_config_change<system>(caller, "sneed_governance", optPv(governance), optPv(old));
    };

    public query func getSneedGovernance(): async ?Principal {
        sneedGovernance;
    };

    // ============================================
    // PAYMENT CONFIGURATION
    // ============================================

    public shared ({ caller }) func setPaymentConfig(config: T.PaymentConfig): async () {
        assert(isAdminOrGovernance(caller));
        icrc3_config_change<system>(caller, "creation_fee_e8s", n64(config.creationFeeE8s), n64(creationFeeE8s));
        icrc3_config_change<system>(caller, "target_cycles", #Nat(config.targetCyclesAmount), #Nat(targetCyclesAmount));
        icrc3_config_change<system>(caller, "fee_destination", av(config.feeDestination), av(feeDestination));
        icrc3_config_change<system>(caller, "payment_required", flag(config.paymentRequired), flag(paymentRequired));
        creationFeeE8s := config.creationFeeE8s;
        targetCyclesAmount := config.targetCyclesAmount;
        feeDestination := config.feeDestination;
        paymentRequired := config.paymentRequired;
    };

    public query func getPaymentConfig(): async T.PaymentConfig {
        {
            creationFeeE8s = creationFeeE8s;
            targetCyclesAmount = targetCyclesAmount;
            feeDestination = feeDestination;
            paymentRequired = paymentRequired;
        };
    };

    public shared ({ caller }) func setCreationFee(feeE8s: Nat64): async () {
        assert(isAdminOrGovernance(caller));
        icrc3_config_change<system>(caller, "creation_fee_e8s", n64(feeE8s), n64(creationFeeE8s));
        creationFeeE8s := feeE8s;
    };

    public shared ({ caller }) func setTargetCycles(cycles: Nat): async () {
        assert(isAdminOrGovernance(caller));
        icrc3_config_change<system>(caller, "target_cycles", #Nat(cycles), #Nat(targetCyclesAmount));
        targetCyclesAmount := cycles;
    };

    public shared ({ caller }) func setFeeDestination(destination: T.Account): async () {
        assert(isAdminOrGovernance(caller));
        icrc3_config_change<system>(caller, "fee_destination", av(destination), av(feeDestination));
        feeDestination := destination;
    };
    
    // Calculate ICP needed to acquire target cycles based on current CMC rate
    // Returns amount in e8s, or 0 if rate unavailable
    public func calculateIcpForCycles(targetCycles: Nat): async Nat64 {
        try {
            let rateResponse = await cmc.get_icp_xdr_conversion_rate();
            let xdrPerIcp = rateResponse.data.xdr_permyriad_per_icp; // XDR per ICP * 10000
            
            // 1 XDR = 1 Trillion cycles (1T)
            // Cycles per ICP = (xdrPerIcp / 10000) * 1_000_000_000_000
            // = xdrPerIcp * 100_000_000 (cycles per ICP)
            let cyclesPerIcp: Nat = Nat64.toNat(xdrPerIcp) * 100_000_000;
            
            if (cyclesPerIcp == 0) {
                return 0;
            };
            
            // ICP needed (in e8s) = targetCycles * 100_000_000 / cyclesPerIcp
            // We add 5% buffer to account for rate fluctuations
            let icpE8sNeeded = (targetCycles * 100_000_000 * 105) / (cyclesPerIcp * 100);
            
            Nat64.fromNat(icpE8sNeeded);
        } catch (_) {
            0; // Return 0 if we can't get the rate
        };
    };
    
    // Query the current conversion rate info
    public func getConversionRate(): async { cyclesPerIcp: Nat; xdrPermyriadPerIcp: Nat64 } {
        let rateResponse = await cmc.get_icp_xdr_conversion_rate();
        let xdrPerIcp = rateResponse.data.xdr_permyriad_per_icp;
        let cyclesPerIcp = Nat64.toNat(xdrPerIcp) * 100_000_000;
        { cyclesPerIcp = cyclesPerIcp; xdrPermyriadPerIcp = xdrPerIcp };
    };

    public shared ({ caller }) func setPaymentRequired(required: Bool): async () {
        assert(isAdminOrGovernance(caller));
        icrc3_config_change<system>(caller, "payment_required", flag(required), flag(paymentRequired));
        paymentRequired := required;
    };
    
    // ============================================
    // PREMIUM DISCOUNT CONFIGURATION
    // ============================================
    
    // Get the premium creation fee (discounted fee for Sneed Premium members)
    public query func getPremiumCreationFee(): async Nat64 {
        premiumCreationFeeE8s;
    };
    
    // Set the premium creation fee (admin only)
    public shared ({ caller }) func setPremiumCreationFee(feeE8s: Nat64): async () {
        assert(isAdminOrGovernance(caller));
        icrc3_config_change<system>(caller, "premium_creation_fee_e8s", n64(feeE8s), n64(premiumCreationFeeE8s));
        premiumCreationFeeE8s := feeE8s;
    };

    // ============================================
    // SPECIAL PRICES (spec/special_prices.md)
    // ============================================
    // The mint fee of a Sneed DAO app (publisher 0, and createNeuronManager) is the lowest of the
    // regular price, the premium price (members), the admin price (people on this canister's admin
    // list) and the caller's partner price (until its expiry). Ties keep the earlier tier.

    func specialPricesFields(p: SpecialMintPrices): [(Text, ?Nat)] { [("mint_fee_e8s", p.mint_fee_e8s)] };

    func validSpecialPrices(p: SpecialMintPrices): ?Text {
        switch (p.mint_fee_e8s) {
            case (?v) { if (v > 18_446_744_073_709_551_615) { return ?"mint_fee_e8s is larger than a nat64" } };
            case null {};
        };
        null;
    };

    /// The admin and partner overrides of the mint fee that apply to `who` now.
    func specialMintOverrides(who: Principal): (?Nat, ?Nat) {
        let admin = if (isAdmin(who) and SpecialPrices.isPerson(who)) { specialAdminPrices.mint_fee_e8s } else { null };
        let partner = switch (SpecialPrices.activePartner(specialPartners, who, Time.now())) {
            case (?e) { e.prices.mint_fee_e8s };
            case null { null };
        };
        (admin, partner);
    };

    /// What `who` pays for a mint whose regular and premium prices are given. Members pay the
    /// premium price as before; special prices apply only to Sneed DAO mints (`daoFee`).
    func effectiveMintPrice(who: Principal, regular: Nat64, premium: Nat64, isPremiumMember: Bool, daoFee: Bool): (Nat64, SpecialPrices.Tier) {
        let base: Nat64 = if (isPremiumMember) { premium } else { regular };
        let baseTier: SpecialPrices.Tier = if (isPremiumMember) { #premium } else { #regular };
        if (not daoFee) { return (base, baseTier) };
        let (admin, partner) = specialMintOverrides(who);
        let (price, tier) = SpecialPrices.lowest(Nat64.toNat(base), null, admin, partner);
        (Nat64.fromNat(price), switch (tier) { case (#regular) baseTier; case t t });
    };

    public shared ({ caller }) func set_admin_prices(prices: SpecialMintPrices): async { #ok; #err: Text } {
        if (not isAdminOrGovernance(caller)) { return #err("Only admins can set special prices") };
        switch (validSpecialPrices(prices)) { case (?e) { return #err(e) }; case null {} };
        let old = specialAdminPrices;
        specialAdminPrices := prices;
        icrc3_config_change<system>(caller, "admin_prices", SpecialPrices.overridesValue(specialPricesFields(prices)), SpecialPrices.overridesValue(specialPricesFields(old)));
        #ok;
    };

    public shared ({ caller }) func set_partner_prices(partner: Principal, entry: PartnerMintPrices): async { #ok; #err: Text } {
        if (not isAdminOrGovernance(caller)) { return #err("Only admins can set special prices") };
        switch (SpecialPrices.validatePartner(specialPartners, partner, entry, Time.now())) { case (?e) { return #err(e) }; case null {} };
        switch (validSpecialPrices(entry.prices)) { case (?e) { return #err(e) }; case null {} };
        let old = Map.get(specialPartners, Map.phash, partner);
        Map.set(specialPartners, Map.phash, partner, entry);
        let value = SpecialPrices.partnerValue(entry.label_, specialPricesFields(entry.prices), entry.expires_at);
        icrc3_add<system>("sneedapp_config_update", Array.flatten<(Text, T3.Value)>([
            [("caller", pv(caller)), ("key", #Text("partner_prices")), ("partner", pv(partner)), ("value", value)],
            switch (old) { case (?o) [("old_value", SpecialPrices.partnerValue(o.label_, specialPricesFields(o.prices), o.expires_at))]; case null [] },
        ]));
        #ok;
    };

    public shared ({ caller }) func remove_partner_prices(partner: Principal): async { #ok; #err: Text } {
        if (not isAdminOrGovernance(caller)) { return #err("Only admins can set special prices") };
        switch (Map.remove(specialPartners, Map.phash, partner)) {
            case null { #err("No partner prices for this principal") };
            case (?o) {
                icrc3_add<system>("sneedapp_config_update", [
                    ("caller", pv(caller)), ("key", #Text("partner_prices")), ("partner", pv(partner)), ("value", #Text("removed")),
                    ("old_value", SpecialPrices.partnerValue(o.label_, specialPricesFields(o.prices), o.expires_at)),
                ]);
                #ok;
            };
        };
    };

    public query func get_special_prices(): async { admin_prices: SpecialMintPrices; partners: [SpecialPrices.PartnerListing<SpecialMintPrices>] } {
        { admin_prices = specialAdminPrices; partners = SpecialPrices.listing(specialPartners) };
    };

    public query func get_special_prices_for(who: Principal): async { admin_prices: ?SpecialMintPrices; partner: ?PartnerMintPrices } {
        {
            admin_prices = if (isAdmin(who) and SpecialPrices.isPerson(who)) { ?specialAdminPrices } else { null };
            partner = SpecialPrices.activePartner(specialPartners, who, Time.now());
        };
    };
    
    // Get the Sneed Premium canister ID
    public query func getSneedPremiumCanisterId(): async ?Principal {
        sneedPremiumCanisterId;
    };
    
    // Set the Sneed Premium canister ID (admin only)
    public shared ({ caller }) func setSneedPremiumCanisterId(canisterId: ?Principal): async () {
        assert(isAdminOrGovernance(caller));
        icrc3_config_change<system>(caller, "sneed_premium_canister_id", optPv(canisterId), optPv(sneedPremiumCanisterId));
        sneedPremiumCanisterId := canisterId;
    };

// Not exposed since potentially async call (can't be query) that costs cycles.
/*    
    // Check if a user is a Sneed Premium member (uses cache)
    public func checkUserPremiumStatus(user: Principal): async Bool {
        switch (sneedPremiumCanisterId) {
            case null { false }; // No premium canister configured
            case (?canisterId) {
                await* PremiumClient.isPremium(premiumCache, canisterId, user);
            };
        };
    };
*/

    // Get the cycles allocated to new canisters
    public query func getCanisterCreationCycles(): async Nat {
        canisterCreationCycles;
    };

    // Set the cycles allocated to new canisters (admin only)
    public shared ({ caller }) func setCanisterCreationCycles(cycles: Nat): async () {
        assert(isAdminOrGovernance(caller));
        icrc3_config_change<system>(caller, "canister_creation_cycles", #Nat(cycles), #Nat(canisterCreationCycles));
        canisterCreationCycles := cycles;
    };

    // ============================================
    // PUBLISHER MANAGEMENT
    // ============================================

    public query func getPublisher(publisherId: Nat): async ?PublisherInfo {
        publisherMap.get(publisherId);
    };

    public query func getPublishers(): async [PublisherInfo] {
        Iter.toArray(Iter.map<(Nat, PublisherInfo), PublisherInfo>(publisherMap.entries(), func(e) { e.1 }));
    };

    public query func getVerifiedPublishers(): async [PublisherInfo] {
        let buf = Buffer.Buffer<PublisherInfo>(publisherMap.size());
        for ((_, pub) in publisherMap.entries()) {
            if (pub.verified) { buf.add(pub) };
        };
        Buffer.toArray(buf);
    };

    public query func getPublishersByOwner(owner: Principal): async [PublisherInfo] {
        let buf = Buffer.Buffer<PublisherInfo>(4);
        for ((_, pub) in publisherMap.entries()) {
            let isOwner = Array.find<Principal>(pub.owners, func(o) { Principal.equal(o, owner) });
            if (isOwner != null) { buf.add(pub) };
        };
        Buffer.toArray(buf);
    };

    public shared ({ caller }) func createPublisher(input: CreatePublisherInput): async { #Ok: Nat; #Err: Text } {
        if (Principal.isAnonymous(caller)) { return #Err("Anonymous callers cannot create publishers") };
        let id = nextPublisherId;
        nextPublisherId += 1;
        let pub: PublisherInfo = {
            publisherId = id;
            name = input.name;
            description = input.description;
            websiteUrl = input.websiteUrl;
            logoUrl = input.logoUrl;
            links = input.links;
            owners = [caller];
            verified = false;
            families = [];
            defaultPaymentAccount = input.defaultPaymentAccount;
            daoCutBasisPoints = 1000; // 10% default
            createdAt = Time.now();
        };
        publisherMap.put(id, pub);
        icrc3_add<system>("sneedapp_publisher_create", [("caller", pv(caller)), ("publisher", publisherValue(pub))]);
        #Ok(id);
    };

    public shared ({ caller }) func updatePublisher(publisherId: Nat, input: UpdatePublisherInput): async { #Ok; #Err: Text } {
        switch (publisherMap.get(publisherId)) {
            case null { #Err("Publisher not found") };
            case (?pub) {
                if (not isPublisherOwnerOrAdmin(caller, publisherId)) { return #Err("Not authorized") };
                publisherMap.put(publisherId, {
                    publisherId = pub.publisherId;
                    name = input.name;
                    description = input.description;
                    websiteUrl = input.websiteUrl;
                    logoUrl = input.logoUrl;
                    links = input.links;
                    owners = pub.owners;
                    verified = pub.verified;
                    families = pub.families;
                    defaultPaymentAccount = input.defaultPaymentAccount;
                    daoCutBasisPoints = pub.daoCutBasisPoints;
                    createdAt = pub.createdAt;
                });
                icrc3_publisher_written<system>(caller, "updatePublisher", pub);
                #Ok;
            };
        };
    };

    public shared ({ caller }) func addPublisherOwner(publisherId: Nat, newOwner: Principal): async { #Ok; #Err: Text } {
        switch (publisherMap.get(publisherId)) {
            case null { #Err("Publisher not found") };
            case (?pub) {
                if (not isPublisherOwnerOrAdmin(caller, publisherId)) { return #Err("Not authorized") };
                let already = Array.find<Principal>(pub.owners, func(o) { Principal.equal(o, newOwner) });
                if (already != null) { return #Err("Already an owner") };
                publisherMap.put(publisherId, {
                    publisherId = pub.publisherId;
                    name = pub.name;
                    description = pub.description;
                    websiteUrl = pub.websiteUrl;
                    logoUrl = pub.logoUrl;
                    links = pub.links;
                    owners = Array.append(pub.owners, [newOwner]);
                    verified = pub.verified;
                    families = pub.families;
                    defaultPaymentAccount = pub.defaultPaymentAccount;
                    daoCutBasisPoints = pub.daoCutBasisPoints;
                    createdAt = pub.createdAt;
                });
                icrc3_publisher_written<system>(caller, "addPublisherOwner", pub);
                #Ok;
            };
        };
    };

    public shared ({ caller }) func removePublisherOwner(publisherId: Nat, ownerToRemove: Principal): async { #Ok; #Err: Text } {
        switch (publisherMap.get(publisherId)) {
            case null { #Err("Publisher not found") };
            case (?pub) {
                if (not isPublisherOwnerOrAdmin(caller, publisherId)) { return #Err("Not authorized") };
                if (pub.owners.size() <= 1) { return #Err("Cannot remove the last owner") };
                let newOwners = Array.filter<Principal>(pub.owners, func(o) { not Principal.equal(o, ownerToRemove) });
                if (newOwners.size() == pub.owners.size()) { return #Err("Principal is not an owner") };
                publisherMap.put(publisherId, {
                    publisherId = pub.publisherId;
                    name = pub.name;
                    description = pub.description;
                    websiteUrl = pub.websiteUrl;
                    logoUrl = pub.logoUrl;
                    links = pub.links;
                    owners = newOwners;
                    verified = pub.verified;
                    families = pub.families;
                    defaultPaymentAccount = pub.defaultPaymentAccount;
                    daoCutBasisPoints = pub.daoCutBasisPoints;
                    createdAt = pub.createdAt;
                });
                icrc3_publisher_written<system>(caller, "removePublisherOwner", pub);
                #Ok;
            };
        };
    };

    public shared ({ caller }) func addPublisherFamily(publisherId: Nat, family: Text): async { #Ok; #Err: Text } {
        switch (publisherMap.get(publisherId)) {
            case null { #Err("Publisher not found") };
            case (?pub) {
                if (not isPublisherOwnerOrAdmin(caller, publisherId)) { return #Err("Not authorized") };
                let already = Array.find<Text>(pub.families, func(f) { f == family });
                if (already != null) { return #Err("Family already exists") };
                publisherMap.put(publisherId, {
                    publisherId = pub.publisherId;
                    name = pub.name;
                    description = pub.description;
                    websiteUrl = pub.websiteUrl;
                    logoUrl = pub.logoUrl;
                    links = pub.links;
                    owners = pub.owners;
                    verified = pub.verified;
                    families = Array.append(pub.families, [family]);
                    defaultPaymentAccount = pub.defaultPaymentAccount;
                    daoCutBasisPoints = pub.daoCutBasisPoints;
                    createdAt = pub.createdAt;
                });
                icrc3_publisher_written<system>(caller, "addPublisherFamily", pub);
                #Ok;
            };
        };
    };

    public shared ({ caller }) func removePublisherFamily(publisherId: Nat, family: Text): async { #Ok; #Err: Text } {
        switch (publisherMap.get(publisherId)) {
            case null { #Err("Publisher not found") };
            case (?pub) {
                if (not isPublisherOwnerOrAdmin(caller, publisherId)) { return #Err("Not authorized") };
                let newFamilies = Array.filter<Text>(pub.families, func(f) { f != family });
                publisherMap.put(publisherId, {
                    publisherId = pub.publisherId;
                    name = pub.name;
                    description = pub.description;
                    websiteUrl = pub.websiteUrl;
                    logoUrl = pub.logoUrl;
                    links = pub.links;
                    owners = pub.owners;
                    verified = pub.verified;
                    families = newFamilies;
                    defaultPaymentAccount = pub.defaultPaymentAccount;
                    daoCutBasisPoints = pub.daoCutBasisPoints;
                    createdAt = pub.createdAt;
                });
                icrc3_publisher_written<system>(caller, "removePublisherFamily", pub);
                // Cascade: remove this family from all of this publisher's apps
                // a named <system> function and a loop, not Array.map: appending log blocks needs the system capability
                func withoutFamily<system>(a : AppInfo) : AppInfo {
                    if (a.publisherId == publisherId) {
                        let updatedApp = {
                            appId = a.appId; numericAppId = a.numericAppId; publisherId = a.publisherId;
                            name = a.name; description = a.description; iconUrl = a.iconUrl;
                            mintPriceE8s = a.mintPriceE8s; premiumMintPriceE8s = a.premiumMintPriceE8s;
                            viewUrl = a.viewUrl; manageUrl = a.manageUrl; mintUrl = a.mintUrl;
                            families = Array.filter<Text>(a.families, func(f) { f != family });
                            paymentAccount = a.paymentAccount; daoCutBasisPoints = a.daoCutBasisPoints;
                            createdAt = a.createdAt; enabled = a.enabled;
                        };
                        appByNumericId.put(updatedApp.numericAppId, updatedApp);
                        icrc3_app_update<system>(caller, "removePublisherFamily", a, updatedApp);
                        updatedApp;
                    } else { a };
                };
                let results = Buffer.Buffer<AppInfo>(apps.size());
                for (a in apps.vals()) { results.add(withoutFamily<system>(a)) };
                apps := Buffer.toArray(results);
                #Ok;
            };
        };
    };

    // Admin-only publisher mutations
    public shared ({ caller }) func verifyPublisher(publisherId: Nat): async () {
        assert(isAdmin(caller));
        switch (publisherMap.get(publisherId)) {
            case null { assert(false) };
            case (?pub) {
                publisherMap.put(publisherId, {
                    publisherId = pub.publisherId; name = pub.name; description = pub.description;
                    websiteUrl = pub.websiteUrl; logoUrl = pub.logoUrl; links = pub.links;
                    owners = pub.owners; verified = true; families = pub.families;
                    defaultPaymentAccount = pub.defaultPaymentAccount;
                    daoCutBasisPoints = pub.daoCutBasisPoints; createdAt = pub.createdAt;
                });
                if (not pub.verified) { icrc3_add<system>("sneedapp_publisher_verify", [("caller", pv(caller)), ("publisher_id", #Nat(publisherId))]) };
            };
        };
    };

    public shared ({ caller }) func unverifyPublisher(publisherId: Nat): async () {
        assert(isAdmin(caller));
        switch (publisherMap.get(publisherId)) {
            case null { assert(false) };
            case (?pub) {
                publisherMap.put(publisherId, {
                    publisherId = pub.publisherId; name = pub.name; description = pub.description;
                    websiteUrl = pub.websiteUrl; logoUrl = pub.logoUrl; links = pub.links;
                    owners = pub.owners; verified = false; families = pub.families;
                    defaultPaymentAccount = pub.defaultPaymentAccount;
                    daoCutBasisPoints = pub.daoCutBasisPoints; createdAt = pub.createdAt;
                });
                if (pub.verified) { icrc3_add<system>("sneedapp_publisher_unverify", [("caller", pv(caller)), ("publisher_id", #Nat(publisherId))]) };
            };
        };
    };

    public shared ({ caller }) func setPublisherDaoCut(publisherId: Nat, basisPoints: Nat): async () {
        assert(isAdmin(caller));
        assert(basisPoints <= 10000);
        switch (publisherMap.get(publisherId)) {
            case null { assert(false) };
            case (?pub) {
                publisherMap.put(publisherId, {
                    publisherId = pub.publisherId; name = pub.name; description = pub.description;
                    websiteUrl = pub.websiteUrl; logoUrl = pub.logoUrl; links = pub.links;
                    owners = pub.owners; verified = pub.verified; families = pub.families;
                    defaultPaymentAccount = pub.defaultPaymentAccount;
                    daoCutBasisPoints = basisPoints; createdAt = pub.createdAt;
                });
                icrc3_publisher_written<system>(caller, "setPublisherDaoCut", pub);
            };
        };
    };

    // ============================================
    // MANAGER WASM MANAGEMENT
    // ============================================

    // Upload manager WASM module (admin only)
    // This WASM will be used when creating new manager canisters
    public shared ({ caller }) func setManagerWasm(wasm: Blob): async () {
        assert(isAdminOrGovernance(caller));
        managerWasm := ?wasm;
        icrc3_add<system>("sneedapp_manager_wasm_set", [("caller", pv(caller)), ("wasm_sha256", #Text(wasmSha256Hex(wasm))), ("wasm_size", #Nat(wasm.size()))]);
    };

    // Check if manager WASM is set
    public query func hasManagerWasm(): async Bool {
        switch (managerWasm) {
            case null { false };
            case (?_) { true };
        };
    };

    // Get manager WASM size (for verification)
    public query func getManagerWasmSize(): async Nat {
        switch (managerWasm) {
            case null { 0 };
            case (?wasm) { wasm.size() };
        };
    };

    // Clear manager WASM (admin only)
    public shared ({ caller }) func clearManagerWasm(): async () {
        assert(isAdminOrGovernance(caller));
        if (managerWasm != null) { icrc3_add<system>("sneedapp_manager_wasm_clear", [("caller", pv(caller))]) };
        managerWasm := null;
    };

    // ============================================
    // VERSION MANAGEMENT
    // ============================================

    // Get the current manager version (set by admin)
    public query func getCurrentVersion(): async T.Version {
        currentVersion;
    };

    // Set the current manager version (admin only)
    // Should be called when uploading a new WASM
    public shared ({ caller }) func setCurrentVersion(version: T.Version): async () {
        assert(isAdminOrGovernance(caller));
        icrc3_config_change<system>(caller, "current_version", verValue(version.major, version.minor, version.patch), verValue(currentVersion.major, currentVersion.minor, currentVersion.patch));
        currentVersion := version;
    };

    // ============================================
    // OFFICIAL VERSIONS REGISTRY
    // ============================================

    // Get all official versions (public)
    public query func getOfficialVersions(): async [T.OfficialVersion] {
        officialVersions;
    };

    // Get official version by WASM hash (public)
    public query func getOfficialVersionByHash(wasmHash: Text): async ?T.OfficialVersion {
        let lowerHash = Text.toLowercase(wasmHash);
        for (v in officialVersions.vals()) {
            if (Text.toLowercase(v.wasmHash) == lowerHash) {
                return ?v;
            };
        };
        null;
    };

    // Add a new official version (admin only)
    public shared ({ caller }) func addOfficialVersion(version: T.OfficialVersion): async () {
        assert(isAdmin(caller));
        let old = officialVersions;
        
        // Check if version with same hash already exists
        let lowerHash = Text.toLowercase(version.wasmHash);
        for (v in officialVersions.vals()) {
            if (Text.toLowercase(v.wasmHash) == lowerHash) {
                // Update existing version
                officialVersions := Array.map<T.OfficialVersion, T.OfficialVersion>(
                    officialVersions,
                    func(ov) {
                        if (Text.toLowercase(ov.wasmHash) == lowerHash) {
                            version;
                        } else {
                            ov;
                        };
                    }
                );
                icrc3_official_changes<system>(caller, "addOfficialVersion", old, officialVersions);
                return;
            };
        };
        
        // Add new version
        officialVersions := Array.append(officialVersions, [version]);
        icrc3_official_changes<system>(caller, "addOfficialVersion", old, officialVersions);
    };

    // Update an official version (admin only)
    public shared ({ caller }) func updateOfficialVersion(wasmHash: Text, version: T.OfficialVersion): async Bool {
        assert(isAdmin(caller));
        let old = officialVersions;
        let lowerHash = Text.toLowercase(wasmHash);
        var found = false;
        officialVersions := Array.map<T.OfficialVersion, T.OfficialVersion>(
            officialVersions,
            func(ov) {
                if (Text.toLowercase(ov.wasmHash) == lowerHash) {
                    found := true;
                    version;
                } else {
                    ov;
                };
            }
        );
        icrc3_official_changes<system>(caller, "updateOfficialVersion", old, officialVersions);
        found;
    };

    // Remove an official version (admin only)
    public shared ({ caller }) func removeOfficialVersion(wasmHash: Text): async Bool {
        assert(isAdmin(caller));
        
        let lowerHash = Text.toLowercase(wasmHash);
        let originalSize = officialVersions.size();
        let old = officialVersions;
        officialVersions := Array.filter<T.OfficialVersion>(
            officialVersions,
            func(ov) { Text.toLowercase(ov.wasmHash) != lowerHash }
        );
        icrc3_official_changes<system>(caller, "removeOfficialVersion", old, officialVersions);
        officialVersions.size() < originalSize;
    };

    // Set all official versions at once (admin only, for bulk updates)
    public shared ({ caller }) func setOfficialVersions(versions: [T.OfficialVersion]): async () {
        assert(isAdmin(caller));
        let old = officialVersions;
        officialVersions := versions;
        icrc3_official_changes<system>(caller, "setOfficialVersions", old, versions);
    };

    // ============================================
    // FACTORY OPERATIONS
    // ============================================

    // Compute subaccount for a user (standard ICRC1 subaccount derivation)
    // The subaccount is: [length_byte, principal_bytes..., 0_padding...]
    func principalToSubaccount(principal: Principal): Blob {
        let principalBytes = Blob.toArray(Principal.toBlob(principal));
        let subaccount = Array.init<Nat8>(32, 0);
        subaccount[0] := Nat8.fromNat(principalBytes.size());
        var i = 0;
        while (i < principalBytes.size() and i < 31) {
            subaccount[i + 1] := principalBytes[i];
            i += 1;
        };
        Blob.fromArray(Array.freeze(subaccount));
    };

    // Encode a Nat as 8-byte big-endian into a mutable array at the given offset
    func encodeNatBigEndian8(arr: [var Nat8], offset: Nat, n: Nat) {
        var val = n;
        var i = 7 : Nat;
        loop {
            arr[offset + i] := Nat8.fromNat(val % 256);
            val := val / 256;
            if (i == 0) { return };
            i -= 1;
        };
    };

    // Subaccount for publisher revenue: [0x50("P"), publisherId:8 bytes BE, zeros:23 bytes]
    func publisherRevenueSubaccount(publisherId: Nat): Blob {
        let sub = Array.init<Nat8>(32, 0);
        sub[0] := 0x50; // "P"
        encodeNatBigEndian8(sub, 1, publisherId);
        Blob.fromArray(Array.freeze(sub));
    };

    // Subaccount for app-specific revenue: [0x41("A"), publisherId:8 bytes BE, appNumericId:8 bytes BE, zeros:15 bytes]
    func appRevenueSubaccount(publisherId: Nat, appNumericId: Nat): Blob {
        let sub = Array.init<Nat8>(32, 0);
        sub[0] := 0x41; // "A"
        encodeNatBigEndian8(sub, 1, publisherId);
        encodeNatBigEndian8(sub, 9, appNumericId);
        Blob.fromArray(Array.freeze(sub));
    };

    // Get the revenue subaccount for an app (app-specific if it has a payment override, otherwise publisher-level)
    func getRevenueSubaccount(app: AppInfo): Blob {
        switch (app.paymentAccount) {
            case (?_) { appRevenueSubaccount(app.publisherId, app.numericAppId) };
            case null { publisherRevenueSubaccount(app.publisherId) };
        };
    };

    // Get the subaccount where user should send payment (unchanged - one per user)
    public query func getPaymentSubaccount(user: Principal): async Blob {
        principalToSubaccount(user);
    };

    // Get balance of user's payment subaccount on this canister
    public func getUserPaymentBalance(user: Principal): async Nat {
        let subaccount = principalToSubaccount(user);
        await ledger.icrc1_balance_of({
            owner = Principal.fromActor(this);
            subaccount = ?subaccount;
        });
    };

    // Allow user to withdraw their deposited payment
    public shared ({ caller }) func withdrawUserPayment(): async T.TransferResult {
        await* withdrawPaymentOf(caller);
    };

    func withdrawPaymentOf(caller: Principal): async* T.TransferResult {
        let subaccount = principalToSubaccount(caller);
        let fee = Nat64.toNat(T.ICP_FEE);

        // Refuse while a mint or another withdrawal for this caller is in flight.
        // Without this, a withdrawal racing a mint can drain the subaccount after
        // the mint's balance check but before its fee/publisher transfers settle,
        // letting the caller keep the price while the canister is still minted.
        if (isPaymentLocked(caller)) {
            return #Err(#TemporarilyUnavailable);
        };
        lockPayment(caller);

        try {
            // Get balance in user's subaccount
            let balance = await ledger.icrc1_balance_of({
                owner = Principal.fromActor(this);
                subaccount = ?subaccount;
            });

            // Check if there's anything to withdraw (accounting for fee)
            if (balance <= fee) {
                return #Err(#InsufficientFunds({ balance = balance }));
            };

            // Withdraw to caller's main account (balance - fee)
            let withdrawAmount = balance - fee;

            let result = await ledger.icrc1_transfer({
                to = { owner = caller; subaccount = null };
                fee = ?fee;
                memo = null;
                from_subaccount = ?subaccount;
                created_at_time = null;
                amount = withdrawAmount;
            });
            switch (result) {
                case (#Ok(blockIndex)) {
                    icrc3_add<system>("sneedapp_deposit_withdraw", [
                        ("caller", pv(caller)), ("amount_e8s", #Nat(withdrawAmount)), ("fee_e8s", #Nat(fee)),
                        ("to", av({ owner = caller; subaccount = null })), ("icp_tx", #Nat(blockIndex)),
                    ]);
                };
                case (#Err(_)) {};
            };
            result;
        } finally {
            unlockPayment(caller);
        };
    };

    // Callers with a withdrawUserToken of a ledger other than ICP running (transient). Separate
    // from the payment locks, so a slow or hostile token ledger never holds up the caller's mints.
    transient var tokenWithdrawLocks = Map.new<Principal, ()>();
    // Bounded wait (seconds) for calls to a token ledger named by the caller: an unknown canister
    // that never answers cannot keep a call context open (which would block stopping for upgrades)
    transient let TOKEN_LEDGER_TIMEOUT: Nat32 = 60;

    // Take back any ICRC-1 token sent by mistake to your own payment subaccount
    // (getPaymentSubaccount(you)) on `ledgerId`: the whole balance minus that ledger's fee goes to
    // your default account, never anywhere else. For the ICP ledger this is withdrawUserPayment
    // (same lock, same block). Logged as sneedapp_deposit_token_withdraw (ICRC-3).
    public shared ({ caller }) func withdrawUserToken(ledgerId: Principal): async T.TransferResult {
        if (Principal.isAnonymous(caller)) {
            return #Err(#GenericError({ message = "Sign in to withdraw"; error_code = 0 }));
        };
        if (ledgerId == Principal.fromText(T.LEDGER_CANISTER_ID)) {
            return await* withdrawPaymentOf(caller);
        };
        if (Map.has(tokenWithdrawLocks, Map.phash, caller)) {
            return #Err(#TemporarilyUnavailable);
        };
        Map.set(tokenWithdrawLocks, Map.phash, caller, ());
        try {
            let token: T.LedgerActor = actor (Principal.toText(ledgerId));
            let subaccount = principalToSubaccount(caller);
            let to: T.Account = { owner = caller; subaccount = null };
            let (balance, fee) = try {
                let b = await (with timeout = TOKEN_LEDGER_TIMEOUT) token.icrc1_balance_of({ owner = Principal.fromActor(this); subaccount = ?subaccount });
                (b, await (with timeout = TOKEN_LEDGER_TIMEOUT) token.icrc1_fee());
            } catch (e) {
                return #Err(#GenericError({ message = "Could not reach the ledger: " # Error.message(e); error_code = 0 }));
            };
            if (balance <= fee) {
                return #Err(#InsufficientFunds({ balance = balance }));
            };
            let result = try {
                await (with timeout = TOKEN_LEDGER_TIMEOUT) token.icrc1_transfer({
                    to = to;
                    fee = ?fee;
                    memo = null;
                    from_subaccount = ?subaccount;
                    // the ledger deduplicates a retry after an unknown outcome
                    created_at_time = ?Nat64.fromNat(Int.abs(Time.now()));
                    amount = balance - fee;
                });
            } catch (e) {
                return #Err(#GenericError({ message = "The ledger call failed (the outcome may be unknown; check your balance before retrying): " # Error.message(e); error_code = 0 }));
            };
            switch (result) {
                case (#Ok(blockIndex)) {
                    icrc3_add<system>("sneedapp_deposit_token_withdraw", [
                        ("caller", pv(caller)), ("ledger", pv(ledgerId)), ("amount", #Nat(balance - fee)), ("fee", #Nat(fee)),
                        ("to", av(to)), ("ledger_tx", #Nat(blockIndex)),
                    ]);
                };
                case (#Err(_)) {};
            };
            result;
        } finally {
            Map.delete(tokenWithdrawLocks, Map.phash, caller);
        };
    };

    // Undo internal payment transfers after a later payment step failed, so a
    // failed payment never leaves the caller partially charged. Each entry is
    // (source account inside this canister: null = main, ?blob = subaccount;
    // amount moved there). Returns the total e8s that could NOT be returned and
    // those legs — that ICP then still sits inside this canister's own accounts
    // (never externally); refundPayment records it as a refund credit the payer
    // claims with claim_refund_credit.
    // Also returns what arrived back in the subaccount and the ledger blocks of the returns.
    func undoPaymentTransfers(userSubaccount: Blob, moved: [(?Blob, Nat64)]): async* { stuck: Nat64; returned: Nat64; txs: [Nat]; stuckLegs: [RefundLeg] } {
        let fee = T.ICP_FEE;
        var stuck: Nat64 = 0;
        var returnedE8s: Nat64 = 0;
        let txs = Buffer.Buffer<Nat>(moved.size());
        let stuckLegs = Buffer.Buffer<RefundLeg>(0);
        for ((fromSubaccount, amountE8s) in moved.vals()) {
            // Dust at or below one ledger fee cannot be returned and was never
            // material; skip it.
            if (amountE8s > fee) {
                // A thrown call (a reject of this guaranteed-response call) never executed on the ledger
                let returned = try {
                    switch (await ledger.icrc1_transfer({
                        to = { owner = Principal.fromActor(this); subaccount = ?userSubaccount };
                        fee = ?Nat64.toNat(fee);
                        memo = null;
                        from_subaccount = fromSubaccount;
                        created_at_time = null;
                        amount = Nat64.toNat(amountE8s - fee);
                    })) {
                        case (#Ok(blockIndex)) { txs.add(blockIndex); true };
                        case (#Err(_)) { false };
                    };
                } catch (_) { false };
                if (returned) { returnedE8s += amountE8s - fee } else {
                    stuck += amountE8s;
                    stuckLegs.add({ fromSubaccount = fromSubaccount; amountE8s = amountE8s });
                };
            };
        };
        { stuck = stuck; returned = returnedE8s; txs = Buffer.toArray(txs); stuckLegs = Buffer.toArray(stuckLegs) };
    };

    type RefundOutcome = { stuck: Nat64; credit: ?Nat };

    // Returns the ICP an aborted paid mint had moved to the caller's payment subaccount and
    // logs it (sneedapp_mint_refund): what the mint was for (`mint`), the ledger blocks of the
    // legs that had moved, what came back and what is stuck. What is stuck becomes a refund
    // credit of the caller (claim_refund_credit), named in the block as credit_id.
    func refundPayment(caller: Principal, appId: Text, userSubaccount: Blob, moved: [(?Blob, Nat64)], mint: [(Text, T3.Value)], paymentTxs: [Nat], reason: Text, canisterId: ?Principal): async* RefundOutcome {
        let r = await* undoPaymentTransfers(userSubaccount, moved);
        var movedE8s: Nat64 = 0;
        for ((_, amountE8s) in moved.vals()) { movedE8s += amountE8s };
        let credit: ?Nat = if (r.stuckLegs.size() == 0) { null } else {
            let id = nextRefundCreditId;
            nextRefundCreditId += 1;
            Map.set(refundCredits, Map.nhash, id, {
                id = id; payer = caller; appId = appId; legs = r.stuckLegs; canisterId = canisterId; recordedAt = Time.now(); reason = reason;
            });
            ?id;
        };
        icrc3_add<system>("sneedapp_mint_refund", Array.flatten<(Text, T3.Value)>([
            [("caller", pv(caller)), ("app_id", #Text(appId))],
            mint,
            [("reason", #Text(reason)), ("payment_txs", nats(paymentTxs)), ("moved_e8s", n64(movedE8s)),
             ("returned_e8s", n64(r.returned)), ("stuck_e8s", n64(r.stuck)), ("refund_txs", nats(r.txs))],
            opt("canister_id", switch (canisterId) { case (?c) ?pv(c); case null null }),
            opt("credit_id", switch (credit) { case (?c) ?#Nat(c); case null null }),
        ]));
        { stuck = r.stuck; credit = credit };
    };

    func paymentAbortMessage(step: Text, r: RefundOutcome): Text {
        if (r.stuck == 0) {
            step # "; your deposit (less ledger fees) remains in your payment subaccount";
        } else {
            step # "; returning " # Nat64.toText(r.stuck) # " e8s to your payment subaccount also failed - that ICP is held inside the factory canister pending manual return"
            # (switch (r.credit) { case (?id) "; claim it back with claim_refund_credit(" # Nat.toText(id) # ")"; case null "" });
        };
    };

    // A ledger transfer whose throw (a reject of this guaranteed-response call: the ledger
    // never executed it) is answered as an error instead of propagating
    func transferOrErr(args: T.TransferArg): async* T.TransferResult {
        try { await ledger.icrc1_transfer(args) } catch (e) {
            #Err(#GenericError({ message = "the ledger call failed: " # Error.message(e); error_code = 0 }));
        };
    };

    // Transfer ICP to CMC and notify to top up this canister with cycles
    func topUpSelfWithCycles(icpAmountE8s: Nat64): async* T.NotifyTopUpResult {
        let selfPrincipal = Principal.fromActor(this);
        let cmcPrincipal = Principal.fromText(T.CMC_CANISTER_ID);
        
        // Compute CMC subaccount for this canister
        let cmcSubaccount = principalToSubaccount(selfPrincipal);
        
        // Transfer ICP to CMC
        let transferResult = await ledger.icrc1_transfer({
            to = { owner = cmcPrincipal; subaccount = ?cmcSubaccount };
            fee = ?Nat64.toNat(T.ICP_FEE);
            memo = ?TOP_UP_MEMO;
            from_subaccount = null;
            created_at_time = null;
            amount = Nat64.toNat(icpAmountE8s);
        });
        
                switch (transferResult) {
            case (#Err(_)) {
                return #Err(#InvalidTransaction("Transfer to CMC failed"));
            };
            case (#Ok(blockIndex)) {
                // Notify CMC to mint cycles
                await cmc.notify_top_up({
                    block_index = Nat64.fromNat(blockIndex);
                    canister_id = selfPrincipal;
                });
            };
        };
    };

    type TopUpOutcome = {
        #Ok: { cycles: Nat; block: Nat };
        #Refunded: { block: Nat; reason: Text }; // the CMC sent the ICP back to the main account
        #Failed: { block: ?Nat; reason: Text };  // block = null: the ICP is still in the main account
    };

    func notifyErrorText(e: T.NotifyError): Text {
        switch (e) {
            case (#Refunded(r)) { "refunded: " # r.reason };
            case (#InvalidTransaction(t)) { "invalid transaction: " # t };
            case (#Other(o)) { "CMC error " # Nat64.toText(o.error_code) # ": " # o.error_message };
            case (#Processing) { "the CMC is still processing the block" };
            case (#TransactionTooOld(b)) { "the block is too old for the CMC (oldest it accepts: " # Nat64.toText(b) # ")" };
        };
    };

    // Buys cycles for this canister with `icpE8s` from its main account, or (block = ?b) only
    // notifies the CMC of an earlier transfer. Never throws: every outcome is an answer.
    func buyCycles(icpE8s: Nat64, block: ?Nat): async* TopUpOutcome {
        let selfPrincipal = Principal.fromActor(this);
        let b: Nat = switch (block) {
            case (?b) { b };
            case null {
                let r = await* transferOrErr({
                    to = { owner = Principal.fromText(T.CMC_CANISTER_ID); subaccount = ?principalToSubaccount(selfPrincipal) };
                    fee = ?Nat64.toNat(T.ICP_FEE);
                    memo = ?TOP_UP_MEMO;
                    from_subaccount = null;
                    created_at_time = null;
                    amount = Nat64.toNat(icpE8s);
                });
                switch (r) {
                    case (#Ok(b)) { b };
                    case (#Err(e)) { return #Failed({ block = null; reason = "the transfer to the CMC failed: " # debug_show(e) }) };
                };
            };
        };
        try {
            switch (await cmc.notify_top_up({ block_index = Nat64.fromNat(b); canister_id = selfPrincipal })) {
                case (#Ok(cycles)) { #Ok({ cycles = cycles; block = b }) };
                case (#Err(#Refunded(r))) { #Refunded({ block = b; reason = r.reason }) };
                case (#Err(e)) { #Failed({ block = ?b; reason = notifyErrorText(e) }) };
            };
        } catch (e) {
            #Failed({ block = ?b; reason = "notify_top_up failed: " # Error.message(e) });
        };
    };

    // The cycles purchase of a paid mint, after the hand-over. Never throws. A failure is kept
    // as a pending top-up (retry_top_up). Answers the cycles received (if any) and the fields
    // the sneedapp_mint block adds about it.
    func topUpForMint(pm: PendingMint): async* (?Nat, [(Text, T3.Value)]) {
        switch (await* buyCycles(pm.icpForCyclesE8s, null)) {
            case (#Ok(r)) { (?r.cycles, []) };
            case (#Refunded(r)) {
                (null, [("top_up_tx", #Nat(r.block)), ("top_up_error", #Text("refunded by the CMC: " # r.reason))]);
            };
            case (#Failed(f)) {
                let id = nextPendingTopUpId;
                nextPendingTopUpId += 1;
                Map.set(pendingTopUps, Map.nhash, id, {
                    id = id; canisterId = pm.canisterId; payer = pm.minter; icpE8s = pm.icpForCyclesE8s;
                    block = f.block; recordedAt = Time.now(); reason = f.reason;
                });
                (null, Array.flatten<(Text, T3.Value)>([
                    opt("top_up_tx", switch (f.block) { case (?b) ?#Nat(b); case null null }),
                    [("top_up_error", #Text(f.reason)), ("top_up_pending_id", #Nat(id))],
                ]));
            };
        };
    };

    // Records a mint whose canister its minter now controls: wallet, mint log, creation and
    // financial logs, totals, revenue stats and the sneedapp_mint block (plus `extra`).
    func recordMint<system>(pm: PendingMint, cyclesReceived: ?Nat, extra: [(Text, T3.Value)]) {
        let cyclesBalanceAfter = Cycles.balance();
        walletAdd(pm.minter, pm.canisterId, pm.appId);
        addMintLogEntry(pm.canisterId, pm.minter, pm.appId, pm.numericAppId, pm.publisherId, pm.verMajor, pm.verMinor, pm.verPatch, pm.icpPaidE8s, pm.premium, pm.daoCutE8s, pm.publisherRevenueE8s);
        let createdAt = Time.now();
        creationLog := Array.append(creationLog, [{
            canisterId = pm.canisterId;
            caller = pm.minter;
            createdAt = createdAt;
            index = creationLogNextIndex;
        }]);
        creationLogNextIndex += 1;
        let cyclesFromCmc: Nat = switch (cyclesReceived) { case (?c) c; case null 0 };
        financialLog := Array.append(financialLog, [{
            canisterId = pm.canisterId;
            index = financialLogNextIndex;
            createdAt = createdAt;
            icpPaidE8s = pm.icpPaidE8s;
            icpForCyclesE8s = pm.icpForCyclesE8s;
            icpProfitE8s = pm.icpProfitE8s;
            icpTransferFeesE8s = pm.icpTransferFeesE8s;
            cyclesReceivedFromCmc = cyclesFromCmc;
            cyclesSpentOnCreation = canisterCreationCycles;
            cyclesBalanceBefore = pm.cyclesBalanceBefore;
            cyclesBalanceAfter = cyclesBalanceAfter;
        }]);
        financialLogNextIndex += 1;
        totalIcpPaidE8s += Nat64.toNat(pm.icpPaidE8s);
        totalIcpForCyclesE8s += Nat64.toNat(pm.icpForCyclesE8s);
        totalIcpProfitE8s += Nat64.toNat(pm.icpProfitE8s);
        totalIcpTransferFeesE8s += Nat64.toNat(pm.icpTransferFeesE8s);
        totalCyclesReceivedFromCmc += cyclesFromCmc;
        totalCyclesSpentOnCreation += canisterCreationCycles;
        if (not pm.legacy) {
            if (pm.publisherId == 0) {
                totalDirectRevenueE8s += Nat64.toNat(pm.daoCutE8s);
            } else {
                totalDaoCutReceivedE8s += Nat64.toNat(pm.daoCutE8s);
            };
            updateStatsOnMint(pm.publisherId, pm.numericAppId, Nat64.toNat(pm.publisherRevenueE8s), Nat64.toNat(pm.daoCutE8s));
        };
        icrc3_add<system>("sneedapp_mint", Array.flatten<(Text, T3.Value)>([
            [("caller", pv(pm.minter)), ("canister_id", pv(pm.canisterId)), ("app_id", #Text(pm.appId)), ("numeric_app_id", #Nat(pm.numericAppId)),
             ("publisher_id", #Nat(pm.publisherId)), ("ver", verValue(pm.verMajor, pm.verMinor, pm.verPatch)), ("wasm_sha256", #Text(pm.wasmSha256)), ("wasm_size", #Nat(pm.wasmSize)),
             ("price_e8s", n64(pm.icpPaidE8s)), ("premium", flag(pm.premium)), ("price_tier", #Text(pm.priceTier))],
            if (pm.paid) pm.payFields else [],
            opt("cycles_received", switch (cyclesReceived) { case (?c) ?#Nat(c); case null null }),
            if (pm.legacy) [("method", #Text("createNeuronManager"))] else [],
            extra,
        ]));
    };

    // After the hand-over: the cycles purchase (paid mints) and the records. Never throws.
    func finishMint(pm: PendingMint, extra: [(Text, T3.Value)]): async* () {
        let (cycles, topUpFields) = if (pm.paid) { await* topUpForMint(pm) } else { (null, []) };
        recordMint<system>(pm, cycles, Array.append(topUpFields, extra));
    };

    // -- Cycles pricing --

    // Cycles the CMC currently gives per ICP, or 0 when the rate is unavailable
    func currentCyclesPerIcp(): async* Nat {
        try {
            let rateResponse = await cmc.get_icp_xdr_conversion_rate();
            Nat64.toNat(rateResponse.data.xdr_permyriad_per_icp) * 100_000_000;
        } catch (_) { 0 };
    };

    // ICP (e8s) that buys `cycles` at `cyclesPerIcp` with 5% headroom, rounded up
    func icpE8sForCycles(cycles: Nat, cyclesPerIcp: Nat): Nat64 {
        let den = cyclesPerIcp * 100;
        Nat64.fromNat((cycles * 100_000_000 * 105 + den - 1) / den);
    };

    type PaymentPlan = {
        icpForCycles: Nat64;      // converted to cycles through the CMC
        totalTransferFees: Nat64; // every ledger fee of the mint, the CMC transfer's included
        profit: Nat64;            // what is left for the DAO / the publisher
    };

    // Splits a price paid with `userTransfers` transfers out of the caller's
    // payment subaccount, plus the factory's own transfer of the cycles ICP
    // from its main account to the CMC. The ICP for cycles is at least what
    // buys the cycles a creation spends (canisterCreationCycles) and at most
    // what buys targetCyclesAmount. A price that cannot cover the minimum, or
    // an unknown rate, is refused: the factory never mints at its own expense
    // while payment is required. Nothing moves here.
    func planPayment(price: Nat64, userTransfers: Nat64): async* { #Ok: PaymentPlan; #Err: Text } {
        let cyclesPerIcp = await* currentCyclesPerIcp();
        if (cyclesPerIcp == 0) {
            return #Err("The ICP/cycles rate is unavailable from the CMC, so the cycles a new canister costs cannot be priced; nothing was charged, please retry later");
        };
        let minimum = icpE8sForCycles(canisterCreationCycles, cyclesPerIcp);
        let desired = icpE8sForCycles(Nat.max(targetCyclesAmount, canisterCreationCycles), cyclesPerIcp);
        let totalTransferFees: Nat64 = T.ICP_FEE * (userTransfers + 1);
        let available: Nat64 = if (price > totalTransferFees) { price - totalTransferFees } else { 0 };
        if (available < minimum) {
            return #Err("The price of " # Nat64.toText(price) # " e8s is too low to cover the cycles a new canister costs (at least " # Nat64.toText(minimum + totalTransferFees) # " e8s including ledger fees); nothing was charged");
        };
        let icpForCycles: Nat64 = if (desired > available) { available } else { desired };
        #Ok({ icpForCycles = icpForCycles; totalTransferFees = totalTransferFees; profit = available - icpForCycles });
    };

    // -- Canister creation --

    transient let EMPTY_ARGS: Blob = "\44\49\44\4c\00\00"; // DIDL header for empty args

    // `extra`: the payment fields of the mint when it had been paid in full (hand-over failed)
    func recordOrphan<system>(canisterId: Principal, minter: Principal, appId: Text, reason: Text, extra: [(Text, T3.Value)]) {
        orphanCanisters := Array.append(orphanCanisters, [{
            canisterId = canisterId;
            minter = minter;
            appId = appId;
            recordedAt = Time.now();
            reason = reason;
        }]);
        icrc3_add<system>("sneedapp_orphan_canister", Array.append<(Text, T3.Value)>(
            [("caller", pv(minter)), ("canister_id", pv(canisterId)), ("app_id", #Text(appId)), ("reason", #Text(reason))], extra));
    };

    // Stops and deletes a canister the factory created for a mint that did not
    // complete (the factory is its only controller). If that fails, the
    // canister is recorded for the admins.
    func discardCanister(canisterId: Principal, minter: Principal, appId: Text, reason: Text): async* () {
        try {
            await icLifecycle.stop_canister({ canister_id = canisterId });
            await icLifecycle.delete_canister({ canister_id = canisterId });
        } catch (e) {
            recordOrphan<system>(canisterId, minter, appId, reason # "; deleting it failed: " # Error.message(e), []);
        };
    };

    // Creates a canister controlled by the factory alone (so nobody else can
    // change it before it is handed over) and installs `wasm`. A canister whose
    // installation fails is discarded.
    func createAndInstall(minter: Principal, appId: Text, wasm: Blob): async* { #Ok: Principal; #Err: Text } {
        let canisterId = try {
            let createResult = await (with cycles = canisterCreationCycles) ic.create_canister({
                settings = ?{
                    controllers = ?[Principal.fromActor(this)];
                    compute_allocation = null;
                    memory_allocation = null;
                    freezing_threshold = null;
                };
            });
            createResult.canister_id;
        } catch (e) {
            return #Err("Creating the canister failed: " # Error.message(e));
        };
        try {
            await ic.install_code({
                mode = #install;
                canister_id = canisterId;
                wasm_module = wasm;
                arg = EMPTY_ARGS;
            });
            #Ok(canisterId);
        } catch (e) {
            let msg = "Installing the wasm failed: " # Error.message(e);
            await* discardCanister(canisterId, minter, appId, msg);
            #Err(msg);
        };
    };

    // Makes `owner` the canister's only controller (the factory steps down).
    // On failure the canister is recorded as an orphan, with the mint `pm` kept
    // pending: retry_handover (the minter or an admin) or adminSettleOrphan
    // hands it to that minter later and records the mint.
    func handOver(canisterId: Principal, owner: Principal, appId: Text, payment: [(Text, T3.Value)], pm: PendingMint): async* { #Ok; #Err: Text } {
        try {
            await ic.update_settings({
                canister_id = canisterId;
                settings = {
                    controllers = ?[owner];
                    compute_allocation = null;
                    memory_allocation = null;
                    freezing_threshold = null;
                };
            });
            #Ok;
        } catch (e) {
            let msg = "Canister " # Principal.toText(canisterId) # " was created and installed but handing control to you failed (" # Error.message(e) # "); it is recorded and nothing is lost: call retry_handover(" # Principal.toText(canisterId) # ") to receive it, or ask an admin";
            recordOrphan<system>(canisterId, owner, appId, msg, payment);
            Map.set(pendingMints, Map.phash, canisterId, pm);
            #Err(msg);
        };
    };

    // Admins: canisters of failed mints the factory could not clean up
    public query ({ caller }) func getOrphanCanisters(): async [OrphanCanister] {
        assert(isAdmin(caller));
        orphanCanisters;
    };

    type OrphanInfo = {
        canisterId: Principal;
        minter: Principal;
        appId: Text;
        recordedAt: Int;
        reason: Text;
        // a mint whose hand-over failed: the minter receives the canister with retry_handover
        handOverPending: Bool;
    };

    func orphanInfo(o: OrphanCanister): OrphanInfo {
        { canisterId = o.canisterId; minter = o.minter; appId = o.appId; recordedAt = o.recordedAt; reason = o.reason;
          handOverPending = Map.has(pendingMints, Map.phash, o.canisterId) };
    };

    // Public: the orphaned canisters recorded for `minter` (canisters of their failed mints
    // that the factory still controls), for support and for the minter's own recovery.
    public query func get_orphans_for(minter: Principal): async [OrphanInfo] {
        Array.map<OrphanCanister, OrphanInfo>(Array.filter<OrphanCanister>(orphanCanisters, func(o) { o.minter == minter }), orphanInfo);
    };

    func findOrphan(canisterId: Principal): ?OrphanCanister {
        Array.find<OrphanCanister>(orphanCanisters, func(o) { o.canisterId == canisterId });
    };

    func removeOrphan(canisterId: Principal) {
        orphanCanisters := Array.filter<OrphanCanister>(orphanCanisters, func(o) { o.canisterId != canisterId });
    };

    // Hands an orphan to exactly its recorded minter and, for a failed hand-over of a mint,
    // records that mint (and buys its cycles). Idempotent: a canister already settled answers
    // #Ok when its mint log entry names the minter; nothing happens twice. Logged as
    // sneedapp_orphan_settled with `reason`.
    func settleHandOver(caller: Principal, canisterId: Principal, reason: Text): async* { #Ok; #Err: Text } {
        if (Map.has(settlingCanisters, Map.phash, canisterId)) {
            return #Err("A settlement of this canister is already in progress; please retry");
        };
        let o = switch (findOrphan(canisterId)) {
            case null {
                return switch (mintLogIndexMap.get(canisterId)) {
                    case (?_) { #Ok }; // settled before (the mint is recorded)
                    case null { #Err("No orphaned canister " # Principal.toText(canisterId) # " is recorded") };
                };
            };
            case (?o) { o };
        };
        Map.set(settlingCanisters, Map.phash, canisterId, ());
        try {
            try {
                await ic.update_settings({
                    canister_id = canisterId;
                    settings = { controllers = ?[o.minter]; compute_allocation = null; memory_allocation = null; freezing_threshold = null };
                });
            } catch (e) {
                return #Err("Handing control to " # Principal.toText(o.minter) # " failed again (" # Error.message(e) # "); nothing changed, please retry later");
            };
            // The minter alone controls it now
            removeOrphan(canisterId);
            let pm = Map.remove(pendingMints, Map.phash, canisterId);
            icrc3_add<system>("sneedapp_orphan_settled", [
                ("caller", pv(caller)), ("canister_id", pv(canisterId)), ("minter", pv(o.minter)), ("app_id", #Text(o.appId)),
                ("action", #Text("hand_over")), ("reason", #Text(reason)), ("mint_recorded", flag(pm != null)),
            ]);
            switch (pm) {
                case (?p) { await* finishMint(p, [("settled_by", pv(caller))]) };
                case null {};
            };
            #Ok;
        } finally {
            Map.delete(settlingCanisters, Map.phash, canisterId);
        };
    };

    // The minter of a mint whose hand-over failed (or an admin) retries the hand-over: the
    // canister goes to the recorded minter only, and the mint is then recorded as usual.
    public shared ({ caller }) func retry_handover(canisterId: Principal): async { #Ok; #Err: Text } {
        let allowed = switch (findOrphan(canisterId)) {
            case (?o) { o.minter == caller or isAdmin(caller) };
            case null {
                switch (mintLogIndexMap.get(canisterId)) {
                    case (?i) { isAdmin(caller) or (i < mintLog.size() and mintLog[i].minter == caller) };
                    case null { false };
                };
            };
        };
        if (not allowed) {
            return #Err("Only the minter of an orphaned canister (or an admin) can retry its hand-over");
        };
        if (findOrphan(canisterId) != null and not Map.has(pendingMints, Map.phash, canisterId) and not isAdmin(caller)) {
            return #Err("This canister is not a failed hand-over of a mint (its mint was refunded); only an admin can settle it");
        };
        await* settleHandOver(caller, canisterId, "retried by " # (if (isAdmin(caller)) "an admin" else "the minter"));
    };

    // Admins settle an orphan: #HandOver gives it to its recorded minter (as retry_handover);
    // #Delete stops and deletes it, refused while its minter is owed it (a failed hand-over
    // of a mint). Logged with `reason`.
    public shared ({ caller }) func adminSettleOrphan(canisterId: Principal, action: { #HandOver; #Delete }, reason: Text): async { #Ok; #Err: Text } {
        assert(isAdmin(caller));
        switch (action) {
            case (#HandOver) { await* settleHandOver(caller, canisterId, reason) };
            case (#Delete) {
                let o = switch (findOrphan(canisterId)) {
                    case null { return #Err("No orphaned canister " # Principal.toText(canisterId) # " is recorded") };
                    case (?o) { o };
                };
                if (Map.has(pendingMints, Map.phash, canisterId)) {
                    return #Err("Its minter paid for this canister and is owed it: hand it over instead");
                };
                if (Map.has(settlingCanisters, Map.phash, canisterId)) {
                    return #Err("A settlement of this canister is already in progress; please retry");
                };
                Map.set(settlingCanisters, Map.phash, canisterId, ());
                try {
                    try {
                        await icLifecycle.stop_canister({ canister_id = canisterId });
                        await icLifecycle.delete_canister({ canister_id = canisterId });
                    } catch (e) {
                        return #Err("Deleting it failed (" # Error.message(e) # "); it stays recorded");
                    };
                    removeOrphan(canisterId);
                    icrc3_add<system>("sneedapp_orphan_settled", [
                        ("caller", pv(caller)), ("canister_id", pv(canisterId)), ("minter", pv(o.minter)), ("app_id", #Text(o.appId)),
                        ("action", #Text("delete")), ("reason", #Text(reason)), ("mint_recorded", flag(false)),
                    ]);
                    #Ok;
                } finally {
                    Map.delete(settlingCanisters, Map.phash, canisterId);
                };
            };
        };
    };

    // Public: cycles purchases of paid mints that did not complete (the factory's own cycles)
    public query func get_pending_top_ups(): async [PendingTopUp] {
        Iter.toArray(Map.vals(pendingTopUps));
    };

    // The payer of the mint (or an admin) retries a pending cycles purchase: notify_top_up
    // with the recorded block (idempotent at the CMC), or the transfer to the CMC first when
    // it never happened. Only ever buys cycles for this canister.
    public shared ({ caller }) func retry_top_up(id: Nat): async { #Ok: Nat; #Err: Text } {
        let p = switch (Map.get(pendingTopUps, Map.nhash, id)) {
            case null { return #Err("No pending top-up " # Nat.toText(id)) };
            case (?p) { p };
        };
        if (caller != p.payer and not isAdmin(caller)) {
            return #Err("Only the payer of the mint (or an admin) can retry its top-up");
        };
        if (Map.has(topUpsInFlight, Map.nhash, id)) {
            return #Err("A retry of this top-up is already in progress; please retry");
        };
        Map.set(topUpsInFlight, Map.nhash, id, ());
        try {
            let common: [(Text, T3.Value)] = [("caller", pv(caller)), ("pending_id", #Nat(id)), ("canister_id", pv(p.canisterId)), ("amount_e8s", n64(p.icpE8s))];
            switch (await* buyCycles(p.icpE8s, p.block)) {
                case (#Ok(r)) {
                    Map.delete(pendingTopUps, Map.nhash, id);
                    totalCyclesReceivedFromCmc += r.cycles;
                    icrc3_add<system>("sneedapp_top_up_retry", Array.append(common, [("top_up_tx", #Nat(r.block)), ("outcome", #Text("ok")), ("cycles", #Nat(r.cycles))]));
                    #Ok(r.cycles);
                };
                case (#Refunded(r)) {
                    // the CMC returned the ICP to the main account (less its fee): nothing is pending any more
                    Map.delete(pendingTopUps, Map.nhash, id);
                    icrc3_add<system>("sneedapp_top_up_retry", Array.append(common, [("top_up_tx", #Nat(r.block)), ("outcome", #Text("refunded")), ("reason", #Text(r.reason))]));
                    #Err("The CMC refunded the ICP to the factory's main account: " # r.reason);
                };
                case (#Failed(f)) {
                    // keep it pending, with the block if the transfer happened now
                    Map.set(pendingTopUps, Map.nhash, id, { p with block = f.block; reason = f.reason });
                    #Err(f.reason);
                };
            };
        } finally {
            Map.delete(topUpsInFlight, Map.nhash, id);
        };
    };

    // Public: the refund credits of `payer` (ICP of their aborted mints still inside the factory)
    public query func get_refund_credits_for(payer: Principal): async [RefundCredit] {
        Array.filter<RefundCredit>(Iter.toArray(Map.vals(refundCredits)), func(c) { c.payer == payer });
    };

    // The payer (or an admin, for the payer) moves a refund credit back to the payer's payment
    // subaccount, from where withdrawUserPayment or a mint uses it. Legs that fail again stay
    // in the credit. Serialised with the payer's other payment operations.
    public shared ({ caller }) func claim_refund_credit(id: Nat): async { #Ok: { returnedE8s: Nat64; remainingE8s: Nat64 }; #Err: Text } {
        let c = switch (Map.get(refundCredits, Map.nhash, id)) {
            case null { return #Err("No refund credit " # Nat.toText(id)) };
            case (?c) { c };
        };
        if (caller != c.payer and not isAdmin(caller)) {
            return #Err("Only the payer (or an admin, for the payer) can claim this credit");
        };
        if (isPaymentLocked(c.payer)) {
            return #Err("A payment operation is already in progress for this account; please retry");
        };
        lockPayment(c.payer);
        try {
            let r = await* undoPaymentTransfers(principalToSubaccount(c.payer),
                Array.map<RefundLeg, (?Blob, Nat64)>(c.legs, func(l) { (l.fromSubaccount, l.amountE8s) }));
            if (r.stuckLegs.size() == 0) {
                Map.delete(refundCredits, Map.nhash, id);
            } else {
                Map.set(refundCredits, Map.nhash, id, { c with legs = r.stuckLegs });
            };
            if (r.txs.size() > 0) {
                icrc3_add<system>("sneedapp_refund_credit_claim", [
                    ("caller", pv(caller)), ("payer", pv(c.payer)), ("credit_id", #Nat(id)), ("returned_e8s", n64(r.returned)),
                    ("refund_txs", nats(r.txs)), ("remaining_e8s", n64(r.stuck)),
                    ("to", av({ owner = Principal.fromActor(this); subaccount = ?principalToSubaccount(c.payer) })),
                ]);
            };
            if (r.txs.size() == 0 and r.stuck > 0) {
                return #Err("Returning the credit failed again; it is kept, please retry later");
            };
            #Ok({ returnedE8s = r.returned; remainingE8s = r.stuck });
        } finally {
            unlockPayment(c.payer);
        };
    };

    // Admins close a refund credit that was settled another way (e.g. returned by hand with
    // adminWithdrawIcp), so it cannot be paid twice. Logged with `reason`.
    public shared ({ caller }) func adminCloseRefundCredit(id: Nat, reason: Text): async { #Ok; #Err: Text } {
        assert(isAdmin(caller));
        switch (Map.remove(refundCredits, Map.nhash, id)) {
            case null { #Err("No refund credit " # Nat.toText(id)) };
            case (?c) {
                var total: Nat64 = 0;
                for (l in c.legs.vals()) { total += l.amountE8s };
                icrc3_add<system>("sneedapp_refund_credit_closed", [
                    ("caller", pv(caller)), ("payer", pv(c.payer)), ("credit_id", #Nat(id)), ("amount_e8s", n64(total)), ("reason", #Text(reason)),
                ]);
                #Ok;
            };
        };
    };

    // The ICP still owed to `payer` from aborted mints: the sum of their open refund credits
    // (each the stuck_e8s of a sneedapp_mint_refund block, less what was claimed since)
    func refundCreditsOf(payer: Principal): [RefundCredit] {
        let mine = Array.filter<RefundCredit>(Iter.toArray(Map.vals(refundCredits)), func(c) { c.payer == payer });
        Array.sort<RefundCredit>(mine, func(a, b) { Nat.compare(a.id, b.id) });
    };
    func creditTotal(c: RefundCredit): Nat64 {
        var t: Nat64 = 0;
        for (l in c.legs.vals()) { t += l.amountE8s };
        t;
    };

    // Admins return ICP a user is owed from aborted mints by hand, when claim_refund_credit
    // cannot (the leg's source account no longer holds it): `amountE8s` from the factory's main
    // account, and only to `user`'s own payment subaccount (getPaymentSubaccount(user)), at most
    // the user's open refund credits (get_refund_credits_for(user)), which shrink by it, oldest
    // first (a credit that reaches 0 is closed). The user receives amountE8s minus the ledger fee,
    // as with claim_refund_credit. Logged with `reason` (sneedapp_admin_stuck_return). The
    // restricted form of adminWithdrawIcp for this case; serialised with the user's payments.
    public shared ({ caller }) func adminReturnStuckIcp(user: Principal, amountE8s: Nat64, reason: Text): async { #Ok: { blockIndex: Nat; returnedE8s: Nat64; remainingE8s: Nat64; creditsClosed: [Nat] }; #Err: Text } {
        assert(isAdmin(caller));
        if (Text.size(reason) == 0) { return #Err("A reason is required") };
        let fee = T.ICP_FEE;
        if (amountE8s <= fee) { return #Err("The amount must be more than the ledger fee (" # Nat64.toText(fee) # " e8s)") };
        var owed: Nat64 = 0;
        for (c in refundCreditsOf(user).vals()) { owed += creditTotal(c) };
        if (amountE8s > owed) {
            return #Err("At most the user's open refund credits: " # Nat64.toText(owed) # " e8s");
        };
        if (isPaymentLocked(user)) {
            return #Err("A payment operation is already in progress for this account; please retry");
        };
        lockPayment(user);
        try {
            let to: T.Account = { owner = Principal.fromActor(this); subaccount = ?principalToSubaccount(user) };
            switch (await* transferOrErr({ to = to; fee = ?Nat64.toNat(fee); memo = null; from_subaccount = null; created_at_time = null; amount = Nat64.toNat(amountE8s - fee) })) {
                case (#Err(e)) { #Err("The transfer failed: " # debug_show (e)) };
                case (#Ok(blockIndex)) {
                    // shrink the credits by what was returned (re-read: one may have been closed meanwhile)
                    var left = amountE8s;
                    let closed = Buffer.Buffer<Nat>(1);
                    let touched = Buffer.Buffer<Nat>(1);
                    for (c in refundCreditsOf(user).vals()) {
                        if (left > 0) {
                            touched.add(c.id);
                            let legs = Buffer.Buffer<RefundLeg>(c.legs.size());
                            for (l in c.legs.vals()) {
                                let take = if (l.amountE8s < left) l.amountE8s else left;
                                left -= take;
                                if (l.amountE8s > take) { legs.add({ l with amountE8s = l.amountE8s - take }) };
                            };
                            if (legs.size() == 0) {
                                Map.delete(refundCredits, Map.nhash, c.id);
                                closed.add(c.id);
                            } else {
                                Map.set(refundCredits, Map.nhash, c.id, { c with legs = Buffer.toArray(legs) });
                            };
                        };
                    };
                    var remaining: Nat64 = 0;
                    for (c in refundCreditsOf(user).vals()) { remaining += creditTotal(c) };
                    icrc3_add<system>("sneedapp_admin_stuck_return", [
                        ("caller", pv(caller)), ("user", pv(user)), ("amount_e8s", n64(amountE8s - fee)), ("fee_e8s", n64(fee)),
                        ("to", av(to)), ("icp_tx", #Nat(blockIndex)), ("reason", #Text(reason)),
                        ("credit_ids", nats(Buffer.toArray(touched))), ("credits_closed", nats(Buffer.toArray(closed))), ("remaining_e8s", n64(remaining)),
                    ]);
                    #Ok({ blockIndex = blockIndex; returnedE8s = amountE8s - fee; remainingE8s = remaining; creditsClosed = Buffer.toArray(closed) });
                };
            };
        } finally {
            unlockPayment(user);
        };
    };

    // Public: the activity-log blocks that name ICP ledger block `icpTx` (a mint's payment legs,
    // refunds, withdrawals, top-ups), with the block itself while it is still in this canister
    // (otherwise read it from the archive with icrc3_get_blocks). `indexedFrom`: blocks below
    // this ICRC-3 index were archived before the index existed and are not covered.
    public query func lookupLedgerTx(icpTx: Nat): async { hits: [{ block_id: Nat; btype: Text; field: Text; block: ?T3.Value }]; indexedFrom: Nat } {
        let refs = switch (Map.get(icpTxIndex, Map.nhash, icpTx)) { case (?xs) xs; case null [] };
        {
            hits = Array.map<LedgerTxRef, { block_id: Nat; btype: Text; field: Text; block: ?T3.Value }>(refs, func(r) {
                let got = Icrc3Log.getBlocks(icrc3, [{ start = r.block_id; length = 1 }]).blocks;
                { block_id = r.block_id; btype = r.btype; field = r.field; block = if (got.size() == 1) ?got[0].block else null };
            });
            indexedFrom = switch (icpTxIndexFrom) { case (?f) f; case null 0 };
        };
    };

    // Create a new neuron manager canister for the caller
    // Users can create multiple managers (one neuron per manager)
    // Payment flow:
    // 1. User sends ICP to their subaccount on this factory
    // 2. User calls createNeuronManager
    // 3. Factory checks the wasm, the balance and the price, moves the ICP for
    //    cycles to its main account, creates and installs the canister, takes
    //    the creation fee, hands the canister over and buys the cycles back.
    //    If creation fails, the payment is returned to the subaccount.
    public shared ({ caller }) func createNeuronManager(): async T.CreateManagerResult {
        // Check that we have a WASM module to install (before any payment)
        let wasm = switch (managerWasm) {
            case null {
                return #Err(#CanisterCreationFailed("No manager WASM uploaded. Admin must upload WASM first."));
            };
            case (?w) { w };
        };
        if (not looksLikeWasm(wasm)) {
            return #Err(#CanisterCreationFailed("The manager WASM is not a WebAssembly module"));
        };
        // what the log names: the module installed and the version it is filed under
        let wasmSha = wasmSha256Hex(wasm);
        let version = currentVersion;
        let mintVer = verValue(version.major, version.minor, version.patch);

        // Check cycles
        if (Cycles.balance() < canisterCreationCycles) {
            return #Err(#InsufficientCycles);
        };

        // Track financial metrics for this creation
        var trackedIcpPaidE8s: Nat64 = 0;
        var trackedIcpForCyclesE8s: Nat64 = 0;
        var trackedIcpProfitE8s: Nat64 = 0;
        var trackedIcpTransferFeesE8s: Nat64 = 0;
        var wasPremium = false;
        var priceTier: SpecialPrices.Tier = #regular;
        let cyclesBalanceBefore = Cycles.balance();
        // ledger blocks of the payment's transfers, for the log
        var cyclesTx: Nat = 0;
        var feeTx: ?(Nat, T.Account) = null;
        let what = func(price: Nat64): [(Text, T3.Value)] {
            [("ver", mintVer), ("price_e8s", n64(price)), ("price_tier", #Text(SpecialPrices.tierText(priceTier))), ("method", #Text("createNeuronManager"))];
        };
        let payFields = func(): [(Text, T3.Value)] {
            Array.flatten<(Text, T3.Value)>([
                [("cycles_icp_e8s", n64(trackedIcpForCyclesE8s)), ("cycles_tx", #Nat(cyclesTx)), ("publisher_share_e8s", #Nat(0)),
                 ("dao_cut_e8s", n64(trackedIcpProfitE8s))],
                switch (feeTx) { case (?(b, to)) [("dao_cut_to", av(to)), ("dao_cut_tx", #Nat(b))]; case null [] },
                [("fees_e8s", n64(trackedIcpTransferFeesE8s))],
            ]);
        };

        let paid = paymentRequired;
        // the mint as recorded once its canister is handed over (kept pending if that fails)
        let pending = func(canisterId: Principal): PendingMint {
            {
                canisterId = canisterId; minter = caller; appId = STAKING_BOT_APP_ID; numericAppId = 0; publisherId = 0; legacy = true;
                verMajor = version.major; verMinor = version.minor; verPatch = version.patch; wasmSha256 = wasmSha; wasmSize = wasm.size();
                paid = paid; icpPaidE8s = trackedIcpPaidE8s; icpForCyclesE8s = trackedIcpForCyclesE8s; icpProfitE8s = trackedIcpProfitE8s;
                icpTransferFeesE8s = trackedIcpTransferFeesE8s; daoCutE8s = trackedIcpProfitE8s; publisherRevenueE8s = 0;
                premium = wasPremium; priceTier = SpecialPrices.tierText(priceTier); payFields = if (paid) payFields() else [];
                cyclesBalanceBefore = cyclesBalanceBefore; recordedAt = Time.now();
            };
        };
        let canisterId: Principal = if (paid) {
            let userSubaccount = principalToSubaccount(caller);

            // Serialize with any other operation on this caller's payment
            // subaccount (a withdrawal or a second concurrent mint) so the
            // deposit can't be drained or double-spent across the awaits below.
            if (isPaymentLocked(caller)) {
                return #Err(#TransferFailed("A payment operation is already in progress for this account; please retry"));
            };
            lockPayment(caller);

            try {
            // Check if user is a Sneed Premium member for discounted pricing
            let isPremiumMember: Bool = switch (sneedPremiumCanisterId) {
                case null { false };
                case (?premCanisterId) {
                    await* PremiumClient.isPremium(premiumCache, premCanisterId, caller);
                };
            };
            wasPremium := isPremiumMember;
            
            // Determine the applicable fee (premium members get a discount; special prices, spec/special_prices.md)
            let (applicableFeeE8s, appliedTier) = effectiveMintPrice(caller, creationFeeE8s, premiumCreationFeeE8s, isPremiumMember, true);
            priceTier := appliedTier;
            
            // Check user's balance on their subaccount
            let userBalance = await ledger.icrc1_balance_of({
                owner = Principal.fromActor(this);
                subaccount = ?userSubaccount;
            });
            
            if (userBalance < Nat64.toNat(applicableFeeE8s)) {
                return #Err(#InsufficientPayment({
                    required = applicableFeeE8s;
                    provided = Nat64.fromNat(userBalance);
                }));
            };
            
            // Two transfers out of the subaccount: ICP for cycles and the creation fee
            let plan = switch (await* planPayment(applicableFeeE8s, 2)) {
                case (#Err(msg)) { return #Err(#CanisterCreationFailed(msg)) };
                case (#Ok(p)) { p };
            };
            let actualIcpForCycles = plan.icpForCycles;
            let feeAmount = plan.profit;
            trackedIcpPaidE8s := applicableFeeE8s;
            trackedIcpForCyclesE8s := actualIcpForCycles;
            trackedIcpProfitE8s := feeAmount;
            trackedIcpTransferFeesE8s := plan.totalTransferFees;
            
            // Payment transfers. The subaccount is balance-checked and locked, so a
            // failure here is a genuine ledger error rather than a drain. Exact
            // accounting: either every step succeeds and the mint completes, or
            // the mint aborts and everything already moved is returned to the
            // caller's subaccount (less ledger fees). To make the undo possible,
            // the transfer into an account this canister controls runs first, the
            // canister is created and installed next (the factory its only
            // controller), and the single external transfer (the creation fee)
            // runs only once the canister is installed, before the hand-over.

            // Step 1: ICP for cycles, plus the fee of its later transfer to the
            // CMC, to the factory's main account
            let cyclesLeg: Nat64 = actualIcpForCycles + T.ICP_FEE;
            let cyclesTransfer = await* transferOrErr({
                to = { owner = Principal.fromActor(this); subaccount = null };
                fee = ?Nat64.toNat(T.ICP_FEE);
                memo = null;
                from_subaccount = ?userSubaccount;
                created_at_time = null;
                amount = Nat64.toNat(cyclesLeg);
            });
            switch (cyclesTransfer) {
                case (#Err(_)) {
                    // Nothing has moved yet.
                    return #Err(#TransferFailed(paymentAbortMessage("Failed to transfer ICP for cycles", { stuck = 0; credit = null })));
                };
                case (#Ok(b)) { cyclesTx := b };
            };

            // Step 2: create the canister and install the manager
            let newId = switch (await* createAndInstall(caller, STAKING_BOT_APP_ID, wasm)) {
                case (#Err(msg)) {
                    let stuck = await* refundPayment(caller, STAKING_BOT_APP_ID, userSubaccount, [(null, cyclesLeg)], what(applicableFeeE8s), [cyclesTx], msg, null);
                    return #Err(#CanisterCreationFailed(paymentAbortMessage(msg, stuck)));
                };
                case (#Ok(id)) { id };
            };

            // Step 3: Transfer the creation fee to the fee destination (external, last)
            if (feeAmount > 0) {
                let feeTo = feeDestination; // as configured now: the log names this account
                let feeTransfer = await* transferOrErr({
                    to = feeTo;
                    fee = ?Nat64.toNat(T.ICP_FEE);
                    memo = null;
                    from_subaccount = ?userSubaccount;
                    created_at_time = null;
                    amount = Nat64.toNat(feeAmount);
                });

                switch (feeTransfer) {
                    case (#Err(_)) {
                        // Discard the canister and undo step 1 so the caller is not left partially charged.
                        await* discardCanister(newId, caller, STAKING_BOT_APP_ID, "creation fee transfer failed");
                        let stuck = await* refundPayment(caller, STAKING_BOT_APP_ID, userSubaccount, [(null, cyclesLeg)], what(applicableFeeE8s), [cyclesTx], "Failed to transfer creation fee", ?newId);
                        return #Err(#TransferFailed(paymentAbortMessage("Failed to transfer creation fee", stuck)));
                    };
                    case (#Ok(b)) { feeTx := ?(b, feeTo) };
                };
            };

            // Step 4: the caller becomes the only controller
            switch (await* handOver(newId, caller, STAKING_BOT_APP_ID, Array.append(what(applicableFeeE8s), payFields()), pending(newId))) {
                case (#Err(msg)) { return #Err(#CanisterCreationFailed(msg)) };
                case (#Ok) {};
            };
            
            // Step 5 (after the lock): the cycles purchase, in finishMint
            newId;
            } finally {
                unlockPayment(caller);
            };
        } else {
            // Payment turned off by an admin: the factory pays the cycles
            let newId = switch (await* createAndInstall(caller, STAKING_BOT_APP_ID, wasm)) {
                case (#Err(msg)) { return #Err(#CanisterCreationFailed(msg)) };
                case (#Ok(id)) { id };
            };
            switch (await* handOver(newId, caller, STAKING_BOT_APP_ID, what(0), pending(newId))) {
                case (#Err(msg)) { return #Err(#CanisterCreationFailed(msg)) };
                case (#Ok) {};
            };
            newId;
        };

        // Record the mint (after buying its cycles; a failed purchase is kept pending, never an error)
        await* finishMint(pending(canisterId), []);

        #Ok({
            canisterId = canisterId;
            accountId = computeAccountId(canisterId, null);
        });
    };
    
    // Admin function to manually top up factory with cycles from its ICP balance
    public shared ({ caller }) func adminTopUpCycles(icpAmountE8s: Nat64): async T.NotifyTopUpResult {
        assert(isAdmin(caller));
        let result = await* topUpSelfWithCycles(icpAmountE8s);
        switch (result) {
            case (#Ok(cycles)) {
                icrc3_add<system>("sneedapp_admin_top_up", [("caller", pv(caller)), ("amount_e8s", n64(icpAmountE8s)), ("cycles", #Nat(cycles))]);
            };
            case (#Err(_)) {};
        };
        result;
    };

    // Get all manager canister IDs registered by the caller (bookmarks)
    // Backward compatible: returns canister IDs from both old and new storage
    public query ({ caller }) func getMyManagers(): async [Principal] {
        walletGetCanisterIds(caller);
    };

    // DEPRECATED: Get manager info by canister ID
    public query func getManagerByCanisterId(_canisterId: Principal): async ?T.ManagerInfo {
        null;
    };

    // Get all manager canister IDs registered by a specific owner
    public query func getManagersByOwner(owner: Principal): async [Principal] {
        walletGetCanisterIds(owner);
    };

    // Get all registrations (admin only) - returns owner -> canister IDs mapping
    public query ({ caller }) func getAllRegistrations(): async [(Principal, [Principal])] {
        assert(isAdmin(caller));
        let buf = Buffer.Buffer<(Principal, [Principal])>(userWalletMap.size());
        for ((owner, entries) in userWalletMap.entries()) {
            let ids = Array.map<UserCanisterEntry, Principal>(entries, func(e) { e.canisterId });
            buf.add((owner, ids));
        };
        Buffer.toArray(buf);
    };

    // Get total number of unique users with registrations
    public query func getRegisteredUserCount(): async Nat {
        userWalletMap.size();
    };
    
    // Get total number of registrations across all users
    public query func getTotalRegistrationCount(): async Nat {
        var count = 0;
        for ((_, list) in userWalletMap.entries()) {
            count += list.size();
        };
        count;
    };
    
    // BACKWARD COMPAT: Alias for getTotalRegistrationCount
    public query func getManagerCount(): async Nat {
        var count = 0;
        for ((_, list) in userWalletMap.entries()) {
            count += list.size();
        };
        count;
    };

    // DEPRECATED: Update neuron ID for a manager
    // With the new bookmark system, we no longer store neuron IDs in the factory
    // The neuron ID should be queried directly from the manager canister
    public shared ({ caller = _caller }) func updateManagerNeuronId(_canisterId: Principal, _neuronId: ?T.NeuronId): async () {
        // No-op - kept for API compatibility during transition
    };

    // ============================================
    // MANAGER REGISTRATION (bookmarks - now backed by userWalletMap)
    // ============================================

    // Register a manager canister to the caller's bookmarks
    // Anyone can register any canister - we don't verify ownership
    public shared ({ caller }) func registerManager(canisterId: Principal): async { #Ok; #Err: Text } {
        walletAdd(caller, canisterId, "");
        #Ok;
    };

    // Deregister a manager canister from the caller's bookmarks
    public shared ({ caller }) func deregisterManager(canisterId: Principal): async { #Ok; #Err: Text } {
        if (walletRemove(caller, canisterId)) {
            #Ok;
        } else {
            #Err("Canister is not in your registered list");
        };
    };

    // Transfer a manager canister registration from the caller to a new owner
    public shared ({ caller }) func transferManager(canisterId: Principal, newOwner: Principal): async { #Ok; #Err: Text } {
        // Find the entry to get its appId
        let entries = walletGetEntries(caller);
        let found = Array.find<UserCanisterEntry>(entries, func(e) { Principal.equal(e.canisterId, canisterId) });
        switch (found) {
            case null {
                #Err("Canister is not in your registered list");
            };
            case (?entry) {
                ignore walletRemove(caller, canisterId);
                walletAdd(newOwner, canisterId, entry.appId);
                icrc3_add<system>("sneedapp_wallet_transfer", Array.flatten<(Text, T3.Value)>([
                    [("caller", pv(caller)), ("canister_id", pv(canisterId))],
                    if (entry.appId == "") [] else [("app_id", #Text(entry.appId))],
                    [("new_owner", pv(newOwner))],
                ]));
                #Ok;
            };
        };
    };

    // ============================================
    // "FOR" METHODS (callable by authorized canisters like Sneedex)
    // ============================================
    
    func isAuthorizedForCaller(caller: Principal): Bool {
        authorizedForCallers.get(caller) != null or isAdmin(caller);
    };
    
    public shared ({ caller }) func addAuthorizedForCaller(canisterId: Principal): async () {
        assert(isAdminOrGovernance(caller));
        if (authorizedForCallers.get(canisterId) == null) { icrc3_config<system>(caller, "authorized_caller_added", pv(canisterId), null) };
        authorizedForCallers.put(canisterId, true);
    };
    
    public shared ({ caller }) func removeAuthorizedForCaller(canisterId: Principal): async () {
        assert(isAdminOrGovernance(caller));
        if (authorizedForCallers.get(canisterId) != null) { icrc3_config<system>(caller, "authorized_caller_removed", pv(canisterId), null) };
        authorizedForCallers.delete(canisterId);
    };
    
    public query func getAuthorizedForCallers(): async [Principal] {
        Iter.toArray(authorizedForCallers.keys());
    };
    
    // Register a manager canister to a user's bookmarks (callable by authorized canisters)
    public shared ({ caller }) func registerManagerFor(user: Principal, canisterId: Principal): async { #Ok; #Err: Text } {
        if (not isAuthorizedForCaller(caller)) { return #Err("Not authorized"); };
        if (Principal.isAnonymous(user)) { return #Err("Cannot register for anonymous"); };
        if (walletAddChanged(user, canisterId, "")) { icrc3_wallet_register<system>(caller, user, canisterId, "") };
        #Ok;
    };
    
    // Deregister a manager canister from a user's bookmarks (callable by authorized canisters)
    public shared ({ caller }) func deregisterManagerFor(user: Principal, canisterId: Principal): async { #Ok; #Err: Text } {
        if (not isAuthorizedForCaller(caller)) { return #Err("Not authorized"); };
        if (Principal.isAnonymous(user)) { return #Err("Cannot deregister for anonymous"); };
        if (walletRemove(user, canisterId)) {
            icrc3_add<system>("sneedapp_wallet_deregister", [("caller", pv(caller)), ("user", pv(user)), ("canister_id", pv(canisterId))]);
        };
        #Ok;
    };

    // ============================================
    // MULTI-APP: APP REGISTRY
    // ============================================

    public query func getApps(): async [AppInfo] { apps };

    public query func getApp(appId: Text): async ?AppInfo { getAppById(appId) };

    public query func getAppByNumericId(numericAppId: Nat): async ?AppInfo { appByNumericId.get(numericAppId) };

    public query func getAppsByPublisher(publisherId: Nat): async [AppInfo] {
        Array.filter<AppInfo>(apps, func(a) { a.publisherId == publisherId });
    };

    public query func getAppsByFamily(family: Text): async [AppInfo] {
        Array.filter<AppInfo>(apps, func(a) {
            Array.find<Text>(a.families, func(f) { f == family }) != null;
        });
    };

    // Add a new app (publisher owner or admin)
    public shared ({ caller }) func addApp(publisherId: Nat, input: AddAppInput): async { #Ok: Nat; #Err: Text } {
        if (not isPublisherOwnerOrAdmin(caller, publisherId)) { return #Err("Not authorized") };
        if (getAppById(input.appId) != null) { return #Err("App ID already exists") };
        if (input.appId == LEGACY_STAKING_BOT_APP_ID) { return #Err("App ID is reserved") };
        // A slug that an app removed before 2026-10-20 left versions or mints behind
        // under can only be re-added by an admin, so no other publisher inherits them.
        if ((getVersionsForApp(input.appId).size() > 0 or mintCountForSlug(input.appId) > 0) and not isAdmin(caller)) {
            return #Err("App ID was used by a removed app; ask an admin");
        };
        switch (publisherMap.get(publisherId)) {
            case null { return #Err("Publisher not found") };
            case (?pub) {
                // Validate families are subset of publisher's families
                for (fam in input.families.vals()) {
                    if (Array.find<Text>(pub.families, func(f) { f == fam }) == null) {
                        return #Err("Family '" # fam # "' not in publisher's families");
                    };
                };
            };
        };
        let numId = nextAppId;
        nextAppId += 1;
        let app: AppInfo = {
            appId = input.appId;
            numericAppId = numId;
            publisherId = publisherId;
            name = input.name;
            description = input.description;
            iconUrl = input.iconUrl;
            mintPriceE8s = input.mintPriceE8s;
            premiumMintPriceE8s = input.premiumMintPriceE8s;
            viewUrl = input.viewUrl;
            manageUrl = input.manageUrl;
            mintUrl = input.mintUrl;
            families = input.families;
            paymentAccount = null;
            daoCutBasisPoints = null;
            createdAt = Time.now();
            enabled = false;
        };
        apps := Array.append(apps, [app]);
        appByNumericId.put(numId, app);
        appByStringId.put(input.appId, numId);
        icrc3_add<system>("sneedapp_app_add", [("caller", pv(caller)), ("app", appValue(app))]);
        #Ok(numId);
    };

    // Update app info (publisher owner or admin)
    public shared ({ caller }) func updateApp(numericAppId: Nat, input: UpdateAppInput): async { #Ok; #Err: Text } {
        switch (appByNumericId.get(numericAppId)) {
            case null { #Err("App not found") };
            case (?app) {
                if (not isPublisherOwnerOrAdmin(caller, app.publisherId)) { return #Err("Not authorized") };
                // Validate families
                switch (publisherMap.get(app.publisherId)) {
                    case null {};
                    case (?pub) {
                        for (fam in input.families.vals()) {
                            if (Array.find<Text>(pub.families, func(f) { f == fam }) == null) {
                                return #Err("Family '" # fam # "' not in publisher's families");
                            };
                        };
                    };
                };
                let updated: AppInfo = {
                    appId = app.appId;
                    numericAppId = app.numericAppId;
                    publisherId = app.publisherId;
                    name = input.name;
                    description = input.description;
                    iconUrl = input.iconUrl;
                    mintPriceE8s = input.mintPriceE8s;
                    premiumMintPriceE8s = input.premiumMintPriceE8s;
                    viewUrl = input.viewUrl;
                    manageUrl = input.manageUrl;
                    mintUrl = input.mintUrl;
                    families = input.families;
                    paymentAccount = app.paymentAccount;
                    daoCutBasisPoints = app.daoCutBasisPoints;
                    createdAt = app.createdAt;
                    enabled = app.enabled;
                };
                updateAppInStorage(updated);
                icrc3_app_update<system>(caller, "updateApp", app, updated);
                #Ok;
            };
        };
    };

    // Remove an app (admin only)
    //
    // Refused while the mint log has canisters minted from the app: their owners
    // upgrade from its version list, and a later app re-using the slug would
    // inherit those versions (disable the app with setAppEnabled instead). An app
    // nobody minted goes together with its versions and WASM blobs, so nothing is
    // left keyed by its slug.
    public shared ({ caller }) func removeApp(numericAppId: Nat): async { #Ok; #Err: Text } {
        assert(isAdmin(caller));
        switch (appByNumericId.get(numericAppId)) {
            case null { #Err("App not found") };
            case (?app) {
                let minted = mintCountForSlug(app.appId);
                if (minted > 0) {
                    return #Err(Nat.toText(minted) # " canister(s) were minted from this app and their owners rely on its versions; disable it with setAppEnabled instead");
                };
                let removedVersions = getVersionsForApp(app.appId);
                for (v in getVersionsForApp(app.appId).vals()) {
                    appVersionWasmsMap.delete(makeVersionKey(app.appId, v.major, v.minor, v.patch));
                };
                appVersions := Array.filter<(Text, [AppVersion])>(appVersions, func(pair) { pair.0 != app.appId });
                apps := Array.filter<AppInfo>(apps, func(a) { a.numericAppId != numericAppId });
                appByNumericId.delete(numericAppId);
                appByStringId.delete(app.appId);
                icrc3_add<system>("sneedapp_app_remove", [
                    ("caller", pv(caller)), ("app", appValue(app)), ("versions", #Array(Array.map<AppVersion, T3.Value>(removedVersions, versionValue))),
                ]);
                #Ok;
            };
        };
    };

    func mintCountForSlug(appId: Text): Nat {
        var count = 0;
        for (entry in mintLog.vals()) {
            if (entry.appId == appId) { count += 1 };
        };
        count;
    };

    // Enable/disable minting (publisher owner or admin)
    public shared ({ caller }) func setAppEnabled(numericAppId: Nat, enabled: Bool): async { #Ok; #Err: Text } {
        switch (appByNumericId.get(numericAppId)) {
            case null { #Err("App not found") };
            case (?app) {
                if (not isPublisherOwnerOrAdmin(caller, app.publisherId)) { return #Err("Not authorized") };
                updateAppInStorage({
                    appId = app.appId; numericAppId = app.numericAppId; publisherId = app.publisherId;
                    name = app.name; description = app.description; iconUrl = app.iconUrl;
                    mintPriceE8s = app.mintPriceE8s; premiumMintPriceE8s = app.premiumMintPriceE8s;
                    viewUrl = app.viewUrl; manageUrl = app.manageUrl; mintUrl = app.mintUrl;
                    families = app.families; paymentAccount = app.paymentAccount;
                    daoCutBasisPoints = app.daoCutBasisPoints; createdAt = app.createdAt;
                    enabled = enabled;
                });
                if (app.enabled != enabled) {
                    icrc3_add<system>(if enabled "sneedapp_app_enable" else "sneedapp_app_disable", [
                        ("caller", pv(caller)), ("app_id", #Text(app.appId)), ("numeric_app_id", #Nat(app.numericAppId)), ("publisher_id", #Nat(app.publisherId)),
                    ]);
                };
                #Ok;
            };
        };
    };

    // Set pricing (publisher owner or admin)
    public shared ({ caller }) func setAppPricing(numericAppId: Nat, mintPrice: Nat64, premiumMintPrice: Nat64): async { #Ok; #Err: Text } {
        switch (appByNumericId.get(numericAppId)) {
            case null { #Err("App not found") };
            case (?app) {
                if (not isPublisherOwnerOrAdmin(caller, app.publisherId)) { return #Err("Not authorized") };
                updateAppInStorage({
                    appId = app.appId; numericAppId = app.numericAppId; publisherId = app.publisherId;
                    name = app.name; description = app.description; iconUrl = app.iconUrl;
                    mintPriceE8s = mintPrice; premiumMintPriceE8s = premiumMintPrice;
                    viewUrl = app.viewUrl; manageUrl = app.manageUrl; mintUrl = app.mintUrl;
                    families = app.families; paymentAccount = app.paymentAccount;
                    daoCutBasisPoints = app.daoCutBasisPoints; createdAt = app.createdAt;
                    enabled = app.enabled;
                });
                icrc3_app_written<system>(caller, "setAppPricing", app);
                #Ok;
            };
        };
    };

    // Set app payment account override (publisher owner or admin)
    public shared ({ caller }) func setAppPaymentAccount(numericAppId: Nat, account: ?T.Account): async { #Ok; #Err: Text } {
        switch (appByNumericId.get(numericAppId)) {
            case null { #Err("App not found") };
            case (?app) {
                if (not isPublisherOwnerOrAdmin(caller, app.publisherId)) { return #Err("Not authorized") };
                updateAppInStorage({
                    appId = app.appId; numericAppId = app.numericAppId; publisherId = app.publisherId;
                    name = app.name; description = app.description; iconUrl = app.iconUrl;
                    mintPriceE8s = app.mintPriceE8s; premiumMintPriceE8s = app.premiumMintPriceE8s;
                    viewUrl = app.viewUrl; manageUrl = app.manageUrl; mintUrl = app.mintUrl;
                    families = app.families; paymentAccount = account;
                    daoCutBasisPoints = app.daoCutBasisPoints; createdAt = app.createdAt;
                    enabled = app.enabled;
                });
                icrc3_app_written<system>(caller, "setAppPaymentAccount", app);
                #Ok;
            };
        };
    };

    // Set app DAO cut override (admin only)
    public shared ({ caller }) func setAppDaoCut(numericAppId: Nat, basisPoints: ?Nat): async () {
        assert(isAdmin(caller));
        switch (appByNumericId.get(numericAppId)) {
            case null { assert(false) };
            case (?app) {
                switch (basisPoints) {
                    case (?bps) { assert(bps <= 10000) };
                    case null {};
                };
                updateAppInStorage({
                    appId = app.appId; numericAppId = app.numericAppId; publisherId = app.publisherId;
                    name = app.name; description = app.description; iconUrl = app.iconUrl;
                    mintPriceE8s = app.mintPriceE8s; premiumMintPriceE8s = app.premiumMintPriceE8s;
                    viewUrl = app.viewUrl; manageUrl = app.manageUrl; mintUrl = app.mintUrl;
                    families = app.families; paymentAccount = app.paymentAccount;
                    daoCutBasisPoints = basisPoints; createdAt = app.createdAt;
                    enabled = app.enabled;
                });
                icrc3_app_written<system>(caller, "setAppDaoCut", app);
            };
        };
    };

    // Set app families (publisher owner or admin)
    public shared ({ caller }) func setAppFamilies(numericAppId: Nat, families: [Text]): async { #Ok; #Err: Text } {
        switch (appByNumericId.get(numericAppId)) {
            case null { #Err("App not found") };
            case (?app) {
                if (not isPublisherOwnerOrAdmin(caller, app.publisherId)) { return #Err("Not authorized") };
                switch (publisherMap.get(app.publisherId)) {
                    case null { return #Err("Publisher not found") };
                    case (?pub) {
                        for (fam in families.vals()) {
                            if (Array.find<Text>(pub.families, func(f) { f == fam }) == null) {
                                return #Err("Family '" # fam # "' not in publisher's families");
                            };
                        };
                    };
                };
                updateAppInStorage({
                    appId = app.appId; numericAppId = app.numericAppId; publisherId = app.publisherId;
                    name = app.name; description = app.description; iconUrl = app.iconUrl;
                    mintPriceE8s = app.mintPriceE8s; premiumMintPriceE8s = app.premiumMintPriceE8s;
                    viewUrl = app.viewUrl; manageUrl = app.manageUrl; mintUrl = app.mintUrl;
                    families = families; paymentAccount = app.paymentAccount;
                    daoCutBasisPoints = app.daoCutBasisPoints; createdAt = app.createdAt;
                    enabled = app.enabled;
                });
                icrc3_app_written<system>(caller, "setAppFamilies", app);
                #Ok;
            };
        };
    };

    // ============================================
    // MULTI-APP: APP VERSIONS
    // ============================================

    // Get all versions for an app (public, no WASM blobs)
    public query func getAppVersions(appId: Text): async [AppVersionInfo] {
        let versions = getVersionsForApp(appId);
        Array.map<AppVersion, AppVersionInfo>(versions, func(v) { versionToInfo(v, appId) });
    };

    // Get a specific version (public, no WASM blob)
    public query func getAppVersion(appId: Text, major: Nat, minor: Nat, patch: Nat): async ?AppVersionInfo {
        switch (findVersion(appId, major, minor, patch)) {
            case null { null };
            case (?v) { ?versionToInfo(v, appId) };
        };
    };

    // Get the latest version that has a WASM blob (public)
    public query func getLatestAppVersion(appId: Text): async ?AppVersionInfo {
        switch (getLatestVersionWithWasm(appId)) {
            case null { null };
            case (?v) { ?versionToInfo(v, appId) };
        };
    };

    // Check if a version has a WASM blob (public)
    public query func hasAppVersionWasm(appId: Text, major: Nat, minor: Nat, patch: Nat): async Bool {
        appVersionWasmsMap.get(makeVersionKey(appId, major, minor, patch)) != null;
    };

    // Check authorization for app version management via string appId
    func assertAppVersionAuth(caller: Principal, appId: Text) {
        switch (getAppById(appId)) {
            case null { assert(false) };
            case (?app) { assert(isPublisherOwnerOrAdmin(caller, app.publisherId)) };
        };
    };

    // Add a new version (publisher owner or admin) - inserted at the beginning (newest first)
    public shared ({ caller }) func addAppVersion(appId: Text, input: AppVersionInput): async () {
        assertAppVersionAuth(caller, appId);
        let version: AppVersion = {
            major = input.major;
            minor = input.minor;
            patch = input.patch;
            wasmHash = input.wasmHash;
            wasmUrl = input.wasmUrl;
            sourceUrl = input.sourceUrl;
            releaseNotes = input.releaseNotes;
            releaseDate = input.releaseDate;
            wasmSize = 0;
        };
        let existing = getVersionsForApp(appId);
        // Check for duplicate version number
        let dup = Array.find<AppVersion>(existing, func(v) { v.major == input.major and v.minor == input.minor and v.patch == input.patch });
        assert(dup == null);
        // Insert in descending version order (highest first), so the list's
        // first version with a wasm is the one mints default to
        let buf = Buffer.Buffer<AppVersion>(existing.size() + 1);
        var inserted = false;
        for (v in existing.vals()) {
            if (not inserted and versionGreater(version, v)) {
                buf.add(version);
                inserted := true;
            };
            buf.add(v);
        };
        if (not inserted) { buf.add(version) };
        setVersionsForApp(appId, Buffer.toArray(buf));
        icrc3_add<system>("sneedapp_version_add", [("caller", pv(caller)), ("app_id", #Text(appId)), ("version", versionValue(version))]);
    };

    // Update version metadata (publisher owner or admin)
    public shared ({ caller }) func updateAppVersion(appId: Text, major: Nat, minor: Nat, patch: Nat, input: AppVersionInput): async () {
        assertAppVersionAuth(caller, appId);
        let versions = getVersionsForApp(appId);
        let key = makeVersionKey(appId, major, minor, patch);
        let currentWasmSize = switch (appVersionWasmsMap.get(key)) {
            case null { 0 };
            case (?blob) { blob.size() };
        };
        // With a wasm already uploaded, the hash must match it (empty = the actual hash)
        let newHash = switch (appVersionWasmsMap.get(key)) {
            case null { input.wasmHash };
            case (?blob) { checkedWasmHash(input.wasmHash, blob) };
        };
        var changed: ?(AppVersion, AppVersion) = null; // (old, new)
        setVersionsForApp(appId, Array.map<AppVersion, AppVersion>(versions, func(v) {
            if (v.major == major and v.minor == minor and v.patch == patch) {
                let updated: AppVersion = {
                    major = input.major;
                    minor = input.minor;
                    patch = input.patch;
                    wasmHash = newHash;
                    wasmUrl = input.wasmUrl;
                    sourceUrl = input.sourceUrl;
                    releaseNotes = input.releaseNotes;
                    releaseDate = input.releaseDate;
                    wasmSize = currentWasmSize;
                };
                changed := ?(v, updated);
                updated;
            } else { v };
        }));
        switch (changed) {
            case (?(old, new)) {
                if (versionValue(old) != versionValue(new)) {
                    icrc3_add<system>("sneedapp_version_update", [("caller", pv(caller)), ("app_id", #Text(appId)), ("version", versionValue(new)), ("old_version", versionValue(old))]);
                };
            };
            case null {};
        };
    };

    // Remove a version (publisher owner or admin)
    public shared ({ caller }) func removeAppVersion(appId: Text, major: Nat, minor: Nat, patch: Nat): async () {
        assertAppVersionAuth(caller, appId);
        let versions = getVersionsForApp(appId);
        let removed = findVersion(appId, major, minor, patch);
        setVersionsForApp(appId, Array.filter<AppVersion>(versions, func(v) {
            not (v.major == major and v.minor == minor and v.patch == patch);
        }));
        // Also remove WASM blob if any
        let key = makeVersionKey(appId, major, minor, patch);
        let hadWasm = appVersionWasmsMap.get(key) != null;
        appVersionWasmsMap.delete(key);
        switch (removed) {
            case (?old) {
                icrc3_add<system>("sneedapp_version_remove", [("caller", pv(caller)), ("app_id", #Text(appId)), ("old_version", versionValue(old)), ("had_wasm", flag(hadWasm))]);
            };
            case null {};
        };
    };

    // Upload WASM blob for a version (publisher owner or admin)
    public shared ({ caller }) func uploadAppVersionWasm(appId: Text, major: Nat, minor: Nat, patch: Nat, wasm: Blob): async () {
        assertAppVersionAuth(caller, appId);
        // Ensure version exists
        let existingVersion = switch (findVersion(appId, major, minor, patch)) {
            case null { Debug.trap("version not found") };
            case (?v) { v };
        };
        if (not looksLikeWasm(wasm)) { Debug.trap("not a WebAssembly module (no wasm or gzip magic bytes)") };
        // The declared hash must be the sha256 of this blob (an empty one is filled in)
        let verifiedHash = checkedWasmHash(existingVersion.wasmHash, wasm);
        let key = makeVersionKey(appId, major, minor, patch);
        appVersionWasmsMap.put(key, wasm);
        // Update wasmSize in version metadata
        let versions = getVersionsForApp(appId);
        setVersionsForApp(appId, Array.map<AppVersion, AppVersion>(versions, func(v) {
            if (v.major == major and v.minor == minor and v.patch == patch) {
                {
                    major = v.major;
                    minor = v.minor;
                    patch = v.patch;
                    wasmHash = verifiedHash;
                    wasmUrl = v.wasmUrl;
                    sourceUrl = v.sourceUrl;
                    releaseNotes = v.releaseNotes;
                    releaseDate = v.releaseDate;
                    wasmSize = wasm.size();
                };
            } else { v };
        }));
        switch (findVersion(appId, major, minor, patch)) {
            case (?v) {
                icrc3_add<system>("sneedapp_wasm_upload", [("caller", pv(caller)), ("app_id", #Text(appId)), ("version", versionValue(v)), ("wasm_sha256", #Text(verifiedHash))]);
            };
            case null {};
        };
    };

    // Clear WASM blob for a version (publisher owner or admin)
    public shared ({ caller }) func clearAppVersionWasm(appId: Text, major: Nat, minor: Nat, patch: Nat): async () {
        assertAppVersionAuth(caller, appId);
        let key = makeVersionKey(appId, major, minor, patch);
        let dropped = appVersionWasmsMap.get(key);
        let before = findVersion(appId, major, minor, patch);
        appVersionWasmsMap.delete(key);
        switch (dropped, before) {
            case (?blob, ?v) {
                icrc3_add<system>("sneedapp_wasm_clear", [("caller", pv(caller)), ("app_id", #Text(appId)), ("version", versionValue(v)), ("wasm_size", #Nat(blob.size()))]);
            };
            case _ {};
        };
        // Update wasmSize to 0
        let versions = getVersionsForApp(appId);
        setVersionsForApp(appId, Array.map<AppVersion, AppVersion>(versions, func(v) {
            if (v.major == major and v.minor == minor and v.patch == patch) {
                {
                    major = v.major;
                    minor = v.minor;
                    patch = v.patch;
                    wasmHash = v.wasmHash;
                    wasmUrl = v.wasmUrl;
                    sourceUrl = v.sourceUrl;
                    releaseNotes = v.releaseNotes;
                    releaseDate = v.releaseDate;
                    wasmSize = 0;
                };
            } else { v };
        }));
    };

    // ============================================
    // MULTI-APP: IMMUTABLE MINT LOG
    // ============================================

    // Query mint log with filtering and paging (public)
    public query func getMintLog(params: MintLogQuery): async MintLogResult {
        let startIndex = switch (params.startIndex) { case null { 0 }; case (?s) { s } };
        let limit = switch (params.limit) { case null { 50 }; case (?l) { if (l > 100) { 100 } else { l } } };
        
        let filtered = Array.filter<MintLogEntry>(mintLog, func(entry) {
            switch (params.appIdFilter) {
                case (?appId) { if (entry.appId != appId) { return false } };
                case null {};
            };
            switch (params.minterFilter) {
                case (?minter) { if (not Principal.equal(entry.minter, minter)) { return false } };
                case null {};
            };
            switch (params.fromTime) {
                case (?from) { if (entry.mintedAt < from) { return false } };
                case null {};
            };
            switch (params.toTime) {
                case (?to) { if (entry.mintedAt > to) { return false } };
                case null {};
            };
            true;
        });
        
        let totalCount = filtered.size();
        let buf = Buffer.Buffer<MintLogEntry>(limit);
        var idx: Nat = 0;
        var count: Nat = 0;
        for (entry in filtered.vals()) {
            if (idx >= startIndex and count < limit) {
                buf.add(entry);
                count += 1;
            };
            idx += 1;
        };
        
        {
            entries = Buffer.toArray(buf);
            totalCount = totalCount;
            hasMore = (startIndex + count) < totalCount;
        };
    };

    // Get a specific mint log entry by index
    public query func getMintLogEntry(index: Nat): async ?MintLogEntry {
        if (index < mintLog.size()) { ?mintLog[index] } else { null };
    };

    // Lookup a minted canister by canister ID (fast, O(1))
    public query func lookupMintedCanister(canisterId: Principal): async ?MintLogEntry {
        switch (mintLogIndexMap.get(canisterId)) {
            case null { null };
            case (?index) {
                if (index < mintLog.size()) { ?mintLog[index] } else { null };
            };
        };
    };

    // Quick check if a canister was minted by us
    public query func wasMintedByUs(canisterId: Principal): async Bool {
        mintLogIndexMap.get(canisterId) != null;
    };

    // Get total mint log count
    public query func getMintLogCount(): async Nat {
        mintLog.size();
    };

    // Get mint log count for a specific app
    public query func getMintLogCountForApp(appId: Text): async Nat {
        var count = 0;
        for (entry in mintLog.vals()) {
            if (entry.appId == appId) { count += 1 };
        };
        count;
    };

    // ============================================
    // MULTI-APP: ENHANCED USER WALLET
    // ============================================

    // Get caller's full wallet (with app info)
    public query ({ caller }) func getMyWallet(): async [UserCanisterEntry] {
        walletGetEntries(caller);
    };

    // Get caller's wallet filtered by app
    public query ({ caller }) func getMyWalletForApp(appId: Text): async [UserCanisterEntry] {
        Array.filter<UserCanisterEntry>(walletGetEntries(caller), func(e) { e.appId == appId });
    };

    // Register a canister to the caller's wallet with app info
    public shared ({ caller }) func registerCanister(canisterId: Principal, appId: Text): async { #Ok; #Err: Text } {
        walletAdd(caller, canisterId, appId);
        #Ok;
    };

    // Deregister a canister from the caller's wallet
    public shared ({ caller }) func deregisterCanister(canisterId: Principal): async { #Ok; #Err: Text } {
        if (walletRemove(caller, canisterId)) { #Ok } else { #Err("Canister not found in wallet") };
    };

    // Register a canister for another user (authorized callers only)
    public shared ({ caller }) func registerCanisterFor(user: Principal, canisterId: Principal, appId: Text): async { #Ok; #Err: Text } {
        if (not isAuthorizedForCaller(caller)) { return #Err("Not authorized") };
        if (Principal.isAnonymous(user)) { return #Err("Cannot register for anonymous") };
        if (walletAddChanged(user, canisterId, appId)) { icrc3_wallet_register<system>(caller, user, canisterId, appId) };
        #Ok;
    };

    // Deregister a canister for another user (authorized callers only)
    public shared ({ caller }) func deregisterCanisterFor(user: Principal, canisterId: Principal): async { #Ok; #Err: Text } {
        if (not isAuthorizedForCaller(caller)) { return #Err("Not authorized") };
        if (Principal.isAnonymous(user)) { return #Err("Cannot deregister for anonymous") };
        if (walletRemove(user, canisterId)) {
            icrc3_add<system>("sneedapp_wallet_deregister", [("caller", pv(caller)), ("user", pv(user)), ("canister_id", pv(canisterId))]);
        };
        #Ok;
    };

    // Get wallet entries for a specific user (admin only)
    public query ({ caller }) func getUserWallet(user: Principal): async [UserCanisterEntry] {
        assert(isAdmin(caller));
        walletGetEntries(user);
    };

    // Get all wallet entries (admin only)
    public query ({ caller }) func getAllWallets(): async [(Principal, [UserCanisterEntry])] {
        assert(isAdmin(caller));
        Iter.toArray(userWalletMap.entries());
    };

    // ============================================
    // MULTI-APP: GENERIC MINTING
    // ============================================

    // Mint a canister for any app
    // If version is null, uses the highest version with a WASM blob
    // Only apps of verified publishers (and Sneed DAO's own, publisher 0) mint.
    public shared ({ caller }) func mintCanister(
        appId: Text,
        versionMajor: ?Nat,
        versionMinor: ?Nat,
        versionPatch: ?Nat
    ): async MintResult {
        // 1. Validate app and publisher
        let app = switch (getAppById(appId)) {
            case null { return #Err(#AppNotFound) };
            case (?a) { a };
        };
        if (not app.enabled) { return #Err(#AppDisabled) };
        let publisher = switch (publisherMap.get(app.publisherId)) {
            case null { return #Err(#PublisherNotFound) };
            case (?p) { p };
        };
        // Anyone can create a publisher and an app; only an admin's verification
        // lets the factory spend its cycles on that publisher's apps.
        if (app.publisherId != 0 and not publisher.verified) {
            return #Err(#PublisherNotVerified);
        };

        // 2. Resolve version
        let version = switch (versionMajor, versionMinor, versionPatch) {
            case (?maj, ?min, ?pat) {
                switch (findVersion(appId, maj, min, pat)) {
                    case null { return #Err(#VersionNotFound) };
                    case (?v) { v };
                };
            };
            case _ {
                switch (getLatestVersionWithWasm(appId)) {
                    case null { return #Err(#NoWasmForVersion) };
                    case (?v) { v };
                };
            };
        };

        // 3. Get WASM blob
        let wasmKey = makeVersionKey(appId, version.major, version.minor, version.patch);
        let wasm = switch (appVersionWasmsMap.get(wasmKey)) {
            case null { return #Err(#NoWasmForVersion) };
            case (?w) { w };
        };
        if (not looksLikeWasm(wasm)) {
            return #Err(#CanisterCreationFailed("The wasm of this version is not a WebAssembly module"));
        };
        // the log names the module actually installed, hashed here from the blob
        let wasmSha = wasmSha256Hex(wasm);
        let mintVer = verValue(version.major, version.minor, version.patch);

        // 4. Check cycles
        if (Cycles.balance() < canisterCreationCycles) {
            return #Err(#InsufficientCycles);
        };

        // Track financial metrics
        var trackedIcpPaidE8s: Nat64 = 0;
        var trackedIcpForCyclesE8s: Nat64 = 0;
        var trackedIcpProfitE8s: Nat64 = 0;
        var trackedIcpTransferFeesE8s: Nat64 = 0;
        var trackedDaoCutE8s: Nat64 = 0;
        var trackedPublisherRevenueE8s: Nat64 = 0;
        let cyclesBalanceBefore = Cycles.balance();
        var wasPremium = false;
        var priceTier: SpecialPrices.Tier = #regular;
        // ledger blocks of the payment's transfers (with the accounts paid), for the log
        var cyclesTx: Nat = 0;
        var pubTx: ?(Nat, T.Account) = null;
        var daoTx: ?(Nat, T.Account) = null;
        var reservedShare: ?(Blob, Nat) = null; // the publisher share held while this mint runs
        let what = func(price: Nat64): [(Text, T3.Value)] {
            [("ver", mintVer), ("price_e8s", n64(price)), ("price_tier", #Text(SpecialPrices.tierText(priceTier)))];
        };
        let payFields = func(): [(Text, T3.Value)] {
            Array.flatten<(Text, T3.Value)>([
                [("cycles_icp_e8s", n64(trackedIcpForCyclesE8s)), ("cycles_tx", #Nat(cyclesTx)), ("publisher_share_e8s", n64(trackedPublisherRevenueE8s))],
                switch (pubTx) { case (?(b, to)) [("publisher_share_to", av(to)), ("publisher_share_tx", #Nat(b))]; case null [] },
                [("dao_cut_e8s", n64(trackedDaoCutE8s))],
                switch (daoTx) { case (?(b, to)) [("dao_cut_to", av(to)), ("dao_cut_tx", #Nat(b))]; case null [] },
                [("fees_e8s", n64(trackedIcpTransferFeesE8s))],
            ]);
        };

        // 5. Process payment and create the canister
        let paid = paymentRequired;
        // the mint as recorded once its canister is handed over (kept pending if that fails)
        let pending = func(canisterId: Principal): PendingMint {
            {
                canisterId = canisterId; minter = caller; appId = appId; numericAppId = app.numericAppId; publisherId = app.publisherId; legacy = false;
                verMajor = version.major; verMinor = version.minor; verPatch = version.patch; wasmSha256 = wasmSha; wasmSize = wasm.size();
                paid = paid; icpPaidE8s = trackedIcpPaidE8s; icpForCyclesE8s = trackedIcpForCyclesE8s; icpProfitE8s = trackedIcpProfitE8s;
                icpTransferFeesE8s = trackedIcpTransferFeesE8s; daoCutE8s = trackedDaoCutE8s; publisherRevenueE8s = trackedPublisherRevenueE8s;
                premium = wasPremium; priceTier = SpecialPrices.tierText(priceTier); payFields = if (paid) payFields() else [];
                cyclesBalanceBefore = cyclesBalanceBefore; recordedAt = Time.now();
            };
        };
        let newCanisterId: Principal = if (paid) {
            let userSubaccount = principalToSubaccount(caller);

            // Serialize with any other operation on this caller's payment
            // subaccount (a withdrawal or a second concurrent mint) so the
            // deposit can't be drained or double-spent across the awaits below.
            if (isPaymentLocked(caller)) {
                return #Err(#TransferFailed("A payment operation is already in progress for this account; please retry"));
            };
            lockPayment(caller);

            try {
            let isPremiumMember: Bool = switch (sneedPremiumCanisterId) {
                case null { false };
                case (?premCanisterId) {
                    await* PremiumClient.isPremium(premiumCache, premCanisterId, caller);
                };
            };
            wasPremium := isPremiumMember;
            
            // special prices apply to Sneed DAO apps only (spec/special_prices.md)
            let (applicableFeeE8s, appliedTier) = effectiveMintPrice(caller, app.mintPriceE8s, app.premiumMintPriceE8s, isPremiumMember, app.publisherId == 0);
            priceTier := appliedTier;
            
            let userBalance = await ledger.icrc1_balance_of({
                owner = Principal.fromActor(this);
                subaccount = ?userSubaccount;
            });
            
            if (userBalance < Nat64.toNat(applicableFeeE8s)) {
                return #Err(#InsufficientPayment({
                    required = applicableFeeE8s;
                    provided = Nat64.fromNat(userBalance);
                }));
            };

            let isSneedDao = app.publisherId == 0;
            // Transfers out of the subaccount: ICP for cycles, then the DAO
            // profit (Sneed DAO) or the publisher share and the DAO cut
            let numTransfers: Nat64 = if (isSneedDao) { 2 } else { 3 };
            let plan = switch (await* planPayment(applicableFeeE8s, numTransfers)) {
                case (#Err(msg)) { return #Err(#CanisterCreationFailed(msg)) };
                case (#Ok(p)) { p };
            };
            let actualIcpForCycles = plan.icpForCycles;
            let profit = plan.profit;
            trackedIcpPaidE8s := applicableFeeE8s;
            trackedIcpForCyclesE8s := actualIcpForCycles;
            trackedIcpTransferFeesE8s := plan.totalTransferFees;
            trackedIcpProfitE8s := profit;

            // Split the profit: all to the fee destination for Sneed DAO apps,
            // otherwise a DAO cut and the publisher's share
            let daoCut: Nat64 = if (isSneedDao) { profit } else {
                Nat64.fromNat((Nat64.toNat(profit) * getEffectiveDaoCutBps(app)) / 10000);
            };
            let publisherShare: Nat64 = profit - daoCut;
            trackedDaoCutE8s := daoCut;
            trackedPublisherRevenueE8s := publisherShare;
            let revSubaccount = getRevenueSubaccount(app);
            
            // Payment transfers. The subaccount is balance-checked and locked, so a
            // failure here is a genuine ledger error rather than a drain. Exact
            // accounting: either every step succeeds and the mint completes, or
            // the mint aborts and everything already moved is returned to the
            // caller's subaccount (less ledger fees). To make the undo possible,
            // transfers into accounts this canister controls (main account for
            // cycles, the publisher's revenue subaccount) run first, the canister
            // is then created and installed (the factory its only controller),
            // and the single external transfer (DAO profit / DAO cut to the fee
            // destination) runs only once it is installed, before the hand-over.

            // Step 1: ICP for cycles, plus the fee of its later transfer to the
            // CMC, to the factory's main account
            let cyclesLeg: Nat64 = actualIcpForCycles + T.ICP_FEE;
            let cyclesTransfer = await* transferOrErr({
                to = { owner = Principal.fromActor(this); subaccount = null };
                fee = ?Nat64.toNat(T.ICP_FEE);
                memo = null;
                from_subaccount = ?userSubaccount;
                created_at_time = null;
                amount = Nat64.toNat(cyclesLeg);
            });
            switch (cyclesTransfer) {
                case (#Err(_)) {
                    // Nothing has moved yet.
                    return #Err(#TransferFailed(paymentAbortMessage("Failed to transfer ICP for cycles", { stuck = 0; credit = null })));
                };
                case (#Ok(b)) { cyclesTx := b };
            };

            // Step 2: Transfer publisher share to revenue subaccount (internal)
            if (publisherShare > 0) {
                let pubTo: T.Account = { owner = Principal.fromActor(this); subaccount = ?revSubaccount };
                let pubTransfer = await* transferOrErr({
                    to = pubTo;
                    fee = ?Nat64.toNat(T.ICP_FEE);
                    memo = null;
                    from_subaccount = ?userSubaccount;
                    created_at_time = null;
                    amount = Nat64.toNat(publisherShare);
                });
                switch (pubTransfer) {
                    case (#Err(_)) {
                        // Undo step 1.
                        let stuck = await* refundPayment(caller, appId, userSubaccount, [(null, cyclesLeg)], what(applicableFeeE8s), [cyclesTx], "Failed to transfer publisher share", null);
                        return #Err(#TransferFailed(paymentAbortMessage("Failed to transfer publisher share", stuck)));
                    };
                    case (#Ok(b)) { pubTx := ?(b, pubTo); reserveRevenue(revSubaccount, Nat64.toNat(publisherShare)); reservedShare := ?(revSubaccount, Nat64.toNat(publisherShare)) };
                };
            };
            let internalMoves: [(?Blob, Nat64)] = [(?revSubaccount, publisherShare), (null, cyclesLeg)];
            let movedTxs: [Nat] = switch (pubTx) { case (?(b, _)) [cyclesTx, b]; case null [cyclesTx] };

            // Step 3: create the canister and install the version's wasm
            let newId = switch (await* createAndInstall(caller, appId, wasm)) {
                case (#Err(msg)) {
                    // Undo steps 2 and 1.
                    let stuck = await* refundPayment(caller, appId, userSubaccount, internalMoves, what(applicableFeeE8s), movedTxs, msg, null);
                    return #Err(#CanisterCreationFailed(paymentAbortMessage(msg, stuck)));
                };
                case (#Ok(id)) { id };
            };

            // Step 4: Transfer DAO profit / DAO cut to the fee destination (external, last)
            if (daoCut > 0) {
                let daoTo = feeDestination; // as configured now: the log names this account
                let daoCutTransfer = await* transferOrErr({
                    to = daoTo;
                    fee = ?Nat64.toNat(T.ICP_FEE);
                    memo = null;
                    from_subaccount = ?userSubaccount;
                    created_at_time = null;
                    amount = Nat64.toNat(daoCut);
                });
                switch (daoCutTransfer) {
                    case (#Err(_)) {
                        // Discard the canister, undo steps 2 and 1.
                        let step = if (isSneedDao) { "Failed to transfer DAO profit" } else { "Failed to transfer DAO cut" };
                        await* discardCanister(newId, caller, appId, step);
                        let stuck = await* refundPayment(caller, appId, userSubaccount, internalMoves, what(applicableFeeE8s), movedTxs, step, ?newId);
                        return #Err(#TransferFailed(paymentAbortMessage(step, stuck)));
                    };
                    case (#Ok(b)) { daoTx := ?(b, daoTo) };
                };
            };

            // Step 5: the caller becomes the only controller
            switch (await* handOver(newId, caller, appId, Array.append(what(applicableFeeE8s), payFields()), pending(newId))) {
                case (#Err(msg)) { return #Err(#CanisterCreationFailed(msg)) };
                case (#Ok) {};
            };
            
            // Step 6 (after the lock): the cycles purchase, in finishMint
            newId;
            } finally {
                unlockPayment(caller);
                // the mint ended (delivered, or its payment moved back): the share is no longer held
                switch (reservedShare) { case (?(sub, amt)) { releaseRevenue(sub, amt) }; case null {} };
            };
        } else {
            // Payment turned off by an admin: the factory pays the cycles
            let newId = switch (await* createAndInstall(caller, appId, wasm)) {
                case (#Err(msg)) { return #Err(#CanisterCreationFailed(msg)) };
                case (#Ok(id)) { id };
            };
            switch (await* handOver(newId, caller, appId, what(0), pending(newId))) {
                case (#Err(msg)) { return #Err(#CanisterCreationFailed(msg)) };
                case (#Ok) {};
            };
            newId;
        };

        // 6. Record the mint (after buying its cycles; a failed purchase is kept pending, never an error)
        await* finishMint(pending(newCanisterId), []);

        #Ok({
            canisterId = newCanisterId;
            accountId = computeAccountId(newCanisterId, null);
        });
    };

    // Get pricing info for an app (convenience method)
    public func getAppMintPrice(appId: Text, user: Principal): async { regular: Nat64; premium: Nat64; applicable: Nat64; isPremium: Bool } {
        let app = switch (getAppById(appId)) {
            case null { return { regular = 0: Nat64; premium = 0: Nat64; applicable = 0: Nat64; isPremium = false } };
            case (?a) { a };
        };
        let isPremiumMember: Bool = switch (sneedPremiumCanisterId) {
            case null { false };
            case (?canisterId) {
                await* PremiumClient.isPremium(premiumCache, canisterId, user);
            };
        };
        {
            regular = app.mintPriceE8s;
            premium = app.premiumMintPriceE8s;
            // what `user` pays, special prices included (spec/special_prices.md)
            applicable = effectiveMintPrice(user, app.mintPriceE8s, app.premiumMintPriceE8s, isPremiumMember, app.publisherId == 0).0;
            isPremium = isPremiumMember;
        };
    };

    // ============================================
    // PUBLISHER REVENUE & WITHDRAWAL
    // ============================================

    public func getPublisherRevenueBalance(publisherId: Nat): async Nat {
        let sub = publisherRevenueSubaccount(publisherId);
        withdrawable(sub, await ledger.icrc1_balance_of({
            owner = Principal.fromActor(this);
            subaccount = ?sub;
        }));
    };

    public func getAppRevenueBalance(publisherId: Nat, numericAppId: Nat): async Nat {
        let sub = appRevenueSubaccount(publisherId, numericAppId);
        withdrawable(sub, await ledger.icrc1_balance_of({
            owner = Principal.fromActor(this);
            subaccount = ?sub;
        }));
    };

    public query func getPublisherRevenueSubaccount(publisherId: Nat): async Blob {
        publisherRevenueSubaccount(publisherId);
    };

    public query func getAppRevenueSubaccount(publisherId: Nat, numericAppId: Nat): async Blob {
        appRevenueSubaccount(publisherId, numericAppId);
    };

    public query func getEffectiveDaoCutForApp(appId: Text): async Nat {
        switch (getAppById(appId)) {
            case null { 1000 };
            case (?app) { getEffectiveDaoCutBps(app) };
        };
    };

    // Withdraw publisher revenue to publisher's defaultPaymentAccount
    public shared ({ caller }) func withdrawPublisherFunds(publisherId: Nat): async { #Ok: Nat; #Err: Text } {
        if (not isPublisherOwner(caller, publisherId)) { return #Err("Not authorized") };
        let publisher = switch (publisherMap.get(publisherId)) {
            case null { return #Err("Publisher not found") };
            case (?p) { p };
        };
        let sub = publisherRevenueSubaccount(publisherId);
        let fee = Nat64.toNat(T.ICP_FEE);
        let balance = await ledger.icrc1_balance_of({
            owner = Principal.fromActor(this);
            subaccount = ?sub;
        });
        // a running mint's publisher share is not the publisher's yet
        let available = withdrawable(sub, balance);
        if (available <= fee) { return #Err(if (available < balance) { "Insufficient balance to cover transfer fee (a mint in progress holds part of it)" } else { "Insufficient balance to cover transfer fee" }) };
        let withdrawAmount = available - fee;
        let result = await ledger.icrc1_transfer({
            to = publisher.defaultPaymentAccount;
            fee = ?fee;
            memo = null;
            from_subaccount = ?sub;
            created_at_time = null;
            amount = withdrawAmount;
        });
        switch (result) {
            case (#Err(_)) { #Err("Transfer failed") };
            case (#Ok(blockIndex)) {
                updateStatsOnWithdrawal(publisherId, null, withdrawAmount);
                icrc3_add<system>("sneedapp_publisher_withdraw", [
                    ("caller", pv(caller)), ("publisher_id", #Nat(publisherId)), ("amount_e8s", #Nat(withdrawAmount)), ("fee_e8s", #Nat(fee)),
                    ("to", av(publisher.defaultPaymentAccount)), ("icp_tx", #Nat(blockIndex)),
                ]);
                #Ok(withdrawAmount);
            };
        };
    };

    // Withdraw app-specific revenue to app's paymentAccount
    public shared ({ caller }) func withdrawAppFunds(publisherId: Nat, numericAppId: Nat): async { #Ok: Nat; #Err: Text } {
        if (not isPublisherOwner(caller, publisherId)) { return #Err("Not authorized") };
        let app = switch (appByNumericId.get(numericAppId)) {
            case null { return #Err("App not found") };
            case (?a) { a };
        };
        if (app.publisherId != publisherId) { return #Err("App does not belong to this publisher") };
        let dest = switch (app.paymentAccount) {
            case null { return #Err("App has no payment account override; use withdrawPublisherFunds") };
            case (?account) { account };
        };
        let sub = appRevenueSubaccount(publisherId, numericAppId);
        let fee = Nat64.toNat(T.ICP_FEE);
        let balance = await ledger.icrc1_balance_of({
            owner = Principal.fromActor(this);
            subaccount = ?sub;
        });
        // a running mint's publisher share is not the publisher's yet
        let available = withdrawable(sub, balance);
        if (available <= fee) { return #Err(if (available < balance) { "Insufficient balance to cover transfer fee (a mint in progress holds part of it)" } else { "Insufficient balance to cover transfer fee" }) };
        let withdrawAmount = available - fee;
        let result = await ledger.icrc1_transfer({
            to = dest;
            fee = ?fee;
            memo = null;
            from_subaccount = ?sub;
            created_at_time = null;
            amount = withdrawAmount;
        });
        switch (result) {
            case (#Err(_)) { #Err("Transfer failed") };
            case (#Ok(blockIndex)) {
                updateStatsOnWithdrawal(publisherId, ?numericAppId, withdrawAmount);
                icrc3_add<system>("sneedapp_publisher_withdraw", [
                    ("caller", pv(caller)), ("publisher_id", #Nat(publisherId)), ("numeric_app_id", #Nat(numericAppId)), ("amount_e8s", #Nat(withdrawAmount)),
                    ("fee_e8s", #Nat(fee)), ("to", av(dest)), ("icp_tx", #Nat(blockIndex)),
                ]);
                #Ok(withdrawAmount);
            };
        };
    };

    // ============================================
    // CREATION LOG (Admin audit trail)
    // ============================================

    // Query creation log with filtering and paging (admin only)
    public query ({ caller }) func getCreationLog(params: T.CreationLogQuery): async T.CreationLogResult {
        assert(isAdmin(caller));
        
        let startIndex = switch (params.startIndex) { case null { 0 }; case (?s) { s } };
        let limit = switch (params.limit) { case null { 50 }; case (?l) { if (l > 500) { 500 } else { l } } };
        
        // Filter entries
        let filtered = Array.filter<T.CreationLogEntry>(creationLog, func(entry) {
            // Filter by caller
            switch (params.callerFilter) {
                case (?filterCaller) {
                    if (not Principal.equal(entry.caller, filterCaller)) {
                        return false;
                    };
                };
                case null {};
            };
            
            // Filter by canister
            switch (params.canisterFilter) {
                case (?filterCanister) {
                    if (not Principal.equal(entry.canisterId, filterCanister)) {
                        return false;
                    };
                };
                case null {};
            };
            
            // Filter by time range
            switch (params.fromTime) {
                case (?from) {
                    if (entry.createdAt < from) {
                        return false;
                    };
                };
                case null {};
            };
            
            switch (params.toTime) {
                case (?to) {
                    if (entry.createdAt > to) {
                        return false;
                    };
                };
                case null {};
            };
            
            true;
        });
        
        let totalCount = filtered.size();
        
        // Apply paging (skip to startIndex, take limit)
        let buf = Buffer.Buffer<T.CreationLogEntry>(limit);
        var idx: Nat = 0;
        var count: Nat = 0;
        
        for (entry in filtered.vals()) {
            if (idx >= startIndex and count < limit) {
                buf.add(entry);
                count += 1;
            };
            idx += 1;
        };
        
        {
            entries = Buffer.toArray(buf);
            totalCount = totalCount;
            hasMore = (startIndex + count) < totalCount;
        };
    };

    // Get total count of creation log entries (admin only)
    public query ({ caller }) func getCreationLogCount(): async Nat {
        assert(isAdmin(caller));
        creationLog.size();
    };

    // Get recent creations (convenience method, admin only)
    public query ({ caller }) func getRecentCreations(limit: Nat): async [T.CreationLogEntry] {
        assert(isAdmin(caller));
        let safeLimit = if (limit > 100) { 100 } else { limit };
        let size = creationLog.size();
        
        if (size <= safeLimit) {
            // Return all in reverse order (most recent first)
            Array.tabulate<T.CreationLogEntry>(size, func(i) {
                creationLog[size - 1 - i];
            });
        } else {
            // Return last `safeLimit` entries in reverse order
            Array.tabulate<T.CreationLogEntry>(safeLimit, func(i) {
                creationLog[size - 1 - i];
            });
        };
    };

    // ============================================
    // FINANCIAL LOG QUERIES (admin only)
    // ============================================

    // Query financial log with filtering and paging (admin only)
    public query ({ caller }) func getFinancialLog(params: T.FinancialLogQuery): async T.FinancialLogResult {
        assert(isAdmin(caller));
        
        let startIndex = switch (params.startIndex) {
            case (?idx) { idx };
            case null { 0 };
        };
        
        let limit = switch (params.limit) {
            case (?l) { if (l > 100) { 100 } else { l } };
            case null { 50 };
        };
        
        // Apply filters
        let filtered = Array.filter<T.FinancialLogEntry>(financialLog, func(entry) {
            // Filter by canister
            switch (params.canisterFilter) {
                case (?canister) {
                    if (entry.canisterId != canister) {
                        return false;
                    };
                };
                case null {};
            };
            
            // Filter by time range
            switch (params.fromTime) {
                case (?from) {
                    if (entry.createdAt < from) {
                        return false;
                    };
                };
                case null {};
            };
            
            switch (params.toTime) {
                case (?to) {
                    if (entry.createdAt > to) {
                        return false;
                    };
                };
                case null {};
            };
            
            true;
        });
        
        let totalCount = filtered.size();
        
        // Apply paging
        let buf = Buffer.Buffer<T.FinancialLogEntry>(limit);
        var idx: Nat = 0;
        var count: Nat = 0;
        
        for (entry in filtered.vals()) {
            if (idx >= startIndex and count < limit) {
                buf.add(entry);
                count += 1;
            };
            idx += 1;
        };
        
        {
            entries = Buffer.toArray(buf);
            totalCount = totalCount;
            hasMore = (startIndex + count) < totalCount;
        };
    };

    // Get merged log (combines creation and financial logs) - admin only
    // Supports full filtering like getCreationLog
    public query ({ caller }) func getMergedLog(params: T.MergedLogQuery): async T.MergedLogResult {
        assert(isAdmin(caller));
        
        let startIndex = switch (params.startIndex) {
            case (?idx) { idx };
            case null { 0 };
        };
        
        let limit = switch (params.limit) {
            case (?l) { if (l > 100) { 100 } else { l } };
            case null { 50 };
        };
        
        // First, filter the creation log entries
        let filtered = Array.filter<T.CreationLogEntry>(creationLog, func(entry) {
            // Filter by caller
            switch (params.callerFilter) {
                case (?callerFilter) {
                    if (entry.caller != callerFilter) {
                        return false;
                    };
                };
                case null {};
            };
            
            // Filter by canister
            switch (params.canisterFilter) {
                case (?canister) {
                    if (entry.canisterId != canister) {
                        return false;
                    };
                };
                case null {};
            };
            
            // Filter by time range
            switch (params.fromTime) {
                case (?from) {
                    if (entry.createdAt < from) {
                        return false;
                    };
                };
                case null {};
            };
            
            switch (params.toTime) {
                case (?to) {
                    if (entry.createdAt > to) {
                        return false;
                    };
                };
                case null {};
            };
            
            true;
        });
        
        let totalCount = filtered.size();
        
        // Build merged entries with paging
        let buf = Buffer.Buffer<T.MergedLogEntry>(limit);
        var idx: Nat = 0;
        var count: Nat = 0;
        
        for (creationEntry in filtered.vals()) {
            if (idx >= startIndex and count < limit) {
                // Find matching financial entry by canisterId
                var financialData: ?{
                    icpPaidE8s: Nat64;
                    icpForCyclesE8s: Nat64;
                    icpProfitE8s: Nat64;
                    icpTransferFeesE8s: Nat64;
                    cyclesReceivedFromCmc: Nat;
                    cyclesSpentOnCreation: Nat;
                    cyclesBalanceBefore: Nat;
                    cyclesBalanceAfter: Nat;
                } = null;
                
                for (finEntry in financialLog.vals()) {
                    if (finEntry.canisterId == creationEntry.canisterId) {
                        financialData := ?{
                            icpPaidE8s = finEntry.icpPaidE8s;
                            icpForCyclesE8s = finEntry.icpForCyclesE8s;
                            icpProfitE8s = finEntry.icpProfitE8s;
                            icpTransferFeesE8s = finEntry.icpTransferFeesE8s;
                            cyclesReceivedFromCmc = finEntry.cyclesReceivedFromCmc;
                            cyclesSpentOnCreation = finEntry.cyclesSpentOnCreation;
                            cyclesBalanceBefore = finEntry.cyclesBalanceBefore;
                            cyclesBalanceAfter = finEntry.cyclesBalanceAfter;
                        };
                    };
                };
                
                buf.add({
                    canisterId = creationEntry.canisterId;
                    caller = creationEntry.caller;
                    createdAt = creationEntry.createdAt;
                    index = creationEntry.index;
                    financialData = financialData;
                });
                count += 1;
            };
            idx += 1;
        };
        
        {
            entries = Buffer.toArray(buf);
            totalCount = totalCount;
            hasMore = (startIndex + count) < totalCount;
        };
    };

    // Get factory aggregate statistics (admin only)
    public query ({ caller }) func getFactoryAggregates(): async T.FactoryAggregates {
        assert(isAdmin(caller));
        {
            totalCanistersCreated = creationLog.size();
            totalIcpPaidE8s = totalIcpPaidE8s;
            totalIcpForCyclesE8s = totalIcpForCyclesE8s;
            totalIcpProfitE8s = totalIcpProfitE8s;
            totalIcpTransferFeesE8s = totalIcpTransferFeesE8s;
            totalCyclesReceivedFromCmc = totalCyclesReceivedFromCmc;
            totalCyclesSpentOnCreation = totalCyclesSpentOnCreation;
        };
    };

    // Get financial log count (admin only)
    public query ({ caller }) func getFinancialLogCount(): async Nat {
        assert(isAdmin(caller));
        financialLog.size();
    };

    // ============================================
    // REVENUE STATS
    // ============================================

    public query func getPublisherStats(publisherId: Nat): async ?PublisherStats {
        publisherStatsMap.get(publisherId);
    };

    public query func getAllPublisherStats(): async [PublisherStats] {
        Iter.toArray(Iter.map<(Nat, PublisherStats), PublisherStats>(publisherStatsMap.entries(), func(e) { e.1 }));
    };

    public query func getAppRevenueStats(numericAppId: Nat): async ?AppRevenueStats {
        appRevenueStatsMap.get(numericAppId);
    };

    public query func getAllAppRevenueStats(): async [AppRevenueStats] {
        Iter.toArray(Iter.map<(Nat, AppRevenueStats), AppRevenueStats>(appRevenueStatsMap.entries(), func(e) { e.1 }));
    };

    public query func getDaoRevenueStats(): async DaoRevenueStats {
        {
            totalDaoCutReceivedE8s = totalDaoCutReceivedE8s;
            totalDirectRevenueE8s = totalDirectRevenueE8s;
            totalRevenueE8s = totalDaoCutReceivedE8s + totalDirectRevenueE8s;
        };
    };

    // ============================================
    // ADMIN: REGISTER CANISTERS FOR USERS
    // ============================================

    // Register a canister in a user's wallet (admin only, for migration)
    public shared ({ caller }) func adminRegisterCanister(user: Principal, canisterId: Principal, appId: Text) : async () {
        assert(isAdmin(caller));
        if (walletAddChanged(user, canisterId, appId)) { icrc3_wallet_register<system>(caller, user, canisterId, appId) };
    };

    // Bulk register canisters for users (admin only, for migration)
    public shared ({ caller }) func adminBulkRegisterCanisters(entries: [(Principal, Principal, Text)]) : async Nat {
        assert(isAdmin(caller));
        var count: Nat = 0;
        for ((user, canisterId, appId) in entries.vals()) {
            if (walletAddChanged(user, canisterId, appId)) { icrc3_wallet_register<system>(caller, user, canisterId, appId) };
            count += 1;
        };
        count;
    };

    // ============================================
    // HELPER FUNCTIONS
    // ============================================

    // Get this canister's principal
    public query func getCanisterId(): async Principal {
        Principal.fromActor(this);
    };

    // Get cycles balance
    public query func getCyclesBalance(): async Nat {
        Cycles.balance();
    };
    
    // Get ICP balance of this canister's main account
    public func getIcpBalance(): async Nat {
        await ledger.icrc1_balance_of({
            owner = Principal.fromActor(this);
            subaccount = null;
        });
    };
    
    // Admin: Withdraw ICP from factory's main account
    public shared ({ caller }) func adminWithdrawIcp(amount: Nat64, to: T.Account): async T.TransferResult {
        assert(isAdmin(caller));
        let result = await ledger.icrc1_transfer({
            to = to;
            fee = ?Nat64.toNat(T.ICP_FEE);
            memo = null;
            from_subaccount = null;
            created_at_time = null;
            amount = Nat64.toNat(amount);
        });
        switch (result) {
            case (#Ok(blockIndex)) {
                icrc3_add<system>("sneedapp_admin_withdraw", [
                    ("caller", pv(caller)), ("amount_e8s", n64(amount)), ("fee_e8s", n64(T.ICP_FEE)), ("to", av(to)), ("icp_tx", #Nat(blockIndex)),
                ]);
            };
            case (#Err(_)) {};
        };
        result;
    };

    // Compute account identifier
    func computeAccountId(principal: Principal, subaccount: ?Blob): T.AccountIdentifier {
        let hash = computeAccountIdHash(principal, subaccount);
        let crc = crc32(hash);
        let result = Buffer.Buffer<Nat8>(32);
        result.add(Nat8.fromNat(Nat32.toNat((crc >> 24) & 0xFF)));
        result.add(Nat8.fromNat(Nat32.toNat((crc >> 16) & 0xFF)));
        result.add(Nat8.fromNat(Nat32.toNat((crc >> 8) & 0xFF)));
        result.add(Nat8.fromNat(Nat32.toNat(crc & 0xFF)));
        for (byte in hash.vals()) {
            result.add(byte);
        };
        Blob.fromArray(Buffer.toArray(result));
    };

    func computeAccountIdHash(principal: Principal, subaccount: ?Blob): [Nat8] {
        let principalBytes = Blob.toArray(Principal.toBlob(principal));
        let subaccountBytes = switch (subaccount) {
            case null { Array.tabulate<Nat8>(32, func(_) = 0) };
            case (?sa) { Blob.toArray(sa) };
        };
        
        // Domain separator: 0x0a + "account-id"
        let domainSeparatorText = Blob.toArray(Text.encodeUtf8("account-id"));
        
        let preimage = Buffer.Buffer<Nat8>(1 + domainSeparatorText.size() + principalBytes.size() + subaccountBytes.size());
        preimage.add(0x0a);
        for (b in domainSeparatorText.vals()) { preimage.add(b) };
        for (b in principalBytes.vals()) { preimage.add(b) };
        for (b in subaccountBytes.vals()) { preimage.add(b) };
        
        sha224(Buffer.toArray(preimage));
    };

    // SHA-224 implementation
    transient let SHA224_H: [Nat32] = [
        0xc1059ed8, 0x367cd507, 0x3070dd17, 0xf70e5939,
        0xffc00b31, 0x68581511, 0x64f98fa7, 0xbefa4fa4
    ];

    transient let K: [Nat32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ];

    func sha224(data: [Nat8]): [Nat8] {
        let paddedData = padMessage(data);
        var h = Array.thaw<Nat32>(SHA224_H);
        
        let numBlocks = paddedData.size() / 64;
        var blockIdx = 0;
        while (blockIdx < numBlocks) {
            let blockStart = blockIdx * 64;
            
            var w = Array.init<Nat32>(64, 0);
            var i = 0;
            while (i < 16) {
                let byteIdx = blockStart + i * 4;
                w[i] := (Nat32.fromNat(Nat8.toNat(paddedData[byteIdx])) << 24) |
                        (Nat32.fromNat(Nat8.toNat(paddedData[byteIdx + 1])) << 16) |
                        (Nat32.fromNat(Nat8.toNat(paddedData[byteIdx + 2])) << 8) |
                        Nat32.fromNat(Nat8.toNat(paddedData[byteIdx + 3]));
                i += 1;
            };
            
            while (i < 64) {
                let s0 = rotr32(w[i-15], 7) ^ rotr32(w[i-15], 18) ^ (w[i-15] >> 3);
                let s1 = rotr32(w[i-2], 17) ^ rotr32(w[i-2], 19) ^ (w[i-2] >> 10);
                w[i] := w[i-16] +% s0 +% w[i-7] +% s1;
                i += 1;
            };
            
            var a = h[0];
            var b = h[1];
            var c = h[2];
            var d = h[3];
            var e = h[4];
            var f = h[5];
            var g = h[6];
            var hh = h[7];
            
            i := 0;
            while (i < 64) {
                let S1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
                let ch = (e & f) ^ ((^e) & g);
                let temp1 = hh +% S1 +% ch +% K[i] +% w[i];
                let S0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
                let maj = (a & b) ^ (a & c) ^ (b & c);
                let temp2 = S0 +% maj;
                
                hh := g;
                g := f;
                f := e;
                e := d +% temp1;
                d := c;
                c := b;
                b := a;
                a := temp1 +% temp2;
                i += 1;
            };
            
            h[0] +%= a;
            h[1] +%= b;
            h[2] +%= c;
            h[3] +%= d;
            h[4] +%= e;
            h[5] +%= f;
            h[6] +%= g;
            h[7] +%= hh;
            
            blockIdx += 1;
        };
        
        // SHA-224 returns first 28 bytes (7 words)
        let result = Buffer.Buffer<Nat8>(28);
        var wordIdx = 0;
        while (wordIdx < 7) {
            result.add(Nat8.fromNat(Nat32.toNat((h[wordIdx] >> 24) & 0xFF)));
            result.add(Nat8.fromNat(Nat32.toNat((h[wordIdx] >> 16) & 0xFF)));
            result.add(Nat8.fromNat(Nat32.toNat((h[wordIdx] >> 8) & 0xFF)));
            result.add(Nat8.fromNat(Nat32.toNat(h[wordIdx] & 0xFF)));
            wordIdx += 1;
        };
        Buffer.toArray(result);
    };

    func padMessage(data: [Nat8]): [Nat8] {
        let dataLen = data.size();
        let bitLen = dataLen * 8;
        
        var paddingLen = 64 - ((dataLen + 9) % 64);
        if (paddingLen == 64) { paddingLen := 0 };
        
        let totalLen = dataLen + 1 + paddingLen + 8;
        let padded = Array.init<Nat8>(totalLen, 0);
        
        var i = 0;
        while (i < dataLen) {
            padded[i] := data[i];
            i += 1;
        };
        
        padded[dataLen] := 0x80;
        
        let bitLenNat64 = Nat64.fromNat(bitLen);
        padded[totalLen - 8] := Nat8.fromNat(Nat64.toNat((bitLenNat64 >> 56) & 0xFF));
        padded[totalLen - 7] := Nat8.fromNat(Nat64.toNat((bitLenNat64 >> 48) & 0xFF));
        padded[totalLen - 6] := Nat8.fromNat(Nat64.toNat((bitLenNat64 >> 40) & 0xFF));
        padded[totalLen - 5] := Nat8.fromNat(Nat64.toNat((bitLenNat64 >> 32) & 0xFF));
        padded[totalLen - 4] := Nat8.fromNat(Nat64.toNat((bitLenNat64 >> 24) & 0xFF));
        padded[totalLen - 3] := Nat8.fromNat(Nat64.toNat((bitLenNat64 >> 16) & 0xFF));
        padded[totalLen - 2] := Nat8.fromNat(Nat64.toNat((bitLenNat64 >> 8) & 0xFF));
        padded[totalLen - 1] := Nat8.fromNat(Nat64.toNat(bitLenNat64 & 0xFF));
        
        Array.freeze(padded);
    };

    func rotr32(x: Nat32, n: Nat32): Nat32 {
        (x >> n) | (x << (32 - n));
    };

    func crc32(data: [Nat8]): Nat32 {
        var crc: Nat32 = 0xFFFFFFFF;
        for (byte in data.vals()) {
            let index = Nat32.toNat((crc ^ Nat32.fromNat(Nat8.toNat(byte))) & 0xFF);
            crc := CRC32_TABLE[index] ^ (crc >> 8);
        };
        ^crc;
    };

    transient let CRC32_TABLE: [Nat32] = [
        0x00000000, 0x77073096, 0xee0e612c, 0x990951ba, 0x076dc419, 0x706af48f, 0xe963a535, 0x9e6495a3,
        0x0edb8832, 0x79dcb8a4, 0xe0d5e91e, 0x97d2d988, 0x09b64c2b, 0x7eb17cbd, 0xe7b82d07, 0x90bf1d91,
        0x1db71064, 0x6ab020f2, 0xf3b97148, 0x84be41de, 0x1adad47d, 0x6ddde4eb, 0xf4d4b551, 0x83d385c7,
        0x136c9856, 0x646ba8c0, 0xfd62f97a, 0x8a65c9ec, 0x14015c4f, 0x63066cd9, 0xfa0f3d63, 0x8d080df5,
        0x3b6e20c8, 0x4c69105e, 0xd56041e4, 0xa2677172, 0x3c03e4d1, 0x4b04d447, 0xd20d85fd, 0xa50ab56b,
        0x35b5a8fa, 0x42b2986c, 0xdbbbc9d6, 0xacbcf940, 0x32d86ce3, 0x45df5c75, 0xdcd60dcf, 0xabd13d59,
        0x26d930ac, 0x51de003a, 0xc8d75180, 0xbfd06116, 0x21b4f4b5, 0x56b3c423, 0xcfba9599, 0xb8bda50f,
        0x2802b89e, 0x5f058808, 0xc60cd9b2, 0xb10be924, 0x2f6f7c87, 0x58684c11, 0xc1611dab, 0xb6662d3d,
        0x76dc4190, 0x01db7106, 0x98d220bc, 0xefd5102a, 0x71b18589, 0x06b6b51f, 0x9fbfe4a5, 0xe8b8d433,
        0x7807c9a2, 0x0f00f934, 0x9609a88e, 0xe10e9818, 0x7f6a0dbb, 0x086d3d2d, 0x91646c97, 0xe6635c01,
        0x6b6b51f4, 0x1c6c6162, 0x856530d8, 0xf262004e, 0x6c0695ed, 0x1b01a57b, 0x8208f4c1, 0xf50fc457,
        0x65b0d9c6, 0x12b7e950, 0x8bbeb8ea, 0xfcb9887c, 0x62dd1ddf, 0x15da2d49, 0x8cd37cf3, 0xfbd44c65,
        0x4db26158, 0x3ab551ce, 0xa3bc0074, 0xd4bb30e2, 0x4adfa541, 0x3dd895d7, 0xa4d1c46d, 0xd3d6f4fb,
        0x4369e96a, 0x346ed9fc, 0xad678846, 0xda60b8d0, 0x44042d73, 0x33031de5, 0xaa0a4c5f, 0xdd0d7a9b,
        0x5005713c, 0x270241aa, 0xbe0b1010, 0xc90c2086, 0x5768b525, 0x206f85b3, 0xb966d409, 0xce61e49f,
        0x5edef90e, 0x29d9c998, 0xb0d09822, 0xc7d7a8b4, 0x59b33d17, 0x2eb40d81, 0xb7bd5c3b, 0xc0ba6cad,
        0xedb88320, 0x9abfb3b6, 0x03b6e20c, 0x74b1d29a, 0xead54739, 0x9dd277af, 0x04db2615, 0x73dc1683,
        0xe3630b12, 0x94643b84, 0x0d6d6a3e, 0x7a6a5aa8, 0xe40ecf0b, 0x9309ff9d, 0x0a00ae27, 0x7d079eb1,
        0xf00f9344, 0x8708a3d2, 0x1e01f268, 0x6906c2fe, 0xf762575d, 0x806567cb, 0x196c3671, 0x6e6b06e7,
        0xfed41b76, 0x89d32be0, 0x10da7a5a, 0x67dd4acc, 0xf9b9df6f, 0x8ebeeff9, 0x17b7be43, 0x60b08ed5,
        0xd6d6a3e8, 0xa1d1937e, 0x38d8c2c4, 0x4fdff252, 0xd1bb67f1, 0xa6bc5767, 0x3fb506dd, 0x48b2364b,
        0xd80d2bda, 0xaf0a1b4c, 0x36034af6, 0x41047a60, 0xdf60efc3, 0xa867df55, 0x316e8eef, 0x4669be79,
        0xcb61b38c, 0xbc66831a, 0x256fd2a0, 0x5268e236, 0xcc0c7795, 0xbb0b4703, 0x220216b9, 0x5505262f,
        0xc5ba3bbe, 0xb2bd0b28, 0x2bb45a92, 0x5cb36a04, 0xc2d7ffa7, 0xb5d0cf31, 0x2cd99e8b, 0x5bdeae1d,
        0x9b64c2b0, 0xec63f226, 0x756aa39c, 0x026d930a, 0x9c0906a9, 0xeb0e363f, 0x72076785, 0x05005713,
        0x95bf4a82, 0xe2b87a14, 0x7bb12bae, 0x0cb61b38, 0x92d28e9b, 0xe5d5be0d, 0x7cdcefb7, 0x0bdbdf21,
        0x86d3d2d4, 0xf1d4e242, 0x68ddb3f8, 0x1fda836e, 0x81be16cd, 0xf6b9265b, 0x6fb077e1, 0x18b74777,
        0x88085ae6, 0xff0f6a70, 0x66063bca, 0x11010b5c, 0x8f659eff, 0xf862ae69, 0x616bffd3, 0x166ccf45,
        0xa00ae278, 0xd70dd2ee, 0x4e048354, 0x3903b3c2, 0xa7672661, 0xd06016f7, 0x4969474d, 0x3e6e77db,
        0xaed16a4a, 0xd9d65adc, 0x40df0b66, 0x37d83bf0, 0xa9bcae53, 0xdebb9ec5, 0x47b2cf7f, 0x30b5ffe9,
        0xbdbdf21c, 0xcabac28a, 0x53b39330, 0x24b4a3a6, 0xbad03605, 0xcdd706b3, 0x54de5729, 0x23d967bf,
        0xb3667a2e, 0xc4614ab8, 0x5d681b02, 0x2a6f2b94, 0xb40bbe37, 0xc30c8ea1, 0x5a05df1b, 0x2d02ef8d
    ];

    // ============================================
    // ICRC-3 ACTIVITY LOG (library src/icrc3, design spec/sneedapp_icrc3.md)
    // ============================================

    transient let icrc3_catalogue : Icrc3Log.Config = {
        block_types_url = "https://app.sneeddao.com/api/sneedapp#block-types";
        block_types = [
            "sneedapp_app_add",
            "sneedapp_app_update",
            "sneedapp_app_enable",
            "sneedapp_app_disable",
            "sneedapp_app_remove",
            "sneedapp_version_add",
            "sneedapp_version_update",
            "sneedapp_version_remove",
            "sneedapp_wasm_upload",
            "sneedapp_wasm_clear",
            "sneedapp_official_version_set",
            "sneedapp_official_version_remove",
            "sneedapp_manager_wasm_set",
            "sneedapp_manager_wasm_clear",
            "sneedapp_publisher_create",
            "sneedapp_publisher_update",
            "sneedapp_publisher_verify",
            "sneedapp_publisher_unverify",
            "sneedapp_mint",
            "sneedapp_mint_refund",
            "sneedapp_orphan_canister",
            "sneedapp_orphan_settled",
            "sneedapp_top_up_retry",
            "sneedapp_refund_credit_claim",
            "sneedapp_refund_credit_closed",
            "sneedapp_deposit_withdraw",
            "sneedapp_deposit_token_withdraw",
            "sneedapp_admin_stuck_return",
            "sneedapp_publisher_withdraw",
            "sneedapp_admin_withdraw",
            "sneedapp_admin_top_up",
            "sneedapp_wallet_transfer",
            "sneedapp_wallet_register",
            "sneedapp_wallet_deregister",
            "sneedapp_config_update",
        ];
    };

    func icrc3_cid(): Nat { icrc3_next_cid += 1; icrc3_next_cid };
    // Sneedapp has no text log; the library's lines go to the canister log
    func icrc3_print(cid: Nat, message: Text) { Debug.print("[icrc3 " # Nat.toText(cid) # "] " # message) };

    func icrc3_env(): Icrc3Log.Environment {
        {
            self = Principal.fromActor(this);
            archive_controllers = [SNEED_SNS_ROOT];
            cycle_reserve = 2_000_000_000_000; // never spend this canister's balance below 2 T
            new_correlation_id = icrc3_cid;
            log_info = icrc3_print;
            log_error = icrc3_print;
        };
    };

    func icrc3_sns_env(): Icrc3Sns.Environment {
        {
            // the configured Sneed governance, else Sneed's (production leaves it unset)
            governance = switch (sneedGovernance) { case (?g) g; case null SNEED_SNS_GOVERNANCE };
            name = "Sneedapp";
            doc_url = "https://app.sneeddao.com/api/sneedapp#activity-log-icrc-3";
            new_correlation_id = icrc3_cid;
            log_info = icrc3_print;
            log_error = icrc3_print;
            describe = null;
        };
    };

    // ---- standard ICRC-3 read interface ----

    public query func icrc3_get_blocks(args: T3.GetBlocksArgs): async T3.GetBlocksResult {
        Icrc3Log.getBlocks(icrc3, args);
    };

    public query func icrc3_get_archives(args: T3.GetArchivesArgs): async T3.GetArchivesResult {
        Icrc3Log.getArchives(icrc3, args);
    };

    public query func icrc3_get_tip_certificate(): async ?T3.DataCertificate {
        Icrc3Log.tipCertificate(icrc3);
    };

    public query func icrc3_supported_block_types(): async [T3.BlockType] {
        Icrc3Log.supportedBlockTypes(icrc3_catalogue);
    };

    public query func icrc10_supported_standards(): async [T3.SupportedStandard] {
        Icrc3Log.supportedStandards();
    };

    public query func icrc3_log_status(): async T3.LogStatus {
        Icrc3Log.status(icrc3, icrc3_rt);
    };

    // ---- administration (admins and the configured governance) ----

    public shared ({ caller }) func admin_set_icrc3_settings(update: T3.SettingsUpdate): async { #Ok: T3.Settings; #Err: Text } {
        if (not isAdminOrGovernance(caller)) { return #Err("Only admins can change the ICRC-3 settings") };
        switch (Icrc3Log.applySettings(icrc3, update)) {
            case (#Err(e)) { #Err(e) };
            case (#Ok(changes)) {
                for ((key, old_value, new_value) in changes.vals()) {
                    icrc3_config<system>(caller, key, #Nat(new_value), ?#Nat(old_value));
                };
                #Ok(icrc3.settings);
            };
        };
    };

    /// Move every live block to the archives now (creating archives as needed). Returns the number of blocks moved.
    public shared ({ caller }) func admin_icrc3_spill_now(): async { #Ok: Nat; #Err: Text } {
        if (not isAdminOrGovernance(caller)) { return #Err("Only admins can trigger a spill") };
        if (icrc3_rt.spilling) { return #Err("A spill is already in progress") };
        let moved = await* Icrc3Log.spill(icrc3, icrc3_rt, icrc3_env(), true);
        ignore await* Icrc3Sns.registerMissing(icrc3_sns, icrc3_sns_rt, icrc3.archives, icrc3_sns_env());
        #Ok(moved);
    };

    /// Re-apply the intended controllers (this canister and SNS root) to every archive.
    public shared ({ caller }) func admin_icrc3_repair_archive_controllers(): async [(Principal, { #Ok; #Err: Text })] {
        if (not isAdminOrGovernance(caller)) { Debug.trap("Only admins can repair archive controllers") };
        await* Icrc3Log.repairArchiveControllers(icrc3, icrc3_env());
    };

    // ---- SNS registration of archives ----

    /// Where each archive stands with its RegisterDappCanisters proposal.
    public query func icrc3_registration_status(): async Icrc3Sns.Status {
        Icrc3Sns.status(icrc3_sns, icrc3_sns_env());
    };

    /// The SNS neuron (32-byte id) that has this canister as a hotkey and submits the
    /// registration proposals; null switches the step off.
    public shared ({ caller }) func admin_set_icrc3_proposal_neuron(neuron: ?Blob): async { #Ok; #Err: Text } {
        if (not isAdminOrGovernance(caller)) { return #Err("Only admins can set the proposal neuron") };
        let old = icrc3_sns.neuron;
        switch (Icrc3Sns.setNeuron(icrc3_sns, neuron)) {
            case (#Err(e)) { #Err(e) };
            case (#Ok) {
                let asValue = func(n: ?Blob): T3.Value { switch (n) { case (?b) { #Blob(b) }; case null { #Text("none") } } };
                icrc3_config_change<system>(caller, "icrc3_proposal_neuron", asValue(neuron), asValue(old));
                #Ok;
            };
        };
    };

    /// Submit the pending registration proposals now instead of at the next spill check.
    public shared ({ caller }) func admin_icrc3_register_archives_now(): async { #Ok: Nat; #Err: Text } {
        if (not isAdminOrGovernance(caller)) { return #Err("Only admins can submit registration proposals") };
        #Ok(await* Icrc3Sns.registerMissing(icrc3_sns, icrc3_sns_rt, icrc3.archives, icrc3_sns_env()));
    };

    /// Forget an archive's proposal (after a rejection) so a new one is submitted.
    public shared ({ caller }) func admin_icrc3_reset_archive_registration(canister_id: Principal): async { #Ok: Bool; #Err: Text } {
        if (not isAdminOrGovernance(caller)) { return #Err("Only admins can reset a registration") };
        let found = Icrc3Sns.reset(icrc3_sns, canister_id);
        Icrc3Log.armIfNeeded<system>(icrc3, icrc3_rt); // a reset registration wants a new proposal
        #Ok(found);
    };

    // ---- background work ----

    func icrc3_timer_job(): async () {
        ignore await* Icrc3Log.spill(icrc3, icrc3_rt, icrc3_env(), false);
        ignore await* Icrc3Sns.registerMissing(icrc3_sns, icrc3_sns_rt, icrc3.archives, icrc3_sns_env());
    };

    // the ICRC-3 spill check (every 15 minutes; started on install and on every upgrade, as the
    // actor body runs then too)
    Icrc3Log.ensureSpillWith<system>(icrc3, icrc3_rt, 15 * 60, icrc3_timer_job, func() : Bool { Icrc3Sns.pending(icrc3_sns, icrc3.archives) });

    // lookupLedgerTx's index: covers the blocks still held here on the upgrade that adds it
    backfillIcpTxIndex();

    // Checks of the ingress guard below
    transient let MAX_APP_ID : Nat = 256;
    func appIdOk(arg : Blob, appId : Text) : Bool = arg.size() <= IngressGuard.textArg(MAX_APP_ID) and IngressGuard.text(appId, MAX_APP_ID);
    func appOwnerOrAdmin(caller : Principal, numericAppId : Nat) : Bool = switch (appByNumericId.get(numericAppId)) {
        case null false;
        case (?app) isPublisherOwnerOrAdmin(caller, app.publisherId);
    };
    func versionAuthOk(caller : Principal, appId : Text) : Bool = IngressGuard.text(appId, MAX_APP_ID) and (switch (getAppById(appId)) {
        case null false;
        case (?app) isPublisherOwnerOrAdmin(caller, app.publisherId);
    });

    // get_api_doc (ICP service discoverability): a short Markdown guide for agents and integrators,
    // with the full reference at https://app.sneeddao.com/api-docs/. A static text: no state read.
    public query func get_api_doc() : async Text { ApiDoc.text };

    // Ingress guard (src/IngressGuard.mo): queries are never accepted as update calls, which
    // would go through consensus at our cost, and arguments are capped in size.
    system func inspect({ caller : Principal; arg : Blob; msg : {
        #get_api_doc : Any;
        #get_special_prices : Any;
        #get_special_prices_for : Any;
        #set_admin_prices : Any;
        #set_partner_prices : Any;
        #remove_partner_prices : Any;
        #admin_icrc3_register_archives_now : Any;
        #admin_icrc3_repair_archive_controllers : Any;
        #admin_icrc3_reset_archive_registration : Any;
        #admin_icrc3_spill_now : Any;
        #admin_set_icrc3_proposal_neuron : Any;
        #admin_set_icrc3_settings : Any;
        #icrc10_supported_standards : Any;
        #icrc3_get_archives : Any;
        #icrc3_get_blocks : Any;
        #icrc3_get_tip_certificate : Any;
        #icrc3_log_status : Any;
        #icrc3_registration_status : Any;
        #icrc3_supported_block_types : Any;
        #addAdmin : Any;
        #addApp : () -> (Nat, AddAppInput);
        #addAppVersion : () -> (Text, AppVersionInput);
        #addAuthorizedForCaller : Any;
        #addOfficialVersion : Any;
        #addPublisherFamily : () -> (Nat, Text);
        #addPublisherOwner : Any;
        #adminBulkRegisterCanisters : Any;
        #adminRegisterCanister : Any;
        #adminTopUpCycles : Any;
        #adminWithdrawIcp : Any;
        #calculateIcpForCycles : Any;
        #clearAppVersionWasm : () -> (Text, Nat, Nat, Nat);
        #clearManagerWasm : Any;
        #createNeuronManager : Any;
        #createPublisher : Any;
        #deregisterCanister : Any;
        #deregisterCanisterFor : Any;
        #deregisterManager : Any;
        #deregisterManagerFor : Any;
        #getAdmins : Any;
        #getAllAppRevenueStats : Any;
        #getAllPublisherStats : Any;
        #getAllRegistrations : Any;
        #getAllWallets : Any;
        #getApp : Any;
        #getAppByNumericId : Any;
        #getAppMintPrice : () -> (Text, Principal);
        #getAppRevenueBalance : Any;
        #getAppRevenueStats : Any;
        #getAppRevenueSubaccount : Any;
        #getAppVersion : Any;
        #getAppVersions : Any;
        #getApps : Any;
        #getAppsByFamily : Any;
        #getAppsByPublisher : Any;
        #getAuthorizedForCallers : Any;
        #getCanisterCreationCycles : Any;
        #getCanisterId : Any;
        #getConversionRate : Any;
        #getCreationLog : Any;
        #getCreationLogCount : Any;
        #getCurrentVersion : Any;
        #getCyclesBalance : Any;
        #getDaoRevenueStats : Any;
        #getEffectiveDaoCutForApp : Any;
        #getFactoryAggregates : Any;
        #getFinancialLog : Any;
        #getFinancialLogCount : Any;
        #getIcpBalance : Any;
        #getLatestAppVersion : Any;
        #getManagerByCanisterId : Any;
        #getManagerCount : Any;
        #getManagerWasmSize : Any;
        #getManagersByOwner : Any;
        #getMergedLog : Any;
        #getMintLog : Any;
        #getMintLogCount : Any;
        #getMintLogCountForApp : Any;
        #getMintLogEntry : Any;
        #getMyManagers : Any;
        #getMyWallet : Any;
        #getMyWalletForApp : Any;
        #getOfficialVersionByHash : Any;
        #getOfficialVersions : Any;
        #getOrphanCanisters : Any;
        #getPaymentConfig : Any;
        #getPaymentSubaccount : Any;
        #getPremiumCreationFee : Any;
        #getPublisher : Any;
        #getPublisherRevenueBalance : Any;
        #getPublisherRevenueSubaccount : Any;
        #getPublisherStats : Any;
        #getPublishers : Any;
        #getPublishersByOwner : Any;
        #getRecentCreations : Any;
        #getRegisteredUserCount : Any;
        #getSneedGovernance : Any;
        #getSneedPremiumCanisterId : Any;
        #getTotalRegistrationCount : Any;
        #getUserPaymentBalance : Any;
        #getUserWallet : Any;
        #getVerifiedPublishers : Any;
        #hasAppVersionWasm : Any;
        #hasManagerWasm : Any;
        #lookupMintedCanister : Any;
        #mintCanister : () -> (Text, ?Nat, ?Nat, ?Nat);
        #registerCanister : () -> (Principal, Text);
        #registerCanisterFor : () -> (Principal, Principal, Text);
        #registerManager : Any;
        #registerManagerFor : Any;
        #removeAdmin : Any;
        #removeApp : Any;
        #removeAppVersion : () -> (Text, Nat, Nat, Nat);
        #removeAuthorizedForCaller : Any;
        #removeOfficialVersion : Any;
        #removePublisherFamily : () -> (Nat, Text);
        #removePublisherOwner : Any;
        #setAppDaoCut : Any;
        #setAppEnabled : Any;
        #setAppFamilies : () -> (Nat, [Text]);
        #setAppPaymentAccount : Any;
        #setAppPricing : Any;
        #setCanisterCreationCycles : Any;
        #setCreationFee : Any;
        #setCurrentVersion : Any;
        #setFeeDestination : Any;
        #setManagerWasm : Any;
        #setOfficialVersions : Any;
        #setPaymentConfig : Any;
        #setPaymentRequired : Any;
        #setPremiumCreationFee : Any;
        #setPublisherDaoCut : Any;
        #setSneedGovernance : Any;
        #setSneedPremiumCanisterId : Any;
        #setTargetCycles : Any;
        #transferManager : Any;
        #unverifyPublisher : Any;
        #updateApp : () -> (Nat, UpdateAppInput);
        #updateAppVersion : () -> (Text, Nat, Nat, Nat, AppVersionInput);
        #updateManagerNeuronId : Any;
        #updateOfficialVersion : Any;
        #updatePublisher : () -> (Nat, UpdatePublisherInput);
        #uploadAppVersionWasm : () -> (Text, Nat, Nat, Nat, Blob);
        #verifyPublisher : Any;
        #wasMintedByUs : Any;
        #withdrawAppFunds : Any;
        #withdrawPublisherFunds : Any;
        #withdrawUserPayment : Any;
        #retry_handover : Any;
        #adminSettleOrphan : Any;
        #get_orphans_for : Any;
        #get_pending_top_ups : Any;
        #retry_top_up : Any;
        #get_refund_credits_for : Any;
        #claim_refund_credit : Any;
        #adminCloseRefundCredit : Any;
        #adminReturnStuckIcp : Any;
        #lookupLedgerTx : Any;
        #withdrawUserToken : Any;
    } }) : Bool {
        switch (msg) {
            case (
                #get_api_doc _
                or #get_special_prices _
                or #get_special_prices_for _
                or #getAdmins _
                or #getAllAppRevenueStats _
                or #getAllPublisherStats _
                or #getAllRegistrations _
                or #getAllWallets _
                or #getApp _
                or #getAppByNumericId _
                or #getAppRevenueStats _
                or #getAppRevenueSubaccount _
                or #getAppVersion _
                or #getAppVersions _
                or #getApps _
                or #getAppsByFamily _
                or #getAppsByPublisher _
                or #getAuthorizedForCallers _
                or #getCanisterCreationCycles _
                or #getCanisterId _
                or #getCreationLog _
                or #getCreationLogCount _
                or #getCurrentVersion _
                or #getCyclesBalance _
                or #getDaoRevenueStats _
                or #getEffectiveDaoCutForApp _
                or #getFactoryAggregates _
                or #getFinancialLog _
                or #getFinancialLogCount _
                or #getLatestAppVersion _
                or #getManagerByCanisterId _
                or #getManagerCount _
                or #getManagerWasmSize _
                or #getManagersByOwner _
                or #getMergedLog _
                or #getMintLog _
                or #getMintLogCount _
                or #getMintLogCountForApp _
                or #getMintLogEntry _
                or #getMyManagers _
                or #getMyWallet _
                or #getMyWalletForApp _
                or #getOfficialVersionByHash _
                or #getOfficialVersions _
                or #getOrphanCanisters _
                or #get_orphans_for _
                or #get_pending_top_ups _
                or #get_refund_credits_for _
                or #lookupLedgerTx _
                or #getPaymentConfig _
                or #getPaymentSubaccount _
                or #getPremiumCreationFee _
                or #getPublisher _
                or #getPublisherRevenueSubaccount _
                or #getPublisherStats _
                or #getPublishers _
                or #getPublishersByOwner _
                or #getRecentCreations _
                or #getRegisteredUserCount _
                or #getSneedGovernance _
                or #getSneedPremiumCanisterId _
                or #getTotalRegistrationCount _
                or #getUserWallet _
                or #getVerifiedPublishers _
                or #hasAppVersionWasm _
                or #hasManagerWasm _
                or #lookupMintedCanister _
                or #wasMintedByUs _
                or #icrc10_supported_standards _
                or #icrc3_get_archives _
                or #icrc3_get_blocks _
                or #icrc3_get_tip_certificate _
                or #icrc3_log_status _
                or #icrc3_registration_status _
                or #icrc3_supported_block_types _
            ) false;
            // a publisher's own content (wasms included): its owners and admins only
            case (#addApp f) isPublisherOwnerOrAdmin(caller, f().0);
            case (#updatePublisher f) isPublisherOwnerOrAdmin(caller, f().0);
            case (#addPublisherFamily f) isPublisherOwnerOrAdmin(caller, f().0);
            case (#removePublisherFamily f) isPublisherOwnerOrAdmin(caller, f().0);
            case (#updateApp f) appOwnerOrAdmin(caller, f().0);
            case (#setAppFamilies f) appOwnerOrAdmin(caller, f().0);
            case (#addAppVersion f) versionAuthOk(caller, f().0);
            case (#updateAppVersion f) versionAuthOk(caller, f().0);
            case (#uploadAppVersionWasm f) versionAuthOk(caller, f().0);
            case (#clearAppVersionWasm f) versionAuthOk(caller, f().0);
            case (#removeAppVersion f) versionAuthOk(caller, f().0);
            // admin tools with free-form content
            case (#addOfficialVersion _ or #updateOfficialVersion _ or #removeOfficialVersion _ or #setOfficialVersions _ or #adminBulkRegisterCanisters _ or #adminRegisterCanister _) isAdmin(caller);
            case (#adminSettleOrphan _ or #adminCloseRefundCredit _ or #adminReturnStuckIcp _) isAdmin(caller) and arg.size() <= IngressGuard.SMALL_ARG;
            // a ledger id: signed-in callers only
            case (#withdrawUserToken _) not Principal.isAnonymous(caller) and arg.size() <= IngressGuard.SMALL_ARG;
            case (#setManagerWasm _) isAdminOrGovernance(caller);
            // special prices (spec/special_prices.md)
            case (#set_admin_prices _ or #set_partner_prices _ or #remove_partner_prices _) isAdminOrGovernance(caller) and arg.size() <= IngressGuard.SMALL_ARG;
            // anyone signed in may start a publisher
            case (#createPublisher _) not Principal.isAnonymous(caller) and (arg.size() <= IngressGuard.MEDIUM_ARG or isAdmin(caller));
            // an app id
            case (#registerCanister f) appIdOk(arg, f().1);
            case (#registerCanisterFor f) appIdOk(arg, f().2);
            case (#mintCanister f) appIdOk(arg, f().0);
            case (#getAppMintPrice f) appIdOk(arg, f().0);
            case _ arg.size() <= IngressGuard.SMALL_ARG;
        };
    };

};


import Principal "mo:base/Principal";
import Result "mo:base/Result";
import Buffer "mo:base/Buffer";
import Option "mo:base/Option";
import Text "mo:base/Text";
import HashMap "mo:base/HashMap";
import List "mo:base/List";
import Iter "mo:base/Iter";
import Time "mo:base/Time";
import Nat "mo:base/Nat";
import Nat64 "mo:base/Nat64";
import Hash "mo:base/Hash";
import Int "mo:base/Int";
import Array "mo:base/Array";
import Nat8 "mo:base/Nat8";
import Blob "mo:base/Blob";
import Bool "mo:base/Bool";
import Debug "mo:base/Debug";
import Error "mo:base/Error";

import Map "mo:map/Map";
import { phash; nhash; thash } "mo:map/Map";
import D "Dissolve";
import N "Nft";

import T "Types";

import CircularBuffer "CircularBuffer";
import PremiumClient "../PremiumClient";
import IngressGuard "../IngressGuard";
import RateLimit "../RateLimit";
import SP "../SpecialPrices";
import ApiDoc "ApiDoc";
import DaoSettings "../DaoSettings";
import Timer "mo:base/Timer";

import Icrc3Log "../icrc3/Log";
import Icrc3Sns "../icrc3/SnsRegister";
import T3 "../icrc3/Types";

// TODO: figure out when new instances of actors are created, whether or not that depends on the client at all, and how this effects the persistent state of the actor.
//       https://internetcomputer.org/docs/current/motoko/main/writing-motoko/actor-classes

shared (deployer) persistent actor class SneedLock() = this {

  ////////////////
  // locks
  ////////////////

  // aliases
  type TokenType = T.TokenType;
  type Balance = T.Balance;
  type Expiry = T.Expiry;
  type Lock = T.Lock;
  type FullyQualifiedLock = T.FullyQualifiedLock;
  type StableLocks = T.StableLocks;
  type StablePositionOwnerships = T.StablePositionOwnerships;
  type Locks = T.Locks;
  type TokenLockMap = T.TokenLockMap;
  type PrincipalTokenLockMap = T.PrincipalTokenLockMap;
  type State = T.State;
  type CreateLockResult = T.CreateLockResult;
  type CreateLockError = T.CreateLockError;
  type Subaccount = T.Subaccount;
  type Account = T.Account;
  type SetLockFeeResult = T.SetLockFeeResult;
  type TransferArgs = T.TransferArgs;
  type TransferResult = T.TransferResult;
  type TransferError = T.TransferError;
  type StablePrincipalSwapCanisters = T.StablePrincipalSwapCanisters;
  type StablePrincipalLedgerCanisters = T.StablePrincipalLedgerCanisters;
  type GetUserPositionIdsByPrincipalResult = T.GetUserPositionIdsByPrincipalResult;
  type FullyQualifiedPositionLock = T.FullyQualifiedPositionLock;
  type StablePositionLocks = T.StablePositionLocks;
  type PositionLocks = T.PositionLocks;
  type PositionLockMap = T.PositionLockMap;
  type PrincipalPositionLocksMap = T.PrincipalPositionLocksMap;
  type CircularBuffer = CircularBuffer.CircularBuffer;
  type BufferEntry = CircularBuffer.BufferEntry;
  type TransferPositionOwnershipResult = T.TransferPositionOwnershipResult;
  type TransferPositionOwnershipError = T.TransferPositionOwnershipError;
  type TransferTokenLockOwnershipResult = T.TransferTokenLockOwnershipResult;
  type TransferTokenLockOwnershipError = T.TransferTokenLockOwnershipError;
  type ClaimRequestId = T.ClaimRequestId;
  type ClaimRequestStatus = T.ClaimRequestStatus;
  type ClaimRequest = T.ClaimRequest;
  type ClaimAndWithdrawResult = T.ClaimAndWithdrawResult;
  type QueueProcessingState = T.QueueProcessingState;
  type StableClaimRequests = T.StableClaimRequests;
  type ArchivedTokenLock = T.ArchivedTokenLock;
  type ArchivedPositionLock = T.ArchivedPositionLock;

  // consts
  transient let second_ns : Nat64 = 1_000_000_000; // 1 second in nanoseconds
  transient let minute_ns : Nat64 = 60 * second_ns; // 1 minute in nanoseconds
  transient let hour_ns : Nat64 = 60 * minute_ns; // 1 hour in nanoseconds
  transient let day_ns : Nat64 = 24 * hour_ns; // 1 day in nanoseconds
  /// Special-price overrides (spec/special_prices.md): one optional ICP amount (e8s) per lock fee.
  public type SpecialLockPrices = { token_lock_fee_icp_e8s : ?Nat; position_lock_fee_icp_e8s : ?Nat };
  public type SpecialLockPartner = SP.Partner<SpecialLockPrices>;

  // dex consts
  transient let dex_icpswap : T.Dex = 1;
  // claim queue consts

  // stable memory
  stable var stableLocks : StableLocks = [];
  stable var stable_position_locks : StablePositionLocks = [];
  stable var stable_position_ownerships : StablePositionOwnerships = [];
  stable var token_lock_fee_sneed_e8s : Nat = 0;
  stable var min_lock_length_ns : Nat64 = 5 * second_ns;
  stable var max_lock_length_ns : Nat64 = 7 * day_ns;
  stable var current_lock_id : Nat = 0;
  stable var error_log : CircularBuffer = CircularBuffer.CircularBufferLogic.create(10_000);
  stable var info_log : CircularBuffer = CircularBuffer.CircularBufferLogic.create(10_000);
  stable var next_correlation_id : Nat = 0;
  
  // Claim history (still in use)
  stable var completed_claim_requests : StableClaimRequests = []; // Completed claims with structured data
  stable var failed_claim_requests : StableClaimRequests = []; // Failed claims with structured data
  stable var next_claim_request_id : Nat = 0;

  // RETIRED claim-queue state. Fee claims are synchronous now (see
  // claim_position_fees), so nothing reads or writes these any more. They are
  // deliberately kept, with their original types, so the stable signature is
  // unchanged across the upgrade and no state migration is involved.
  stable var stable_claim_requests : StableClaimRequests = []; // retired: was the active request queue
  stable var claim_queue_processing_state : QueueProcessingState = #Active; // retired
  stable var claim_requests_processed_in_batch : Nat = 0; // retired
  stable var enforce_zero_balance_before_claim : Bool = true; // retired (was never read)
  stable var last_timer_execution_time : ?T.Timestamp = null; // retired
  stable var last_timer_execution_correlation_id : ?Nat = null; // retired
  stable var consecutive_empty_processing_cycles : Nat = 0; // retired
  stable var is_processing_claim_queue : Bool = false; // retired
  stable var claim_processing_timer_id : ?Nat = null; // retired
 
  
  // Admin management
  stable var admin_list : [Principal] = []; // List of additional admin principals
  
  // Archive storage - expired locks kept for history
  stable var archived_token_locks_stable : T.StableArchivedTokenLocks = [];
  stable var archived_position_locks_stable : T.StableArchivedPositionLocks = [];
  
  // Premium integration - ICP pricing for locks
  stable var sneed_premium_canister_id : ?Principal = null;
  stable var premium_cache = PremiumClient.emptyCache();
  
  // ICP lock fee settings (in e8s - 1 ICP = 100_000_000 e8s)
  stable var token_lock_fee_icp_e8s : Nat64 = 0; // Default 0 - free for non-premium
  stable var position_lock_fee_icp_e8s : Nat64 = 0; // Default 0 - free for non-premium
  stable var premium_token_lock_fee_icp_e8s : Nat64 = 0; // Default 0 - free for premium
  stable var premium_position_lock_fee_icp_e8s : Nat64 = 0; // Default 0 - free for premium
  
  // ICP fee recipient account (where lock fees are sent)
  stable var icp_fee_recipient_principal : ?Principal = null; // Default: this canister
  stable var icp_fee_recipient_subaccount : ?Blob = null; // Default: null (main account)
  
  // ICP fee collection stats
  stable var total_token_lock_fees_collected_e8s : Nat = 0;
  stable var total_position_lock_fees_collected_e8s : Nat = 0;
  
  // Payment log stable storage
  stable var payment_log : [T.PaymentLogEntry] = [];
  stable var next_payment_log_id : Nat = 0;

  // Special prices (spec/special_prices.md): an admin price for this canister's admins (people
  // only) and partner prices per principal; each override is optional and the lowest applicable
  // price among regular, premium, admin and partner is charged. Nothing set = as before.
  stable var special_admin_prices : SpecialLockPrices = { token_lock_fee_icp_e8s = null; position_lock_fee_icp_e8s = null };
  stable var special_partner_prices : Map.Map<Principal, SP.Partner<SpecialLockPrices>> = Map.new();
  // The price tier each payment log entry paid (payment id -> tier), for payments made since special prices.
  stable var payment_price_tiers : Map.Map<Nat, SP.Tier> = Map.new();

  // Dissolve delays (spec/sneed_lock_v2.md, section 1; rules in Dissolve.mo). One entry per
  // lock that has or had a delay, kept after the lock is archived so its history reads
  // right. A lock's record carries the EFFECTIVE expiry (Dissolve.effectiveExpiry), so
  // every existing expiry check keeps deciding correctly what is locked.
  stable var dissolve_infos = Map.new<Nat, D.Info>();
  // Token locks whose ownership transfer is awaiting the ledger. Their record sits with the
  // recipient and is put back from a copy if the transfer fails, so nothing may change
  // them meanwhile.
  transient var lock_ids_in_flight = Map.new<Nat, ()>();
  // Token lock ownership transfers whose ledger outcome is unknown (the ledger call threw with
  // a reject code that does not rule out execution). The lock is held by both sides until
  // reconcile_token_lock resolves it to exactly one. The transfer carried created_at_time and
  // a memo, so resubmitting it exactly is deduplicated by an ICRC-1 ledger (#Duplicate proves
  // it landed). Keyed by lock id. New stable field (additive).
  type UncertainMove = {
    lock_id : Nat;
    ledger : Principal;
    from : Principal;
    to : Principal;
    amount : Nat;
    created_at_time : Nat64;
    memo : Blob;
    from_label : ?Blob; // the NFT's account labels before and after the move
    to_label : ?Blob;
    correlation_id : Nat;
    recorded_at : Nat64;
    error : Text;
  };
  stable var uncertain_moves = Map.new<Nat, UncertainMove>();
  // Positions whose withdrawal is awaiting the pool. Their claim must not change hands
  // meanwhile: the withdrawal clears the withdrawer's claim afterwards, so a recipient would
  // be left holding a claim on a position that has left.
  transient var positions_in_flight = Map.new<Text, ()>();
  // Callers with a lock creation or a payment-balance withdrawal running: their ICP payment
  // subaccount is checked before an await and charged after it, so the two exclude each other
  // (spec/support_audit.md P1-12, P1-14).
  transient var payment_ops_in_flight = Map.new<Principal, ()>();
  // Tokens stranded inside a pool by a failed step of add_liquidity_to_locked_position, by id
  // (spec/support_audit.md P1-14). Each is also an ICRC-3 sneedlock_stranded block, and
  // admin_withdraw_stranded_to_owner pays one to its recorded owner, once. New stable fields (additive).
  stable var stranded = Map.new<Nat, T.Stranded>();
  stable var next_stranded_id : Nat = 0;
  transient var stranded_in_flight = Map.new<Nat, ()>();
  private func position_key(swap_canister_id : Principal, position_id : T.PositionId) : Text {
    Principal.toText(swap_canister_id) # ":" # Nat.toText(position_id)
  };
  /// A token lock's gas tank (spec section 4): byte 0 = 0xFE, bytes 1-3 = "GAS", bytes 24-31 =
  /// the lock id big-endian. A Sneed wallet subaccount starts with the principal's length (at
  /// most 29), so no tank is anyone's wallet. Anyone may fund it; only the lock pays from it.
  private func gas_subaccount(lock_id : T.LockId) : Blob {
    let a = Array.init<Nat8>(32, 0);
    a[0] := 0xFE; a[1] := 0x47; a[2] := 0x41; a[3] := 0x53;
    var n = lock_id;
    var i = 31;
    while (i >= 24) { a[i] := Nat8.fromNat(n % 256); n := n / 256; i -= 1 };
    Blob.fromArray(Array.freeze(a));
  };
  // When each lock was created (lock id -> ns). Locks created before this was kept get
  // their time once from the ICRC-3 log's create blocks (postupgrade); locks older than
  // the log have none. Kept after a lock is archived.
  stable var lock_created_at = Map.new<Nat, Nat64>();
  stable var lock_created_at_backfilled : Bool = false;

  // LP locks as NFTs, ICRC-7 with ICRC-37 (spec/sneed_lock_v2.md, sections 2 and 3). One NFT
  // per position held here that has been locked at least once; its id is the lock id of the
  // position's first lock and stays through extensions and re-locks. Its owner is the
  // principal holding the position's claim; the label says which of that principal's
  // accounts holds it (absent = the default account). Burned when the position leaves.
  stable var nft_tokens = Map.new<Nat, N.Position>();               // token id -> position
  stable var nft_by_position = Map.new<Text, Nat>();                // position_key -> token id
  stable var nft_labels = Map.new<Nat, Blob>();                     // token id -> subaccount
  stable var nft_token_approvals = Map.new<Nat, [N.ApprovalInfo]>(); // of the token's current owner account
  stable var nft_collection_approvals = Map.new<Text, [N.ApprovalInfo]>(); // owner accountKey -> approvals
  stable var nft_recent = Map.new<Text, (Nat64, Nat)>();            // dedup: request -> (created_at_time, block)
  stable var nft_activated : Bool = false;                          // existing positions minted once
  stable var ledger_symbols = Map.new<Principal, Text>();           // for NFT names and cards
  // Token locks as NFTs (spec section 4): every live token lock is one, id = its lock id.
  stable var token_nfts_activated : Bool = false;                   // live token locks minted once
  stable var ledger_decimals = Map.new<Principal, Nat8>();          // for token-lock NFT names
  stable var ledger_fees = Map.new<Principal, Nat>();               // the ledger fee when last seen

  // ICRC-3 activity log: hash-chained, certified blocks of every action, with
  // archive canisters for old blocks. Library: src/icrc3; design and the block
  // catalogue of this canister: spec/sneed_lock_icrc3.md.
  stable var icrc3 : Icrc3Log.State = Icrc3Log.init();
  transient let icrc3_rt : Icrc3Log.Runtime = Icrc3Log.runtime();
  transient let sneed_sns_root = Principal.fromText("fp274-iaaaa-aaaaq-aacha-cai");
  

  transient let sneed_governance = Principal.fromText("fi3zi-fyaaa-aaaaq-aachq-cai");

  transient let icrc1_sneed_ledger_canister_id = Principal.fromText("hvgxa-wqaaa-aaaaq-aacia-cai");
  
  // ICP Ledger for lock creation fees
  transient let ICP_LEDGER_ID : Text = "ryjl3-tyaaa-aaaaa-aaaba-cai";
  transient let ICP_FEE : Nat64 = 10_000; // 0.0001 ICP
  // Calls to canisters a caller names (token ledgers, pools) and to the ICPSwap factory are
  // bounded-wait (audit 2026-11-02, M1): the system answers SYS_UNKNOWN after this many seconds
  // (300 = the maximum) instead of letting a canister that never answers keep a call open, which
  // would keep Sneed Lock from stopping, so from being upgraded. Every such call site treats an
  // unknown outcome safely (see the notes there). The ICP ledger calls of the lock fees and the
  // payment balance (the NNS ledger by its fixed id) and the Sneed Premium check stay unbounded.
  transient let UNTRUSTED_CALL_TIMEOUT_S : Nat32 = 300;

  // ephemeral state
  transient let state : State = object { 
    // initialize as empty here, see postupgrade for how to populate from stable memory
    public let principal_token_locks: PrincipalTokenLockMap = HashMap.HashMap<Principal, TokenLockMap>(100, Principal.equal, Principal.hash);
    public let principal_position_locks : HashMap.HashMap<Principal, T.PositionLockMap> = HashMap.HashMap<Principal, T.PositionLockMap>(100, Principal.equal, Principal.hash);
    public let principal_position_ownerships: T.PrincipalSwapPositionsMap = HashMap.HashMap<Principal, T.SwapPositionsMap>(100, Principal.equal, Principal.hash);
  };

  // Owner indexes of the state above (ephemeral like it, kept up to date by the few helpers that
  // change it: add_lock_for_principal, remove_token_lock, clear_expired_locks_for_principal,
  // add_position_ownership_for_principal, clear_position_claim; postupgrade rebuilds them through
  // the same helpers). They answer "who holds this lock / position" without a scan of every
  // owner (spec/paging_audit.md S15): lock id -> the (owner, ledger) record lists that hold it,
  // and position key -> the principals holding a claim on it.
  transient let token_lock_index = Map.new<Nat, [(Principal, Principal)]>();
  transient let claim_index = Map.new<Text, [Principal]>();

  /// Re-reads whether `owner`'s record list for `ledger` holds lock `lock_id` and files it in
  /// token_lock_index accordingly. Called after every change of that list.
  private func reindex_token_lock(owner : Principal, ledger : Principal, lock_id : Nat) {
    let present = switch (state.principal_token_locks.get(owner)) {
      case (?m) switch (m.get(ledger)) { case (?l) List.some<Lock>(l, func(x) { x.lock_id == lock_id }); case null false };
      case null false;
    };
    let cur = switch (Map.get(token_lock_index, nhash, lock_id)) { case (?a) a; case null [] };
    let others = Array.filter<(Principal, Principal)>(cur, func((o, l)) { not (o == owner and l == ledger) });
    let next = if (present) Array.append(others, [(owner, ledger)]) else others;
    if (next.size() == 0) Map.delete(token_lock_index, nhash, lock_id) else Map.set(token_lock_index, nhash, lock_id, next);
  };

  /// Re-reads whether `principal` holds a claim on the position and files it in claim_index.
  private func reindex_claim(principal : Principal, swap_canister_id : T.SwapCanisterId, position_id : T.PositionId) {
    let k = position_key(swap_canister_id, position_id);
    let cur = switch (Map.get(claim_index, thash, k)) { case (?a) a; case null [] };
    let others = Array.filter<Principal>(cur, func(o) { o != principal });
    let next = if (has_claim_record(principal, swap_canister_id, position_id)) Array.append(others, [principal]) else others;
    if (next.size() == 0) Map.delete(claim_index, thash, k) else Map.set(claim_index, thash, k, next);
  };

  /// token_lock_records through the index: the same records (possibly in another order), reading
  /// only the record lists that hold the lock.
  private func token_lock_records_indexed(lock_id : T.LockId) : [(Principal, TokenType, Lock)] {
    let out = Buffer.Buffer<(Principal, TokenType, Lock)>(1);
    switch (Map.get(token_lock_index, nhash, lock_id)) {
      case (?pairs) {
        for ((owner, ledger) in pairs.vals()) {
          switch (state.principal_token_locks.get(owner)) {
            case (?m) switch (m.get(ledger)) {
              case (?l) { for (lock in List.toIter(l)) { if (lock.lock_id == lock_id) out.add((owner, ledger, lock)) } };
              case null {};
            };
            case null {};
          };
        };
      };
      case null {};
    };
    Buffer.toArray(out);
  };

  // Archive HashMaps (ephemeral, rebuilt from stable storage on upgrade)
  transient let archived_token_locks = HashMap.HashMap<T.LockId, ArchivedTokenLock>(1000, Nat.equal, Hash.hash);
  transient let archived_position_locks = HashMap.HashMap<T.LockId, ArchivedPositionLock>(1000, Nat.equal, Hash.hash);

  // In-flight guard for a caller's token subaccount (transient — intentionally
  // reset on upgrade). A caller's locked tokens sit in their own subaccount and
  // are protected only by the balance-vs-sum_locked check in the transfer paths.
  // On ICP every await is a commit point and concurrent ingress messages
  // interleave, so without serialization two concurrent transfer_tokens (or
  // transfer_token_lock_ownership) calls can each pass that check across the
  // ledger awaits and collectively move out more than the unlocked balance,
  // dipping into locked funds. This set serializes those operations per caller.
  transient var token_op_locks = Map.new<Principal, ()>();

  private func is_token_op_locked(p : Principal) : Bool {
    Map.has(token_op_locks, phash, p);
  };
  private func lock_token_op(p : Principal) {
    Map.set(token_op_locks, phash, p, ());
  };
  private func unlock_token_op(p : Principal) {
    Map.delete(token_op_locks, phash, p);
  };

  // ---------------------------------------------------------------------------
  // ICPSwap pool account coordination
  //
  // This canister has one account per pool, shared by every user whose locked
  // position lives here. Two kinds of operation touch it: fee claims (the pool
  // credits the fees to the account, then delivers them to the owner's wallet
  // subaccount from its own withdraw queue a moment later) and liquidity
  // additions (deposit, add, return the unused remainder).
  //
  // Serialization is a transient per-pool mutex held for the duration of one
  // call and released in `finally`: no queue, no timers, no persisted state. A
  // caller that finds the pool busy is told to retry.
  //
  // Exact accounting for a liquidity addition needs the account to be quiet:
  // no claim delivery in transit. Claimed amounts at or below the ledger fee are
  // credited by the pool but never delivered, so the account accumulates dust.
  // `pool_quiescent_balances` tracks that expected resting level per pool; an
  // addition starts only when the live balance equals it (anything above it is
  // a delivery in transit) and measures its own leftover as the delta from it.
  // The level is transient and re-baselined from the live balance after an
  // upgrade; a balance below the level simply becomes the new level, since the
  // only way it can drop is a delivery completing.
  // ---------------------------------------------------------------------------
  transient var pool_op_locks = Map.new<Principal, ()>();
  private func is_pool_op_locked(p : Principal) : Bool { Map.has(pool_op_locks, phash, p) };
  private func lock_pool_op(p : Principal) { Map.set(pool_op_locks, phash, p, ()) };
  private func unlock_pool_op(p : Principal) { Map.delete(pool_op_locks, phash, p) };

  transient var pool_quiescent_balances = Map.new<Principal, (Nat, Nat)>();

  // Record dust that a claim credited but the pool will never deliver.
  private func note_pool_dust(pool_id : Principal, dust0 : Nat, dust1 : Nat) {
    switch (Map.get(pool_quiescent_balances, phash, pool_id)) {
      case (?(l0, l1)) { Map.set(pool_quiescent_balances, phash, pool_id, (l0 + dust0, l1 + dust1)) };
      case null {}; // not baselined yet; the first baseline will include it
    };
  };

  type IcpSwapPool = actor {
    getUserUnusedBalance : (principal : Principal) -> async { #ok : { balance0 : Nat; balance1 : Nat }; #err : T.SwapCanisterError };
    deposit : (args : { token : Text; amount : Nat; fee : Nat }) -> async { #ok : Nat; #err : T.SwapCanisterError };
    increaseLiquidity : (args : { positionId : Nat; amount0Desired : Text; amount1Desired : Text }) -> async { #ok : Nat; #err : T.SwapCanisterError };
    withdrawToSubaccount : (args : { token : Text; amount : Nat; fee : Nat; subaccount : Blob }) -> async { #ok : Nat; #err : T.SwapCanisterError };
  };
  type Icrc1Ledger = actor {
    icrc1_fee : () -> async Nat;
    icrc1_balance_of : (account : Account) -> async Nat;
    icrc1_transfer : (args : TransferArgs) -> async T.TransferResult;
  };

  // The whole-store list queries (get_all_*, get_active_*, get_expired_*, get_ledger_token_locks,
  // get_swap_position_locks, get_token_position_locks) were removed in v2: their replies grow
  // with every lock. get_lock_states_page answers all of them, paged.

  // sum everything for each token and return an array of tuples for the amount locked for each token for this principal.
  public query ({ caller }) func get_summed_locks(): async [(TokenType, Balance)] {
    get_summed_locks_from_principal(caller);
  };

  private func get_summed_locks_from_principal(principal : Principal): [(TokenType, Balance)] {
    //clear_expired_locks_for_principal(principal);

    let allLocks = switch (state.principal_token_locks.get(principal)) {
      case (?_tokenLocks) _tokenLocks;
      case _ HashMap.HashMap<TokenType, Locks>(10, Principal.equal, Principal.hash);
    };

    let tokenIter : Iter.Iter<TokenType> = allLocks.keys();
    var result = List.nil<(Principal, Balance)>();
    for (token in tokenIter) {
      let locks = switch (allLocks.get(token)) {
        case (?existingLocks) existingLocks;
        case _ List.nil<Lock>();
      };

      var sum : Balance = 0;
      let locksIter : Iter.Iter<Lock> = List.toIter<Lock>(locks);
      for (lock in locksIter) {
          sum += lock.amount;
      };

      result := List.push<(Principal, Balance)>((token, sum), result);
    };

    List.toArray<(Principal, Balance)>(result);

  };

  private func get_summed_locks_from_principal_and_token(principal : Principal, token_type : TokenType): Balance {
    let summed_locks_from_principal = get_summed_locks_from_principal(principal);

    for (i in Iter.range(0, summed_locks_from_principal.size() - 1)) {
      let (token, locked_count) = summed_locks_from_principal[i];
      if (token == token_type) {
        return locked_count;
      };
    };

    return 0;
  };

  // return all locks for a given principal
  // TODO: line 134/135: Can allLocks.get(tokenType) return null? I think that would result in running line 135 since there is a ? in "case (?existingLocks)"
  public query (msg) func get_token_locks(): async [(T.LockId, TokenType, Balance, Expiry)] {

    let principal: Principal = msg.caller;

    //clear_expired_locks_for_principal(principal);
      
    let allLocks = switch (state.principal_token_locks.get(principal)) {
      case (?_tokenLocks) _tokenLocks;
      case _ HashMap.HashMap<TokenType, Locks>(10, Principal.equal, Principal.hash);
    };

    let tokenIter : Iter.Iter<TokenType> = allLocks.keys();
    var result = List.nil<(T.LockId, Principal, Balance, Expiry)>();
    for (token in tokenIter) {
      let locks = switch (allLocks.get(token)) {
        case (?existingLocks) existingLocks;
        case _ List.nil<Lock>();
      };

      let locksIter : Iter.Iter<Lock> = List.toIter<Lock>(locks);
      for (lock in locksIter) {
        result := List.push<(T.LockId, Principal, Balance, Expiry)>((lock.lock_id, token, lock.amount, lock.expiry), result);
      };
    };
      
    List.toArray<(T.LockId, Principal, Balance, Expiry)>(result);
  };

  public query (msg) func get_position_ownerships(): async [(T.SwapCanisterId, T.PositionId)] {

    get_position_ownerships_impl(msg.caller);

  };

  // return all claims for a given principal
  private func get_position_ownerships_impl(principal : Principal): [(T.SwapCanisterId, T.PositionId)] {
      
    let allPositions = switch (state.principal_position_ownerships.get(principal)) {
      case (?_swapPositions) _swapPositions;
      case _ HashMap.HashMap<T.SwapCanisterId, T.Positions>(10, Principal.equal, Principal.hash);
    };

    let swapIter : Iter.Iter<T.SwapCanisterId> = allPositions.keys();
    var result = List.nil<(T.SwapCanisterId, T.PositionId)>();
    for (swap in swapIter) {
      let positions = switch (allPositions.get(swap)) {
        case (?existingPositions) existingPositions;
        case _ List.nil<T.PositionId>();
      };

      let positionsIter : Iter.Iter<T.PositionId> = List.toIter<T.PositionId>(positions);
      for (position_id in positionsIter) {
        result := List.push<(T.SwapCanisterId, T.PositionId)>((swap, position_id), result);
      };
    };
      
    List.toArray<(T.SwapCanisterId, T.PositionId)>(result);
  };

  /// True when `principal` holds a claim on the position and nobody else does. A claim records
  /// that its holder owned the position on the pool when claiming; a claim left behind after
  /// the position moved to someone else at the pool must never act for it (claim_position
  /// removes such claims, and this refuses any that predate that).
  private func has_claimed_position_impl(principal : Principal, swap_canister_id : T.SwapCanisterId, position_id : T.PositionId): Bool {
    // the claim index holds exactly the principals with a claim record on the position
    let c = position_claimants(swap_canister_id, position_id);
    c.size() == 1 and c[0] == principal;
  };

  /// Every principal holding a claim on the position.
  private func position_claimants(swap_canister_id : T.SwapCanisterId, position_id : T.PositionId) : [Principal] {
    switch (Map.get(claim_index, thash, position_key(swap_canister_id, position_id))) { case (?a) a; case null [] };
  };

  /// An unexpired lock on the position, whoever's record it is in.
  private func position_has_active_lock(swap_canister_id : T.SwapCanisterId, position_id : T.PositionId) : Bool {
    let now = NowAsNat64();
    for (owner in state.principal_position_locks.keys()) {
      switch (get_position_lock(owner, swap_canister_id, position_id)) {
        case (?l) { if (l.expiry > now) { return true } };
        case null {};
      };
    };
    false;
  };

  private func has_claim_record(principal : Principal, swap_canister_id : T.SwapCanisterId, position_id : T.PositionId): Bool {
      
    let allPositions = switch (state.principal_position_ownerships.get(principal)) {
      case (?_swapPositions) _swapPositions;
      case _ HashMap.HashMap<T.SwapCanisterId, T.Positions>(10, Principal.equal, Principal.hash);
    };

    let position_ids = switch (allPositions.get(swap_canister_id)) {
      case (?existingPositions) existingPositions;
      case _ List.nil<T.PositionId>();
    };

    List.some<T.PositionId>(position_ids, func test_position_id { test_position_id == position_id; } );

  };

  private func get_position_lock(principal : Principal, swap_canister_id : T.SwapCanisterId, position_id : T.PositionId): ?T.PositionLock {

    let allPositionLocks = switch (state.principal_position_locks.get(principal)) {
      case (?_positionLocks) _positionLocks;
      case _ HashMap.HashMap<T.SwapCanisterId, T.PositionLocks>(10, Principal.equal, Principal.hash);
    };

    let positionLocks = switch (allPositionLocks.get(swap_canister_id)) {
      case (?existingPositionLocks) existingPositionLocks;
      case _ List.nil<T.PositionLock>();
    };

    let positionLocksIter : Iter.Iter<T.PositionLock> = List.toIter<T.PositionLock>(positionLocks);
    for (positionLock in positionLocksIter) {
      if (positionLock.position_id == position_id) {
        return ?positionLock;
      };
    };

    null;
  };

  // Public query to get token lock by lock_id (checks archive first, then active locks)
  public query func get_token_lock_by_id(lock_id : T.LockId) : async ?T.FullyQualifiedLock {
    // First check the archive (O(1) HashMap lookup)
    switch (archived_token_locks.get(lock_id)) {
      case (?archived) {
        // Found in archive - return the fully qualified lock
        return ?(archived.owner, archived.token_type, archived.lock);
      };
      case null {
        // Not in archive, search active locks (O(n))
        for ((principal, token_locks_map) in state.principal_token_locks.entries()) {
          for ((token_type, locks_list) in token_locks_map.entries()) {
            let locks_iter = List.toIter(locks_list);
            for (lock in locks_iter) {
              if (lock.lock_id == lock_id) {
                return ?(principal, token_type, lock);
              };
            };
          };
        };
        // Not found anywhere
        return null;
      };
    };
  };

  // Public query to get position lock by lock_id (checks archive first, then active locks)
  public query func get_position_lock_by_id(lock_id : T.LockId) : async ?T.FullyQualifiedPositionLock {
    // First check the archive (O(1) HashMap lookup)
    switch (archived_position_locks.get(lock_id)) {
      case (?archived) {
        // Found in archive - return the fully qualified position lock
        return ?(archived.owner, archived.swap_canister_id, archived.lock);
      };
      case null {
        // Not in archive, search active locks (O(n))
        for ((principal, position_locks_map) in state.principal_position_locks.entries()) {
          for ((swap_canister_id, position_locks_list) in position_locks_map.entries()) {
            let locks_iter = List.toIter(position_locks_list);
            for (position_lock in locks_iter) {
              if (position_lock.lock_id == lock_id) {
                return ?(principal, swap_canister_id, position_lock);
              };
            };
          };
        };
        // Not found anywhere
        return null;
      };
    };
  };

  // Private helper to determine lock type by lock_id
  private func get_lock_type_impl(lock_id : T.LockId) : ?T.LockType {
    // Check token lock archive first (O(1))
    switch (archived_token_locks.get(lock_id)) {
      case (?_) { return ?#TokenLock; };
      case null {};
    };

    // Check position lock archive (O(1))
    switch (archived_position_locks.get(lock_id)) {
      case (?_) { return ?#PositionLock; };
      case null {};
    };

    // Search active token locks (O(n))
    for ((principal, token_locks_map) in state.principal_token_locks.entries()) {
      for ((token_type, locks_list) in token_locks_map.entries()) {
        let locks_iter = List.toIter(locks_list);
        for (lock in locks_iter) {
          if (lock.lock_id == lock_id) {
            return ?#TokenLock;
          };
        };
      };
    };

    // Search active position locks (O(n))
    for ((principal, position_locks_map) in state.principal_position_locks.entries()) {
      for ((swap_canister_id, position_locks_list) in position_locks_map.entries()) {
        let locks_iter = List.toIter(position_locks_list);
        for (position_lock in locks_iter) {
          if (position_lock.lock_id == lock_id) {
            return ?#PositionLock;
          };
        };
      };
    };

    // Not found anywhere
    null;
  };

  // Public query to get lock type by lock_id
  public query func get_lock_type(lock_id : T.LockId) : async ?T.LockType {
    get_lock_type_impl(lock_id);
  };

  // Public query to get any lock by lock_id (returns either token lock or position lock)
  public query func get_lock_by_id(lock_id : T.LockId) : async ?T.LockInfo {
    // Check token lock archive first (O(1))
    switch (archived_token_locks.get(lock_id)) {
      case (?archived) {
        return ?#TokenLock(archived.owner, archived.token_type, archived.lock);
      };
      case null {};
    };

    // Check position lock archive (O(1))
    switch (archived_position_locks.get(lock_id)) {
      case (?archived) {
        return ?#PositionLock(archived.owner, archived.swap_canister_id, archived.lock);
      };
      case null {};
    };

    // Search active token locks (O(n))
    for ((principal, token_locks_map) in state.principal_token_locks.entries()) {
      for ((token_type, locks_list) in token_locks_map.entries()) {
        let locks_iter = List.toIter(locks_list);
        for (lock in locks_iter) {
          if (lock.lock_id == lock_id) {
            return ?#TokenLock(principal, token_type, lock);
          };
        };
      };
    };

    // Search active position locks (O(n))
    for ((principal, position_locks_map) in state.principal_position_locks.entries()) {
      for ((swap_canister_id, position_locks_list) in position_locks_map.entries()) {
        let locks_iter = List.toIter(position_locks_list);
        for (position_lock in locks_iter) {
          if (position_lock.lock_id == lock_id) {
            return ?#PositionLock(principal, swap_canister_id, position_lock);
          };
        };
      };
    };

    // Not found anywhere
    null;
  };

  public shared ({ caller }) func clear_expired_position_locks() : async () {
    let correlation_id = get_next_correlation_id();
    log_info(caller, correlation_id, "Clearing expired position locks for " # debug_show(caller));
    clear_expired_position_locks_for_principal(caller, correlation_id);
  };

  private func clear_expired_position_locks_for_principal(principal : Principal, correlation_id: Nat) : () {
    let allPositionLocks = switch (state.principal_position_locks.get(principal)) {
      case (?_positionLocks) _positionLocks;
      case _ HashMap.HashMap<T.SwapCanisterId, T.PositionLocks>(10, Principal.equal, Principal.hash);
    };

    var cnt_archived : Nat = 0;
    let swapIter : Iter.Iter<T.SwapCanisterId> = allPositionLocks.keys();
    for (swap in swapIter) {
      let positionLocks = switch (allPositionLocks.get(swap)) {
        case (?existingPositionLocks) existingPositionLocks;
        case _ List.nil<T.PositionLock>();
      };

      let now = NowAsNat64();
      var expired_locks = List.nil<T.PositionLock>();
      var valid_locks = List.nil<T.PositionLock>();
      
      // Separate expired and valid locks
      let locks_iter = List.toIter(positionLocks);
      for (lock in locks_iter) {
        if (lock.expiry <= now) {
          expired_locks := List.push(lock, expired_locks);
        } else {
          valid_locks := List.push(lock, valid_locks);
        };
      };

      // Archive expired locks
      let expired_iter = List.toIter(expired_locks);
      for (lock in expired_iter) {
        let archived_lock : ArchivedPositionLock = {
          lock = lock;
          owner = principal;
          swap_canister_id = swap;
          archived_at = now;
        };
        archived_position_locks.put(lock.lock_id, archived_lock);
        cnt_archived += 1;
      };

      allPositionLocks.put(swap, valid_locks);
    };

    state.principal_position_locks.put(principal, allPositionLocks);
    log_info(principal, correlation_id, "Archived " # debug_show(cnt_archived) # " expired position locks for " # debug_show(principal));
  };

  public query ({ caller }) func has_expired_position_locks() : async Bool {
    let allPositionLocks = switch (state.principal_position_locks.get(caller)) {
      case (?_positionLocks) _positionLocks;
      case _ HashMap.HashMap<T.SwapCanisterId, T.PositionLocks>(10, Principal.equal, Principal.hash);
    };

    let swapIter : Iter.Iter<T.SwapCanisterId> = allPositionLocks.keys();
    for (swap in swapIter) {
      let positionLocks = switch (allPositionLocks.get(swap)) {
        case (?existingPositionLocks) existingPositionLocks;
        case _ List.nil<T.PositionLock>();
      };

      let now = NowAsNat64();
      if (List.some<T.PositionLock>(positionLocks, func test_position_lock { test_position_lock.expiry < now; } )) {
        return true;
      };
    };

    false;
  };

  private func update_position_lock_expiry(principal : Principal, correlation_id : Nat, swap_canister_id : T.SwapCanisterId, position_lock : T.PositionLock, new_expiry: Expiry): () {

    let allPositionLocks = switch (state.principal_position_locks.get(principal)) {
      case (?_positionLocks) _positionLocks;
      case _ HashMap.HashMap<T.SwapCanisterId, T.PositionLocks>(10, Principal.equal, Principal.hash);
    };

    let positionLocks = switch (allPositionLocks.get(swap_canister_id)) {
      case (?existingPositionLocks) existingPositionLocks;
      case _ List.nil<T.PositionLock>();
    };

    let filteredPositionLocks = List.filter<T.PositionLock>(positionLocks, func (p) { position_lock.lock_id != p.lock_id; });

    let updatedPositionLock : T.PositionLock = { 
      dex = position_lock.dex;
      lock_id = position_lock.lock_id;
      position_id = position_lock.position_id;
      expiry = new_expiry;
      token0 = position_lock.token0;
      token1 = position_lock.token1;
    };
    let newPositionLocks = List.push<T.PositionLock>(updatedPositionLock, filteredPositionLocks);

    allPositionLocks.put(swap_canister_id, newPositionLocks);
    log_info(principal, correlation_id, "Updated position lock with new expiry: " # debug_show(updatedPositionLock));
  };

  ////////////////
  // emergency unlocks (SNS proposal only, GNSF)
  ////////////////

  /// The still-locked position locks on one pool (or on every pool), as (owner, pool, lock).
  /// Locks with an operation in flight are left out and answered separately.
  private func emergency_targets(only_pool : ?Principal) : ([(Principal, T.SwapCanisterId, T.PositionLock)], [T.LockId]) {
    let now = NowAsNat64();
    let targets = Buffer.Buffer<(Principal, T.SwapCanisterId, T.PositionLock)>(16);
    let skipped = Buffer.Buffer<T.LockId>(0);
    for ((owner, by_pool) in state.principal_position_locks.entries()) {
      for ((swap, locks) in by_pool.entries()) {
        let wanted = switch (only_pool) { case (?p) Principal.equal(p, swap); case null true };
        if (wanted) {
          for (lock in List.toIter(locks)) {
            if (lock.expiry > now or Map.has(dissolve_infos, nhash, lock.lock_id)) {
              if (Map.has(lock_ids_in_flight, nhash, lock.lock_id)) { skipped.add(lock.lock_id) }
              else { targets.add((owner, swap, lock)) };
            };
          };
        };
      };
    };
    (Buffer.toArray(targets), Buffer.toArray(skipped));
  };

  /// Ends the locks found by emergency_targets now: expiry = now, no dissolve delay. Synchronous
  /// and without calls, so it works while the pool does not answer. Owners withdraw as usual.
  private func emergency_unlock<system>(caller : Principal, only_pool : ?Principal, reason : Text) : T.EmergencyUnlockResult {
    if (not Principal.equal(caller, sneed_governance)) {
      Debug.trap("Only the SNEED governance canister can call this (by SNS proposal).");
    };
    let correlation_id = get_next_correlation_id();
    let now = NowAsNat64();
    let (targets, skipped) = emergency_targets(only_pool);
    let unlocked = Buffer.Buffer<T.LockId>(targets.size());
    for ((owner, swap, lock) in targets.vals()) {
      Map.delete(dissolve_infos, nhash, lock.lock_id);
      update_position_lock_expiry(owner, correlation_id, swap, lock, now);
      icrc3_add<system>("sneedlock_emergency_unlock", [
        ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("owner", Icrc3Log.principal(owner)),
        ("lock_id", #Nat(lock.lock_id)), ("kind", #Text("position")), ("pool", Icrc3Log.principal(swap)),
        ("position_id", #Nat(lock.position_id)), ("old_expiry", Icrc3Log.nat64(lock.expiry)),
        ("expiry", Icrc3Log.nat64(now)), ("reason", #Text(reason)),
      ]);
      unlocked.add(lock.lock_id);
    };
    log_info(caller, correlation_id, "Emergency unlock (" # (switch (only_pool) { case (?p) "pool " # Principal.toText(p); case null "all pools" })
      # "): unlocked " # debug_show(Buffer.toArray(unlocked)) # ", skipped in flight " # debug_show(skipped) # ". Reason: " # reason);
    { unlocked = Buffer.toArray(unlocked); skipped_in_flight = skipped };
  };

  private func emergency_validate(only_pool : ?Principal, reason : Text) : { #Ok : Text; #Err : Text } {
    if (reason.size() == 0) { return #Err("Give a reason: it is written to the ICRC-3 log with every unlocked lock.") };
    if (reason.size() > 1_000) { return #Err("The reason is longer than 1000 bytes.") };
    let (targets, skipped) = emergency_targets(only_pool);
    #Ok("Emergency unlock of " # (switch (only_pool) { case (?p) "the position locks on pool " # Principal.toText(p); case null "the position locks on all pools" })
      # ": " # Nat.toText(targets.size()) # " lock(s) still locked now (" # debug_show(Array.map<(Principal, T.SwapCanisterId, T.PositionLock), T.LockId>(targets, func(t) { t.2.lock_id }))
      # "), " # Nat.toText(skipped.size()) # " busy. Reason: " # reason);
  };

  /// GNSF: unlock every locked LP position of one pool now. Does not call the pool.
  public shared ({ caller }) func emergency_unlock_pool(pool : Principal, reason : Text) : async T.EmergencyUnlockResult {
    emergency_unlock<system>(caller, ?pool, reason);
  };

  /// GNSF: unlock every locked LP position on every pool now. Does not call any pool.
  public shared ({ caller }) func emergency_unlock_all_pools(reason : Text) : async T.EmergencyUnlockResult {
    emergency_unlock<system>(caller, null, reason);
  };

  public query func validate_emergency_unlock_pool(pool : Principal, reason : Text) : async { #Ok : Text; #Err : Text } {
    emergency_validate(?pool, reason);
  };

  public query func validate_emergency_unlock_all_pools(reason : Text) : async { #Ok : Text; #Err : Text } {
    emergency_validate(null, reason);
  };

  public shared ({ caller }) func claim_position(swap_canister_id : Principal, position_id : T.PositionId) : async Bool /*ClaimPositionResult*/ {
    // Anyone can call as the anonymous principal, so a claim (and a lock) held by it would be anyone's.
    if (Principal.isAnonymous(caller)) { return false };

    let correlation_id = get_next_correlation_id();

    log_info(caller, correlation_id, "Claiming position " # debug_show(position_id) # " on swap canister " # debug_show(swap_canister_id) # " for " # debug_show(caller));

    // idempotent
    if (has_claimed_position_impl(caller, swap_canister_id, position_id)) {
      log_info(caller, correlation_id, "Already claimed position " # debug_show(position_id) # " on swap canister " # debug_show(swap_canister_id) # " for " # debug_show(caller));
      return true;
    };

    if (await verify_position_ownership(caller, swap_canister_id, position_id)) {
      // The pool says the caller owns the position now, so it is not in this canister and
      // any other claim on it is left over from an earlier owner: remove those, or they
      // could take the position once the caller deposits and locks it.
      let stale = Array.filter<Principal>(position_claimants(swap_canister_id, position_id), func(p) { p != caller });
      for (p in stale.vals()) { clear_position_claim(p, swap_canister_id, position_id) };
      if (stale.size() > 0) {
        log_info(caller, correlation_id, "Removed stale claims on position " # debug_show(position_id) # " on swap canister " # debug_show(swap_canister_id) # " of " # debug_show(stale));
      };
      add_position_ownership_for_principal(caller, swap_canister_id, position_id);
      icrc3_add<system>("sneedlock_position_claim", Array.append<(Text, T3.Value)>([
        ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("owner", Icrc3Log.principal(caller)),
        ("pool", Icrc3Log.principal(swap_canister_id)), ("position_id", #Nat(position_id)),
      ], if (stale.size() > 0) { [("removed_claims", #Array(Array.map<Principal, T3.Value>(stale, Icrc3Log.principal)))] } else { [] }));
      log_info(caller, correlation_id, "Claimed position " # debug_show(position_id) # " on swap canister " # debug_show(swap_canister_id) # " for " # debug_show(caller));
      return true;
    };

    log_error(caller, correlation_id, "Failed to verify when claiming position " # debug_show(position_id) # " on swap canister " # debug_show(swap_canister_id) # " for " # debug_show(caller));
    false;
  };

  public shared ({ caller }) func transfer_tokens(to_principal : Principal, to_subaccount : ?T.Subaccount, icrc1_ledger_canister_id : Principal, amount : T.Balance) : async T.TransferResult /*ClaimPositionResult*/ {

    let correlation_id = get_next_correlation_id();
    log_info(caller, correlation_id, "Transferring " # Nat.toText(amount) # " tokens to " # debug_show(to_principal) # " with subaccount " # debug_show(to_subaccount) # " on ledger canister " # debug_show(icrc1_ledger_canister_id) # " for " # debug_show(caller));
    
    let icrc1_ledger_canister = actor (Principal.toText(icrc1_ledger_canister_id)) : actor {
          icrc1_transfer(args : TransferArgs) : async T.TransferResult;
          icrc1_balance_of(account : Account) : async Nat;
          icrc1_fee() : async T.Balance;
    };

    let from_subaccount = PrincipalToSubaccount(caller);

    // Serialize with any other token operation on this caller's subaccount.
    // Without this, two concurrent calls both read balance/sum_locked before
    // either transfer settles, both pass the check, and together they move out
    // more than the unlocked balance — draining locked funds.
    if (is_token_op_locked(caller)) {
      let error = #Err(#GenericError{
        message = "A token operation is already in progress for caller: " # debug_show(caller);
        error_code = 2;
      });
      log_error(caller, correlation_id, debug_show(error));
      return error;
    };
    lock_token_op(caller);

    try {
    let token_fee = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) icrc1_ledger_canister.icrc1_fee();
    let caller_subaccount_on_this : T.Account =  { owner = this_canister_id(); subaccount = ?Blob.fromArray(from_subaccount); };
    let token_balance = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) icrc1_ledger_canister.icrc1_balance_of(caller_subaccount_on_this);

    // The locked sum is read AFTER the balance, never before: a token lock moved to the caller
    // meanwhile (its owner's transfer_token_lock_ownership, which this caller's guard does not
    // exclude) is recorded here before its tokens are sent, so a balance that already holds
    // those tokens is always checked against a sum that includes their lock. Read before the
    // awaits, the new tokens counted as free and the recipient could withdraw a lock at once.
    clear_expired_locks_for_principal<system>(caller, correlation_id);
    let sum_locked = get_summed_locks_from_principal_and_token(caller, icrc1_ledger_canister_id);
    let full_amount = amount + token_fee;
    if (token_balance < full_amount + sum_locked) {
        let error = #Err(#GenericError{
          message = "Insufficient balance to transfer for caller: " # debug_show(caller) # " on account " # debug_show(caller_subaccount_on_this) # ". Has: " # Nat.toText(token_balance) # ", Required: " # Nat.toText(full_amount);
          error_code = 1;
        });
        log_error(caller, correlation_id, debug_show(error));
        return error;
    };
    let to : T.Account = {
      owner = to_principal;
      subaccount = to_subaccount;
    };
    let transfer_args : TransferArgs = {
        from_subaccount = ?Blob.fromArray(from_subaccount);
        to = to;
        amount = amount;
        fee = null;
        memo = null;
        created_at_time = null;
    };

    // Bounded wait (M1). An unknown outcome is safe here: nothing is recorded for the transfer,
    // and the next token operation of the caller reads the balance again. That read is a later call
    // to the same ledger, which the IC delivers after this one (calls from one canister to another
    // arrive in order), so it sees this transfer if it was executed: the locked tokens stay covered.
    let result = try {
      await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) icrc1_ledger_canister.icrc1_transfer(transfer_args);
    } catch (e) {
      let error = #Err(#GenericError{
        message = "The ledger call failed (" # Error.message(e) # "); the transfer may or may not have happened: check the wallet balance before retrying";
        error_code = 3;
      });
      log_error(caller, correlation_id, "Transfer outcome unknown. Args: " # debug_show(transfer_args) # ". " # debug_show(error));
      return error;
    };

    switch (result) {
      case (#Ok(tx_index)) {
        log_info(caller, correlation_id, "Transfer complete. Args: " # debug_show(transfer_args) # ". Result: " # debug_show(result));
        icrc3_add<system>("sneedlock_token_withdraw", [
          ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("ledger", Icrc3Log.principal(icrc1_ledger_canister_id)),
          ("amount", #Nat(amount)), ("to", Icrc3Log.account(to_principal, to_subaccount)), ("ledger_tx", #Nat(tx_index)),
        ]);
      };
      case (#Err(_)) {
        log_error(caller, correlation_id, "Transfer Failed. Args: " # debug_show(transfer_args) # ". Result: " # debug_show(result));
      };
    };

    return result;
    } finally {
      unlock_token_op(caller);
    };
  };

  public shared ({ caller }) func transfer_position(to : Principal, swap_canister_id : Principal, position_id : T.PositionId) : async T.TransferPositionResult /*ClaimPositionResult*/ {

    let correlation_id = get_next_correlation_id();
    log_info(caller, correlation_id, "Transferring position " # Nat.toText(position_id) # " on swap canister " # debug_show(swap_canister_id) # " to " # debug_show(to));

    // A position under an active lock must stay in this canister until the
    // lock expires. Without this check the owner could withdraw a "locked"
    // position at any time with a direct call, which would make the lock
    // meaningless. Expired locks are archived first so they do not block.
    clear_expired_position_locks_for_principal(caller, correlation_id);
    switch (get_position_lock(caller, swap_canister_id, position_id)) {
      case (?lock) {
        if (lock.expiry > NowAsNat64()) {
          let error = #err(#InternalError("Position " # Nat.toText(position_id) # " on swap canister " # debug_show(swap_canister_id) # " is locked until " # Nat64.toText(lock.expiry) # " (ns since epoch) and cannot be withdrawn before the lock expires"));
          log_error(caller, correlation_id, debug_show(error));
          return error;
        };
      };
      case null {};
    };
    // Whoever's record the lock is in: a lock binds the position, not only its owner's claim.
    if (position_has_active_lock(swap_canister_id, position_id)) {
      let error = #err(#InternalError("Position " # Nat.toText(position_id) # " on swap canister " # debug_show(swap_canister_id) # " is locked and cannot be withdrawn before the lock expires"));
      log_error(caller, correlation_id, debug_show(error));
      return error;
    };

    // Only the position's claimant may withdraw it (checked again after the await below).
    if (not has_claimed_position_impl(caller, swap_canister_id, position_id)) {
      let error = #err(#InternalError("Failed to validate claim when transferring position " # Nat.toText(position_id) # " on swap canister " # debug_show(swap_canister_id) # " to " # debug_show(to)));
      log_error(caller, correlation_id, debug_show(error));
      return error;
    };

    // The position is marked in flight in the same message as the lock checks above, before
    // the first await: create_position_lock re-checks this mark after its own awaits, so no
    // lock can be created while the withdrawal runs. (Marked only after the ownership await, a
    // lock created in that window stayed "active" on a position that then left.)
    let pkey = position_key(swap_canister_id, position_id);
    if (Map.has(positions_in_flight, thash, pkey)) {
      return #err(#InternalError("A withdrawal of this position is already in progress"));
    };
    Map.set(positions_in_flight, thash, pkey, ());
    try {

    // Ensure the position is currently controlled by this canister
    if (await verify_position_ownership(this_canister_id(), swap_canister_id, position_id)) {

      // Ensure the caller has claimed ownership of the position
      if (has_claimed_position_impl(caller, swap_canister_id, position_id)) {

        let swap_canister = actor (Principal.toText(swap_canister_id)) : actor {
            transferPosition(from : Principal, to : Principal, positionId : Nat) : async T.TransferPositionResult;
        };

        // Bounded wait (M1). When the outcome is unknown the pool is asked again where the position
        // is (a later call to the same pool, delivered after this one): gone from this canister means
        // the transfer happened; still here means it did not; no answer keeps the claim (the safe side:
        // a claim on a position that left cannot lock or move anything it does not hold).
        let result : T.TransferPositionResult = try {
          await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) swap_canister.transferPosition(this_canister_id(), to, position_id);
        } catch (e) {
          log_error(caller, correlation_id, "transferPosition of " # pkey # " failed with an unknown outcome: " # Error.message(e) # "; asking the pool where the position is");
          switch (await* position_held_by(this_canister_id(), swap_canister_id, position_id)) {
            case (?false) { #ok(true) };
            case (?true) { #err(#InternalError("The pool did not answer the transfer (" # Error.message(e) # "); the position is still held by Sneed Lock")) };
            case null { #err(#InternalError("The pool did not answer the transfer (" # Error.message(e) # ") nor where the position is now; your claim stays: try again later")) };
          };
        };
        Map.delete(positions_in_flight, thash, pkey);

        // if result is #ok, we can clear the position claim. this code uses the switch keyword.
        switch (result) {
          case (#ok(_)) {
            clear_position_claim(caller, swap_canister_id, position_id);
            // The position has left: its NFT is burned.
            switch (Map.get(nft_by_position, thash, pkey)) {
              case (?t) { nft_burn<system>(t, { owner = caller; subaccount = Map.get(nft_labels, nhash, t) }) };
              case null {};
            };
            icrc3_add<system>("sneedlock_position_withdraw", [
              ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("owner", Icrc3Log.principal(caller)), ("to", Icrc3Log.principal(to)),
              ("pool", Icrc3Log.principal(swap_canister_id)), ("position_id", #Nat(position_id)),
            ]);
            log_info(caller, correlation_id, "Transfer position complete. Transferred (and cleared claim on) position " # Nat.toText(position_id) # " on swap canister " # debug_show(swap_canister_id) # " to " # debug_show(to) # " with result " # debug_show(result));
          };
          case (#err(_)) { 
            log_error(caller, correlation_id, "Transfer position failed. Failed transferring position " # Nat.toText(position_id) # " on swap canister " # debug_show(swap_canister_id) # " to " # debug_show(to) # " with error " # debug_show(result));
          };
        };

        return result;
      } else {
        let error = #err(#InternalError("Failed to validate claim when transferring position " # Nat.toText(position_id) # " on swap canister " # debug_show(swap_canister_id) # " to " # debug_show(to)));
        log_error(caller, correlation_id, debug_show(error));
        return error;
      };
    };

    let error = #err(#InternalError("Failed to verify ownership when transferring position " # Nat.toText(position_id) # " on swap canister " # debug_show(swap_canister_id) # " to " # debug_show(to)));
    log_error(caller, correlation_id, debug_show(error));
    return error;
    } finally {
      Map.delete(positions_in_flight, thash, pkey);
    };
  };

  private func clear_position_claim(principal : Principal, swap_canister_id : T.SwapCanisterId, position_id : T.PositionId) : () {
    let allPositions = switch (state.principal_position_ownerships.get(principal)) {
      case (?_swapPositions) _swapPositions;
      case _ HashMap.HashMap<T.SwapCanisterId, T.Positions>(10, Principal.equal, Principal.hash);
    };

    let position_ids = switch (allPositions.get(swap_canister_id)) {
      case (?existingPositions) existingPositions;
      case _ List.nil<T.PositionId>();
    };

    let new_position_ids = List.filter<T.PositionId>(position_ids, func test_position_id { test_position_id != position_id; } );
    allPositions.put(swap_canister_id, new_position_ids);
    state.principal_position_ownerships.put(principal, allPositions);
    reindex_claim(principal, swap_canister_id, position_id);
  };

  private func remove_position_lock_from_principal(principal : Principal, swap_canister_id : T.SwapCanisterId, position_id : T.PositionId) : ?T.PositionLock {
    let allPositionLocks = switch (state.principal_position_locks.get(principal)) {
      case (?_positionLocks) _positionLocks;
      case _ HashMap.HashMap<T.SwapCanisterId, T.PositionLocks>(10, Principal.equal, Principal.hash);
    };

    let positionLocks = switch (allPositionLocks.get(swap_canister_id)) {
      case (?existingPositionLocks) existingPositionLocks;
      case _ List.nil<T.PositionLock>();
    };

    // Find the lock for this position
    var foundLock : ?T.PositionLock = null;
    let positionLocksIter : Iter.Iter<T.PositionLock> = List.toIter<T.PositionLock>(positionLocks);
    for (positionLock in positionLocksIter) {
      if (positionLock.position_id == position_id) {
        foundLock := ?positionLock;
      };
    };

    // Remove the lock from the list
    switch (foundLock) {
      case (?lock) {
        let filteredPositionLocks = List.filter<T.PositionLock>(positionLocks, func (p) { p.position_id != position_id; });
        allPositionLocks.put(swap_canister_id, filteredPositionLocks);
        state.principal_position_locks.put(principal, allPositionLocks);
      };
      case null {};
    };

    foundLock;
  };

  /// Moves a position's claim and its lock record from one principal to another, and logs it.
  /// The caller has checked that `from` is the position's only claimant. No awaits.
  private func move_position<system>(caller : Principal, correlation_id : Nat, from : Principal, to_principal : Principal, swap_canister_id : T.SwapCanisterId, position_id : T.PositionId) : ?T.PositionLock {
    // Transfer the position ownership
    clear_position_claim(from, swap_canister_id, position_id);
    add_position_ownership_for_principal(to_principal, swap_canister_id, position_id);
    log_info(caller, correlation_id, "Transferred position ownership from " # debug_show(from) # " to " # debug_show(to_principal) # " for position " # debug_show(position_id));

    // If there's a lock on this position, transfer it to the new owner
    let removed_lock = remove_position_lock_from_principal(from, swap_canister_id, position_id);
    switch (removed_lock) {
      case (?lock) {
        add_position_lock_for_principal(to_principal, swap_canister_id, lock);
        log_info(caller, correlation_id, "Transferred position lock from " # debug_show(from) # " to " # debug_show(to_principal) # " for position " # debug_show(position_id) # ": " # debug_show(lock));
      };
      case null {
        log_info(caller, correlation_id, "No position lock to transfer for position " # debug_show(position_id));
      };
    };

    let position_transfer_tx : [(Text, T3.Value)] = [
      ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("from", Icrc3Log.principal(from)), ("to", Icrc3Log.principal(to_principal)),
      ("pool", Icrc3Log.principal(swap_canister_id)), ("position_id", #Nat(position_id)),
    ];
    icrc3_add<system>("sneedlock_position_transfer", switch (removed_lock) {
      case (?lock) { Array.append(position_transfer_tx, [("lock_id", #Nat(lock.lock_id)), ("expiry", Icrc3Log.nat64(lock.expiry))]) };
      case null { position_transfer_tx };
    });
    removed_lock;
  };

  public shared ({ caller }) func transfer_position_ownership(to_principal : Principal, swap_canister_id : T.SwapCanisterId, position_id : T.PositionId) : async TransferPositionOwnershipResult {
    let correlation_id = get_next_correlation_id();
    log_info(caller, correlation_id, "Transferring position ownership from " # debug_show(caller) # " to " # debug_show(to_principal) # " for position " # debug_show(position_id) # " on swap canister " # debug_show(swap_canister_id));

    if (Map.has(positions_in_flight, thash, position_key(swap_canister_id, position_id))) {
      return #Err({ message = "A withdrawal of this position is in progress" });
    };
    if (Principal.isAnonymous(to_principal)) { return #Err({ message = "The anonymous principal is everyone's: it cannot own a lock or a position here" }) };

    // Verify that the caller is the current owner
    if (not has_claimed_position_impl(caller, swap_canister_id, position_id)) {
      let error = #Err({
        message = "Caller is not the owner of position " # debug_show(position_id) # " on swap canister " # debug_show(swap_canister_id);
      });
      log_error(caller, correlation_id, debug_show(error));
      return error;
    };

    let tid = Map.get(nft_by_position, thash, position_key(swap_canister_id, position_id));
    let from_label = switch (tid) { case (?t) Map.get(nft_labels, nhash, t); case null null };
    ignore move_position<system>(caller, correlation_id, caller, to_principal, swap_canister_id, position_id);
    // The NFT goes along, to the recipient's default account (this call names no subaccount).
    switch (tid) {
      case (?t) { ignore nft_after_move<system>(t, { owner = caller; subaccount = from_label }, { owner = to_principal; subaccount = null }, null, null, null) };
      case null {};
    };
    log_info(caller, correlation_id, "Successfully transferred position ownership from " # debug_show(caller) # " to " # debug_show(to_principal) # " for position " # debug_show(position_id));
    #Ok;
  };

  private func find_token_lock(principal : Principal, token_type : T.TokenType, lock_id : T.LockId) : ?Lock {
    let allLocks = switch (state.principal_token_locks.get(principal)) {
      case (?_tokenLocks) _tokenLocks;
      case _ HashMap.HashMap<TokenType, Locks>(10, Principal.equal, Principal.hash);
    };

    let locks = switch (allLocks.get(token_type)) {
      case (?existingLocks) existingLocks;
      case _ List.nil<Lock>();
    };

    // Find the lock with the specified lock_id
    var foundLock : ?Lock = null;
    let locksIter : Iter.Iter<Lock> = List.toIter<Lock>(locks);
    for (lock in locksIter) {
      if (lock.lock_id == lock_id) {
        foundLock := ?lock;
      };
    };

    foundLock;
  };

  private func remove_token_lock(principal : Principal, token_type : T.TokenType, lock_id : T.LockId) : () {
    let allLocks = switch (state.principal_token_locks.get(principal)) {
      case (?_tokenLocks) _tokenLocks;
      case _ HashMap.HashMap<TokenType, Locks>(10, Principal.equal, Principal.hash);
    };

    let locks = switch (allLocks.get(token_type)) {
      case (?existingLocks) existingLocks;
      case _ List.nil<Lock>();
    };

    let filteredLocks = List.filter<Lock>(locks, func (l) { l.lock_id != lock_id; });
    allLocks.put(token_type, filteredLocks);
    state.principal_token_locks.put(principal, allLocks);
    reindex_token_lock(principal, token_type, lock_id);
  };

  public shared ({ caller }) func transfer_token_lock_ownership(
    to_principal : Principal,
    token_type : T.TokenType,
    lock_id : T.LockId
  ) : async TransferTokenLockOwnershipResult {
    let correlation_id = get_next_correlation_id();
    log_info(caller, correlation_id, "Transferring token lock " # debug_show(lock_id) # " from " # debug_show(caller) # " to " # debug_show(to_principal) # " for token " # debug_show(token_type));
    let from_label = nft_label(lock_id);
    switch (await* token_lock_move(caller, caller, to_principal, token_type, lock_id, correlation_id, true, (from_label, null))) {
      case (#err(e)) { #Err({ message = e.message; transfer_error = e.transfer_error }) };
      case (#ok(_)) {
        // The NFT goes along, to the recipient's default account (this call names no subaccount).
        if (token_nfts_activated and not (caller == to_principal and from_label == null)) {
          ignore nft_after_move<system>(lock_id, { owner = caller; subaccount = from_label }, { owner = to_principal; subaccount = null }, null, null, null);
        };
        #Ok;
      };
    };
  };

  type MoveError = { code : Nat; message : Text; transfer_error : ?T.TransferError };

  /// Moves token lock `lock_id` of `owner` to `to_principal`: the lock record first, then the
  /// locked amount from the owner's Sneed wallet to the recipient's, the ledger fee from the
  /// owner's free balance or (with `use_tank`) the lock's gas tank. `caller` is who asked (the
  /// owner, or an approved spender), for the logs. Error codes: 3 busy, 7 no gas, 8 expired,
  /// 9 other. Shared by transfer_token_lock_ownership and the NFT transfers.
  private func token_lock_move(caller : Principal, owner : Principal, to_principal : Principal, token_type : T.TokenType, lock_id : T.LockId, correlation_id : Nat, use_tank : Bool, labels : (?Blob, ?Blob)) : async* Result.Result<Text, MoveError> {
    // To its own owner a move would send the locked tokens from the wallet to itself (a fee) and, if
    // that transfer's outcome were unknown, leave two records of the lock on one owner, which
    // reconciliation cannot tell apart. An NFT move between one owner's accounts only relabels.
    if (to_principal == owner) {
      return #err({ code = 9; message = "The lock already belongs to " # Principal.toText(owner); transfer_error = null });
    };
    if (Principal.isAnonymous(to_principal)) {
      return #err({ code = 9; message = "The anonymous principal is everyone's: it cannot own a lock or a position here"; transfer_error = null });
    };
    // A lock held by two parties (an earlier transfer's outcome is unknown) moves only once
    // reconciled: moving it again could leave a third copy.
    if (token_lock_records(lock_id).size() > 1) {
      let error = #err({
        code = 3;
        message = "Lock " # Nat.toText(lock_id) # " awaits reconciliation of an earlier transfer with an unknown outcome; call reconcile_token_lock(" # Nat.toText(lock_id) # ") first";
        transfer_error = null;
      });
      log_error(caller, correlation_id, debug_show(error));
      return error;
    };
    // Serialize with any other token operation on this caller's subaccount so a
    // concurrent transfer_tokens / ownership transfer can't race this one and
    // double-spend the tokens or duplicate the lock across the ledger awaits below.
    if (is_token_op_locked(owner) or Map.has(lock_ids_in_flight, nhash, lock_id)) {
      let error = #err({
        code = 3;
        message = "A token operation is already in progress for " # debug_show(owner);
        transfer_error = null;
      });
      log_error(caller, correlation_id, debug_show(error));
      return error;
    };
    lock_token_op(owner);
    Map.set(lock_ids_in_flight, nhash, lock_id, ());

    try {
    // Find the lock (without removing it yet)
    let lock = find_token_lock(owner, token_type, lock_id);

    switch (lock) {
      case null {
        let error = #err({
          code = 9;
          message = "Lock " # debug_show(lock_id) # " not found for " # debug_show(owner) # " and token " # debug_show(token_type);
          transfer_error = null;
        });
        log_error(caller, correlation_id, debug_show(error));
        return error;
      };
      case (?found_lock) {
        // Verify the lock hasn't expired
        let now = NowAsNat64();
        if (found_lock.expiry <= now) {
          let error = #err({
            code = 8;
            message = "Lock " # debug_show(lock_id) # " has expired. Expiry: " # debug_show(found_lock.expiry) # ", Now: " # debug_show(now);
            transfer_error = null;
          });
          log_error(caller, correlation_id, debug_show(error));
          return error;
        };

        // Clean up any expired locks first
        clear_expired_locks_for_principal<system>(owner, correlation_id);

        // Verify the caller's subaccount has the locked balance BEFORE making any mutations
        let icrc1_ledger_canister = actor (Principal.toText(token_type)) : actor {
          icrc1_transfer(args : TransferArgs) : async T.TransferResult;
          icrc1_balance_of(account : Account) : async Nat;
          icrc1_fee() : async T.Balance;
        };

        let caller_subaccount = PrincipalToSubaccount(owner);
        let caller_account : T.Account = { owner = this_canister_id(); subaccount = ?Blob.fromArray(caller_subaccount); };
        var caller_balance = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) icrc1_ledger_canister.icrc1_balance_of(caller_account);

        // Get the transfer fee
        let token_fee = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) icrc1_ledger_canister.icrc1_fee();
        Map.set(ledger_fees, phash, token_type, token_fee);

        // Calculate total locked balance for this token (this includes the lock being transferred)
        let sum_locked = get_summed_locks_from_principal_and_token(owner, token_type);

        // Check 1: Verify the locked balance is >= the amount being transferred
        // This ensures the lock is legitimate and they actually have this amount locked
        if (sum_locked < found_lock.amount) {
          let error = #err({
            code = 9;
            message = "Inconsistent lock state. Total locked: " # Nat.toText(sum_locked) # ", Lock amount: " # Nat.toText(found_lock.amount);
            transfer_error = null;
          });
          log_error(caller, correlation_id, debug_show(error));
          return error;
        };

        // The fee (spec/sneed_lock_v2.md section 4): the owner's free balance (balance beyond
        // everything locked there), else the lock's gas tank, which first sends one fee to the
        // owner's wallet (that hop costs the tank a second fee). With neither: refused, nothing moved.
        var gas_source = "owner";
        if (caller_balance < sum_locked + token_fee) {
          let free_balance = if (caller_balance >= sum_locked) { caller_balance - sum_locked } else { 0 };
          let tank : T.Account = { owner = this_canister_id(); subaccount = ?gas_subaccount(lock_id) };
          let tank_balance = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) icrc1_ledger_canister.icrc1_balance_of(tank);
          if (not use_tank or tank_balance < 2 * token_fee) {
            let error = #err({
              code = 7;
              message = "This lock needs gas: its transfer costs one ledger fee (" # Nat.toText(token_fee) # "), and neither the owner's free balance (" # Nat.toText(free_balance) # ") nor the lock's gas tank (" # Nat.toText(tank_balance) # ", needs " # Nat.toText(2 * token_fee) # ") covers it. Anyone can add gas: send tokens of this ledger to the account " # Principal.toText(this_canister_id()) # " with subaccount " # N.hex(gas_subaccount(lock_id)) # " (get_lock_gas).";
              transfer_error = null;
            });
            log_error(caller, correlation_id, debug_show(error));
            return error;
          };
          let hop = try {
            await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) icrc1_ledger_canister.icrc1_transfer({ from_subaccount = ?gas_subaccount(lock_id); to = caller_account; amount = token_fee; fee = null; memo = null; created_at_time = null });
          } catch (e) {
            let error = #err({ code = 9; message = "The gas tank's fee transfer failed: " # Error.message(e); transfer_error = null });
            log_error(caller, correlation_id, debug_show(error));
            return error;
          };
          switch (hop) {
            case (#Err(te)) {
              let error = #err({ code = 9; message = "The gas tank's fee transfer was refused by the ledger"; transfer_error = ?te });
              log_error(caller, correlation_id, debug_show(error));
              return error;
            };
            case (#Ok(_)) { gas_source := "tank"; caller_balance += token_fee };
          };
        };

        // All validations passed. Move the lock from the caller to the recipient
        // BEFORE transferring the tokens. Recording the recipient's lock first
        // guarantees that once the tokens land in the recipient's subaccount there
        // is already a lock covering them, so the recipient can never observe the
        // incoming tokens as unlocked (and withdraw them) in the window between the
        // transfer settling and the lock being recorded.
        remove_token_lock(owner, token_type, lock_id);
        add_lock_for_principal(to_principal, token_type, found_lock);
        log_info(caller, correlation_id, "Moved lock " # debug_show(lock_id) # " from " # debug_show(owner) # " to " # debug_show(to_principal) # " (pending token transfer)");

        // Transfer the tokens from caller's subaccount to recipient's subaccount
        let recipient_subaccount = PrincipalToSubaccount(to_principal);
        let recipient_account : T.Account = { owner = this_canister_id(); subaccount = ?Blob.fromArray(recipient_subaccount); };

        // created_at_time and a memo make the transfer deduplicable: resubmitting exactly these
        // arguments (reconcile_token_lock) answers #Duplicate if it landed
        let transfer_args : TransferArgs = {
          from_subaccount = ?Blob.fromArray(caller_subaccount);
          to = recipient_account;
          amount = found_lock.amount;
          fee = null;
          memo = ?move_memo(lock_id, correlation_id);
          created_at_time = ?NowAsNat64();
        };

        // A thrown call (as opposed to a returned #Err) is handled by its error
        // code. Codes that guarantee the call never executed (not delivered, or
        // the ledger trapped and rolled back) are rolled back exactly like #Err.
        // Any other code is ambiguous — the transfer may have landed — so the
        // lock is kept on the recipient AND restored to the caller: whichever
        // subaccount now holds the tokens is covered by a lock, at the cost of
        // temporarily over-locking the other until expiry. Never leave either
        // side's tokens unlocked.
        let transfer_result = try {
          await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) icrc1_ledger_canister.icrc1_transfer(transfer_args);
        } catch e {
          let not_executed = switch (Error.code(e)) {
            case (#system_fatal or #system_transient or #destination_invalid or #canister_error) { true };
            case _ { false };
          };
          if (not_executed) {
            remove_token_lock(to_principal, token_type, lock_id);
          };
          if (not not_executed) {
            // The transfer may have landed: the lock is now held for both
            // parties until reconciled (reconcile_token_lock), and the log says so.
            Map.set(uncertain_moves, nhash, lock_id, {
              lock_id; ledger = token_type; from = owner; to = to_principal; amount = found_lock.amount;
              created_at_time = switch (transfer_args.created_at_time) { case (?t) t; case null 0 };
              memo = switch (transfer_args.memo) { case (?m) m; case null "" };
              from_label = labels.0; to_label = labels.1; correlation_id; recorded_at = NowAsNat64(); error = Error.message(e);
            } : UncertainMove);
            icrc3_add<system>("sneedlock_token_lock_transfer", [
              ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("from", Icrc3Log.principal(owner)), ("to", Icrc3Log.principal(to_principal)),
              ("ledger", Icrc3Log.principal(token_type)), ("lock_id", #Nat(lock_id)), ("amount", #Nat(found_lock.amount)),
              ("expiry", Icrc3Log.nat64(found_lock.expiry)), ("outcome", #Text("uncertain")),
            ]);
          };
          add_lock_for_principal(owner, token_type, found_lock);
          let error = #err({
            code = 9;
            message = if (not_executed) {
              "Ledger call failed (not executed); lock restored to caller: " # Error.message(e);
            } else {
              "Ledger call failed with unknown outcome; lock kept on both caller and recipient pending reconciliation (correlation id " # debug_show(correlation_id) # "): " # Error.message(e);
            };
            transfer_error = null;
          });
          log_error(caller, correlation_id, "Token transfer threw: " # debug_show(error));
          return error;
        };

        switch (transfer_result) {
          case (#Err(transfer_error)) {
            // Roll back the optimistic lock move: the transfer failed, so remove
            // the lock we added to the recipient and restore it to the caller.
            remove_token_lock(to_principal, token_type, lock_id);
            add_lock_for_principal(owner, token_type, found_lock);
            let error = #err({
              code = 9;
              message = "Failed to transfer tokens from the owner's subaccount to the recipient's subaccount";
              transfer_error = ?transfer_error;
            });
            log_error(caller, correlation_id, "Token transfer failed: " # debug_show(error));
            return error;
          };
          case (#Ok(tx_index)) {
            // The lock was already recorded on the recipient above.
            log_info(caller, correlation_id, "Transferred " # Nat.toText(found_lock.amount) # " tokens from " # debug_show(caller) # " to " # debug_show(to_principal) # " with tx_index: " # debug_show(tx_index));

            icrc3_add<system>("sneedlock_token_lock_transfer", [
              ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("from", Icrc3Log.principal(owner)), ("to", Icrc3Log.principal(to_principal)),
              ("ledger", Icrc3Log.principal(token_type)), ("lock_id", #Nat(lock_id)), ("amount", #Nat(found_lock.amount)),
              ("expiry", Icrc3Log.nat64(found_lock.expiry)), ("ledger_tx", #Nat(tx_index)), ("outcome", #Text("ok")),
              ("gas_source", #Text(gas_source)), ("fee", #Nat(token_fee)),
            ]);
            log_info(caller, correlation_id, "Successfully transferred token lock ownership from " # debug_show(owner) # " to " # debug_show(to_principal) # " for lock " # debug_show(lock_id));
            #ok(gas_source);
          };
        };
      };
    };
    } finally {
      unlock_token_op(owner);
      Map.delete(lock_ids_in_flight, nhash, lock_id);
    };
  };

  /// The memo of a token lock transfer: "SLMV", then the lock id and the correlation id
  /// (8 bytes each, big-endian).
  private func move_memo(lock_id : Nat, cid : Nat) : Blob {
    let a = Array.init<Nat8>(20, 0);
    a[0] := 0x53; a[1] := 0x4C; a[2] := 0x4D; a[3] := 0x56;
    var n = lock_id;
    var i = 11;
    while (i >= 4) { a[i] := Nat8.fromNat(n % 256); n := n / 256; i -= 1 };
    n := cid;
    i := 19;
    while (i >= 12) { a[i] := Nat8.fromNat(n % 256); n := n / 256; i -= 1 };
    Blob.fromArray(Array.freeze(a));
  };

  type ReconcileResult = { #Ok : { owner : Principal; evidence : Text }; #Err : Text };

  /// A token lock held by two parties after a transfer with an unknown ledger outcome is
  /// resolved to exactly one of them. Callable by either holder or an admin; idempotent (a
  /// lock held once answers #Ok with its owner). Evidence, in order:
  ///  1. balances: a lock stays with the holder whose Sneed wallet covers all its locks
  ///     (this one included) when the other's does not; the tokens are there.
  ///  2. both cover it: the original transfer is resubmitted exactly (same created_at_time
  ///     and memo). #Duplicate proves it landed; #Ok means it had not and now has: either way
  ///     the recipient keeps the lock. Only when the sender's wallet would still cover all its
  ///     other locks afterwards, so even a ledger that does not deduplicate cannot leave a lock
  ///     unbacked. Past the ledger's deduplication window the original owner keeps it.
  ///  3. a transfer from before reconciliation was recorded (direction unknown) with both
  ///     covered: an admin names the side to keep (`keep`, admins only, and only then).
  /// Whichever side is kept is covered by its wallet, so no lock is ever left unbacked;
  /// nothing is paid out to anyone. Logged as sneedlock_token_lock_reconcile.
  public shared ({ caller }) func reconcile_token_lock(lock_id : T.LockId, keep : ?Principal) : async ReconcileResult {
    await* reconcile_token_lock_impl<system>(caller, lock_id, keep);
  };

  private func reconcile_token_lock_impl<system>(caller : Principal, lock_id : T.LockId, keep : ?Principal) : async* ReconcileResult {
    let recs = token_lock_records(lock_id);
    if (recs.size() == 0) {
      Map.delete(uncertain_moves, nhash, lock_id);
      return #Err("No live token lock " # Nat.toText(lock_id));
    };
    if (recs.size() == 1) {
      return #Ok({ owner = recs[0].0; evidence = "held by one party: nothing to reconcile" });
    };
    if (recs.size() > 2) {
      return #Err("Lock " # Nat.toText(lock_id) # " is held by " # Nat.toText(recs.size()) # " parties; reconcile it with the admins");
    };
    let (p1, ledger, lock) = recs[0];
    let (p2, ledger2, _) = recs[1];
    if (ledger != ledger2 or p1 == p2) {
      return #Err("Lock " # Nat.toText(lock_id) # " has inconsistent records; reconcile it with the admins");
    };
    let mv : ?UncertainMove = switch (Map.get(uncertain_moves, nhash, lock_id)) {
      case (?m) { if ((m.from == p1 and m.to == p2) or (m.from == p2 and m.to == p1)) ?m else null };
      case null null;
    };
    if (caller != p1 and caller != p2 and not isAdmin(caller)) {
      return #Err("Only the lock's holders or an admin can reconcile it");
    };
    if (keep != null and not isAdmin(caller)) {
      return #Err("Only an admin can name the side to keep");
    };
    if (Map.has(lock_ids_in_flight, nhash, lock_id) or is_token_op_locked(p1) or is_token_op_locked(p2)) {
      return #Err("A token operation of a holder is in progress; try again shortly");
    };
    lock_token_op(p1);
    lock_token_op(p2);
    Map.set(lock_ids_in_flight, nhash, lock_id, ());
    let correlation_id = get_next_correlation_id();
    try {
      let l = actor (Principal.toText(ledger)) : Icrc1Ledger;
      let wallet = func(p : Principal) : T.Account { { owner = this_canister_id(); subaccount = ?Blob.fromArray(PrincipalToSubaccount(p)) } };
      let (bal1, bal2, fee) = try {
        let b1 = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) l.icrc1_balance_of(wallet(p1));
        let b2 = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) l.icrc1_balance_of(wallet(p2));
        let f = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) l.icrc1_fee();
        (b1, b2, f);
      } catch (e) {
        return #Err("The ledger did not answer (" # Error.message(e) # "); nothing changed, please retry");
      };
      let sum1 = get_summed_locks_from_principal_and_token(p1, ledger);
      let sum2 = get_summed_locks_from_principal_and_token(p2, ledger);
      let cov1 = bal1 >= sum1;
      let cov2 = bal2 >= sum2;
      var ledger_tx : ?Nat = null;
      let (kept, evidence) : (Principal, Text) = if (cov1 and not cov2) {
        (p1, "balances: only this holder's wallet covers its locks")
      } else if (cov2 and not cov1) {
        (p2, "balances: only this holder's wallet covers its locks")
      } else if (not cov1 and not cov2) {
        return #Err("Neither holder's wallet covers its locks (balances " # Nat.toText(bal1) # " / " # Nat.toText(sum1) # " and " # Nat.toText(bal2) # " / " # Nat.toText(sum2) # "); nothing changed, reconcile it with the admins");
      } else {
        switch (keep, mv) {
          case (?k, _) {
            if (k != p1 and k != p2) { return #Err("The side to keep must be one of the lock's holders") };
            (k, "both wallets cover the lock: kept by admin choice")
          };
          case (null, ?m) {
            let (from_bal, from_sum) = if (m.from == p1) (bal1, sum1) else (bal2, sum2);
            if (from_bal < from_sum + fee) {
              (m.from, "both wallets cover the lock; the sender cannot pay a resubmission: kept by the original owner")
            } else {
              let r = try {
                await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) l.icrc1_transfer({ from_subaccount = wallet(m.from).subaccount; to = wallet(m.to); amount = m.amount; fee = null; memo = ?m.memo; created_at_time = ?m.created_at_time });
              } catch (e) {
                return #Err("Resubmitting the transfer failed (" # Error.message(e) # "); nothing changed here, please retry (the ledger deduplicates it)");
              };
              switch (r) {
                case (#Ok(tx)) { ledger_tx := ?tx; (m.to, "ledger: the transfer had not landed; resubmitted, it has now") };
                case (#Err(#Duplicate({ duplicate_of }))) { ledger_tx := ?duplicate_of; (m.to, "ledger: the transfer had landed (duplicate of block " # Nat.toText(duplicate_of) # ")") };
                case (#Err(#TooOld) or #Err(#CreatedInFuture(_))) { (m.from, "both wallets cover the lock; past the ledger's deduplication window: kept by the original owner") };
                case (#Err(e)) { return #Err("The ledger refused the resubmission (" # debug_show(e) # "); nothing changed, please retry later") };
              };
            };
          };
          case (null, null) {
            return #Err("Both holders' wallets cover the lock and the transfer's direction was not recorded (it predates reconciliation): an admin names the side to keep");
          };
        };
      };
      let released = if (kept == p1) p2 else p1;
      remove_token_lock(released, ledger, lock_id);
      Map.delete(uncertain_moves, nhash, lock_id);
      // The NFT follows when the recipient keeps the lock
      switch (mv) {
        case (?m) {
          if (token_nfts_activated and kept == m.to) {
            ignore nft_after_move<system>(lock_id, { owner = m.from; subaccount = m.from_label }, { owner = m.to; subaccount = m.to_label }, null, null, null);
          };
        };
        case null {};
      };
      icrc3_add<system>("sneedlock_token_lock_reconcile", Array.flatten<(Text, T3.Value)>([
        [("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("lock_id", #Nat(lock_id)), ("ledger", Icrc3Log.principal(ledger)),
         ("amount", #Nat(lock.amount)), ("owner", Icrc3Log.principal(kept)), ("released", Icrc3Log.principal(released)), ("evidence", #Text(evidence)),
         ("balances", #Array([#Nat(bal1), #Nat(sum1), #Nat(bal2), #Nat(sum2)]))],
        switch (mv) { case (?m) [("from", Icrc3Log.principal(m.from)), ("to", Icrc3Log.principal(m.to)), ("move_cid", #Nat(m.correlation_id))]; case null [] },
        switch (ledger_tx) { case (?t) [("ledger_tx", #Nat(t))]; case null [] },
      ]));
      log_info(caller, correlation_id, "Reconciled token lock " # Nat.toText(lock_id) # ": kept by " # Principal.toText(kept) # ", released from " # Principal.toText(released) # " (" # evidence # ")");
      #Ok({ owner = kept; evidence });
    } finally {
      unlock_token_op(p1);
      unlock_token_op(p2);
      Map.delete(lock_ids_in_flight, nhash, lock_id);
    };
  };

  type UncertainTokenLock = { lock_id : Nat; holders : [Principal]; move : ?UncertainMove };

  /// Public: token locks held by more than one party (a transfer with an unknown ledger
  /// outcome), with the recorded transfer when there is one. reconcile_token_lock resolves them.
  public query func get_uncertain_token_locks() : async [UncertainTokenLock] {
    let holders = Map.new<Nat, [Principal]>();
    for ((owner, token_locks_map) in state.principal_token_locks.entries()) {
      for ((_, locks_list) in token_locks_map.entries()) {
        for (lock in List.toIter(locks_list)) {
          let prev = switch (Map.get(holders, nhash, lock.lock_id)) { case (?h) h; case null [] };
          Map.set(holders, nhash, lock.lock_id, Array.append(prev, [owner]));
        };
      };
    };
    let out = Buffer.Buffer<UncertainTokenLock>(0);
    for ((id, hs) in Map.entries(holders)) {
      if (hs.size() > 1 or Map.has(uncertain_moves, nhash, id)) {
        out.add({ lock_id = id; holders = hs; move = Map.get(uncertain_moves, nhash, id) });
      };
    };
    Buffer.toArray(out);
  };

  /// Whether the pool lists the position under `owner`: ?true / ?false, or null when the pool does
  /// not answer (or answers an error).
  private func position_held_by(owner : Principal, swap_canister_id : Principal, position_id : T.PositionId) : async* ?Bool {
    let swap_canister = actor (Principal.toText(swap_canister_id)) : actor {
      getUserPositionIdsByPrincipal(principal : Principal) : async GetUserPositionIdsByPrincipalResult;
    };
    try {
      switch (await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) swap_canister.getUserPositionIdsByPrincipal(owner)) {
        case (#ok(ids)) { ?(Array.find<Nat>(ids, func(i) { i == position_id }) != null) };
        case (#err(_)) { null };
      };
    } catch (_) { null };
  };

  private func verify_position_ownership(caller : Principal, swap_canister_id : Principal, position_id : T.PositionId) : async Bool {

      try 
      {

        let swap_canister = actor (Principal.toText(swap_canister_id)) : actor {
            getUserPositionIdsByPrincipal(principal : Principal) : async GetUserPositionIdsByPrincipalResult;
        };

        switch (await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) swap_canister.getUserPositionIdsByPrincipal(caller)) {
          case (#ok(userPositionIds)) {
            for (userPositionId in userPositionIds.vals()) {
              if (position_id == userPositionId) { 
                return true;
              }
            };
          };
          case ( _ ) {
            return false;
          }
        };

      } catch (_) {
        return false;
      };

      false;
  };

  /// `dissolve_delay` (v2, optional): with one, the lock period may be zero, the limits apply
  /// to period + delay, and the tokens stay locked until the lock has dissolved.
  public shared ({ caller }) func create_lock(amount : Nat, icrc1_ledger_canister_id : Principal, expires_at : Expiry, dissolve_delay : ?Nat64) : async CreateLockResult {
      if (Principal.isAnonymous(caller)) { return #Err({ message = "The anonymous principal is everyone's: it cannot own a lock or a position here"; transfer_error = null }) };
      if (not rate_take(caller, "create_lock")) { return #Err({ message = rate_limited_text("create_lock"); transfer_error = null }) };
      // Serialized with every other token operation of the caller (the balance checked here
      // must still be there when the lock is recorded after the fee check's awaits) and with
      // the caller's payment-balance withdrawal (the fee verified must still be there to charge).
      if (is_token_op_locked(caller) or Map.has(payment_ops_in_flight, phash, caller)) {
        let error = #Err({ message = "A token operation or lock creation is already in progress for caller: " # debug_show(caller) # "; retry after it completes"; transfer_error = null });
        log_error(caller, get_next_correlation_id(), debug_show(error));
        return error;
      };
      lock_token_op(caller);
      Map.set(payment_ops_in_flight, phash, caller, ());
      try {
        await* create_lock_locked(caller, amount, icrc1_ledger_canister_id, expires_at, dissolve_delay);
      } finally {
        Map.delete(payment_ops_in_flight, phash, caller);
        unlock_token_op(caller);
      };
  };

  private func create_lock_locked(caller : Principal, amount : Nat, icrc1_ledger_canister_id : Principal, expires_at : Expiry, dissolve_delay : ?Nat64) : async* CreateLockResult {
      
      let correlation_id = get_next_correlation_id();
      log_info(caller, correlation_id, " Creating lock for " # debug_show(amount) 
        # " tokens of ledger " # debug_show(icrc1_ledger_canister_id) # " that expires at " # debug_show(expires_at));

      // Sneed DAO token cannot be locked
      
      let delay : Nat64 = switch (dissolve_delay) { case (?d) d; case null 0 };
      if (delay > 0) {
        switch (D.createRefusal(NowAsNat64(), expires_at, delay, lock_limits())) {
          case (?why) {
            let error = #Err({ message = why; transfer_error = null });
            log_error(caller, correlation_id, debug_show(error));
            return error;
          };
          case null {};
        };
      } else {
      if ((TimeAsNat64(Time.now()) + min_lock_length_ns) > expires_at) {
          let error = #Err({
            message = "Minimum lock time not fulfilled.";
            transfer_error = null;
          });
          log_error(caller, correlation_id, debug_show(error));
          return error;
      };
      
      if ((TimeAsNat64(Time.now()) + max_lock_length_ns) < expires_at) {
          let error = #Err({
            message = "Maximum lock time exceeded.";
            transfer_error = null;
          });
          log_error(caller, correlation_id, debug_show(error));
          return error;
      };
      };

      let subaccount = PrincipalToSubaccount(caller);
      let caller_subaccount_on_this : Account = { owner = this_canister_id(); subaccount = ?Blob.fromArray(subaccount); };

      let icrc1_ledger_canister = actor (Principal.toText(icrc1_ledger_canister_id)) : actor {
          icrc1_balance_of(account : Account) : async Nat;
      };

      let token_balance = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) icrc1_ledger_canister.icrc1_balance_of(caller_subaccount_on_this);
      if (token_balance < amount) {
          let error = #Err({
            message = "Insufficient balance to lock for caller: " # debug_show(caller) 
              # ", account " # debug_show(caller_subaccount_on_this) 
              # ". Has: " # Nat.toText(token_balance) 
              # ", Required: " # Nat.toText(amount);
            transfer_error = null;
          });
          log_error(caller, correlation_id, debug_show(error));
          return error;
      };

    // make sure to clean out any expired locks
      clear_expired_locks_for_principal<system>(caller, correlation_id);

      let summed_locks_for_caller = get_summed_locks_from_principal_and_token(caller, icrc1_ledger_canister_id);
      // internal check
      if (summed_locks_for_caller > token_balance) {
          let error = #Err({
            message = "Internal error: existing locks for caller exceeds current token balance.";
            transfer_error = null;
          });
          log_error(caller, correlation_id, debug_show(error));
          return error;
      };

      let new_locked_amount = summed_locks_for_caller + amount; // this is safe because of the token_balance < amount check above
      if (token_balance < new_locked_amount) {
          let error = #Err({
            message = "Insufficient unlocked balance to lock. Has: " # Nat.toText(token_balance) 
              # ", Locked: " # Nat.toText(summed_locks_for_caller) 
              # " Required: " # Nat.toText(new_locked_amount);
            transfer_error = null;
          });
          log_error(caller, correlation_id, debug_show(error));
          return error;
      };

      // Step 1: Verify ICP funds are available (balance check only)
      let icp_verify_result = await* verifyLockFeeIcp(caller, correlation_id, false, if (icrc1_ledger_canister_id == Principal.fromText(ICP_LEDGER_ID)) { amount } else { 0 });
      let fee_and_tier = switch (icp_verify_result) {
          case (#Err(e)) {
            let create_lock_error : CreateLockError = {
              message = "ICP payment verification failed: " # e;
              transfer_error = null;
            };
            let error = #Err(create_lock_error);
            log_error(caller, correlation_id, debug_show(error));
            return error;
          };
          case (#Ok(fee)) { fee };
      };
      let (fee_to_charge, fee_tier) = fee_and_tier;

      // Re-check after the awaits: the caller's token operations are excluded meanwhile, but
      // locks can have arrived (a lock transfer to the caller) or expired.
      clear_expired_locks_for_principal<system>(caller, correlation_id);
      let locked_now = get_summed_locks_from_principal_and_token(caller, icrc1_ledger_canister_id);
      if (token_balance < locked_now + amount) {
          let error = #Err({
            message = "Insufficient unlocked balance to lock. Has: " # Nat.toText(token_balance)
              # ", Locked: " # Nat.toText(locked_now)
              # " Required: " # Nat.toText(locked_now + amount);
            transfer_error = null;
          });
          log_error(caller, correlation_id, debug_show(error));
          return error;
      };

      // Step 2: Create the lock. With a delay its record carries NEVER until it dissolves.
      let lock = add_new_lock_for_principal(caller, icrc1_ledger_canister_id, amount, if (delay > 0) { D.NEVER } else { expires_at });
      Map.set(lock_created_at, nhash, lock.lock_id, NowAsNat64());
      if (delay > 0) {
        Map.set(dissolve_infos, nhash, lock.lock_id, { lock_end = D.clampEnd(NowAsNat64(), expires_at); delay = delay; dissolving_until = null } : D.Info);
      };
      log_info(caller, correlation_id, "Created lock:" # debug_show(lock));
      icrc3_add<system>("sneedlock_token_lock_create", Array.append<(Text, T3.Value)>([
        ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("owner", Icrc3Log.principal(caller)),
        ("ledger", Icrc3Log.principal(icrc1_ledger_canister_id)), ("lock_id", #Nat(lock.lock_id)),
        ("amount", #Nat(amount)), ("expiry", Icrc3Log.nat64(expires_at)),
      ], if (delay > 0) { [("dissolve_delay", Icrc3Log.nat64(delay))] } else { [] }));
      // its NFT, logged after the lock it stands for
      if (token_nfts_activated) { token_nft_mint<system>(lock.lock_id, caller, icrc1_ledger_canister_id, "lock") };
      schedule_symbol_fill<system>([icrc1_ledger_canister_id]);

      // Step 3: Charge the ICP fee (only after lock is successfully created)
      if (fee_to_charge > 0) {
        let charge_result = await chargeLockFeeIcp(caller, correlation_id, fee_to_charge, #TokenLock, fee_tier);
        switch (charge_result) {
          case (#Err(e)) {
            // Lock was created but fee charge failed - log this but don't fail the lock
            log_error(caller, correlation_id, "Warning: Lock created but ICP fee charge failed: " # e);
          };
          case (#Ok(_)) {};
        };
      };

      return #Ok(lock.lock_id);
  };

  // ICPSwap pools (audit 2026-11-02, H2). A pool's own metadata proves nothing: anyone can deploy a
  // canister that answers like a pool and names real tokens. The ICPSwap SwapFactory is the
  // authority: a pool is genuine when the factory's getPool for the pool's token pair and fee
  // answers that very canister id. Verified pools are kept (one factory call per new pool); new
  // position locks and liquidity additions are refused on any other pool.
  transient let ICPSWAP_FACTORY_ID : Text = "4mmnk-kiaaa-aaaag-qbllq-cai";
  public type VerifiedPool = { token0 : Principal; token1 : Principal; fee : Nat; verified_at : Nat64 };
  stable var verified_pools = Map.new<Principal, VerifiedPool>();

  /// Public: the pool's tokens and fee as the ICPSwap factory confirmed them, when Sneed Lock has
  /// verified the pool (null = not verified yet, or not a genuine ICPSwap pool).
  public query func get_verified_pool(pool : Principal) : async ?VerifiedPool { Map.get(verified_pools, phash, pool) };

  /// Null when `pool_id` is a genuine ICPSwap pool (the factory confirms it, or did before) and,
  /// with `tokens`, they are the pool's token0 and token1 in that order; else why not (also when
  /// the pool or the factory cannot be asked).
  private func pool_refusal(pool_id : Principal, tokens : ?(Principal, Principal)) : async* ?Text {
    let vp : VerifiedPool = switch (Map.get(verified_pools, phash, pool_id)) {
      case (?v) v;
      case null {
        let pool = actor (Principal.toText(pool_id)) : actor {
          metadata : () -> async { #ok : { token0 : { address : Text; standard : Text }; token1 : { address : Text; standard : Text }; fee : Nat }; #err : T.SwapCanisterError };
        };
        let meta = try { await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) pool.metadata() } catch (e) {
          return ?("Could not read the pool's tokens (metadata): " # Error.message(e));
        };
        let m = switch (meta) {
          case (#err(e)) { return ?("Could not read the pool's tokens (metadata): " # debug_show(e)) };
          case (#ok(m)) m;
        };
        let factory = actor (ICPSWAP_FACTORY_ID) : actor {
          getPool : shared query ({ token0 : { address : Text; standard : Text }; token1 : { address : Text; standard : Text }; fee : Nat }) -> async { #ok : { canisterId : Principal }; #err : T.SwapCanisterError };
        };
        let answer = try {
          await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) factory.getPool({ token0 = m.token0; token1 = m.token1; fee = m.fee });
        } catch (e) {
          return ?("Could not ask the ICPSwap factory about this pool: " # Error.message(e) # "; please retry");
        };
        switch (answer) {
          case (#ok(p)) {
            if (p.canisterId != pool_id) {
              return ?("Not a genuine ICPSwap pool: the ICPSwap factory's pool for " # m.token0.address # " / " # m.token1.address # " (fee " # Nat.toText(m.fee) # ") is " # Principal.toText(p.canisterId) # ", not " # Principal.toText(pool_id));
            };
          };
          case (#err(e)) {
            return ?("Not a genuine ICPSwap pool: the ICPSwap factory has no pool for " # m.token0.address # " / " # m.token1.address # " (fee " # Nat.toText(m.fee) # "): " # debug_show(e));
          };
        };
        // the factory vouches for the pool, so its token addresses are principals
        let v : VerifiedPool = { token0 = Principal.fromText(m.token0.address); token1 = Principal.fromText(m.token1.address); fee = m.fee; verified_at = NowAsNat64() };
        Map.set(verified_pools, phash, pool_id, v);
        log_info(pool_id, get_next_correlation_id(), "Pool " # Principal.toText(pool_id) # " verified with the ICPSwap factory: " # debug_show(v));
        v;
      };
    };
    switch (tokens) {
      case (?(token0, token1)) {
        if (vp.token0 != token0 or vp.token1 != token1) {
          return ?("token0/token1 must be the pool's own, in its order: token0 = " # Principal.toText(vp.token0) # ", token1 = " # Principal.toText(vp.token1));
        };
      };
      case null {};
    };
    null;
  };

  public shared ({ caller }) func create_position_lock(
    swap_canister_id : Principal,
    dex : T.Dex,
    position_id : T.PositionId,
    expires_at : Expiry,
    token0 : T.TokenType,
    token1 : T.TokenType,
    dissolve_delay : ?Nat64) : async T.CreateLockResult {
      if (Principal.isAnonymous(caller)) { return #Err({ message = "The anonymous principal is everyone's: it cannot own a lock or a position here"; transfer_error = null }) };
      if (not rate_take(caller, "create_position_lock")) { return #Err({ message = rate_limited_text("create_position_lock"); transfer_error = null }) };
      let correlation_id = get_next_correlation_id();
      log_info(caller, correlation_id, "Creating position lock for " # debug_show(caller) # " on swap canister " # debug_show(swap_canister_id) # " for position " # debug_show(position_id) # " to expire at " # debug_show(expires_at));
      // One lock creation (or payment-balance withdrawal) per caller at a time: the lock fee is
      // verified before awaits and charged after them, so concurrent creates could each pass
      // the checks and make two locks with two fees.
      // When the payment subaccount is the caller's wallet (M2), the fee comes from the account
      // their token operations use: those are excluded meanwhile, as in create_lock.
      let is_wallet = payment_is_wallet(caller);
      if (Map.has(payment_ops_in_flight, phash, caller) or (is_wallet and is_token_op_locked(caller))) {
        let error = #Err({ message = "A lock creation, token operation or payment withdrawal is already in progress for caller: " # debug_show(caller) # "; retry after it completes"; transfer_error = null });
        log_error(caller, correlation_id, debug_show(error));
        return error;
      };
      Map.set(payment_ops_in_flight, phash, caller, ());
      if (is_wallet) { lock_token_op(caller) };
      let result = try {
        await create_or_update_position_lock(caller, correlation_id, swap_canister_id, ?dex, position_id, expires_at, ?token0, ?token1, dissolve_delay);
      } finally {
        Map.delete(payment_ops_in_flight, phash, caller);
        if (is_wallet) { unlock_token_op(caller) };
      };
      switch (result) {
        case (#Ok(_)) {
          log_info(caller, correlation_id, "Created position lock for " # debug_show(caller) # " on swap canister " # debug_show(swap_canister_id) # " for position " # debug_show(position_id) # " to expire at " # debug_show(expires_at) # ", result: " # debug_show(result));
        }; 
        case (#Err(_)) {
          log_info(caller, correlation_id, "Failed to create position lock for " # debug_show(caller) # " on swap canister " # debug_show(swap_canister_id) # " for position " # debug_show(position_id) # " to expire at " # debug_show(expires_at) # ", result: " # debug_show(result));
        }; 
      };
      return result;
  };

  public shared ({ caller }) func update_position_lock(
    swap_canister_id : Principal,
    position_id : T.PositionId,
    expires_at : Expiry) : async T.CreateLockResult {
      let correlation_id = get_next_correlation_id();
      log_info(caller, correlation_id, "Updating position lock for " # debug_show(caller) # " on swap canister " # debug_show(swap_canister_id) # " for position " # debug_show(position_id) # " to expire at " # debug_show(expires_at));
      let result = await create_or_update_position_lock(caller, correlation_id, swap_canister_id, null, position_id, expires_at, null, null, null);
      switch (result) {
        case (#Ok(_)) {
          log_info(caller, correlation_id, "Updated position lock for " # debug_show(caller) # " on swap canister " # debug_show(swap_canister_id) # " for position " # debug_show(position_id) # " to expire at " # debug_show(expires_at) # ", result: " # debug_show(result));
        }; 
        case (#Err(_)) {
          log_info(caller, correlation_id, "Failed to update position lock for " # debug_show(caller) # " on swap canister " # debug_show(swap_canister_id) # " for position " # debug_show(position_id) # " to expire at " # debug_show(expires_at) # ", result: " # debug_show(result));
        }; 
      };
      return result;
  };

  private func create_or_update_position_lock(
    caller : Principal,
    correlation_id: Nat,
    swap_canister_id : Principal,
    dex : ?T.Dex,
    position_id : T.PositionId,
    expires_at : Expiry,
    token0 : ?T.TokenType,
    token1 : ?T.TokenType,
    dissolve_delay : ?Nat64) : async T.CreateLockResult {

      let delay : Nat64 = switch (dissolve_delay) { case (?d) d; case null 0 };
      // A lock that already has a dissolve delay is extended by the dissolve rules, checked
      // after the ownership check below. A delay is only set when a lock is created.
      let existing_has_delay = switch (get_position_lock(caller, swap_canister_id, position_id)) {
        case (?pl) { Map.get(dissolve_infos, nhash, pl.lock_id) != null and pl.expiry > NowAsNat64() };
        case null false;
      };
      if (delay > 0) {
        if (get_position_lock(caller, swap_canister_id, position_id) != null and existing_has_delay) {
          return #Err({ message = "This position is already locked; use increase_dissolve_delay to change its delay."; transfer_error = null });
        };
        switch (D.createRefusal(NowAsNat64(), expires_at, delay, lock_limits())) {
          case (?why) { return #Err({ message = why; transfer_error = null }) };
          case null {};
        };
      } else if (not existing_has_delay) {
      if ((TimeAsNat64(Time.now()) + min_lock_length_ns) > expires_at) {
          return #Err({
            message = "Minimum lock time not fulfilled.";
            transfer_error = null;
          });
      };
            
      if ((TimeAsNat64(Time.now()) + max_lock_length_ns) < expires_at) {
          return #Err({
            message = "Maximum lock time exceeded.";
            transfer_error = null;
          });
      };
      };

      let position_is_claimed = has_claimed_position_impl(caller, swap_canister_id, position_id);
      if (not position_is_claimed) {
          return #Err({
            message = "Position not claimed by caller.";
            transfer_error = null;
          });
      };

      let position_on_backend = await verify_position_ownership(this_canister_id(), swap_canister_id, position_id);
      if (not position_on_backend) {
         return #Err({
           message = "Position is not transferred to this canister.";
           transfer_error = null;
         });
      };

      clear_expired_position_locks_for_principal(caller, correlation_id);

      var locked_position = get_position_lock(caller, swap_canister_id, position_id);

      switch(locked_position) {
          case (null) {
            // First validate all required parameters before collecting payment
            let dex_value = switch (dex) {
              case null {
                return #Err({
                  message = "Dex parameter is required.";
                  transfer_error = null;
                });
              };
              case (?dex_value) {
                if (dex_value != dex_icpswap) {
                  return #Err({
                    message = "Dex not supported.";
                    transfer_error = null;
                  });
                };
                dex_value;
              };
            };

            let token0_value = switch (token0) {
              case null {
                return #Err({
                  message = "Token0 parameter is required.";
                  transfer_error = null;
                });
              };
              case (?token0_value) { token0_value; };
            };

            let token1_value = switch (token1) {
              case null {
                return #Err({
                  message = "Token1 parameter is required.";
                  transfer_error = null;
                });
              };
              case (?token1_value) { token1_value; };
            };

            // The pool must be a genuine ICPSwap pool (the factory confirms it) and the tokens its
            // own, in its order: they are stored on the lock and fee claims and liquidity additions
            // use them to talk to the ledgers.
            switch (await* pool_refusal(swap_canister_id, ?(token0_value, token1_value))) {
              case (?why) {
                log_error(caller, correlation_id, why);
                return #Err({ message = why; transfer_error = null });
              };
              case null {};
            };

            // Step 1: Verify ICP funds are available (balance check only)
            let icp_verify_result = await* verifyLockFeeIcp(caller, correlation_id, true, 0);
            let fee_and_tier = switch (icp_verify_result) {
                case (#Err(e)) {
                  return #Err({
                    message = "ICP payment verification failed: " # e;
                    transfer_error = null;
                  });
                };
                case (#Ok(fee)) { fee };
            };
            let (fee_to_charge, fee_tier) = fee_and_tier;

            // Re-check after the awaits: the claim may have moved, the position may be leaving,
            // or a lock may exist now.
            clear_expired_position_locks_for_principal(caller, correlation_id);
            let changed : ?Text = if (not has_claimed_position_impl(caller, swap_canister_id, position_id)) {
              ?"Position is no longer claimed by caller."
            } else if (Map.has(positions_in_flight, thash, position_key(swap_canister_id, position_id))) {
              ?"A withdrawal of this position is in progress."
            } else if (get_position_lock(caller, swap_canister_id, position_id) != null or position_has_active_lock(swap_canister_id, position_id)) {
              ?"This position was locked meanwhile."
            } else { null };
            switch (changed) {
              case (?why) {
                log_error(caller, correlation_id, why);
                return #Err({ message = why; transfer_error = null });
              };
              case null {};
            };

            // Step 2: Create the position lock. With a delay its record carries NEVER until it dissolves.
            let new_position_lock = add_new_position_lock_for_principal(
              caller, correlation_id, swap_canister_id, dex_value, position_id, if (delay > 0) { D.NEVER } else { expires_at }, token0_value, token1_value);
            Map.set(lock_created_at, nhash, new_position_lock.lock_id, NowAsNat64());
            if (delay > 0) {
              Map.set(dissolve_infos, nhash, new_position_lock.lock_id, { lock_end = D.clampEnd(NowAsNat64(), expires_at); delay = delay; dissolving_until = null } : D.Info);
            };
            icrc3_add<system>("sneedlock_position_lock_create", Array.append<(Text, T3.Value)>([
              ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("owner", Icrc3Log.principal(caller)),
              ("pool", Icrc3Log.principal(swap_canister_id)), ("position_id", #Nat(position_id)), ("lock_id", #Nat(new_position_lock.lock_id)),
              ("expiry", Icrc3Log.nat64(expires_at)), ("token0", Icrc3Log.principal(token0_value)), ("token1", Icrc3Log.principal(token1_value)), ("dex", #Nat(dex_value)),
            ], if (delay > 0) { [("dissolve_delay", Icrc3Log.nat64(delay))] } else { [] }));
            // Its NFT, unless the position has one from an earlier lock (re-locked after expiry).
            if (not Map.has(nft_by_position, thash, position_key(swap_canister_id, position_id))) {
              nft_mint<system>(new_position_lock.lock_id, swap_canister_id, position_id, caller, "lock");
            };
            schedule_symbol_fill<system>([token0_value, token1_value]);

            // Step 3: Charge the ICP fee (only after lock is successfully created)
            if (fee_to_charge > 0) {
              let charge_result = await chargeLockFeeIcp(caller, correlation_id, fee_to_charge, #PositionLock, fee_tier);
              switch (charge_result) {
                case (#Err(e)) {
                  // Lock was created but fee charge failed - log this but don't fail the lock
                  log_error(caller, correlation_id, "Warning: Position lock created but ICP fee charge failed: " # e);
                };
                case (#Ok(_)) {};
              };
            };

            return #Ok(new_position_lock.lock_id);
          };
          case (?locked_position) {
            if (delay > 0) {
              return #Err({ message = "This position is already locked; use increase_dissolve_delay to give it a delay."; transfer_error = null });
            };
            // A lock with a dissolve delay is extended by the dissolve rules (its record
            // carries the effective expiry, not the end of its lock period).
            switch (Map.get(dissolve_infos, nhash, locked_position.lock_id)) {
              case (?_) {
                return switch (change_lock<system>(caller, locked_position.lock_id, #Extend(expires_at), correlation_id)) {
                  case (#Ok(st)) #Ok(st.lock_id);
                  case (#Err(e)) #Err({ message = lock_op_error_text(e); transfer_error = null });
                };
              };
              case null {};
            };
            if (expires_at < locked_position.expiry) {
                return #Err({
                  message = "New expiry is before current expiry.";
                  transfer_error = null;
                });
            };
            
            update_position_lock_expiry(caller, correlation_id, swap_canister_id, locked_position, expires_at);
            let lock_id = locked_position.lock_id;
            icrc3_add<system>("sneedlock_position_lock_extend", [
              ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("owner", Icrc3Log.principal(caller)),
              ("pool", Icrc3Log.principal(swap_canister_id)), ("position_id", #Nat(position_id)), ("lock_id", #Nat(lock_id)),
              ("old_expiry", Icrc3Log.nat64(locked_position.expiry)), ("expiry", Icrc3Log.nat64(expires_at)),
            ]);
            return #Ok(lock_id);
          };
      };
  };

  public query func get_claimed_positions_for_principal(owner: Principal) : async [T.ClaimedPosition] {
    let position_ownerships = get_position_ownerships_impl(owner);
    var result = List.nil<T.ClaimedPosition>();

    for (position_ownership in position_ownerships.vals()) {

      let position_lock = get_position_lock(owner, position_ownership.0, position_ownership.1);

      let claimed_position : T.ClaimedPosition = {
        owner = owner;
        swap_canister_id = position_ownership.0;
        position_id = position_ownership.1;
        position_lock = position_lock;
      };

      result := List.push<T.ClaimedPosition>(claimed_position, result);
    };

    List.toArray<T.ClaimedPosition>(result);
  };

  private func add_new_lock_for_principal(principal: Principal, tokenType: TokenType, amount : Balance, expiry : Expiry): Lock {

    current_lock_id += 1;

    let lock : Lock = {
      lock_id = current_lock_id;
      amount = amount;
      expiry = expiry;
    };

    add_lock_for_principal(principal, tokenType, lock);

    lock;

  };

  private func add_new_position_lock_for_principal(
    principal: Principal,
    correlation_id : Nat,
    swap_canister_id: T.SwapCanisterId,
    dex: T.Dex,
    position_id: T.PositionId,
    expiry : T.Expiry,
    token0 : T.TokenType,
    token1 : T.TokenType): T.PositionLock {

    current_lock_id += 1;

    let position_lock : T.PositionLock = {
      dex = dex;
      lock_id = current_lock_id;
      position_id = position_id;
      expiry = expiry;
      token0 = token0;
      token1 = token1;
    };

    add_position_lock_for_principal(principal, swap_canister_id, position_lock);
    log_info(principal, correlation_id, "Created position lock for " # debug_show(swap_canister_id) # ": " # debug_show(position_lock));

    position_lock;
  };

  // this is a helper that is also used to populate the ephemeral state from the stable memory.
  private func add_lock_for_principal(principal: Principal, tokenType: TokenType, lock : Lock): () {

    let allLocks = switch (state.principal_token_locks.get(principal)) {
      case (?_tokenLocks) _tokenLocks;
      case _ HashMap.HashMap<TokenType, Locks>(10, Principal.equal, Principal.hash);
    };

    let locks = switch (allLocks.get(tokenType)) {
      case (?existingLocks) existingLocks;
      case _ List.nil<Lock>();
    };

    let newLocks = List.push<Lock>(lock, locks);
    allLocks.put(tokenType, newLocks);
    state.principal_token_locks.put(principal, allLocks);
    reindex_token_lock(principal, tokenType, lock.lock_id);

  };

  // this is a helper that is also used to populate the ephemeral state from the stable memory.
  private func add_position_ownership_for_principal(principal: Principal, swap_canister_id: T.SwapCanisterId, position_id : T.PositionId): () {

    let all_positions = switch (state.principal_position_ownerships.get(principal)) {
      case (?_swapPositions) _swapPositions;
      case _ HashMap.HashMap<T.SwapCanisterId, T.Positions>(10, Principal.equal, Principal.hash);
    };

    let position_ids = switch (all_positions.get(swap_canister_id)) {
      case (?existingPositions) existingPositions;
      case _ List.nil<T.PositionId>();
    };

    if (not List.some<T.PositionId>(position_ids, func test_position_id { test_position_id == position_id; } )) {

      let new_position_ids = List.push<T.PositionId>(position_id, position_ids);
      all_positions.put(swap_canister_id, new_position_ids);
      state.principal_position_ownerships.put(principal, all_positions);
      reindex_claim(principal, swap_canister_id, position_id);

    };

  };

  // this is a helper that is also used to populate the ephemeral state from the stable memory.
  private func add_position_lock_for_principal(principal: Principal, swap_canister_id: T.SwapCanisterId, position_lock : T.PositionLock): () {

    let allPositionLocks = switch (state.principal_position_locks.get(principal)) {
      case (?_positionLocks) _positionLocks;
      case _ HashMap.HashMap<T.SwapCanisterId, T.PositionLocks>(10, Principal.equal, Principal.hash);
    };

    let positionLocks = switch (allPositionLocks.get(swap_canister_id)) {
      case (?existingPositionLocks) existingPositionLocks;
      case _ List.nil<T.PositionLock>();
    };

    let newPositionLocks = List.push<T.PositionLock>(position_lock, positionLocks);
    allPositionLocks.put(swap_canister_id, newPositionLocks);
    state.principal_position_locks.put(principal, allPositionLocks);
    
  };

  public shared ({ caller }) func clear_expired_locks(): async () {
    let correlation_id = get_next_correlation_id();
    log_info(caller, correlation_id, "Clearing expired token locks for " # debug_show(caller));
    clear_expired_locks_for_principal<system>(caller, correlation_id);
  };

  // loop through all the locks for the principal and archive any that have expired
  private func clear_expired_locks_for_principal<system>(principal: Principal, correlation_id : Nat): () {

    let allLocks = switch (state.principal_token_locks.get(principal)) {
      case (?_tokenLocks) _tokenLocks;
      case _ HashMap.HashMap<TokenType, Locks>(10, Principal.equal, Principal.hash);
    };

    var cnt_archived : Nat = 0;
    var archived_ids = List.nil<Nat>();
    let tokenIter : Iter.Iter<TokenType> = allLocks.keys();
    for (token in tokenIter) {
      let locks = switch (allLocks.get(token)) {
        case (?existingLocks) existingLocks;
        case _ List.nil<Lock>();
      };

      let now = NowAsNat64();
      var expired_locks = List.nil<Lock>();
      var valid_locks = List.nil<Lock>();
      
      // Separate expired and valid locks
      let locks_iter = List.toIter(locks);
      for (lock in locks_iter) {
        if (lock.expiry <= now) {
          expired_locks := List.push(lock, expired_locks);
        } else {
          valid_locks := List.push(lock, valid_locks);
        };
      };

      // Archive expired locks
      let expired_iter = List.toIter(expired_locks);
      for (lock in expired_iter) {
        let archived_lock : ArchivedTokenLock = {
          lock = lock;
          owner = principal;
          token_type = token;
          archived_at = now;
        };
        archived_token_locks.put(lock.lock_id, archived_lock);
        archived_ids := List.push(lock.lock_id, archived_ids);
        cnt_archived += 1;
      };

      allLocks.put(token, valid_locks);
      state.principal_token_locks.put(principal, allLocks);
      for (lock in List.toIter(expired_locks)) { reindex_token_lock(principal, token, lock.lock_id) };
    };

    state.principal_token_locks.put(principal, allLocks);
    // Their NFTs are burned, unless a record of the lock remains elsewhere (an ownership transfer
    // with an unknown outcome keeps it on both parties until reconciled).
    if (token_nfts_activated) {
      for (id in List.toIter(archived_ids)) {
        if (token_lock_records_indexed(id).size() == 0) {
          let label_ = nft_label(id);
          Map.delete(nft_labels, nhash, id);
          Map.delete(nft_token_approvals, nhash, id);
          ignore icrc3_add_i<system>("7burn", [("tid", #Nat(id)), ("from", acct({ owner = principal; subaccount = label_ }))]);
        };
      };
    };
    log_info(principal, correlation_id, "Archived " # debug_show(cnt_archived) # " expired token locks for " # debug_show(principal));
  };

  public query ({ caller }) func has_expired_locks(): async Bool {

    let allLocks = switch (state.principal_token_locks.get(caller)) {
      case (?_tokenLocks) _tokenLocks;
      case _ HashMap.HashMap<TokenType, Locks>(10, Principal.equal, Principal.hash);
    };

    let tokenIter : Iter.Iter<TokenType> = allLocks.keys();
    for (token in tokenIter) {
      let locks = switch (allLocks.get(token)) {
        case (?existingLocks) existingLocks;
        case _ List.nil<Lock>();
      };

      let now = NowAsNat64();
      if (List.some<Lock>(locks, func test_lock { test_lock.expiry < now; })) {
        return true;
      };

    };

    return false;

  };

  /////////////
  // utils
  /////////////
/*  private func PrincipalToSubaccount(p : Principal) : [Nat8] {
    let a = Array.init<Nat8>(32, 0);
    let pa = Principal.toBlob(p);
    a[0] := Nat8.fromNat(pa.size());

    var pos = 1;
    for (x in pa.vals()) {
      a[pos] := x;
      pos := pos + 1;
    };

    Array.freeze(a);
  };
*/
  private func PrincipalToSubaccount(p : Principal) : [Nat8] {
    //let a = List.nil<Nat8>();
    let pa = Principal.toBlob(p);
    let size = pa.size();
    let arr_size = if (size < 31) { 31; } else { size; };
    let a = Array.init<Nat8>(arr_size + 1, 0);
    a[0] := Nat8.fromNat(size);

    var pos = 1;
    for (x in pa.vals()) {
      a[pos] := x;
      pos := pos + 1;
    };

    Array.freeze(a);
  };

  private func TimeAsNat64(time : Int) : Nat64 {
    Nat64.fromNat(Int.abs(time));
  };

  private func NowAsNat64() : Nat64 {
    TimeAsNat64(Time.now());
  };

  private func this_canister_id() : Principal {
    Principal.fromActor(this);
  };

  ////////////////
  // v2: dissolve delays, extending token locks, and one view of a lock for integrators
  // (spec/sneed_lock_v2.md)
  ////////////////

  private func lock_limits() : D.Limits { { min = min_lock_length_ns; max = max_lock_length_ns } };

  /// Every ACTIVE record of this lock id. More than one means a transfer whose outcome was
  /// unknown left it on both owners pending reconciliation (transfer_token_lock_ownership).
  /// Read through the owner index (token_lock_index), not a scan of every owner's locks.
  private func token_lock_records(lock_id : T.LockId) : [(Principal, TokenType, Lock)] {
    token_lock_records_indexed(lock_id);
  };

  private func position_lock_records(lock_id : T.LockId) : [(Principal, T.SwapCanisterId, T.PositionLock)] {
    var out = List.nil<(Principal, T.SwapCanisterId, T.PositionLock)>();
    for ((owner, position_locks_map) in state.principal_position_locks.entries()) {
      for ((swap, locks_list) in position_locks_map.entries()) {
        for (lock in List.toIter(locks_list)) {
          if (lock.lock_id == lock_id) { out := List.push((owner, swap, lock), out) };
        };
      };
    };
    List.toArray(out);
  };

  private func lock_op_error_text(e : T.LockOpError) : Text {
    switch (e) {
      case (#NotFound) "No such lock.";
      case (#NotOwner) "Only the lock's owner can change it.";
      case (#InProgress) "A transfer of this lock is in progress; try again shortly.";
      case (#Invalid(why)) why;
    }
  };

  private func token_lock_state(owner : Principal, ledger : TokenType, lock : Lock, archived : Bool) : T.LockState {
    let info = Map.get(dissolve_infos, nhash, lock.lock_id);
    {
      lock_id = lock.lock_id; kind = #TokenLock; owner;
      owner_subaccount = if (archived) { null } else { nft_label(lock.lock_id) };
      ledger = ?ledger; amount = ?lock.amount;
      swap_canister_id = null; position_id = null; dex = null; token0 = null; token1 = null;
      lock_end = switch (info) { case (?i) i.lock_end; case null lock.expiry };
      dissolve_delay = switch (info) { case (?i) i.delay; case null 0 };
      dissolving_until = switch (info) { case (?i) i.dissolving_until; case null null };
      expiry = lock.expiry; locked = lock.expiry > NowAsNat64(); archived;
      earliest_unlock = switch (info) { case (?i) D.earliestUnlock(i, NowAsNat64()); case null lock.expiry };
      created_at = Map.get(lock_created_at, nhash, lock.lock_id);
    }
  };

  private func position_lock_state(owner : Principal, swap : T.SwapCanisterId, lock : T.PositionLock, archived : Bool) : T.LockState {
    let info = Map.get(dissolve_infos, nhash, lock.lock_id);
    {
      lock_id = lock.lock_id; kind = #PositionLock; owner;
      owner_subaccount = if (archived) { null } else {
        switch (Map.get(nft_by_position, thash, position_key(swap, lock.position_id))) { case (?t) Map.get(nft_labels, nhash, t); case null null }
      };
      ledger = null; amount = null;
      swap_canister_id = ?swap; position_id = ?lock.position_id; dex = ?lock.dex; token0 = ?lock.token0; token1 = ?lock.token1;
      lock_end = switch (info) { case (?i) i.lock_end; case null lock.expiry };
      dissolve_delay = switch (info) { case (?i) i.delay; case null 0 };
      dissolving_until = switch (info) { case (?i) i.dissolving_until; case null null };
      expiry = lock.expiry; locked = lock.expiry > NowAsNat64(); archived;
      earliest_unlock = switch (info) { case (?i) D.earliestUnlock(i, NowAsNat64()); case null lock.expiry };
      created_at = Map.get(lock_created_at, nhash, lock.lock_id);
    }
  };

  /// Once: creation times of locks created since the ICRC-3 log began, from their create
  /// blocks still held by this canister. Blocks already moved to an archive are skipped
  /// (their locks show no creation time). Reads only; never traps on an odd block.
  private func backfill_lock_created_at() {
    if (lock_created_at_backfilled) { return };
    lock_created_at_backfilled := true;
    let live = icrc3.live;
    var i = 0;
    while (i < live.count) {
      switch (Icrc3Log.decode(live.blocks[i])) {
        case (?#Map(fields)) {
          var btype = ""; var ts : ?Nat = null; var lock_id : ?Nat = null;
          for ((k, v) in fields.vals()) {
            switch (k, v) {
              case ("btype", #Text(t)) { btype := t };
              case ("ts", #Nat(n)) { ts := ?n };
              case ("tx", #Map(tx)) {
                for ((k2, v2) in tx.vals()) { switch (k2, v2) { case ("lock_id", #Nat(n)) { lock_id := ?n }; case _ {} } };
              };
              case _ {};
            };
          };
          if (btype == "sneedlock_token_lock_create" or btype == "sneedlock_position_lock_create") {
            switch (ts, lock_id) {
              case (?t, ?id) {
                if (t < 0x1_0000_0000_0000_0000 and Map.get(lock_created_at, nhash, id) == null) {
                  Map.set(lock_created_at, nhash, id, Nat64.fromNat(t));
                };
              };
              case _ {};
            };
          };
        };
        case _ {};
      };
      i += 1;
    };
  };

  private func lock_state_impl(lock_id : T.LockId) : ?T.LockState {
    switch (token_lock_records(lock_id)) { case (r) { if (r.size() > 0) { return ?token_lock_state(r[0].0, r[0].1, r[0].2, false) } } };
    switch (position_lock_records(lock_id)) { case (r) { if (r.size() > 0) { return ?position_lock_state(r[0].0, r[0].1, r[0].2, false) } } };
    switch (archived_token_locks.get(lock_id)) { case (?a) { return ?token_lock_state(a.owner, a.token_type, a.lock, true) }; case null {} };
    switch (archived_position_locks.get(lock_id)) { case (?a) { return ?position_lock_state(a.owner, a.swap_canister_id, a.lock, true) }; case null {} };
    null
  };

  /// One change to one lock (Dissolve.applyOp), owner only. Synchronous: no await between
  /// the checks and the write, so nothing can interleave.
  private func change_lock<system>(caller : Principal, lock_id : T.LockId, op : D.Op, correlation_id : Nat) : T.LockOpResult {
    if (Map.has(lock_ids_in_flight, nhash, lock_id)) { return #Err(#InProgress) };
    let tokens = token_lock_records(lock_id);
    let positions = position_lock_records(lock_id);
    if (tokens.size() + positions.size() == 0) {
      if (archived_token_locks.get(lock_id) != null or archived_position_locks.get(lock_id) != null) {
        return #Err(#Invalid("The lock is no longer locked."));
      };
      return #Err(#NotFound);
    };
    if (tokens.size() + positions.size() > 1) { return #Err(#InProgress) };
    let now = NowAsNat64();
    let (owner, stored) = if (tokens.size() == 1) { (tokens[0].0, tokens[0].2.expiry) } else { (positions[0].0, positions[0].2.expiry) };
    if (owner != caller) { return #Err(#NotOwner) };
    if (tokens.size() == 1 and is_token_op_locked(owner)) { return #Err(#InProgress) };
    let before = Map.get(dissolve_infos, nhash, lock_id);
    let (after, expiry) = switch (D.applyOp(op, before, stored, now, lock_limits())) {
      case (#err(why)) { return #Err(#Invalid(why)) };
      case (#ok(r)) r;
    };
    switch (after) { case (?i) { Map.set(dissolve_infos, nhash, lock_id, i) }; case null {} };
    let (kind, block) = if (tokens.size() == 1) {
      let (_, ledger, lock) = tokens[0];
      remove_token_lock(owner, ledger, lock_id);
      add_lock_for_principal(owner, ledger, { lock with expiry = expiry });
      ("token", ("ledger", Icrc3Log.principal(ledger)))
    } else {
      let (_, swap, lock) = positions[0];
      update_position_lock_expiry(owner, correlation_id, swap, lock, expiry);
      ("position", ("pool", Icrc3Log.principal(swap)))
    };
    let btype = switch (op) {
      case (#Start) "sneedlock_dissolve_start";
      case (#Stop) "sneedlock_dissolve_stop";
      case (#Increase(_)) "sneedlock_dissolve_delay_increase";
      case (#Extend(_)) { if (kind == "token") "sneedlock_token_lock_extend" else "sneedlock_position_lock_extend" };
    };
    let lock_end = switch (after) { case (?i) i.lock_end; case null expiry };
    icrc3_add<system>(btype, Array.append<(Text, T3.Value)>([
      ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("owner", Icrc3Log.principal(owner)),
      ("lock_id", #Nat(lock_id)), ("kind", #Text(kind)), block,
      ("old_expiry", Icrc3Log.nat64(stored)), ("expiry", Icrc3Log.nat64(expiry)), ("lock_end", Icrc3Log.nat64(lock_end)),
    ], switch (after) {
      case (?i) {
        Array.append<(Text, T3.Value)>([("dissolve_delay", Icrc3Log.nat64(i.delay))],
          switch (i.dissolving_until) { case (?u) [("dissolving_until", Icrc3Log.nat64(u))]; case null [] })
      };
      case null [];
    }));
    log_info(caller, correlation_id, "Lock " # Nat.toText(lock_id) # ": " # btype # ", expiry " # debug_show(stored) # " -> " # debug_show(expiry));
    switch (lock_state_impl(lock_id)) { case (?st) #Ok(st); case null #Err(#NotFound) };
  };

  /// Start dissolving: allowed once the lock period has ended, for a lock with a delay.
  public shared ({ caller }) func start_dissolving(lock_id : T.LockId) : async T.LockOpResult {
    change_lock<system>(caller, lock_id, #Start, get_next_correlation_id());
  };

  /// Stop dissolving: the time left becomes the delay again.
  public shared ({ caller }) func stop_dissolving(lock_id : T.LockId) : async T.LockOpResult {
    change_lock<system>(caller, lock_id, #Stop, get_next_correlation_id());
  };

  /// Add to the dissolve delay (a lock without one gets one). While dissolving, the end moves
  /// out by the same amount. Lock period + delay stay within the max lock length.
  public shared ({ caller }) func increase_dissolve_delay(lock_id : T.LockId, additional_ns : Nat64) : async T.LockOpResult {
    change_lock<system>(caller, lock_id, #Increase(additional_ns), get_next_correlation_id());
  };

  /// Move the end of the lock period out, for token and position locks. Not while dissolving.
  public shared ({ caller }) func extend_lock(lock_id : T.LockId, new_lock_end : Expiry) : async T.LockOpResult {
    change_lock<system>(caller, lock_id, #Extend(new_lock_end), get_next_correlation_id());
  };

  public query func get_lock_limits() : async T.LockLimits {
    { min_lock_length_ns; max_lock_length_ns }
  };

  public query func get_lock_state(lock_id : T.LockId) : async ?T.LockState { lock_state_impl(lock_id) };

  public query func get_lock_states(lock_ids : [T.LockId]) : async [?T.LockState] {
    if (lock_ids.size() > 100) { Debug.trap("At most 100 lock ids per call") };
    Array.map<T.LockId, ?T.LockState>(lock_ids, lock_state_impl);
  };

  /// Locks in ascending id order, filtered by owner, ledger, pool and kind, paged by the last
  /// id seen. Archived (unlocked and cleared) locks only when asked for.
  public query func get_lock_states_page(q : T.LockPageQuery) : async [T.LockState] {
    let take = switch (q.take) { case (?t) Nat.min(t, 500); case null 100 };
    let after = func(id : T.LockId) : Bool { switch (q.prev) { case (?p) id > p; case null true } };
    let ownerOk = func(o : Principal) : Bool { switch (q.owner) { case (?x) x == o; case null true } };
    let want = func(k : T.LockType) : Bool { switch (q.kind) { case (?x) x == k; case null true } };
    let statusOk = func(st : T.LockState) : Bool {
      switch (q.status) { case (?#Active) (not st.archived and st.locked); case (?#Expired) (st.archived or not st.locked); case null true };
    };
    let tokenOk = func(st : T.LockState) : Bool {
      switch (q.token) {
        case (?t) { st.ledger == ?t or st.token0 == ?t or st.token1 == ?t };
        case null true;
      };
    };
    var out = List.nil<T.LockState>();
    if (want(#TokenLock) and q.swap_canister_id == null) {
      let ledgerOk = func(l : TokenType) : Bool { switch (q.ledger) { case (?x) x == l; case null true } };
      for ((owner, m) in state.principal_token_locks.entries()) {
        if (ownerOk(owner)) {
          for ((ledger, locks) in m.entries()) {
            if (ledgerOk(ledger)) {
              for (lock in List.toIter(locks)) { if (after(lock.lock_id)) { out := List.push(token_lock_state(owner, ledger, lock, false), out) } };
            };
          };
        };
      };
      if (q.include_archived) {
        for ((id, a) in archived_token_locks.entries()) {
          if (after(id) and ownerOk(a.owner) and ledgerOk(a.token_type)) { out := List.push(token_lock_state(a.owner, a.token_type, a.lock, true), out) };
        };
      };
    };
    if (want(#PositionLock) and q.ledger == null) {
      let swapOk = func(sw : T.SwapCanisterId) : Bool { switch (q.swap_canister_id) { case (?x) x == sw; case null true } };
      for ((owner, m) in state.principal_position_locks.entries()) {
        if (ownerOk(owner)) {
          for ((swap, locks) in m.entries()) {
            if (swapOk(swap)) {
              for (lock in List.toIter(locks)) { if (after(lock.lock_id)) { out := List.push(position_lock_state(owner, swap, lock, false), out) } };
            };
          };
        };
      };
      if (q.include_archived) {
        for ((id, a) in archived_position_locks.entries()) {
          if (after(id) and ownerOk(a.owner) and swapOk(a.swap_canister_id)) { out := List.push(position_lock_state(a.owner, a.swap_canister_id, a.lock, true), out) };
        };
      };
    };
    let sorted = Array.sort<T.LockState>(Array.filter<T.LockState>(List.toArray(out), func(st) { statusOk(st) and tokenOk(st) }), func(a, b) { Nat.compare(a.lock_id, b.lock_id) });
    if (sorted.size() <= take) { sorted } else { Array.tabulate<T.LockState>(take, func(i) { sorted[i] }) };
  };

  ////////////////
  // LP locks as NFTs: ICRC-7 with ICRC-37 (spec/sneed_lock_v2.md, sections 2 and 3)
  ////////////////

  private func nft_label(tid : Nat) : ?Blob { Map.get(nft_labels, nhash, tid) };

  private func set_nft_label(tid : Nat, sub : ?Blob) {
    switch (N.normSub(sub)) { case (?b) Map.set(nft_labels, nhash, tid, b); case null Map.delete(nft_labels, nhash, tid) };
  };

  /// The account holding an NFT: its position's only claimant, with the label. Null when the
  /// token does not exist (or, defensively, when the position has no single claimant).
  private func nft_owner(tid : Nat) : ?N.Account {
    switch (Map.get(nft_tokens, nhash, tid)) {
      case null {
        // a live token lock (exactly one record: none = archived or never, two = a transfer
        // with an unknown outcome awaiting reconciliation)
        if (not token_nfts_activated) { return null };
        let r = token_lock_records_indexed(tid);
        if (r.size() == 1) ?{ owner = r[0].0; subaccount = nft_label(tid) } else null;
      };
      case (?p) {
        let c = position_claimants(p.swap, p.position_id);
        if (c.size() == 1) ?{ owner = c[0]; subaccount = nft_label(tid) } else null;
      };
    };
  };

  private func acct(a : N.Account) : T3.Value { Icrc3Log.account(a.owner, N.normSub(a.subaccount)) };

  private func nft_mint<system>(tid : Nat, swap : Principal, position_id : Nat, owner : Principal, why : Text) {
    Map.set(nft_tokens, nhash, tid, { swap; position_id; minted_at = NowAsNat64() } : N.Position);
    Map.set(nft_by_position, thash, position_key(swap, position_id), tid);
    ignore icrc3_add_i<system>("7mint", [
      ("tid", #Nat(tid)), ("to", Icrc3Log.account(owner, null)),
      ("meta", #Map([("sneedlock:kind", #Text("position")), ("sneedlock:swap", Icrc3Log.principal(swap)), ("sneedlock:position_id", #Nat(position_id)), ("sneedlock:minted_by", #Text(why))])),
    ]);
  };

  private func nft_burn<system>(tid : Nat, from : N.Account) {
    switch (Map.get(nft_tokens, nhash, tid)) {
      case (?p) { Map.delete(nft_by_position, thash, position_key(p.swap, p.position_id)) };
      case null {};
    };
    Map.delete(nft_tokens, nhash, tid);
    Map.delete(nft_labels, nhash, tid);
    Map.delete(nft_token_approvals, nhash, tid);
    ignore icrc3_add_i<system>("7burn", [("tid", #Nat(tid)), ("from", acct(from))]);
  };

  /// After the claim and lock record have moved (or only the label changes): the label, the
  /// token's approvals (cleared, as ICRC-37 requires), the block. Answers the block index.
  private func nft_after_move<system>(tid : Nat, from : N.Account, to : N.Account, spender : ?N.Account, memo : ?Blob, ts : ?Nat64) : Nat {
    set_nft_label(tid, to.subaccount);
    Map.delete(nft_token_approvals, nhash, tid);
    let base : [(Text, T3.Value)] = [("tid", #Nat(tid)), ("from", acct(from)), ("to", acct(to))];
    let extra = Array.append<(Text, T3.Value)>(
      switch (memo) { case (?m) [("memo", #Blob(m))]; case null [] },
      switch (ts) { case (?t) [("ts", Icrc3Log.nat64(t))]; case null [] });
    switch (spender) {
      case (?sp) icrc3_add_i<system>("37xfer", Array.append(Array.append(base, [("spender", acct(sp))]), extra));
      case null icrc3_add_i<system>("7xfer", Array.append(base, extra));
    };
  };

  /// Once: an NFT for every position held here that has been locked at least once, with the
  /// id of its first lock. Runs after the ICRC-3 history import so the log reads in order.
  private func activate_nfts<system>() {
    if (nft_activated or not icrc3.history_imported) { return };
    nft_activated := true;
    let first = Map.new<Text, Nat>(); // position -> lowest lock id
    let ledgers = Map.new<Principal, ()>();
    func note(swap : Principal, l : T.PositionLock) {
      let k = position_key(swap, l.position_id);
      switch (Map.get(first, thash, k)) { case (?id) { if (l.lock_id < id) Map.set(first, thash, k, l.lock_id) }; case null Map.set(first, thash, k, l.lock_id) };
      Map.set(ledgers, phash, l.token0, ()); Map.set(ledgers, phash, l.token1, ());
    };
    for ((_, swaps) in state.principal_position_locks.entries()) {
      for ((swap, locks) in swaps.entries()) { for (l in List.toIter(locks)) note(swap, l) };
    };
    for (a in archived_position_locks.vals()) { note(a.swap_canister_id, a.lock) };
    let minted = Map.new<Nat, ()>();
    for ((owner, swaps) in state.principal_position_ownerships.entries()) {
      for ((swap, ids) in swaps.entries()) {
        for (position_id in List.toIter(ids)) {
          let k = position_key(swap, position_id);
          switch (Map.get(first, thash, k)) {
            case (?tid) {
              if (not Map.has(nft_by_position, thash, k) and not Map.has(minted, nhash, tid) and position_claimants(swap, position_id).size() == 1) {
                nft_mint<system>(tid, swap, position_id, owner, "activation");
                Map.set(minted, nhash, tid, ());
              };
            };
            case null {};
          };
        };
      };
    };
    schedule_symbol_fill<system>(Iter.toArray(Map.keys(ledgers)));
  };

  /// Ledger symbols for NFT names and cards, fetched once per ledger, off the caller's path.
  private func schedule_symbol_fill<system>(ledgers : [Principal]) {
    let missing = Array.filter<Principal>(ledgers, func(l) { not Map.has(ledger_symbols, phash, l) });
    if (missing.size() == 0) { return };
    ignore Timer.setTimer<system>(#seconds 0, func() : async () {
      for (l in missing.vals()) {
        if (not Map.has(ledger_symbols, phash, l)) {
          try {
            let ledger = actor (Principal.toText(l)) : actor {
              icrc1_symbol : shared query () -> async Text;
              icrc1_decimals : shared query () -> async Nat8;
              icrc1_fee : shared query () -> async Nat;
            };
            let sym = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) ledger.icrc1_symbol();
            if (sym.size() > 0 and sym.size() <= 32) { Map.set(ledger_symbols, phash, l, sym) };
            Map.set(ledger_decimals, phash, l, await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) ledger.icrc1_decimals());
            Map.set(ledger_fees, phash, l, await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) ledger.icrc1_fee());
          } catch (_) {};
        };
      };
    });
  };

  private func symbol_of(l : Principal) : Text {
    switch (Map.get(ledger_symbols, phash, l)) { case (?s) s; case null { let t = Principal.toText(l); if (t.size() > 5) Text.join("", Iter.fromArray([trimText(t, 5)])) else t } };
  };

  private func trimText(t : Text, n : Nat) : Text {
    var out = ""; var i = 0;
    for (c in t.chars()) { if (i < n) { out := out # Text.fromChar(c) }; i += 1 };
    out;
  };

  /// The position's current lock record (whoever's), if any.
  private func current_position_lock(swap : Principal, position_id : Nat) : ?T.PositionLock {
    for (owner in state.principal_position_locks.keys()) {
      switch (get_position_lock(owner, swap, position_id)) { case (?l) { return ?l }; case null {} };
    };
    null;
  };

  private func nft_metadata(tid : Nat) : ?[(Text, N.Value)] {
    let p = switch (Map.get(nft_tokens, nhash, tid)) { case (?p) p; case null { return token_nft_metadata(tid) } };
    let lock = current_position_lock(p.swap, p.position_id);
    let (t0, t1) = switch (lock) {
      case (?l) (?l.token0, ?l.token1);
      case null {
        // an expired lock may have been archived; its tokens are still the position's
        var found : (?Principal, ?Principal) = (null, null);
        for (a in archived_position_locks.vals()) {
          if (a.swap_canister_id == p.swap and a.lock.position_id == p.position_id) { found := (?a.lock.token0, ?a.lock.token1) };
        };
        found;
      };
    };
    let pair = switch (t0, t1) { case (?a, ?b) symbol_of(a) # "/" # symbol_of(b); case _ "ICPSwap" };
    let now = NowAsNat64();
    let st : ?T.LockState = switch (lock) { case (?l) ?position_lock_state(Option.get(nft_owner(tid), { owner = this_canister_id(); subaccount = null }).owner, p.swap, l, false); case null null };
    let status = switch (st) {
      case (?s) {
        if (not s.locked) "Unlocked"
        else if (s.dissolve_delay > 0 and s.dissolving_until == null) "Locked until dissolved"
        else "Locked until " # dateText(s.expiry);
      };
      case null "Unlocked";
    };
    let name = pair # " LP lock";
    let b = Buffer.Buffer<(Text, N.Value)>(20);
    b.add(("icrc7:name", #Text(name)));
    b.add(("icrc7:description", #Text("An ICPSwap " # pair # " liquidity position (#" # Nat.toText(p.position_id) # ") held by Sneed Lock. Whoever holds this NFT owns the position and its lock, and collects the position's fees, including any not yet claimed.")));
    b.add(("icrc7:image", #Text(N.card(pair, "LP position #" # Nat.toText(p.position_id), status, tid))));
    b.add(("sneedlock:kind", #Text("position")));
    b.add(("sneedlock:swap", #Text(Principal.toText(p.swap))));
    b.add(("sneedlock:position_id", #Nat(p.position_id)));
    switch (t0, t1) { case (?a, ?b2) { b.add(("sneedlock:token0", #Text(Principal.toText(a)))); b.add(("sneedlock:token1", #Text(Principal.toText(b2)))) }; case _ {} };
    switch (lock) { case (?l) { b.add(("sneedlock:lock_id", #Nat(l.lock_id))); b.add(("sneedlock:dex", #Nat(l.dex))) }; case null {} };
    switch (st) {
      case (?s) {
        b.add(("sneedlock:lock_end", #Nat(Nat64.toNat(s.lock_end))));
        b.add(("sneedlock:dissolve_delay", #Nat(Nat64.toNat(s.dissolve_delay))));
        switch (s.dissolving_until) { case (?u) b.add(("sneedlock:dissolving_until", #Nat(Nat64.toNat(u)))); case null {} };
        b.add(("sneedlock:earliest_unlock", #Nat(Nat64.toNat(s.earliest_unlock))));
        b.add(("sneedlock:locked", #Text(if (s.locked) "true" else "false")));
      };
      case null { b.add(("sneedlock:locked", #Text("false"))) };
    };
    b.add(("sneedlock:minted_at", #Nat(Nat64.toNat(p.minted_at))));
    ignore now;
    ?Buffer.toArray(b);
  };

  /// "2027-01-31" for a time in ns (UTC).
  private func dateText(ns : Nat64) : Text {
    let days = Nat64.toNat(ns / 86_400_000_000_000);
    // civil-from-days (Howard Hinnant), for days since 1970-01-01
    let z : Int = days + 719_468;
    let era : Int = (if (z >= 0) z else z - 146_096) / 146_097;
    let doe : Int = z - era * 146_097;
    let yoe : Int = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y : Int = yoe + era * 400;
    let doy : Int = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp : Int = (5 * doy + 2) / 153;
    let d : Int = doy - (153 * mp + 2) / 5 + 1;
    let m : Int = if (mp < 10) mp + 3 else mp - 9;
    let year : Int = if (m <= 2) y + 1 else y;
    func two(n : Int) : Text { if (n < 10) "0" # Int.toText(n) else Int.toText(n) };
    Int.toText(year) # "-" # two(m) # "-" # two(d);
  };

  /// Drops dedup entries older than the transaction window.
  private func prune_recent(now : Nat64) {
    let old = Buffer.Buffer<Text>(0);
    for ((k, (t, _)) in Map.entries(nft_recent)) {
      if (Nat64.toNat(t) + Nat64.toNat(N.TX_WINDOW_NS) + Nat64.toNat(N.DRIFT_NS) < Nat64.toNat(now)) old.add(k);
    };
    for (k in old.vals()) Map.delete(nft_recent, thash, k);
  };

  private func token_approved(spender : N.Account, owner : N.Account, tid : Nat, now : Nat64) : Bool {
    switch (Map.get(nft_token_approvals, nhash, tid)) {
      case (?l) { for (a in l.vals()) { if (N.sameAccount(a.spender, spender) and N.notExpired(a, now)) return true } };
      case null {};
    };
    switch (Map.get(nft_collection_approvals, thash, N.accountKey(owner))) {
      case (?l) { for (a in l.vals()) { if (N.sameAccount(a.spender, spender) and N.notExpired(a, now)) return true } };
      case null {};
    };
    false;
  };

  /// Why an NFT cannot move right now, if it cannot: a withdrawal of the position, or a fee
  /// claim / liquidity addition on its pool, is awaiting the pool. (Fees being claimed go to
  /// the owner who claimed them; a sale should not race that.)
  private func nft_busy(tid : Nat) : ?Text {
    switch (Map.get(nft_tokens, nhash, tid)) {
      case (?p) {
        if (Map.has(positions_in_flight, thash, position_key(p.swap, p.position_id))) { return ?"A withdrawal of this position is in progress" };
        if (is_pool_op_locked(p.swap)) { return ?"A fee claim or liquidity addition on this pool is in progress; try again shortly" };
      };
      case null {};
    };
    null;
  };

  /// Moves an NFT whose checks have passed: claim and lock record to the new principal (when
  /// it changes), then label, approvals and block. Synchronous.
  private func nft_transfer_now<system>(caller : Principal, tid : Nat, from : N.Account, to : N.Account, spender : ?N.Account, memo : ?Blob, ts : ?Nat64) : Nat {
    let p = switch (Map.get(nft_tokens, nhash, tid)) { case (?p) p; case null { Debug.trap("nft_transfer_now: no token") } };
    if (from.owner != to.owner) {
      ignore move_position<system>(caller, get_next_correlation_id(), from.owner, to.owner, p.swap, p.position_id);
    };
    nft_after_move<system>(tid, from, to, spender, memo, ts);
  };

  // ---- token locks as NFTs (spec section 4) ----

  private func token_nft_mint<system>(lock_id : Nat, owner : Principal, ledger : Principal, why : Text) {
    ignore icrc3_add_i<system>("7mint", [
      ("tid", #Nat(lock_id)), ("to", Icrc3Log.account(owner, null)),
      ("meta", #Map([("sneedlock:kind", #Text("token")), ("sneedlock:ledger", Icrc3Log.principal(ledger)), ("sneedlock:minted_by", #Text(why))])),
    ]);
  };

  /// Once: an NFT for every live token lock. Runs after the ICRC-3 history import.
  private func activate_token_nfts<system>() {
    if (token_nfts_activated or not icrc3.history_imported) { return };
    token_nfts_activated := true;
    let seen = Map.new<Nat, ()>();
    let ledgers = Map.new<Principal, ()>();
    let all = Array.sort<T.FullyQualifiedLock>(get_fully_qualified_locks(), func(a, b) { Nat.compare(a.2.lock_id, b.2.lock_id) });
    for ((owner, ledger, lock) in all.vals()) {
      if (not Map.has(seen, nhash, lock.lock_id) and token_lock_records(lock.lock_id).size() == 1) {
        token_nft_mint<system>(lock.lock_id, owner, ledger, "activation");
        Map.set(seen, nhash, lock.lock_id, ());
      };
      Map.set(ledgers, phash, ledger, ());
    };
    schedule_symbol_fill<system>(Iter.toArray(Map.keys(ledgers)));
  };

  /// "1,234.5" for an amount in base units.
  private func amount_text(amount : Nat, decimals : Nat) : Text {
    var unit = 1;
    var i = 0;
    while (i < decimals) { unit *= 10; i += 1 };
    let whole = amount / unit;
    var frac = amount % unit;
    // whole part with thousands separators
    let w = Nat.toText(whole);
    var grouped = "";
    var n = 0;
    let chars = Iter.toArray(w.chars());
    var k = chars.size();
    while (k > 0) {
      k -= 1;
      grouped := Text.fromChar(chars[k]) # grouped;
      n += 1;
      if (n % 3 == 0 and k > 0) { grouped := "," # grouped };
    };
    if (frac == 0 or decimals == 0) { return grouped };
    // up to 4 decimals, trailing zeros trimmed
    var digits = decimals;
    while (digits > 4) { frac /= 10; digits -= 1 };
    if (frac == 0) { return grouped };
    var f = Nat.toText(frac);
    while (f.size() < digits) { f := "0" # f };
    var trimmed = Iter.toArray(f.chars());
    var len = trimmed.size();
    while (len > 0 and trimmed[len - 1] == '0') { len -= 1 };
    grouped # "." # Text.fromIter(Iter.fromArray(Array.tabulate<Char>(len, func(j) { trimmed[j] })));
  };

  private func token_nft_metadata(tid : Nat) : ?[(Text, N.Value)] {
    if (not token_nfts_activated) { return null };
    let r = token_lock_records(tid);
    if (r.size() != 1) { return null };
    let (owner, ledger, lock) = r[0];
    let st = token_lock_state(owner, ledger, lock, false);
    let sym = symbol_of(ledger);
    let amount = switch (Map.get(ledger_decimals, phash, ledger)) {
      case (?d) amount_text(lock.amount, Nat8.toNat(d)) # " " # sym;
      case null Nat.toText(lock.amount) # " base units of " # sym;
    };
    let status = if (not st.locked) "Unlocked"
      else if (st.dissolve_delay > 0 and st.dissolving_until == null) "Locked until dissolved"
      else "Locked until " # dateText(st.expiry);
    let b = Buffer.Buffer<(Text, N.Value)>(20);
    b.add(("icrc7:name", #Text(amount # " lock")));
    b.add(("icrc7:description", #Text(amount # " locked in Sneed Lock. Whoever holds this NFT owns the lock and receives the tokens once it unlocks. Moving it costs one ledger fee, paid from the owner's free balance in Sneed Lock or from the lock's gas account, which anyone can top up.")));
    b.add(("icrc7:image", #Text(N.card(amount, "Token lock", status, tid))));
    b.add(("sneedlock:kind", #Text("token")));
    b.add(("sneedlock:ledger", #Text(Principal.toText(ledger))));
    b.add(("sneedlock:amount", #Nat(lock.amount)));
    b.add(("sneedlock:lock_id", #Nat(tid)));
    b.add(("sneedlock:lock_end", #Nat(Nat64.toNat(st.lock_end))));
    b.add(("sneedlock:dissolve_delay", #Nat(Nat64.toNat(st.dissolve_delay))));
    switch (st.dissolving_until) { case (?u) b.add(("sneedlock:dissolving_until", #Nat(Nat64.toNat(u)))); case null {} };
    b.add(("sneedlock:earliest_unlock", #Nat(Nat64.toNat(st.earliest_unlock))));
    b.add(("sneedlock:locked", #Text(if (st.locked) "true" else "false")));
    b.add(("sneedlock:gas_owner", #Text(Principal.toText(this_canister_id()))));
    b.add(("sneedlock:gas_subaccount", #Blob(gas_subaccount(tid))));
    switch (Map.get(ledger_fees, phash, ledger)) { case (?f) b.add(("sneedlock:transfer_fee", #Nat(f))); case null {} };
    ?Buffer.toArray(b);
  };

  /// A token lock's gas tank: the account anyone can fund, its ledger and the last seen fee.
  /// Null for ids that are not token locks (live or archived).
  public query func get_lock_gas(lock_id : T.LockId) : async ?{ account : T.Account; ledger : Principal; transfer_fee : ?Nat } {
    let ledger = switch (token_lock_records(lock_id)) {
      case (r) {
        if (r.size() > 0) r[0].1 else switch (archived_token_locks.get(lock_id)) { case (?a) a.token_type; case null { return null } };
      };
    };
    ?{ account = { owner = this_canister_id(); subaccount = ?gas_subaccount(lock_id) }; ledger; transfer_fee = Map.get(ledger_fees, phash, ledger) };
  };

  /// The lock's owner (the last owner once archived) takes the gas back: the tank's balance less
  /// one ledger fee goes to `to`. Answers the ledger block index.
  public shared ({ caller }) func withdraw_lock_gas(lock_id : T.LockId, to : T.Account) : async { #Ok : Nat; #Err : Text } {
    let correlation_id = get_next_correlation_id();
    let (owner, ledger) = switch (token_lock_records(lock_id)) {
      case (r) {
        if (r.size() == 1) (r[0].0, r[0].1)
        else if (r.size() > 1) { return #Err("A transfer of this lock is awaiting reconciliation") }
        else switch (archived_token_locks.get(lock_id)) { case (?a) (a.owner, a.token_type); case null { return #Err("No such token lock") } };
      };
    };
    if (owner != caller) { return #Err("Only the lock's owner can take its gas back") };
    if (is_token_op_locked(owner) or Map.has(lock_ids_in_flight, nhash, lock_id)) { return #Err("A token operation is in progress; try again shortly") };
    lock_token_op(owner);
    try {
      let l = actor (Principal.toText(ledger)) : actor {
        icrc1_balance_of : shared query (T.Account) -> async Nat;
        icrc1_fee : shared query () -> async Nat;
        icrc1_transfer : shared (TransferArgs) -> async T.TransferResult;
      };
      let tank : T.Account = { owner = this_canister_id(); subaccount = ?gas_subaccount(lock_id) };
      let balance = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) l.icrc1_balance_of(tank);
      let fee = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) l.icrc1_fee();
      Map.set(ledger_fees, phash, ledger, fee);
      if (balance <= fee) { return #Err("The gas tank holds " # Nat.toText(balance) # ", not more than one ledger fee (" # Nat.toText(fee) # ")") };
      switch (await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) l.icrc1_transfer({ from_subaccount = ?gas_subaccount(lock_id); to; amount = balance - fee; fee = ?fee; memo = null; created_at_time = null })) {
        case (#Ok(i)) {
          icrc3_add<system>("sneedlock_gas_withdraw", [
            ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("lock_id", #Nat(lock_id)), ("ledger", Icrc3Log.principal(ledger)),
            ("amount", #Nat(balance - fee)), ("to", Icrc3Log.account(to.owner, to.subaccount)), ("ledger_tx", #Nat(i)),
          ]);
          #Ok(i);
        };
        case (#Err(e)) { #Err("The ledger refused: " # debug_show(e)) };
      };
    } catch (e) {
      #Err("The ledger call failed: " # Error.message(e));
    } finally {
      unlock_token_op(owner);
    };
  };

  /// One NFT move whose authorisation has been checked (the owner, or an approved spender):
  /// positions synchronously, token locks through token_lock_move (a ledger transfer, gas).
  private func nft_move_one(caller : Principal, tid : Nat, owner : N.Account, to : N.Account, spender : ?N.Account, memo : ?Blob, ts : ?Nat64) : async* N.TransferResult {
    switch (Map.get(nft_tokens, nhash, tid)) {
      case (?_) {
        switch (nft_busy(tid)) { case (?why) { return #Err(#GenericError({ error_code = 3; message = why })) }; case null {} };
        #Ok(nft_transfer_now<system>(caller, tid, owner, to, spender, memo, ts));
      };
      case null {
        let r = token_lock_records(tid);
        if (r.size() != 1) { return #Err(#NonExistingTokenId) };
        let (_, ledger, lock) = r[0];
        if (lock.expiry <= NowAsNat64()) { return #Err(#GenericError({ error_code = 8; message = "The lock has unlocked; it can no longer be transferred" })) };
        if (is_token_op_locked(owner.owner) or Map.has(lock_ids_in_flight, nhash, tid)) {
          return #Err(#GenericError({ error_code = 3; message = "A token operation of the owner is in progress; try again shortly" }));
        };
        // Between two accounts of one principal only the label changes: no ledger call, no gas.
        if (owner.owner == to.owner) { return #Ok(nft_after_move<system>(tid, owner, to, spender, memo, ts)) };
        switch (await* token_lock_move(caller, owner.owner, to.owner, ledger, tid, get_next_correlation_id(), true, (owner.subaccount, to.subaccount))) {
          case (#ok(_)) { #Ok(nft_after_move<system>(tid, owner, to, spender, memo, ts)) };
          case (#err(e)) { #Err(#GenericError({ error_code = e.code; message = e.message })) };
        };
      };
    };
  };

  // ---- ICRC-7: collection ----
  transient let NFT_NAME = "Sneed Lock";
  transient let NFT_SYMBOL = "SLOCK";
  transient let NFT_DESCRIPTION = "Locks held by Sneed Lock: locked ICPSwap liquidity positions and locked tokens. Each NFT is one lock; whoever holds it owns the lock and what it holds.";

  public query func icrc7_collection_metadata() : async [(Text, N.Value)] {
    let supply = nft_ids_sorted().size();
    [
      ("icrc7:name", #Text(NFT_NAME)), ("icrc7:symbol", #Text(NFT_SYMBOL)), ("icrc7:description", #Text(NFT_DESCRIPTION)),
      ("icrc7:total_supply", #Nat(supply)),
      ("icrc7:max_query_batch_size", #Nat(N.MAX_QUERY_BATCH)), ("icrc7:max_update_batch_size", #Nat(N.MAX_UPDATE_BATCH)),
      ("icrc7:default_take_value", #Nat(N.DEFAULT_TAKE)), ("icrc7:max_take_value", #Nat(N.MAX_TAKE)), ("icrc7:max_memo_size", #Nat(N.MAX_MEMO)),
      ("icrc7:atomic_batch_transfers", #Text("false")),
      ("icrc7:tx_window", #Nat(Nat64.toNat(N.TX_WINDOW_NS / 1_000_000_000))), ("icrc7:permitted_drift", #Nat(Nat64.toNat(N.DRIFT_NS / 1_000_000_000))),
      ("icrc37:max_approvals_per_token_or_collection", #Nat(N.MAX_APPROVALS)), ("icrc37:max_revoke_approvals", #Nat(N.MAX_REVOKE)),
    ];
  };
  public query func icrc7_name() : async Text { NFT_NAME };
  public query func icrc7_symbol() : async Text { NFT_SYMBOL };
  public query func icrc7_description() : async ?Text { ?NFT_DESCRIPTION };
  public query func icrc7_logo() : async ?Text { null };
  public query func icrc7_total_supply() : async Nat { nft_ids_sorted().size() };
  public query func icrc7_supply_cap() : async ?Nat { null };
  public query func icrc7_max_query_batch_size() : async ?Nat { ?N.MAX_QUERY_BATCH };
  public query func icrc7_max_update_batch_size() : async ?Nat { ?N.MAX_UPDATE_BATCH };
  public query func icrc7_default_take_value() : async ?Nat { ?N.DEFAULT_TAKE };
  public query func icrc7_max_take_value() : async ?Nat { ?N.MAX_TAKE };
  public query func icrc7_max_memo_size() : async ?Nat { ?N.MAX_MEMO };
  public query func icrc7_atomic_batch_transfers() : async ?Bool { ?false };
  public query func icrc7_tx_window() : async ?Nat { ?Nat64.toNat(N.TX_WINDOW_NS / 1_000_000_000) };
  public query func icrc7_permitted_drift() : async ?Nat { ?Nat64.toNat(N.DRIFT_NS / 1_000_000_000) };

  // ---- ICRC-7: tokens ----
  public query func icrc7_token_metadata(ids : [Nat]) : async [?[(Text, N.Value)]] {
    if (ids.size() > N.MAX_QUERY_BATCH) { Debug.trap("too many token ids") };
    Array.map<Nat, ?[(Text, N.Value)]>(ids, nft_metadata);
  };
  public query func icrc7_owner_of(ids : [Nat]) : async [?N.Account] {
    if (ids.size() > N.MAX_QUERY_BATCH) { Debug.trap("too many token ids") };
    Array.map<Nat, ?N.Account>(ids, nft_owner);
  };
  private func nft_ids_sorted() : [Nat] {
    let ids = Map.new<Nat, ()>();
    for (k in Map.keys(nft_tokens)) Map.set(ids, nhash, k, ());
    if (token_nfts_activated) {
      for ((_, m) in state.principal_token_locks.entries()) {
        for ((_, locks) in m.entries()) { for (l in List.toIter(locks)) Map.set(ids, nhash, l.lock_id, ()) };
      };
    };
    Array.sort<Nat>(Iter.toArray(Map.keys(ids)), Nat.compare);
  };
  /// The NFTs `a` holds, ascending: the same as filtering nft_ids_sorted() by nft_owner, but read
  /// from the owner's own records (its token locks and claimed positions) instead of checking every
  /// NFT against every lock (spec/paging_audit.md S15).
  private func nft_ids_of(a : N.Account) : [Nat] {
    let ids = Map.new<Nat, ()>();
    if (token_nfts_activated) {
      switch (state.principal_token_locks.get(a.owner)) {
        case (?m) { for ((_, locks) in m.entries()) { for (l in List.toIter(locks)) Map.set(ids, nhash, l.lock_id, ()) } };
        case null {};
      };
    };
    switch (state.principal_position_ownerships.get(a.owner)) {
      case (?m) {
        for ((swap, pids) in m.entries()) {
          for (pid in List.toIter(pids)) {
            switch (Map.get(nft_by_position, thash, position_key(swap, pid))) { case (?t) Map.set(ids, nhash, t, ()); case null {} };
          };
        };
      };
      case null {};
    };
    let sorted = Array.sort<Nat>(Iter.toArray(Map.keys(ids)), Nat.compare);
    Array.filter<Nat>(sorted, func(tid) { switch (nft_owner(tid)) { case (?o) N.sameAccount(o, a); case null false } });
  };
  public query func icrc7_balance_of(accounts : [N.Account]) : async [Nat] {
    if (accounts.size() > N.MAX_QUERY_BATCH) { Debug.trap("too many accounts") };
    Array.map<N.Account, Nat>(accounts, func(a) { nft_ids_of(a).size() });
  };
  public query func icrc7_tokens(prev : ?Nat, take : ?Nat) : async [Nat] { N.page(nft_ids_sorted(), prev, take) };
  public query func icrc7_tokens_of(account : N.Account, prev : ?Nat, take : ?Nat) : async [Nat] { N.page(nft_ids_of(account), prev, take) };

  // ---- ICRC-7: transfer ----
  public shared ({ caller }) func icrc7_transfer(args : [N.TransferArg]) : async [?N.TransferResult] {
    if (args.size() > N.MAX_UPDATE_BATCH) { return [?#Err(#GenericBatchError({ error_code = 1; message = "At most " # Nat.toText(N.MAX_UPDATE_BATCH) # " transfers per call" }))] };
    let out = Buffer.Buffer<?N.TransferResult>(args.size());
    for (a in args.vals()) {
      // each item is checked just before it runs: an earlier item of the batch may have awaited a ledger
      let now = NowAsNat64();
      prune_recent(now);
      let res : N.TransferResult = label item : N.TransferResult {
        switch (a.memo) { case (?m) { if (m.size() > N.MAX_MEMO) { break item(#Err(#GenericError({ error_code = 2; message = "Memo longer than " # Nat.toText(N.MAX_MEMO) # " bytes" }))) } }; case null {} };
        switch (N.checkTime(a.created_at_time, now)) { case (?#TooOld) { break item(#Err(#TooOld)) }; case (?#CreatedInFuture(x)) { break item(#Err(#CreatedInFuture(x))) }; case null {} };
        if (not N.validSub(a.from_subaccount)) { break item(#Err(#Unauthorized)) };
        if (Principal.isAnonymous(a.to.owner) or not N.validSub(a.to.subaccount)) { break item(#Err(#InvalidRecipient)) };
        let owner = switch (nft_owner(a.token_id)) { case (?o) o; case null { break item(#Err(#NonExistingTokenId)) } };
        let from : N.Account = { owner = caller; subaccount = a.from_subaccount };
        if (not N.sameAccount(owner, from)) { break item(#Err(#Unauthorized)) };
        if (N.sameAccount(owner, a.to)) { break item(#Err(#InvalidRecipient)) };
        let key = "7xfer|" # Principal.toText(caller) # "|" # debug_show(a);
        switch (a.created_at_time) {
          case (?_) { switch (Map.get(nft_recent, thash, key)) { case (?(_, i)) { break item(#Err(#Duplicate({ duplicate_of = i }))) }; case null {} } };
          case null {};
        };
        let r = await* nft_move_one(caller, a.token_id, owner, a.to, null, a.memo, a.created_at_time);
        switch (r, a.created_at_time) { case (#Ok(i), ?t) Map.set(nft_recent, thash, key, (t, i)); case _ {} };
        r;
      };
      out.add(?res);
    };
    Buffer.toArray(out);
  };


  // ---- ICRC-37: approvals ----
  public query func icrc37_metadata() : async [(Text, N.Value)] {
    [("icrc37:max_approvals_per_token_or_collection", #Nat(N.MAX_APPROVALS)), ("icrc37:max_revoke_approvals", #Nat(N.MAX_REVOKE))];
  };
  public query func icrc37_max_approvals_per_token_or_collection() : async ?Nat { ?N.MAX_APPROVALS };
  public query func icrc37_max_revoke_approvals() : async ?Nat { ?N.MAX_REVOKE };

  public shared ({ caller }) func icrc37_approve_tokens(args : [N.ApproveTokenArg]) : async [?N.ApproveTokenResult] {
    if (args.size() > N.MAX_UPDATE_BATCH) { return [?#Err(#GenericBatchError({ error_code = 1; message = "At most " # Nat.toText(N.MAX_UPDATE_BATCH) # " approvals per call" }))] };
    let now = NowAsNat64();
    // a named <system> function and a loop, not Array.map: appending log blocks needs the system capability
    func approveOne<system>(a : N.ApproveTokenArg) : ?N.ApproveTokenResult {
      let i = a.approval_info;
      switch (N.checkTime(?i.created_at_time, now)) { case (?#TooOld) { return ?#Err(#TooOld) }; case (?#CreatedInFuture(x)) { return ?#Err(#CreatedInFuture(x)) }; case null {} };
      switch (i.memo) { case (?m) { if (m.size() > N.MAX_MEMO) { return ?#Err(#GenericError({ error_code = 2; message = "Memo too long" })) } }; case null {} };
      switch (i.expires_at) { case (?e) { if (e <= now) { return ?#Err(#GenericError({ error_code = 4; message = "The approval has already expired" })) } }; case null {} };
      if (not N.validSub(i.from_subaccount)) { return ?#Err(#Unauthorized) };
      if (not N.validSub(i.spender.subaccount) or Principal.isAnonymous(i.spender.owner)) { return ?#Err(#InvalidSpender) };
      let owner = switch (nft_owner(a.token_id)) { case (?o) o; case null { return ?#Err(#NonExistingTokenId) } };
      if (not N.sameAccount(owner, { owner = caller; subaccount = i.from_subaccount })) { return ?#Err(#Unauthorized) };
      if (N.sameAccount(i.spender, owner)) { return ?#Err(#InvalidSpender) };
      let others = Array.filter<N.ApprovalInfo>(Option.get(Map.get(nft_token_approvals, nhash, a.token_id), []), func(x) { N.notExpired(x, now) and not N.sameAccount(x.spender, i.spender) });
      if (others.size() >= N.MAX_APPROVALS) { return ?#Err(#GenericError({ error_code = 5; message = "Too many approvals on this token" })) };
      Map.set(nft_token_approvals, nhash, a.token_id, Array.append(others, [i]));
      ?#Ok(icrc3_add_i<system>("37approve", Array.append<(Text, T3.Value)>([
        ("tid", #Nat(a.token_id)), ("from", acct(owner)), ("spender", acct(i.spender)), ("ts", Icrc3Log.nat64(i.created_at_time)),
      ], switch (i.expires_at) { case (?e) [("exp", Icrc3Log.nat64(e))]; case null [] })));
    };
    let results = Buffer.Buffer<?N.ApproveTokenResult>(args.size());
    for (a in args.vals()) { results.add(approveOne<system>(a)) };
    Buffer.toArray(results);
  };

  public shared ({ caller }) func icrc37_approve_collection(args : [N.ApproveCollectionArg]) : async [?N.ApproveCollectionResult] {
    if (args.size() > N.MAX_UPDATE_BATCH) { return [?#Err(#GenericBatchError({ error_code = 1; message = "At most " # Nat.toText(N.MAX_UPDATE_BATCH) # " approvals per call" }))] };
    let now = NowAsNat64();
    // a named <system> function and a loop, not Array.map: appending log blocks needs the system capability
    func approveOne<system>(a : N.ApproveCollectionArg) : ?N.ApproveCollectionResult {
      let i = a.approval_info;
      switch (N.checkTime(?i.created_at_time, now)) { case (?#TooOld) { return ?#Err(#TooOld) }; case (?#CreatedInFuture(x)) { return ?#Err(#CreatedInFuture(x)) }; case null {} };
      switch (i.memo) { case (?m) { if (m.size() > N.MAX_MEMO) { return ?#Err(#GenericError({ error_code = 2; message = "Memo too long" })) } }; case null {} };
      switch (i.expires_at) { case (?e) { if (e <= now) { return ?#Err(#GenericError({ error_code = 4; message = "The approval has already expired" })) } }; case null {} };
      if (not N.validSub(i.from_subaccount)) { return ?#Err(#GenericError({ error_code = 6; message = "A subaccount is 32 bytes" })) };
      if (not N.validSub(i.spender.subaccount) or Principal.isAnonymous(i.spender.owner)) { return ?#Err(#InvalidSpender) };
      let owner : N.Account = { owner = caller; subaccount = N.normSub(i.from_subaccount) };
      if (N.sameAccount(i.spender, owner)) { return ?#Err(#InvalidSpender) };
      let k = N.accountKey(owner);
      let others = Array.filter<N.ApprovalInfo>(Option.get(Map.get(nft_collection_approvals, thash, k), []), func(x) { N.notExpired(x, now) and not N.sameAccount(x.spender, i.spender) });
      if (others.size() >= N.MAX_APPROVALS) { return ?#Err(#GenericError({ error_code = 5; message = "Too many collection approvals for this account" })) };
      Map.set(nft_collection_approvals, thash, k, Array.append(others, [i]));
      ?#Ok(icrc3_add_i<system>("37approve_coll", Array.append<(Text, T3.Value)>([
        ("from", acct(owner)), ("spender", acct(i.spender)), ("ts", Icrc3Log.nat64(i.created_at_time)),
      ], switch (i.expires_at) { case (?e) [("exp", Icrc3Log.nat64(e))]; case null [] })));
    };
    let results = Buffer.Buffer<?N.ApproveCollectionResult>(args.size());
    for (a in args.vals()) { results.add(approveOne<system>(a)) };
    Buffer.toArray(results);
  };

  public shared ({ caller }) func icrc37_revoke_token_approvals(args : [N.RevokeTokenApprovalArg]) : async [?N.RevokeTokenApprovalResult] {
    if (args.size() > N.MAX_REVOKE) { return [?#Err(#GenericBatchError({ error_code = 1; message = "At most " # Nat.toText(N.MAX_REVOKE) # " revocations per call" }))] };
    let now = NowAsNat64();
    // a named <system> function and a loop, not Array.map: appending log blocks needs the system capability
    func revokeOne<system>(a : N.RevokeTokenApprovalArg) : ?N.RevokeTokenApprovalResult {
      switch (N.checkTime(a.created_at_time, now)) { case (?#TooOld) { return ?#Err(#TooOld) }; case (?#CreatedInFuture(x)) { return ?#Err(#CreatedInFuture(x)) }; case null {} };
      let owner = switch (nft_owner(a.token_id)) { case (?o) o; case null { return ?#Err(#NonExistingTokenId) } };
      if (not N.sameAccount(owner, { owner = caller; subaccount = a.from_subaccount })) { return ?#Err(#Unauthorized) };
      let live = Array.filter<N.ApprovalInfo>(Option.get(Map.get(nft_token_approvals, nhash, a.token_id), []), func(x) { N.notExpired(x, now) });
      let kept = Array.filter<N.ApprovalInfo>(live, func(x) { switch (a.spender) { case (?sp) not N.sameAccount(x.spender, sp); case null false } });
      if (kept.size() == live.size()) { return ?#Err(#ApprovalDoesNotExist) };
      if (kept.size() == 0) Map.delete(nft_token_approvals, nhash, a.token_id) else Map.set(nft_token_approvals, nhash, a.token_id, kept);
      ?#Ok(icrc3_add_i<system>("37revoke", Array.append<(Text, T3.Value)>([("tid", #Nat(a.token_id)), ("from", acct(owner))],
        switch (a.spender) { case (?sp) [("spender", acct(sp))]; case null [] })));
    };
    let results = Buffer.Buffer<?N.RevokeTokenApprovalResult>(args.size());
    for (a in args.vals()) { results.add(revokeOne<system>(a)) };
    Buffer.toArray(results);
  };

  public shared ({ caller }) func icrc37_revoke_collection_approvals(args : [N.RevokeCollectionApprovalArg]) : async [?N.RevokeCollectionApprovalResult] {
    if (args.size() > N.MAX_REVOKE) { return [?#Err(#GenericBatchError({ error_code = 1; message = "At most " # Nat.toText(N.MAX_REVOKE) # " revocations per call" }))] };
    let now = NowAsNat64();
    // a named <system> function and a loop, not Array.map: appending log blocks needs the system capability
    func revokeOne<system>(a : N.RevokeCollectionApprovalArg) : ?N.RevokeCollectionApprovalResult {
      switch (N.checkTime(a.created_at_time, now)) { case (?#TooOld) { return ?#Err(#TooOld) }; case (?#CreatedInFuture(x)) { return ?#Err(#CreatedInFuture(x)) }; case null {} };
      let owner : N.Account = { owner = caller; subaccount = N.normSub(a.from_subaccount) };
      let k = N.accountKey(owner);
      let live = Array.filter<N.ApprovalInfo>(Option.get(Map.get(nft_collection_approvals, thash, k), []), func(x) { N.notExpired(x, now) });
      let kept = Array.filter<N.ApprovalInfo>(live, func(x) { switch (a.spender) { case (?sp) not N.sameAccount(x.spender, sp); case null false } });
      if (kept.size() == live.size()) { return ?#Err(#ApprovalDoesNotExist) };
      if (kept.size() == 0) Map.delete(nft_collection_approvals, thash, k) else Map.set(nft_collection_approvals, thash, k, kept);
      ?#Ok(icrc3_add_i<system>("37revoke_coll", Array.append<(Text, T3.Value)>([("from", acct(owner))],
        switch (a.spender) { case (?sp) [("spender", acct(sp))]; case null [] })));
    };
    let results = Buffer.Buffer<?N.RevokeCollectionApprovalResult>(args.size());
    for (a in args.vals()) { results.add(revokeOne<system>(a)) };
    Buffer.toArray(results);
  };

  public query func icrc37_is_approved(args : [N.IsApprovedArg]) : async [Bool] {
    if (args.size() > N.MAX_QUERY_BATCH) { Debug.trap("too many queries") };
    let now = NowAsNat64();
    Array.map<N.IsApprovedArg, Bool>(args, func(a) {
      switch (nft_owner(a.token_id)) {
        case (?o) { N.sameSub(o.subaccount, a.from_subaccount) and token_approved(a.spender, o, a.token_id, now) };
        case null false;
      };
    });
  };

  public query func icrc37_get_token_approvals(token_ids : [Nat], prev : ?N.TokenApproval, take : ?Nat) : async [N.TokenApproval] {
    if (token_ids.size() > N.MAX_QUERY_BATCH) { Debug.trap("too many token ids") };
    let now = NowAsNat64();
    let n = Nat.min(Option.get(take, N.DEFAULT_TAKE), N.MAX_TAKE);
    let all = Buffer.Buffer<N.TokenApproval>(8);
    for (tid in Array.sort<Nat>(token_ids, Nat.compare).vals()) {
      let l = Array.sort<N.ApprovalInfo>(Array.filter<N.ApprovalInfo>(Option.get(Map.get(nft_token_approvals, nhash, tid), []), func(x) { N.notExpired(x, now) }),
        func(x, y) { Text.compare(N.accountKey(x.spender), N.accountKey(y.spender)) });
      for (i in l.vals()) all.add({ token_id = tid; approval_info = i });
    };
    let after = switch (prev) {
      case (?p) Array.filter<N.TokenApproval>(Buffer.toArray(all), func(x) { x.token_id > p.token_id or (x.token_id == p.token_id and Text.compare(N.accountKey(x.approval_info.spender), N.accountKey(p.approval_info.spender)) == #greater) });
      case null Buffer.toArray(all);
    };
    if (after.size() <= n) after else Array.tabulate<N.TokenApproval>(n, func(i) { after[i] });
  };

  public query func icrc37_get_collection_approvals(owner : N.Account, prev : ?N.CollectionApproval, take : ?Nat) : async [N.CollectionApproval] {
    let now = NowAsNat64();
    let n = Nat.min(Option.get(take, N.DEFAULT_TAKE), N.MAX_TAKE);
    let l = Array.sort<N.ApprovalInfo>(Array.filter<N.ApprovalInfo>(Option.get(Map.get(nft_collection_approvals, thash, N.accountKey(owner)), []), func(x) { N.notExpired(x, now) }),
      func(x, y) { Text.compare(N.accountKey(x.spender), N.accountKey(y.spender)) });
    let after = switch (prev) { case (?p) Array.filter<N.ApprovalInfo>(l, func(x) { Text.compare(N.accountKey(x.spender), N.accountKey(p.spender)) == #greater }); case null l };
    if (after.size() <= n) after else Array.tabulate<N.ApprovalInfo>(n, func(i) { after[i] });
  };

  public shared ({ caller }) func icrc37_transfer_from(args : [N.TransferFromArg]) : async [?N.TransferFromResult] {
    if (args.size() > N.MAX_UPDATE_BATCH) { return [?#Err(#GenericBatchError({ error_code = 1; message = "At most " # Nat.toText(N.MAX_UPDATE_BATCH) # " transfers per call" }))] };
    let out = Buffer.Buffer<?N.TransferFromResult>(args.size());
    for (a in args.vals()) {
      let now = NowAsNat64();
      prune_recent(now);
      let res : N.TransferFromResult = label item : N.TransferFromResult {
        switch (a.memo) { case (?m) { if (m.size() > N.MAX_MEMO) { break item(#Err(#GenericError({ error_code = 2; message = "Memo longer than " # Nat.toText(N.MAX_MEMO) # " bytes" }))) } }; case null {} };
        switch (N.checkTime(a.created_at_time, now)) { case (?#TooOld) { break item(#Err(#TooOld)) }; case (?#CreatedInFuture(x)) { break item(#Err(#CreatedInFuture(x))) }; case null {} };
        if (not N.validSub(a.spender_subaccount) or not N.validSub(a.from.subaccount)) { break item(#Err(#Unauthorized)) };
        if (Principal.isAnonymous(a.to.owner) or not N.validSub(a.to.subaccount)) { break item(#Err(#InvalidRecipient)) };
        let owner = switch (nft_owner(a.token_id)) { case (?o) o; case null { break item(#Err(#NonExistingTokenId)) } };
        if (not N.sameAccount(owner, a.from)) { break item(#Err(#Unauthorized)) };
        let spender : N.Account = { owner = caller; subaccount = a.spender_subaccount };
        if (not token_approved(spender, owner, a.token_id, now)) { break item(#Err(#Unauthorized)) };
        if (N.sameAccount(owner, a.to)) { break item(#Err(#InvalidRecipient)) };
        let key = "37xfer|" # Principal.toText(caller) # "|" # debug_show(a);
        switch (a.created_at_time) {
          case (?_) { switch (Map.get(nft_recent, thash, key)) { case (?(_, i)) { break item(#Err(#Duplicate({ duplicate_of = i }))) }; case null {} } };
          case null {};
        };
        let r = await* nft_move_one(caller, a.token_id, owner, a.to, ?spender, a.memo, a.created_at_time);
        switch (r, a.created_at_time) { case (#Ok(i), ?t) Map.set(nft_recent, thash, key, (t, i)); case _ {} };
        r;
      };
      out.add(?res);
    };
    Buffer.toArray(out);
  };


  /// The NFT of a position, if it has one.
  public query func get_position_nft(swap_canister_id : T.SwapCanisterId, position_id : T.PositionId) : async ?Nat {
    Map.get(nft_by_position, thash, position_key(swap_canister_id, position_id));
  };

  ////////////////
  // ICRC-3 activity log (library src/icrc3, design spec/sneed_lock_icrc3.md)
  ////////////////

  transient let icrc3_catalogue : Icrc3Log.Config = {
    block_types_url = "https://app.sneeddao.com/api/sneed_lock#block-types";
    block_types = [
      "sneedlock_log_start",
      "sneedlock_import_token_lock",
      "sneedlock_import_position_lock",
      "sneedlock_import_position_claim",
      "sneedlock_token_lock_create",
      "sneedlock_token_lock_transfer",
      "sneedlock_token_lock_reconcile",
      "sneedlock_token_withdraw",
      "sneedlock_position_claim",
      "sneedlock_position_lock_create",
      "sneedlock_position_lock_extend",
      "sneedlock_position_transfer",
      "sneedlock_position_withdraw",
      "sneedlock_fees_claim",
      "sneedlock_liquidity_add",
      "sneedlock_fee_pay",
      "sneedlock_admin_token_return",
      "sneedlock_admin_token_rescue",
      "sneedlock_admin_pool_deposit",
      "sneedlock_admin_pool_withdraw",
      "sneedlock_config_update",
      // v2 (spec/sneed_lock_v2.md)
      "sneedlock_dissolve_start",
      "sneedlock_dissolve_stop",
      "sneedlock_dissolve_delay_increase",
      "sneedlock_token_lock_extend",
      "sneedlock_gas_withdraw",
      // support fixes (spec/support_audit.md P1-12, P1-14)
      "sneedlock_payment_withdraw",
      "sneedlock_stranded",
      "sneedlock_stranded_settle",
      "sneedlock_emergency_unlock",
    ];
  };

  // SNS registration of archives (optional: skipped until a hotkeyed neuron is configured)
  stable var icrc3_sns : Icrc3Sns.State = Icrc3Sns.init();
  transient let icrc3_sns_rt : Icrc3Sns.Runtime = Icrc3Sns.runtime();

  private func icrc3_sns_env() : Icrc3Sns.Environment {
    {
      governance = sneed_governance;
      name = "Sneed Lock";
      doc_url = "https://app.sneeddao.com/api/sneed_lock#activity-log-icrc-3";
      new_correlation_id = get_next_correlation_id;
      log_info = func(cid : Nat, message : Text) { log_info(this_canister_id(), cid, message) };
      log_error = func(cid : Nat, message : Text) { log_error(this_canister_id(), cid, message) };
      describe = null;
    };
  };

  private func icrc3_env() : Icrc3Log.Environment {
    {
      self = this_canister_id();
      archive_controllers = [sneed_sns_root];
      cycle_reserve = 2_000_000_000_000; // never spend this canister's balance below 2 T
      new_correlation_id = get_next_correlation_id;
      log_info = func(cid : Nat, message : Text) { log_info(this_canister_id(), cid, message) };
      log_error = func(cid : Nat, message : Text) { log_error(this_canister_id(), cid, message) };
    };
  };

  // Append one block for an action that has just been committed to local state.
  private func icrc3_add<system>(btype : Text, tx : [(Text, T3.Value)]) {
    ignore Icrc3Log.append(icrc3, btype, Int.abs(Time.now()), tx);
    Icrc3Log.armIfNeeded<system>(icrc3, icrc3_rt);
  };

  /// Appends a block and answers its index (ICRC-7 and ICRC-37 answer it as the transaction id).
  private func icrc3_add_i<system>(btype : Text, tx : [(Text, T3.Value)]) : Nat {
    let index = Icrc3Log.append(icrc3, btype, Int.abs(Time.now()), tx);
    Icrc3Log.armIfNeeded<system>(icrc3, icrc3_rt);
    index;
  };

  private func icrc3_config<system>(caller : Principal, correlation_id : Nat, key : Text, value : T3.Value, old_value : ?T3.Value) {
    let base : [(Text, T3.Value)] = [("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("key", #Text(key)), ("value", value)];
    icrc3_add<system>("sneedlock_config_update", switch (old_value) {
      case (?old) { Array.append(base, [("old_value", old)]) };
      case null { base };
    });
  };

  // ---- standard ICRC-3 read interface ----

  public query func icrc3_get_blocks(args : T3.GetBlocksArgs) : async T3.GetBlocksResult {
    Icrc3Log.getBlocks(icrc3, args);
  };

  public query func icrc3_get_archives(args : T3.GetArchivesArgs) : async T3.GetArchivesResult {
    Icrc3Log.getArchives(icrc3, args);
  };

  public query func icrc3_get_tip_certificate() : async ?T3.DataCertificate {
    Icrc3Log.tipCertificate(icrc3);
  };

  public query func icrc3_supported_block_types() : async [T3.BlockType] {
    let icrc7 = "https://github.com/dfinity/ICRC/blob/main/ICRCs/ICRC-7/ICRC-7.md";
    let icrc37 = "https://github.com/dfinity/ICRC/blob/main/ICRCs/ICRC-37/ICRC-37.md";
    Array.append(Icrc3Log.supportedBlockTypes(icrc3_catalogue), [
      { block_type = "7mint"; url = icrc7 }, { block_type = "7burn"; url = icrc7 }, { block_type = "7xfer"; url = icrc7 },
      { block_type = "37approve"; url = icrc37 }, { block_type = "37approve_coll"; url = icrc37 }, { block_type = "37revoke"; url = icrc37 },
      { block_type = "37revoke_coll"; url = icrc37 }, { block_type = "37xfer"; url = icrc37 },
    ]);
  };

  public query func icrc10_supported_standards() : async [T3.SupportedStandard] {
    Array.append(Icrc3Log.supportedStandards(), [
      { name = "ICRC-7"; url = "https://github.com/dfinity/ICRC/blob/main/ICRCs/ICRC-7/ICRC-7.md" },
      { name = "ICRC-37"; url = "https://github.com/dfinity/ICRC/blob/main/ICRCs/ICRC-37/ICRC-37.md" },
    ]);
  };

  public query func icrc3_log_status() : async T3.LogStatus {
    Icrc3Log.status(icrc3, icrc3_rt);
  };

  // ---- administration ----

  public shared ({ caller }) func admin_set_icrc3_settings(update : T3.SettingsUpdate) : async { #Ok : T3.Settings; #Err : Text } {
    if (not isAdmin(caller)) { return #Err("Only admins can change the ICRC-3 settings") };
    admin_set_icrc3_settings_impl<system>(caller, update);
  };

  private func admin_set_icrc3_settings_impl<system>(caller : Principal, update : T3.SettingsUpdate) : { #Ok : T3.Settings; #Err : Text } {
    switch (Icrc3Log.applySettings(icrc3, update)) {
      case (#Err(e)) { #Err(e) };
      case (#Ok(changes)) {
        let correlation_id = get_next_correlation_id();
        for ((key, old_value, new_value) in changes.vals()) {
          icrc3_config<system>(caller, correlation_id, key, #Nat(new_value), ?#Nat(old_value));
        };
        log_info(caller, correlation_id, "ICRC-3 settings updated: " # debug_show(icrc3.settings));
        #Ok(icrc3.settings);
      };
    };
  };

  /// Move every live block to the archives now (creating archives as needed).
  /// Returns the number of blocks moved.
  public shared ({ caller }) func admin_icrc3_spill_now() : async { #Ok : Nat; #Err : Text } {
    if (not isAdmin(caller)) { return #Err("Only admins can trigger a spill") };
    await* admin_icrc3_spill_now_impl<system>(caller);
  };

  private func admin_icrc3_spill_now_impl<system>(caller : Principal) : async* { #Ok : Nat; #Err : Text } {
    if (icrc3_rt.spilling) { return #Err("A spill is already in progress") };
    let moved = await* Icrc3Log.spill(icrc3, icrc3_rt, icrc3_env(), true);
    ignore await* Icrc3Sns.registerMissing(icrc3_sns, icrc3_sns_rt, icrc3.archives, icrc3_sns_env());
    #Ok(moved);
  };

  // ---- SNS registration of archives ----

  /// Where each archive stands with its RegisterDappCanisters proposal.
  public query func icrc3_registration_status() : async Icrc3Sns.Status {
    Icrc3Sns.status(icrc3_sns, icrc3_sns_env());
  };

  /// The SNS neuron (32-byte id) that has this canister as a hotkey and submits
  /// the registration proposals; null switches the step off.
  public shared ({ caller }) func admin_set_icrc3_proposal_neuron(neuron : ?Blob) : async { #Ok; #Err : Text } {
    if (not isAdmin(caller)) { return #Err("Only admins can set the proposal neuron") };
    admin_set_icrc3_proposal_neuron_impl<system>(caller, neuron);
  };

  private func admin_set_icrc3_proposal_neuron_impl<system>(caller : Principal, neuron : ?Blob) : { #Ok; #Err : Text } {
    let old = icrc3_sns.neuron;
    switch (Icrc3Sns.setNeuron(icrc3_sns, neuron)) {
      case (#Err(e)) { #Err(e) };
      case (#Ok) {
        let asValue = func(n : ?Blob) : T3.Value { switch (n) { case (?b) { #Blob(b) }; case null { #Text("none") } } };
        icrc3_config<system>(caller, get_next_correlation_id(), "icrc3_proposal_neuron", asValue(neuron), ?asValue(old));
        #Ok;
      };
    };
  };

  /// Submit the pending registration proposals now instead of at the next spill check.
  public shared ({ caller }) func admin_icrc3_register_archives_now() : async { #Ok : Nat; #Err : Text } {
    if (not isAdmin(caller)) { return #Err("Only admins can submit registration proposals") };
    await* admin_icrc3_register_archives_now_impl<system>(caller);
  };

  private func admin_icrc3_register_archives_now_impl<system>(caller : Principal) : async* { #Ok : Nat; #Err : Text } {
    #Ok(await* Icrc3Sns.registerMissing(icrc3_sns, icrc3_sns_rt, icrc3.archives, icrc3_sns_env()));
  };

  /// Forget an archive's proposal (after a rejection) so a new one is submitted.
  public shared ({ caller }) func admin_icrc3_reset_archive_registration(canister_id : Principal) : async { #Ok : Bool; #Err : Text } {
    if (not isAdmin(caller)) { return #Err("Only admins can reset a registration") };
    admin_icrc3_reset_archive_registration_impl<system>(caller, canister_id);
  };

  private func admin_icrc3_reset_archive_registration_impl<system>(caller : Principal, canister_id : Principal) : { #Ok : Bool; #Err : Text } {
    let found = Icrc3Sns.reset(icrc3_sns, canister_id);
    Icrc3Log.armIfNeeded<system>(icrc3, icrc3_rt); // a reset registration wants a new proposal
    #Ok(found);
  };

  /// Write the log start and import blocks if that has not happened yet.
  /// Returns the number of blocks written (0 when already imported).
  public shared ({ caller }) func admin_icrc3_import_history() : async { #Ok : Nat; #Err : Text } {
    if (not isAdmin(caller)) { return #Err("Only admins can import the history") };
    admin_icrc3_import_history_impl<system>(caller);
  };

  private func admin_icrc3_import_history_impl<system>(caller : Principal) : { #Ok : Nat; #Err : Text } {
    let written = icrc3_import_history();
    Icrc3Log.armIfNeeded<system>(icrc3, icrc3_rt); // the import may fill the live store
    #Ok(written);
  };

  /// Re-apply the intended controllers (this canister and SNS root) to every archive.
  public shared ({ caller }) func admin_icrc3_repair_archive_controllers() : async [(Principal, { #Ok; #Err : Text })] {
    if (not isAdmin(caller)) { Debug.trap("Only admins can repair archive controllers") };
    await* admin_icrc3_repair_archive_controllers_impl<system>(caller);
  };

  private func admin_icrc3_repair_archive_controllers_impl<system>(caller : Principal) : async* [(Principal, { #Ok; #Err : Text })] {
    await* Icrc3Log.repairArchiveControllers(icrc3, icrc3_env());
  };

  // ---- background work ----

  private func ensure_icrc3_timer<system>() {
    Icrc3Log.ensureSpillWith<system>(icrc3, icrc3_rt, 15 * 60, icrc3_timer_job, func() : Bool { Icrc3Sns.pending(icrc3_sns, icrc3.archives) });
  };

  private func icrc3_timer_job() : async () {
    ignore await* Icrc3Log.spill(icrc3, icrc3_rt, icrc3_env(), false);
    ignore await* Icrc3Sns.registerMissing(icrc3_sns, icrc3_sns_rt, icrc3.archives, icrc3_sns_env());
  };

  private func schedule_icrc3_import<system>() {
    if (icrc3.history_imported) { return };
    ignore Timer.setTimer<system>(#seconds 0, func() : async () { ignore icrc3_import_history(); Icrc3Log.armIfNeeded<system>(icrc3, icrc3_rt); activate_nfts<system>(); activate_token_nfts<system>() });
  };

  // ---- one-time import of the state that existed before the log ----

  private func icrc3_import_history() : Nat {
    if (icrc3.history_imported) { return 0 };
    let now = Int.abs(Time.now());
    let now64 = NowAsNat64();
    var written = 0;
    func add(btype : Text, tx : [(Text, T3.Value)]) {
      ignore Icrc3Log.append(icrc3, btype, now, tx);
      written += 1;
    };
    func status_of(expiry : Nat64) : T3.Value {
      #Text(if (expiry > now64) { "active" } else { "expired" });
    };

    let active_token = Array.sort<T.FullyQualifiedLock>(get_fully_qualified_locks(), func(a, b) { Nat.compare(a.2.lock_id, b.2.lock_id) });
    let active_position = Array.sort<T.FullyQualifiedPositionLock>(get_fully_qualified_position_locks(), func(a, b) { Nat.compare(a.2.lock_id, b.2.lock_id) });
    let archived_token = Array.sort<ArchivedTokenLock>(Iter.toArray(archived_token_locks.vals()), func(a, b) { Nat.compare(a.lock.lock_id, b.lock.lock_id) });
    let archived_position = Array.sort<ArchivedPositionLock>(Iter.toArray(archived_position_locks.vals()), func(a, b) { Nat.compare(a.lock.lock_id, b.lock.lock_id) });

    add("sneedlock_log_start", [
      ("canister", Icrc3Log.principal(this_canister_id())), ("current_lock_id", #Nat(current_lock_id)),
      ("active_token_locks", #Nat(active_token.size())), ("active_position_locks", #Nat(active_position.size())),
      ("archived_token_locks", #Nat(archived_token.size())), ("archived_position_locks", #Nat(archived_position.size())),
      ("total_token_lock_fees_e8s", #Nat(total_token_lock_fees_collected_e8s)), ("total_position_lock_fees_e8s", #Nat(total_position_lock_fees_collected_e8s)),
    ]);

    for ((owner, ledger, lock) in active_token.vals()) {
      add("sneedlock_import_token_lock", [
        ("owner", Icrc3Log.principal(owner)), ("ledger", Icrc3Log.principal(ledger)), ("lock_id", #Nat(lock.lock_id)),
        ("amount", #Nat(lock.amount)), ("expiry", Icrc3Log.nat64(lock.expiry)), ("status", status_of(lock.expiry)),
      ]);
    };
    for (a in archived_token.vals()) {
      add("sneedlock_import_token_lock", [
        ("owner", Icrc3Log.principal(a.owner)), ("ledger", Icrc3Log.principal(a.token_type)), ("lock_id", #Nat(a.lock.lock_id)),
        ("amount", #Nat(a.lock.amount)), ("expiry", Icrc3Log.nat64(a.lock.expiry)), ("status", #Text("expired")),
      ]);
    };
    for ((owner, pool, lock) in active_position.vals()) {
      add("sneedlock_import_position_lock", [
        ("owner", Icrc3Log.principal(owner)), ("pool", Icrc3Log.principal(pool)), ("position_id", #Nat(lock.position_id)), ("lock_id", #Nat(lock.lock_id)),
        ("expiry", Icrc3Log.nat64(lock.expiry)), ("token0", Icrc3Log.principal(lock.token0)), ("token1", Icrc3Log.principal(lock.token1)), ("dex", #Nat(lock.dex)),
        ("status", status_of(lock.expiry)),
      ]);
    };
    for (a in archived_position.vals()) {
      add("sneedlock_import_position_lock", [
        ("owner", Icrc3Log.principal(a.owner)), ("pool", Icrc3Log.principal(a.swap_canister_id)), ("position_id", #Nat(a.lock.position_id)), ("lock_id", #Nat(a.lock.lock_id)),
        ("expiry", Icrc3Log.nat64(a.lock.expiry)), ("token0", Icrc3Log.principal(a.lock.token0)), ("token1", Icrc3Log.principal(a.lock.token1)), ("dex", #Nat(a.lock.dex)),
        ("status", #Text("expired")),
      ]);
    };
    for ((owner, swaps) in state.principal_position_ownerships.entries()) {
      for ((pool, position_ids) in swaps.entries()) {
        for (position_id in List.toIter(position_ids)) {
          switch (get_position_lock(owner, pool, position_id)) {
            case (?_) {};
            case null {
              add("sneedlock_import_position_claim", [
                ("owner", Icrc3Log.principal(owner)), ("pool", Icrc3Log.principal(pool)), ("position_id", #Nat(position_id)),
              ]);
            };
          };
        };
      };
    };

    icrc3.history_imported := true;
    log_info(this_canister_id(), get_next_correlation_id(), "ICRC-3: imported " # Nat.toText(written) # " history blocks");
    written;
  };

  ////////////////
  // logging
  ////////////////
  // Queries since the support fixes (spec/support_audit.md P1-9; an intentional interface change:
  // they were updates, and the only caller, Sneed Hub, does not use them). The ingress guard
  // refuses them as update calls.
  public query func get_info_id_range() : async ?(Nat, Nat) {
    CircularBuffer.CircularBufferLogic.get_id_range(info_log);
  };

  public query func get_error_id_range() : async ?(Nat, Nat) {
    CircularBuffer.CircularBufferLogic.get_id_range(error_log);
  };

  public query func get_info_entries(start: Nat, length: Nat) : async [?BufferEntry] {
    CircularBuffer.CircularBufferLogic.get_entries_by_id(info_log, start, Nat.min(length, 500)); // capped: a reply must fit
  };

  public query func get_error_entries(start: Nat, length: Nat) : async [?BufferEntry] {
    CircularBuffer.CircularBufferLogic.get_entries_by_id(error_log, start, Nat.min(length, 500)); // capped: a reply must fit
  };

  /// A principal's entries in the info or error log (the entries logged for its calls), newest
  /// first, ids below `before`. For that principal or an admin.
  public query ({ caller }) func get_log_entries_for(p : Principal, q : T.LogEntriesQuery) : async { #Ok : [BufferEntry]; #Err : Text } {
    if (caller != p and not isAdmin(caller)) { return #Err("Only " # Principal.toText(p) # " or an admin can read these entries") };
    let take = switch (q.take) { case (?t) Nat.min(t, 500); case null 100 };
    let cb = if (q.errors) error_log else info_log;
    let out = Buffer.Buffer<BufferEntry>(take);
    if (take == 0 or cb.count == 0) { return #Ok([]) };
    var i = cb.count;
    while (i > 0 and out.size() < take) {
      i -= 1;
      switch (cb.buffer[(cb.start + i) % cb.capacity]) {
        case (?e) {
          let below = switch (q.before) { case (?b) e.id < b; case null true };
          if (below and e.caller == p) { out.add(e) };
        };
        case null {};
      };
    };
    #Ok(Buffer.toArray(out));
  };

  private func log_info(caller : Principal, correlation_id : Nat, message: Text) {
    CircularBuffer.CircularBufferLogic.add(info_log, correlation_id, caller, message);
  };

  private func log_error(caller : Principal, correlation_id : Nat, message: Text) {
    CircularBuffer.CircularBufferLogic.add(error_log, correlation_id, caller, message);
  };

  private func get_next_correlation_id() : Nat {
    next_correlation_id += 1;
    next_correlation_id;
  };

  // // New function to get merged logs by timestamp
  // public shared func get_logs_in_timerange(startTime: Int, endTime: Int) : async [BufferEntry] {
  //     let errorLogs = CircularBuffer.CircularBufferLogic.get_entries_by_timerange(error_log, startTime, endTime);
  //     let infoLogs = CircularBuffer.CircularBufferLogic.get_entries_by_timerange(info_log, startTime, endTime);

  //     // Merge the two arrays
  //     let merged = errorLogs # infoLogs;

  //     // Sort by timestamp
  //     let sorted = Array.sort<BufferEntry>(merged, func (a: BufferEntry, b: BufferEntry) {
  //         a.timestamp < b.timestamp
  //     });

  //     sorted
  // };

  ////////////////
  // admin
  ////////////////
  
  // Helper function to check if a principal has admin privileges
  private func isAdmin(principal : Principal) : Bool {
    // Check if principal is a controller
    if (Principal.isController(principal)) {
      return true;
    };
    
    // Check if principal is sneed_governance
    if (Principal.equal(principal, sneed_governance)) {
      return true;
    };
    
    // Check if principal is in the admin list
    for (admin_principal in admin_list.vals()) {
      if (Principal.equal(principal, admin_principal)) {
        return true;
      };
    };
    
    return false;
  };
  
  // Admin: Add a principal to the admin list
  public shared ({ caller }) func admin_add_admin(new_admin : Principal) : async {
    #Ok : Text;
    #Err : Text;
  } {
    if (not isAdmin(caller)) {
      return #Err("Only admins can add new admins");
    };
    admin_add_admin_impl<system>(caller, new_admin);
  };

  private func admin_add_admin_impl<system>(caller : Principal, new_admin : Principal) : {
    #Ok : Text;
    #Err : Text;
  } {
    
    // Check if already in the list
    for (admin_principal in admin_list.vals()) {
      if (Principal.equal(admin_principal, new_admin)) {
        return #Err("Principal is already an admin");
      };
    };
    
    // Add to the list
    admin_list := Array.append(admin_list, [new_admin]);
    
    let correlation_id = get_next_correlation_id();
    log_info(caller, correlation_id, "Added new admin: " # debug_show(new_admin));
    icrc3_config<system>(caller, correlation_id, "admin_added", #Text(Principal.toText(new_admin)), null);
    
    #Ok("Admin added successfully");
  };
  
  // Admin: Remove a principal from the admin list
  public shared ({ caller }) func admin_remove_admin(admin_to_remove : Principal) : async {
    #Ok : Text;
    #Err : Text;
  } {
    if (not isAdmin(caller)) {
      return #Err("Only admins can remove admins");
    };
    admin_remove_admin_impl<system>(caller, admin_to_remove);
  };

  private func admin_remove_admin_impl<system>(caller : Principal, admin_to_remove : Principal) : {
    #Ok : Text;
    #Err : Text;
  } {
    
    // Check if the admin exists in the list
    let found = Array.find<Principal>(admin_list, func (p) {
      Principal.equal(p, admin_to_remove)
    });
    
    if (found == null) {
      return #Err("Principal is not in the admin list");
    };
    
    // Remove from the list
    let before_count = admin_list.size();
    admin_list := Array.filter<Principal>(admin_list, func (p) {
      not Principal.equal(p, admin_to_remove)
    });
    
    let correlation_id = get_next_correlation_id();
    log_info(caller, correlation_id, "Removed admin: " # debug_show(admin_to_remove));
    icrc3_config<system>(caller, correlation_id, "admin_removed", #Text(Principal.toText(admin_to_remove)), null);
    
    #Ok("Admin removed successfully");
  };
  
  // Query: Get the list of additional admins
  public query func get_admin_list() : async [Principal] {
    admin_list;
  };

  public shared ({ caller }) func set_max_lock_length_days(new_max_lock_length_days: Nat64) : async () {
    if (not isAdmin(caller)) {
      Debug.trap("Only the SNEED governance can set the max lock length.");
    };
    set_max_lock_length_days_impl<system>(caller, new_max_lock_length_days);
  };

  private func set_max_lock_length_days_impl<system>(caller : Principal, new_max_lock_length_days: Nat64) : () {

    let old_max_lock_length_ns = max_lock_length_ns;
    max_lock_length_ns := new_max_lock_length_days * day_ns;
    icrc3_config<system>(caller, get_next_correlation_id(), "max_lock_length_ns", #Nat(Nat64.toNat(max_lock_length_ns)), ?#Nat(Nat64.toNat(old_max_lock_length_ns)));
  };

  ////////////////
  // Premium & ICP Lock Fee System
  ////////////////

  // Generate payment subaccount for a user
  // Structure: principal bytes + 'P' marker byte at position 23
  private func userPaymentSubaccount(user : Principal) : Blob {
    let a = Array.init<Nat8>(32, 0);
    let pa = Principal.toBlob(user);
    let size = pa.size();
    
    // Byte 0: principal length
    a[0] := Nat8.fromNat(size);
    
    // Bytes 1-N: principal bytes
    var pos = 1;
    for (x in Blob.toArray(pa).vals()) {
      a[pos] := x;
      pos += 1;
    };
    
    // Byte 23: type marker for payment
    a[23] := 0x50; // 'P' for Payment
    
    Blob.fromArray(Array.freeze(a));
  };

  // Admin: Set Sneed Premium canister ID
  public shared ({ caller }) func admin_set_sneed_premium_canister_id(canister_id : ?Principal) : async { #Ok : Text; #Err : Text } {
    if (not isAdmin(caller)) {
      return #Err("Only admins can set the premium canister ID");
    };
    admin_set_sneed_premium_canister_id_impl<system>(caller, canister_id);
  };

  private func admin_set_sneed_premium_canister_id_impl<system>(caller : Principal, canister_id : ?Principal) : { #Ok : Text; #Err : Text } {
    sneed_premium_canister_id := canister_id;
    icrc3_config<system>(caller, get_next_correlation_id(), "sneed_premium_canister_id",
      #Text(switch (canister_id) { case (?id) Principal.toText(id); case null "none" }), null);
    switch (canister_id) {
      case (?id) { #Ok("Sneed Premium canister ID set to: " # Principal.toText(id)) };
      case null { #Ok("Sneed Premium canister ID cleared") };
    };
  };

  // Admin: Set ICP lock fees
  public shared ({ caller }) func admin_set_lock_fees_icp(
    token_lock_fee : ?Nat64,
    position_lock_fee : ?Nat64,
    premium_token_lock_fee : ?Nat64,
    premium_position_lock_fee : ?Nat64
  ) : async { #Ok : Text; #Err : Text } {
    if (not isAdmin(caller)) {
      return #Err("Only admins can set lock fees");
    };
    admin_set_lock_fees_icp_impl<system>(caller, token_lock_fee, position_lock_fee, premium_token_lock_fee, premium_position_lock_fee);
  };

  private func admin_set_lock_fees_icp_impl<system>(caller : Principal, token_lock_fee : ?Nat64,
    position_lock_fee : ?Nat64,
    premium_token_lock_fee : ?Nat64,
    premium_position_lock_fee : ?Nat64) : { #Ok : Text; #Err : Text } {
    let correlation_id = get_next_correlation_id();
    
    switch (token_lock_fee) {
      case (?fee) { icrc3_config<system>(caller, correlation_id, "token_lock_fee_icp_e8s", #Nat(Nat64.toNat(fee)), ?#Nat(Nat64.toNat(token_lock_fee_icp_e8s))); token_lock_fee_icp_e8s := fee };
      case null {};
    };
    switch (position_lock_fee) {
      case (?fee) { icrc3_config<system>(caller, correlation_id, "position_lock_fee_icp_e8s", #Nat(Nat64.toNat(fee)), ?#Nat(Nat64.toNat(position_lock_fee_icp_e8s))); position_lock_fee_icp_e8s := fee };
      case null {};
    };
    switch (premium_token_lock_fee) {
      case (?fee) { icrc3_config<system>(caller, correlation_id, "premium_token_lock_fee_icp_e8s", #Nat(Nat64.toNat(fee)), ?#Nat(Nat64.toNat(premium_token_lock_fee_icp_e8s))); premium_token_lock_fee_icp_e8s := fee };
      case null {};
    };
    switch (premium_position_lock_fee) {
      case (?fee) { icrc3_config<system>(caller, correlation_id, "premium_position_lock_fee_icp_e8s", #Nat(Nat64.toNat(fee)), ?#Nat(Nat64.toNat(premium_position_lock_fee_icp_e8s))); premium_position_lock_fee_icp_e8s := fee };
      case null {};
    };
    
    #Ok("Lock fees updated successfully");
  };

  // Admin: Set ICP fee recipient account
  public shared ({ caller }) func admin_set_icp_fee_recipient(
    recipient_principal : ?Principal,
    recipient_subaccount : ?Blob
  ) : async { #Ok : Text; #Err : Text } {
    if (not isAdmin(caller)) {
      return #Err("Only admins can set the fee recipient");
    };
    admin_set_icp_fee_recipient_impl<system>(caller, recipient_principal, recipient_subaccount);
  };

  private func admin_set_icp_fee_recipient_impl<system>(caller : Principal, recipient_principal : ?Principal,
    recipient_subaccount : ?Blob) : { #Ok : Text; #Err : Text } {
    
    icp_fee_recipient_principal := recipient_principal;
    icp_fee_recipient_subaccount := recipient_subaccount;
    
    let principal_text = switch (recipient_principal) {
      case (?p) { Principal.toText(p) };
      case null { "this canister (default)" };
    };
    let subaccount_text = switch (recipient_subaccount) {
      case (?s) { "custom subaccount" };
      case null { "main account" };
    };
    
    icrc3_config<system>(caller, get_next_correlation_id(), "icp_fee_recipient", #Text(principal_text # " / " # subaccount_text), null);
    #Ok("Fee recipient set to: " # principal_text # " / " # subaccount_text);
  };

  // Query: Get ICP lock fee configuration
  public query func get_lock_fees_icp() : async {
    token_lock_fee_icp_e8s : Nat64;
    position_lock_fee_icp_e8s : Nat64;
    premium_token_lock_fee_icp_e8s : Nat64;
    premium_position_lock_fee_icp_e8s : Nat64;
    sneed_premium_canister_id : ?Principal;
    fee_recipient_principal : ?Principal;
    fee_recipient_subaccount : ?Blob;
  } {
    {
      token_lock_fee_icp_e8s = token_lock_fee_icp_e8s;
      position_lock_fee_icp_e8s = position_lock_fee_icp_e8s;
      premium_token_lock_fee_icp_e8s = premium_token_lock_fee_icp_e8s;
      premium_position_lock_fee_icp_e8s = premium_position_lock_fee_icp_e8s;
      sneed_premium_canister_id = sneed_premium_canister_id;
      fee_recipient_principal = icp_fee_recipient_principal;
      fee_recipient_subaccount = icp_fee_recipient_subaccount;
    };
  };

  // Query: Get ICP lock fee collection stats
  public query func get_lock_fee_stats() : async {
    total_token_lock_fees_collected_e8s : Nat;
    total_position_lock_fees_collected_e8s : Nat;
    total_fees_collected_e8s : Nat;
  } {
    {
      total_token_lock_fees_collected_e8s = total_token_lock_fees_collected_e8s;
      total_position_lock_fees_collected_e8s = total_position_lock_fees_collected_e8s;
      total_fees_collected_e8s = total_token_lock_fees_collected_e8s + total_position_lock_fees_collected_e8s;
    };
  };

  // Admin query: Get paginated payment log
  // Returns payments in reverse chronological order (newest first)
  public shared query ({ caller }) func admin_get_payment_log(offset : Nat, limit : Nat) : async {
    payments : [T.PaymentLogEntry];
    total_count : Nat;
    has_more : Bool;
  } {
    // public (owner decision 2026-11-02): payer, amount and time are already public in the
    // sneedlock_fee_pay ICRC-3 blocks, and after the admin list is emptied nobody could read it
    ignore caller;
    let total = payment_log.size();
    
    // Return empty if offset is beyond the log
    if (offset >= total) {
      return {
        payments = [];
        total_count = total;
        has_more = false;
      };
    };
    
    // Calculate reverse index (newest first)
    // offset 0 = most recent, offset 1 = second most recent, etc.
    let effective_limit = if (limit > 1000) { 1000 } else { limit }; // Cap at 1000 per page
    let start_idx = if (total > offset) { total - offset } else { 0 };
    let end_idx = if (start_idx > effective_limit) { start_idx - effective_limit } else { 0 };
    
    var result : [T.PaymentLogEntry] = [];
    var idx = start_idx;
    while (idx > end_idx) {
      idx -= 1;
      result := Array.append(result, [payment_log[idx]]);
    };
    
    {
      payments = result;
      total_count = total;
      has_more = end_idx > 0;
    };
  };

  // Admin query: Get payment log count
  public shared query ({ caller }) func admin_get_payment_log_count() : async Nat {
    ignore caller; // public, like admin_get_payment_log
    payment_log.size();
  };

  /// The fee payments of one payer, newest first (`offset` 0 = the newest), at most 1000 a page.
  /// Public, like admin_get_payment_log (payments are public in the ICRC-3 log).
  public query ({ caller }) func get_payment_log_for(p : Principal, offset : Nat, limit : Nat) : async {
    #Ok : { payments : [T.PaymentLogEntry]; total_count : Nat; has_more : Bool };
    #Err : Text;
  } {
    ignore caller;
    let mine = Array.filter<T.PaymentLogEntry>(payment_log, func(e) { e.payer == p });
    let total = mine.size();
    let lim = Nat.min(limit, 1000);
    if (offset >= total or lim == 0) { return #Ok({ payments = []; total_count = total; has_more = offset < total and lim == 0 }) };
    let n = Nat.min(lim, total - offset);
    // newest first: index total-1-offset downwards
    let page = Array.tabulate<T.PaymentLogEntry>(n, func(i) { mine[total - 1 - offset - i] });
    #Ok({ payments = page; total_count = total; has_more = offset + n < total });
  };

  /// The caller's ICP payment subaccount balance (lock-fee deposits not used by a lock) back to the
  /// caller's own default account, less the ICP ledger fee. Refused while a lock creation of the
  /// caller is running (it may be about to charge that balance). Logged as sneedlock_payment_withdraw.
  public shared ({ caller }) func withdraw_payment_balance() : async { #Ok : { amount : Nat; icp_tx : Nat }; #Err : Text } {
    if (Principal.isAnonymous(caller)) { return #Err("The anonymous principal has no payment balance") };
    let correlation_id = get_next_correlation_id();
    let subaccount = userPaymentSubaccount(caller);
    // For ~1/256 of principals the payment subaccount is their Sneed wallet subaccount (byte 23
    // already 0x50): then locked ICP stays and the wallet's token-operation guard applies too.
    let is_wallet = subaccount == Blob.fromArray(PrincipalToSubaccount(caller));
    if (Map.has(payment_ops_in_flight, phash, caller) or (is_wallet and is_token_op_locked(caller))) {
      let msg = "A lock creation or payment withdrawal is in progress for the caller; retry after it completes";
      log_error(caller, correlation_id, msg);
      return #Err(msg);
    };
    Map.set(payment_ops_in_flight, phash, caller, ());
    if (is_wallet) { lock_token_op(caller) };
    let icp = Principal.fromText(ICP_LEDGER_ID);
    let icpLedger = actor (ICP_LEDGER_ID) : actor {
      icrc1_balance_of : shared query { owner : Principal; subaccount : ?Blob } -> async Nat;
      icrc1_transfer : shared TransferArgs -> async T.TransferResult;
    };
    try {
      let balance = try { await icpLedger.icrc1_balance_of({ owner = this_canister_id(); subaccount = ?subaccount }) } catch (e) {
        let msg = "Reading the payment balance failed: " # Error.message(e);
        log_error(caller, correlation_id, msg);
        return #Err(msg);
      };
      let locked = if (is_wallet) { clear_expired_locks_for_principal<system>(caller, correlation_id); get_summed_locks_from_principal_and_token(caller, icp) } else { 0 };
      let fee = Nat64.toNat(ICP_FEE);
      let free = if (balance > locked) { balance - locked } else { 0 };
      if (free <= fee) {
        let msg = "Nothing to withdraw: payment balance " # Nat.toText(balance) # " e8s" # (if (locked > 0) { ", locked " # Nat.toText(locked) } else { "" }) # ", ledger fee " # Nat.toText(fee);
        log_info(caller, correlation_id, msg);
        return #Err(msg);
      };
      let amount = free - fee;
      let to : Account = { owner = caller; subaccount = null };
      let args : TransferArgs = { from_subaccount = ?subaccount; to; amount; fee = ?fee; memo = ?Text.encodeUtf8("SLPW"); created_at_time = ?NowAsNat64() };
      let result = try { await icpLedger.icrc1_transfer(args) } catch (e) {
        let msg = "The ICP transfer failed with an unknown outcome: " # Error.message(e) # ". Check getPaymentBalance before retrying (correlation id " # Nat.toText(correlation_id) # ")";
        log_error(caller, correlation_id, msg);
        return #Err(msg);
      };
      switch (result) {
        case (#Ok(tx)) {
          icrc3_add<system>("sneedlock_payment_withdraw", [
            ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("owner", Icrc3Log.principal(caller)),
            ("amount", #Nat(amount)), ("fee", #Nat(fee)), ("to", Icrc3Log.account(caller, null)), ("icp_tx", #Nat(tx)),
          ]);
          log_info(caller, correlation_id, "Payment balance withdrawn: " # Nat.toText(amount) # " e8s to the caller, ICP block " # Nat.toText(tx));
          #Ok({ amount; icp_tx = tx });
        };
        case (#Err(e)) {
          let msg = "The ICP transfer failed: " # debug_show(e);
          log_error(caller, correlation_id, msg);
          #Err(msg);
        };
      };
    } finally {
      Map.delete(payment_ops_in_flight, phash, caller);
      if (is_wallet) { unlock_token_op(caller) };
    };
  };

  // Query: Get payment subaccount for a user
  public query func getPaymentSubaccount(user : Principal) : async Blob {
    userPaymentSubaccount(user);
  };

  // Query: Get payment balance for a user
  // An update call that calls the ICP ledger: rate-limited per caller (audit 2026-11-02, LOW), so
  // a script cannot make this canister pay for an endless stream of ledger calls.
  public shared ({ caller }) func getPaymentBalance(user : Principal) : async Nat {
    if (not rate_take(caller, "payment_balance")) { throw Error.reject(rate_limited_text("payment_balance")) };
    let subaccount = userPaymentSubaccount(user);
    let icpLedger = actor(ICP_LEDGER_ID) : actor {
      icrc1_balance_of : shared query { owner : Principal; subaccount : ?Blob } -> async Nat;
    };
    
    await icpLedger.icrc1_balance_of({
      owner = this_canister_id();
      subaccount = ?subaccount;
    });
  };

  // Check if user is premium
  private func checkUserPremium(user : Principal) : async* Bool {
    switch (sneed_premium_canister_id) {
      case (?canisterId) {
        await* PremiumClient.isPremium(premium_cache, canisterId, user);
      };
      case null { false };
    };
  };

  // Get effective lock fee for a user (based on premium status and lock type)
  // An update call that may call Sneed Premium: rate-limited per caller like getPaymentBalance.
  public shared ({ caller }) func getEffectiveLockFee(user : Principal, is_position_lock : Bool) : async {
    fee_e8s : Nat64;
    is_premium : Bool;
  } {
    if (not rate_take(caller, "effective_fee")) { throw Error.reject(rate_limited_text("effective_fee")) };
    let is_premium = await* checkUserPremium(user);
    // the lowest applicable price, special prices included (capped to the Nat64 of this answer)
    let (fee, _) = effectiveLockFee(user, is_premium, is_position_lock);
    { fee_e8s = Nat64.fromNat(Nat.min(fee, 18_446_744_073_709_551_615)); is_premium };
  };

  ////////////////
  // Special prices (spec/special_prices.md)
  ////////////////

  /// The lowest applicable lock fee for `user` and the tier that gave it: regular, premium (members),
  /// admin (admins who are people) or partner (an entry that has not expired).
  private func effectiveLockFee(user : Principal, is_premium : Bool, is_position_lock : Bool) : (Nat, SP.Tier) {
    let pick = func(p : SpecialLockPrices) : ?Nat { if (is_position_lock) { p.position_lock_fee_icp_e8s } else { p.token_lock_fee_icp_e8s } };
    let regular = Nat64.toNat(if (is_position_lock) { position_lock_fee_icp_e8s } else { token_lock_fee_icp_e8s });
    let premium = if (is_premium) { ?Nat64.toNat(if (is_position_lock) { premium_position_lock_fee_icp_e8s } else { premium_token_lock_fee_icp_e8s }) } else { null };
    let admin = if (isAdmin(user) and SP.isPerson(user)) { pick(special_admin_prices) } else { null };
    let partner = switch (SP.activePartner(special_partner_prices, user, Time.now())) { case (?e) { pick(e.prices) }; case null { null } };
    SP.lowest(regular, premium, admin, partner);
  };

  private func specialPricesFields(p : SpecialLockPrices) : [(Text, ?Nat)] {
    [("token_lock_fee_icp_e8s", p.token_lock_fee_icp_e8s), ("position_lock_fee_icp_e8s", p.position_lock_fee_icp_e8s)];
  };

  private func validSpecialPrices(p : SpecialLockPrices) : ?Text {
    let max64 = 18_446_744_073_709_551_615;
    for ((k, v) in specialPricesFields(p).vals()) {
      switch (v) { case (?n) { if (n > max64) { return ?(k # " does not fit in 64 bits") } }; case null {} };
    };
    null;
  };

  /// Admin: set the admin prices (applies to admins who are people; null = no admin price for that fee).
  public shared ({ caller }) func set_admin_prices(prices : SpecialLockPrices) : async { #ok; #err : Text } {
    if (not isAdmin(caller)) { return #err("Only admins can set admin prices") };
    set_admin_prices_impl<system>(caller, prices);
  };

  private func set_admin_prices_impl<system>(caller : Principal, prices : SpecialLockPrices) : { #ok; #err : Text } {
    switch (validSpecialPrices(prices)) { case (?e) { return #err(e) }; case null {} };
    let old = special_admin_prices;
    special_admin_prices := prices;
    icrc3_config<system>(caller, get_next_correlation_id(), "admin_prices", SP.overridesValue(specialPricesFields(prices)), ?SP.overridesValue(specialPricesFields(old)));
    #ok;
  };

  /// Admin: add or replace a partner's prices (public label, overrides, optional expiry in ns).
  public shared ({ caller }) func set_partner_prices(partner : Principal, entry : SpecialLockPartner) : async { #ok; #err : Text } {
    if (not isAdmin(caller)) { return #err("Only admins can set partner prices") };
    set_partner_prices_impl<system>(caller, partner, entry);
  };

  private func set_partner_prices_impl<system>(caller : Principal, partner : Principal, entry : SpecialLockPartner) : { #ok; #err : Text } {
    switch (SP.validatePartner(special_partner_prices, partner, entry, Time.now())) { case (?e) { return #err(e) }; case null {} };
    switch (validSpecialPrices(entry.prices)) { case (?e) { return #err(e) }; case null {} };
    let old = Map.get(special_partner_prices, phash, partner);
    Map.set(special_partner_prices, phash, partner, entry);
    icrc3_partner_config<system>(caller, partner, SP.partnerValue(entry.label_, specialPricesFields(entry.prices), entry.expires_at),
      switch (old) { case (?o) { ?SP.partnerValue(o.label_, specialPricesFields(o.prices), o.expires_at) }; case null { null } });
    #ok;
  };

  /// Admin: remove a partner's prices.
  public shared ({ caller }) func remove_partner_prices(partner : Principal) : async { #ok; #err : Text } {
    if (not isAdmin(caller)) { return #err("Only admins can remove partner prices") };
    remove_partner_prices_impl<system>(caller, partner);
  };

  private func remove_partner_prices_impl<system>(caller : Principal, partner : Principal) : { #ok; #err : Text } {
    switch (Map.remove(special_partner_prices, phash, partner)) {
      case (?o) {
        icrc3_partner_config<system>(caller, partner, #Text("removed"), ?SP.partnerValue(o.label_, specialPricesFields(o.prices), o.expires_at));
        #ok;
      };
      case null { #err("No partner prices for " # Principal.toText(partner)) };
    };
  };

  private func icrc3_partner_config<system>(caller : Principal, partner : Principal, value : T3.Value, old_value : ?T3.Value) {
    let base : [(Text, T3.Value)] = [("cid", #Nat(get_next_correlation_id())), ("caller", Icrc3Log.principal(caller)), ("key", #Text("partner_prices")), ("partner", Icrc3Log.principal(partner)), ("value", value)];
    icrc3_add<system>("sneedlock_config_update", switch (old_value) { case (?o) { Array.append(base, [("old_value", o)]) }; case null { base } });
  };

  /// Public: the admin prices and every partner entry (expired ones too, with their expiry).
  public query func get_special_prices() : async { admin_prices : SpecialLockPrices; partners : [SP.PartnerListing<SpecialLockPrices>] } {
    { admin_prices = special_admin_prices; partners = SP.listing(special_partner_prices) };
  };

  /// Public: the special prices that apply to `p` (admin prices when it is an admin who is a person;
  /// its partner entry when it has one that has not expired).
  public query func get_special_prices_for(p : Principal) : async { admin_prices : ?SpecialLockPrices; partner : ?SpecialLockPartner } {
    {
      admin_prices = if (isAdmin(p) and SP.isPerson(p)) { ?special_admin_prices } else { null };
      partner = SP.activePartner(special_partner_prices, p, Time.now());
    };
  };

  /// Admin: the price tier of payment log entries, by payment id (null for payments made before special prices).
  public shared query ({ caller }) func admin_get_payment_price_tiers(ids : [Nat]) : async [(Nat, ?Text)] {
    ignore caller; // public, like admin_get_payment_log (the price tier of each payment)
    if (ids.size() > 1000) { Debug.trap("At most 1000 payment ids per call") };
    Array.map<Nat, (Nat, ?Text)>(ids, func(id) { (id, switch (Map.get(payment_price_tiers, nhash, id)) { case (?t) { ?SP.tierText(t) }; case null { null } }) });
  };

  // Collect ICP lock fee from user's payment subaccount
  // Verify that user has sufficient ICP in payment subaccount (balance check only)
  // Returns the fee amount if sufficient, or error if insufficient
  // For ~1/256 of principals the payment subaccount IS their Sneed wallet subaccount (byte 23 of
  // the wallet subaccount is already 0x50): the ICP they locked sits in the same account, so the fee
  // may only come from what is not locked there (audit 2026-11-02, M2; as withdraw_payment_balance).
  private func payment_is_wallet(p : Principal) : Bool {
    userPaymentSubaccount(p) == Blob.fromArray(PrincipalToSubaccount(p));
  };

  /// ICP locked in `p`'s payment subaccount: their ICP token locks when it is their wallet, else 0.
  private func locked_in_payment_subaccount<system>(p : Principal, correlation_id : Nat) : Nat {
    if (not payment_is_wallet(p)) { return 0 };
    clear_expired_locks_for_principal<system>(p, correlation_id);
    get_summed_locks_from_principal_and_token(p, Principal.fromText(ICP_LEDGER_ID));
  };

  /// `pending_icp_lock`: ICP about to be locked by the call verifying the fee (a token lock of ICP),
  /// which must stay in the account too.
  private func verifyLockFeeIcp(caller : Principal, correlation_id : Nat, is_position_lock : Bool, pending_icp_lock : Nat) : async* { #Ok : (Nat, SP.Tier); #Err : Text } {
    // Check premium status and get effective fee (the lowest applicable price, spec/special_prices.md)
    let is_premium = await* checkUserPremium(caller);
    let (fee_nat, tier) = effectiveLockFee(caller, is_premium, is_position_lock);
    
    // If fee is 0, no payment needed
    if (fee_nat == 0) {
      log_info(caller, correlation_id, "Lock fee is 0, no payment required");
      return #Ok((0, tier));
    };
    
    // Check payment balance
    let subaccount = userPaymentSubaccount(caller);
    let icpLedger = actor(ICP_LEDGER_ID) : actor {
      icrc1_balance_of : shared query { owner : Principal; subaccount : ?Blob } -> async Nat;
    };
    
    let balance = await icpLedger.icrc1_balance_of({
      owner = this_canister_id();
      subaccount = ?subaccount;
    });
    
    let locked = if (payment_is_wallet(caller)) { locked_in_payment_subaccount<system>(caller, correlation_id) + pending_icp_lock } else { 0 };
    let available = if (balance > locked) { balance - locked } else { 0 };
    if (available < fee_nat) {
      let lockedText = if (locked > 0) { " (balance " # Nat.toText(balance) # " e8s, of which " # Nat.toText(locked) # " e8s are locked)" } else { "" };
      log_error(caller, correlation_id, "Insufficient ICP payment. Required: " # Nat.toText(fee_nat) # ", Available: " # Nat.toText(available) # lockedText);
      return #Err("Insufficient ICP payment. Required: " # Nat.toText(fee_nat) # " e8s, Available: " # Nat.toText(available) # " e8s" # lockedText);
    };
    
    log_info(caller, correlation_id, "ICP payment verified: " # Nat.toText(fee_nat) # " e8s available (" # SP.tierText(tier) # " price)");
    #Ok((fee_nat, tier));
  };

  // Charge the ICP lock fee (transfer from user's payment subaccount to main account)
  // Should only be called after lock is successfully created
  private func chargeLockFeeIcp(caller : Principal, correlation_id : Nat, fee_nat : Nat, lock_type : T.LockType, tier : SP.Tier) : async { #Ok : Nat; #Err : Text } {
    // If fee is 0, nothing to charge
    if (fee_nat == 0) {
      return #Ok(0);
    };
    
    let icp_fee_nat = Nat64.toNat(ICP_FEE);
    let subaccount = userPaymentSubaccount(caller);
    
    let icpLedger = actor(ICP_LEDGER_ID) : actor {
      icrc1_transfer : shared {
        to : { owner : Principal; subaccount : ?Blob };
        fee : ?Nat;
        memo : ?Blob;
        from_subaccount : ?Blob;
        created_at_time : ?Nat64;
        amount : Nat;
      } -> async { #Ok : Nat; #Err : T.TransferError };
    };
    
    // Transfer fee to configured recipient (or this canister's main account by default)
    let recipient_owner = switch (icp_fee_recipient_principal) {
      case (?p) { p };
      case null { this_canister_id() };
    };
    let transfer_amount = if (fee_nat > icp_fee_nat) { fee_nat - icp_fee_nat } else { 0 };
    if (transfer_amount > 0 and payment_is_wallet(caller)) {
      // The account also holds locked ICP: the fee only from what is not locked, read again now
      // (the lock just created may itself be an ICP lock).
      let reader = actor (ICP_LEDGER_ID) : actor { icrc1_balance_of : shared query { owner : Principal; subaccount : ?Blob } -> async Nat };
      let balance = try { await reader.icrc1_balance_of({ owner = this_canister_id(); subaccount = ?subaccount }) } catch (e) {
        log_error(caller, correlation_id, "Lock fee not charged: reading the payment balance failed: " # Error.message(e));
        return #Err("Reading the payment balance failed: " # Error.message(e));
      };
      let locked = locked_in_payment_subaccount<system>(caller, correlation_id);
      if (balance < locked + fee_nat) {
        log_error(caller, correlation_id, "Lock fee not charged: it would take locked ICP (balance " # Nat.toText(balance) # ", locked " # Nat.toText(locked) # ", fee " # Nat.toText(fee_nat) # ")");
        return #Err("The fee would take locked ICP");
      };
    };
    if (transfer_amount > 0) {
      let transfer_result = await icpLedger.icrc1_transfer({
        to = { owner = recipient_owner; subaccount = icp_fee_recipient_subaccount };
        fee = ?icp_fee_nat;
        memo = null;
        from_subaccount = ?subaccount;
        created_at_time = null;
        amount = transfer_amount;
      });
      
      switch (transfer_result) {
        case (#Ok(blockIdx)) {
          // Update stats based on lock type
          switch (lock_type) {
            case (#TokenLock) { total_token_lock_fees_collected_e8s += fee_nat; };
            case (#PositionLock) { total_position_lock_fees_collected_e8s += fee_nat; };
          };
          
          // Record payment in log
          let payment_entry : T.PaymentLogEntry = {
            id = next_payment_log_id;
            timestamp = TimeAsNat64(Time.now());
            payer = caller;
            amount_e8s = fee_nat;
            icp_transaction_id = blockIdx;
            lock_type = lock_type;
            correlation_id = correlation_id;
          };
          payment_log := Array.append(payment_log, [payment_entry]);
          Map.set(payment_price_tiers, nhash, payment_entry.id, tier);
          next_payment_log_id += 1;
          
          icrc3_add<system>("sneedlock_fee_pay", [
            ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("payer", Icrc3Log.principal(caller)),
            ("lock_type", #Text(switch (lock_type) { case (#TokenLock) "token"; case (#PositionLock) "position" })),
            ("fee_e8s", #Nat(fee_nat)), ("amount_e8s", #Nat(transfer_amount)),
            ("to", Icrc3Log.account(recipient_owner, icp_fee_recipient_subaccount)), ("icp_tx", #Nat(blockIdx)),
            ("price_tier", #Text(SP.tierText(tier))),
          ]);
          log_info(caller, correlation_id, "ICP lock fee charged: " # Nat.toText(transfer_amount) # " e8s, block: " # Nat.toText(blockIdx));
          #Ok(fee_nat);
        };
        case (#Err(e)) {
          log_error(caller, correlation_id, "Failed to charge ICP lock fee: " # debug_show(e));
          #Err("Failed to charge ICP payment: " # debug_show(e));
        };
      };
    } else {
      // Fee is less than ICP transaction fee, consider it paid
      log_info(caller, correlation_id, "Lock fee less than ICP tx fee, considered paid");
      #Ok(fee_nat);
    };
  };

  ////////////////
  // Claim and Withdraw Queue
  ////////////////

  // Helper: Get oldest pending request
  // ---------------------------------------------------------------------------
  // Fee claims for locked positions
  //
  // ICPSwap's claimToSubaccount collects a position's accrued fees and has the
  // pool deliver them straight to the caller's account at the given subaccount.
  // sneed_lock passes the owner's wallet subaccount on this canister, so the fees
  // land in the owner's own balance with no shared-account accounting here.
  // Delivery is performed by the pool's withdraw queue shortly after the call
  // returns. A bounded history of claims is kept for owners and admins.
  // ---------------------------------------------------------------------------

  private func archive_completed_request(request : ClaimRequest) : () {
    completed_claim_requests := Array.append(completed_claim_requests, [request]);
    if (completed_claim_requests.size() > 1000) {
      let start_index = completed_claim_requests.size() - 1000;
      completed_claim_requests := Array.subArray(completed_claim_requests, start_index, 1000);
    };
  };

  private func archive_failed_request(request : ClaimRequest) : () {
    failed_claim_requests := Array.append(failed_claim_requests, [request]);
    if (failed_claim_requests.size() > 1000) {
      let start_index = failed_claim_requests.size() - 1000;
      failed_claim_requests := Array.subArray(failed_claim_requests, start_index, 1000);
    };
  };

  private func claim_position_fees_internal(
    caller : Principal,
    swap_canister_id : T.SwapCanisterId,
    position_id : T.PositionId,
    correlation_id : Nat
  ) : async* { #Ok : ClaimRequest; #Err : Text } {
    log_info(caller, correlation_id, "Claiming fees for position " # debug_show(position_id) # " on swap canister " # debug_show(swap_canister_id));

    if (not has_claimed_position_impl(caller, swap_canister_id, position_id)) {
      let error = "Caller does not own position " # debug_show(position_id) # " on swap canister " # debug_show(swap_canister_id);
      log_error(caller, correlation_id, error);
      return #Err(error);
    };

    let (token0, token1) = switch (get_position_lock(caller, swap_canister_id, position_id)) {
      case (?lock) { (lock.token0, lock.token1) };
      case null {
        let error = "Position " # debug_show(position_id) # " is not locked";
        log_error(caller, correlation_id, error);
        return #Err(error);
      };
    };

    if (is_pool_op_locked(swap_canister_id)) {
      let error = "Busy: another operation is in progress on this pool; please retry in a few seconds";
      log_error(caller, correlation_id, error);
      return #Err(error);
    };
    lock_pool_op(swap_canister_id);
    try {
      await* claim_position_fees_locked(caller, swap_canister_id, position_id, token0, token1, correlation_id);
    } finally {
      unlock_pool_op(swap_canister_id);
    };
  };

  private func claim_position_fees_locked(
    caller : Principal,
    swap_canister_id : T.SwapCanisterId,
    position_id : T.PositionId,
    token0 : T.TokenType,
    token1 : T.TokenType,
    correlation_id : Nat
  ) : async* { #Ok : ClaimRequest; #Err : Text } {
    next_claim_request_id += 1;
    let now = TimeAsNat64(Time.now());
    let request : ClaimRequest = {
      request_id = next_claim_request_id;
      caller;
      swap_canister_id;
      position_id;
      token0;
      token1;
      status = #Processing;
      created_at = now;
      started_processing_at = ?now;
      completed_at = null;
      retry_count = 1;
      last_attempted_at = ?now;
    };

    func fail(message : Text) : { #Ok : ClaimRequest; #Err : Text } {
      log_error(caller, correlation_id, message);
      archive_failed_request({ request with status = #Failed(message); completed_at = ?TimeAsNat64(Time.now()) });
      #Err(message);
    };

    let swap_canister = actor (Principal.toText(swap_canister_id)) : actor {
      claimToSubaccount : (args : { positionId : Nat; subaccount : Blob }) -> async { #ok : { amount0 : Nat; amount1 : Nat }; #err : T.SwapCanisterError };
      getUserPosition : (positionId : Nat) -> async { #ok : { tokensOwed0 : Nat; tokensOwed1 : Nat; liquidity : Nat; feeGrowthInside0LastX128 : Nat; feeGrowthInside1LastX128 : Nat }; #err : T.SwapCanisterError };
    };
    let token0_ledger = actor (Principal.toText(token0)) : actor { icrc1_fee : () -> async Nat };
    let token1_ledger = actor (Principal.toText(token1)) : actor { icrc1_fee : () -> async Nat };

    // The pool charges the ledger fee on delivery and drops any amount at or
    // below the fee, so only claim when at least one side is worth delivering.
    let (token0_fee, token1_fee, tokens_owed0, tokens_owed1) = try {
      let fee0 = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) token0_ledger.icrc1_fee();
      let fee1 = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) token1_ledger.icrc1_fee();
      switch (await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) swap_canister.getUserPosition(position_id)) {
        case (#ok(info)) { (fee0, fee1, info.tokensOwed0, info.tokensOwed1) };
        case (#err(err)) { return fail("Failed to get position info: " # debug_show(err)) };
      };
    } catch (e) {
      return fail("Failed to query fees or position: " # Error.message(e));
    };

    if (tokens_owed0 <= token0_fee and tokens_owed1 <= token1_fee) {
      return fail("Insufficient rewards to claim. Token0: " # debug_show(tokens_owed0) # " (need > " # debug_show(token0_fee) # "), Token1: " # debug_show(tokens_owed1) # " (need > " # debug_show(token1_fee) # ")");
    };

    let subaccount = Blob.fromArray(PrincipalToSubaccount(caller));
    let claim_result = try {
      await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) swap_canister.claimToSubaccount({ positionId = position_id; subaccount });
    } catch (e) {
      // The pool either rolled the claim back or will still deliver to the
      // owner's subaccount from its own queue; sneed_lock never holds the funds.
      return fail("Claim call failed with unknown outcome: " # Error.message(e));
    };

    switch (claim_result) {
      case (#err(err)) { fail("Claim failed: " # debug_show(err)) };
      case (#ok(amounts)) {
        let delivered0 = if (amounts.amount0 > token0_fee) { amounts.amount0 - token0_fee } else { 0 };
        let delivered1 = if (amounts.amount1 > token1_fee) { amounts.amount1 - token1_fee } else { 0 };
        let completed : ClaimRequest = {
          request with
          status = #Completed({
            amount0_claimed = amounts.amount0;
            amount1_claimed = amounts.amount1;
            amount0_transferred = delivered0;
            amount1_transferred = delivered1;
            transfer0_tx_id = null; // the pool performs the ledger transfers
            transfer1_tx_id = null;
          });
          completed_at = ?TimeAsNat64(Time.now());
        };
        // Claimed amounts at or below the fee are credited to this canister's
        // pool account but never delivered: record them as resting dust.
        note_pool_dust(
          swap_canister_id,
          if (amounts.amount0 > 0 and amounts.amount0 <= token0_fee) { amounts.amount0 } else { 0 },
          if (amounts.amount1 > 0 and amounts.amount1 <= token1_fee) { amounts.amount1 } else { 0 }
        );
        archive_completed_request(completed);
        icrc3_add<system>("sneedlock_fees_claim", [
          ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("owner", Icrc3Log.principal(caller)),
          ("pool", Icrc3Log.principal(swap_canister_id)), ("position_id", #Nat(position_id)),
          ("token0", Icrc3Log.principal(token0)), ("token1", Icrc3Log.principal(token1)),
          ("amount0", #Nat(amounts.amount0)), ("amount1", #Nat(amounts.amount1)),
          ("delivered0", #Nat(delivered0)), ("delivered1", #Nat(delivered1)), ("request_id", #Nat(request.request_id)),
        ]);
        log_info(caller, correlation_id, "Claimed fees for position " # debug_show(position_id) # ": token0=" # debug_show(amounts.amount0) # ", token1=" # debug_show(amounts.amount1) # "; delivered by the pool to the owner's wallet subaccount");
        #Ok(completed);
      };
    };
  };

  /// Claim the accrued trading fees of a locked position. The pool delivers
  /// them to the caller's wallet subaccount on this canister.
  public shared ({ caller }) func claim_position_fees(swap_canister_id : T.SwapCanisterId, position_id : T.PositionId) : async T.ClaimFeesResult {
    if (not rate_take(caller, "claim")) { return #Err(rate_limited_text("claim")) };
    let correlation_id = get_next_correlation_id();
    switch (await* claim_position_fees_internal(caller, swap_canister_id, position_id, correlation_id)) {
      case (#Err(e)) { #Err(e) };
      case (#Ok(request)) {
        switch (request.status) {
          case (#Completed(details)) {
            #Ok({ request_id = request.request_id; amount0 = details.amount0_claimed; amount1 = details.amount1_claimed; token0 = request.token0; token1 = request.token1 });
          };
          case _ { #Err("Unexpected claim state") };
        };
      };
    };
  };

  /// Compatibility entry point for older frontends: performs the claim
  /// synchronously and returns the history id, which get_claim_request_status
  /// then reports as completed or failed.
  public shared ({ caller }) func request_claim_and_withdraw(swap_canister_id : T.SwapCanisterId, position_id : T.PositionId) : async ClaimAndWithdrawResult {
    if (not rate_take(caller, "claim")) { return #Err(rate_limited_text("claim")) };
    let correlation_id = get_next_correlation_id();
    switch (await* claim_position_fees_internal(caller, swap_canister_id, position_id, correlation_id)) {
      case (#Ok(request)) { #Ok(request.request_id) };
      case (#Err(e)) { #Err(e) };
    };
  };

  // Query: Get the caller's claim history (completed and failed)
  public query ({ caller }) func get_my_claim_history() : async [ClaimRequest] {
    Array.append(
      Array.filter<ClaimRequest>(completed_claim_requests, func (req) { req.caller == caller }),
      Array.filter<ClaimRequest>(failed_claim_requests, func (req) { req.caller == caller })
    );
  };

  // ---------------------------------------------------------------------------
  // Adding liquidity to a locked position
  // ---------------------------------------------------------------------------

  // Stranded tokens (spec/support_audit.md P1-14): every path of an addition that leaves a
  // user's tokens inside the pool records them, with an ICRC-3 block, so an admin pays exactly
  // that to exactly that user (admin_withdraw_stranded_to_owner), once.
  private func record_stranded<system>(owner : Principal, correlation_id : Nat, pool_id : Principal, ledger : Principal, amount : Nat,
    held_in : T.StrandedHeldIn, uncertain : Bool, reason : Text) : Nat {
    let id = next_stranded_id;
    next_stranded_id += 1;
    let rec : T.Stranded = {
      id; owner; pool = pool_id; ledger; amount; held_in;
      status = if (uncertain) #Uncertain else #Open;
      reason; correlation_id; recorded_at = NowAsNat64();
    };
    Map.set(stranded, nhash, id, rec);
    icrc3_add<system>("sneedlock_stranded", [
      ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(owner)), ("owner", Icrc3Log.principal(owner)),
      ("pool", Icrc3Log.principal(pool_id)), ("ledger", Icrc3Log.principal(ledger)), ("amount", #Nat(amount)),
      ("held_in", #Text(stranded_held_in_text(held_in))), ("outcome", #Text(if (uncertain) "uncertain" else "known")),
      ("stranded_id", #Nat(id)), ("reason", #Text(reason)),
    ]);
    log_error(owner, correlation_id, "ADMIN ACTION: stranded record " # Nat.toText(id) # ": " # Nat.toText(amount) # " of " # Principal.toText(ledger)
      # " for " # Principal.toText(owner) # " in pool " # Principal.toText(pool_id) # " (" # stranded_held_in_text(held_in) # (if (uncertain) ", outcome unknown" else "") # "): " # reason
      # "; pay with admin_withdraw_stranded_to_owner(" # Nat.toText(id) # ", ...)");
    id;
  };

  private func stranded_held_in_text(h : T.StrandedHeldIn) : Text {
    switch (h) { case (#pool_account) "pool_account"; case (#deposit_subaccount) "deposit_subaccount" };
  };

  // Move `amount` of `token` from the caller's backend wallet into this
  // canister's account in the pool: an ICRC-1 transfer to the pool's deposit
  // subaccount for this canister, then the pool's `deposit`. Returns the
  // amount the pool credited.
  private func move_tokens_into_pool(
    caller : Principal,
    correlation_id : Nat,
    pool_id : Principal,
    pool : IcpSwapPool,
    ledger : Icrc1Ledger,
    token : Principal,
    amount : Nat,
    fee : Nat
  ) : async* { #Ok : Nat; #Err : Text } {
    if (amount == 0) { return #Ok(0) };

    let from_subaccount = PrincipalToSubaccount(caller);
    let caller_account : Account = { owner = this_canister_id(); subaccount = ?Blob.fromArray(from_subaccount) };
    let balance = try { await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) ledger.icrc1_balance_of(caller_account) } catch (e) {
      return #Err("Failed to read backend wallet balance for " # debug_show(token) # ": " # Error.message(e));
    };
    // after the balance, as in transfer_tokens: a lock moved to the caller during the await is counted
    let sum_locked = get_summed_locks_from_principal_and_token(caller, token);
    if (balance < amount + fee + sum_locked) {
      return #Err("Insufficient unlocked balance in backend wallet for " # debug_show(token) # ": balance " # debug_show(balance) # ", locked " # debug_show(sum_locked) # ", needed " # debug_show(amount + fee));
    };

    let to : Account = { owner = pool_id; subaccount = ?Blob.fromArray(PrincipalToSubaccount(this_canister_id())) };
    let transfer = try {
      await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) ledger.icrc1_transfer({ from_subaccount = ?Blob.fromArray(from_subaccount); to; amount; fee = ?fee; memo = null; created_at_time = null });
    } catch (e) {
      let sid = record_stranded<system>(caller, correlation_id, pool_id, token, amount, #deposit_subaccount, true,
        "transfer to the pool deposit subaccount failed with unknown outcome: " # Error.message(e) # "; if the wallet still holds it, nothing is stranded");
      return #Err("Transfer of " # debug_show(amount) # " " # debug_show(token) # " to the pool deposit subaccount failed with unknown outcome: " # Error.message(e) # " (stranded record " # Nat.toText(sid) # ")");
    };
    switch (transfer) {
      case (#Err(e)) { return #Err("Transfer of " # debug_show(amount) # " " # debug_show(token) # " to the pool deposit subaccount failed: " # debug_show(e)) };
      case (#Ok(_)) {};
    };
    log_info(caller, correlation_id, "Transferred " # debug_show(amount) # " " # debug_show(token) # " to the deposit subaccount of pool " # debug_show(pool_id));

    let stuck = "ADMIN ACTION: " # debug_show(amount) # " " # debug_show(token) # " for " # debug_show(caller) # " sit in pool " # debug_show(pool_id) # "'s deposit subaccount; an admin pays the stranded record with admin_withdraw_stranded_to_owner";
    let deposited = try { await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) pool.deposit({ token = Principal.toText(token); amount; fee }) } catch (e) {
      let sid = record_stranded<system>(caller, correlation_id, pool_id, token, amount, #deposit_subaccount, true, "pool deposit failed with unknown outcome: " # Error.message(e));
      return #Err("Pool deposit call failed with unknown outcome: " # Error.message(e) # ". " # stuck # " (stranded record " # Nat.toText(sid) # ")");
    };
    switch (deposited) {
      case (#err(e)) {
        let sid = record_stranded<system>(caller, correlation_id, pool_id, token, amount, #deposit_subaccount, false, "pool deposit failed: " # debug_show(e));
        #Err("Pool deposit failed: " # debug_show(e) # ". " # stuck # " (stranded record " # Nat.toText(sid) # ")");
      };
      case (#ok(credited)) {
        log_info(caller, correlation_id, "Pool credited " # debug_show(credited) # " " # debug_show(token));
        #Ok(credited);
      };
    };
  };

  // Send `amount` of `token` from this canister's pool account to the caller's
  // backend wallet. Amounts at or below the fee cannot be delivered and are
  // reported back as dust for the quiescent level. Returns (delivered, dust).
  private func return_pool_balance_to_caller(
    caller : Principal,
    correlation_id : Nat,
    pool_id : Principal,
    pool : IcpSwapPool,
    token : Principal,
    amount : Nat,
    fee : Nat
  ) : async* { #Ok : (Nat, Nat); #Err : Text } {
    if (amount == 0) { return #Ok((0, 0)) };
    if (amount <= fee) { return #Ok((0, amount)) };
    let args = { token = Principal.toText(token); amount; fee; subaccount = Blob.fromArray(PrincipalToSubaccount(caller)) };
    let stuck = "ADMIN ACTION: " # debug_show(amount) # " " # debug_show(token) # " for " # debug_show(caller) # " remain in this canister's account in pool " # debug_show(pool_id) # "; an admin pays the stranded record with admin_withdraw_stranded_to_owner";
    let result = try { await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) pool.withdrawToSubaccount(args) } catch (e) {
      let sid = record_stranded<system>(caller, correlation_id, pool_id, token, amount, #pool_account, true, "returning unused tokens failed with unknown outcome: " # Error.message(e));
      return #Err("Returning unused tokens failed with unknown outcome: " # Error.message(e) # ". " # stuck # " (stranded record " # Nat.toText(sid) # ")");
    };
    switch (result) {
      case (#err(e)) {
        let sid = record_stranded<system>(caller, correlation_id, pool_id, token, amount, #pool_account, false, "returning unused tokens failed: " # debug_show(e));
        #Err("Returning unused tokens failed: " # debug_show(e) # ". " # stuck # " (stranded record " # Nat.toText(sid) # ")");
      };
      case (#ok(_)) {
        log_info(caller, correlation_id, "Returned " # debug_show(amount) # " " # debug_show(token) # " from pool " # debug_show(pool_id) # " to the caller's backend wallet");
        #Ok((amount, 0));
      };
    };
  };

  private func add_liquidity_internal(
    caller : Principal,
    correlation_id : Nat,
    pool_id : Principal,
    position_id : T.PositionId,
    token0 : Principal,
    token1 : Principal,
    amount0 : Nat,
    amount1 : Nat
  ) : async* T.AddLiquidityResult {
    func err(message : Text) : T.AddLiquidityResult {
      log_error(caller, correlation_id, message);
      #Err(message);
    };

    let pool : IcpSwapPool = actor (Principal.toText(pool_id));
    let ledger0 : Icrc1Ledger = actor (Principal.toText(token0));
    let ledger1 : Icrc1Ledger = actor (Principal.toText(token1));

    let (fee0, fee1) = try { (await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) ledger0.icrc1_fee(), await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) ledger1.icrc1_fee()) } catch (e) {
      return err("Failed to query ledger fees: " # Error.message(e));
    };
    // Moving a token in costs one fee for the transfer and one inside the pool's
    // deposit; anything smaller cannot end up as liquidity.
    if (amount0 > 0 and amount0 <= 2 * fee0) { return err("amount0 must exceed twice the ledger fee (" # debug_show(fee0) # ")") };
    if (amount1 > 0 and amount1 <= 2 * fee1) { return err("amount1 must exceed twice the ledger fee (" # debug_show(fee1) # ")") };

    // Quiescence: the live balance must equal the expected resting level.
    let live = try {
      switch (await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) pool.getUserUnusedBalance(this_canister_id())) {
        case (#ok(b)) { b };
        case (#err(e)) { return err("Failed to read pool balance: " # debug_show(e)) };
      };
    } catch (e) { return err("Failed to read pool balance: " # Error.message(e)) };
    let level = switch (Map.get(pool_quiescent_balances, phash, pool_id)) {
      case null { (live.balance0, live.balance1) };
      case (?(l0, l1)) { (Nat.min(l0, live.balance0), Nat.min(l1, live.balance1)) };
    };
    Map.set(pool_quiescent_balances, phash, pool_id, level);
    if (live.balance0 > level.0 or live.balance1 > level.1) {
      return err("Busy: a fee delivery from this pool is still in transit; please retry in a few seconds");
    };

    clear_expired_locks_for_principal<system>(caller, correlation_id);

    // Move both tokens in. If the second fails after the first was credited,
    // return the first before giving up.
    let credited0 = switch (await* move_tokens_into_pool(caller, correlation_id, pool_id, pool, ledger0, token0, amount0, fee0)) {
      case (#Err(m)) { return err(m) };
      case (#Ok(c)) { c };
    };
    let credited1 = switch (await* move_tokens_into_pool(caller, correlation_id, pool_id, pool, ledger1, token1, amount1, fee1)) {
      case (#Err(m)) {
        var note = "";
        switch (await* return_pool_balance_to_caller(caller, correlation_id, pool_id, pool, token0, credited0, fee0)) {
          case (#Ok((_, dust0))) { note_pool_dust(pool_id, dust0, 0); note := " token0 was returned to your backend wallet." };
          case (#Err(m0)) { note := " Returning token0 also failed: " # m0 };
        };
        return err(m # note);
      };
      case (#Ok(c)) { c };
    };

    // Add liquidity. Whatever the outcome, the leftover is measured from the
    // live balance afterwards, which is exact while the pool lock is held.
    let increase_error : ?Text = try {
      switch (await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) pool.increaseLiquidity({ positionId = position_id; amount0Desired = Nat.toText(credited0); amount1Desired = Nat.toText(credited1) })) {
        case (#ok(_)) { null };
        case (#err(e)) { ?("Pool refused to add liquidity: " # debug_show(e)) };
      };
    } catch (e) { ?("increaseLiquidity call failed with unknown outcome: " # Error.message(e)) };
    switch (increase_error) {
      case (?m) { log_error(caller, correlation_id, m) };
      case null { log_info(caller, correlation_id, "Pool accepted liquidity for position " # debug_show(position_id) # " (desired " # debug_show(credited0) # " / " # debug_show(credited1) # ")") };
    };

    // The leftover is unknown when the balance cannot be read: each credited amount is recorded
    // as an upper bound (uncertain), for an admin to pay what the pool shows.
    func strand_unmeasured<system>(why : Text) : Text {
      var ids = "";
      for ((tok, credited) in [(token0, credited0), (token1, credited1)].vals()) {
        if (credited > 0) {
          let sid = record_stranded<system>(caller, correlation_id, pool_id, tok, credited, #pool_account, true,
            "liquidity step done but the leftover could not be measured (" # why # "); amount is an upper bound: pay what the pool shows unused for this addition");
          ids := ids # (if (ids == "") "" else ", ") # Nat.toText(sid);
        };
      };
      "Liquidity step done but reading the pool balance failed: " # why # ". ADMIN ACTION: check this canister's balance in pool " # debug_show(pool_id) # " for " # debug_show(caller) # " (stranded records " # ids # ")";
    };
    let after = try {
      switch (await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) pool.getUserUnusedBalance(this_canister_id())) {
        case (#ok(b)) { b };
        case (#err(e)) { return err(strand_unmeasured<system>(debug_show(e))) };
      };
    } catch (e) { return err(strand_unmeasured<system>(Error.message(e))) };

    func leftover(live_after : Nat, base : Nat, credited : Nat) : Nat {
      let delta = if (live_after > base) { live_after - base } else { 0 };
      if (delta > credited) { credited } else { delta };
    };
    let leftover0 = leftover(after.balance0, level.0, credited0);
    let leftover1 = leftover(after.balance1, level.1, credited1);
    let used0 = credited0 - leftover0;
    let used1 = credited1 - leftover1;

    var returned0 = 0; var returned1 = 0; var dust0 = 0; var dust1 = 0; var return_errors = "";
    switch (await* return_pool_balance_to_caller(caller, correlation_id, pool_id, pool, token0, leftover0, fee0)) {
      case (#Ok((r, d))) { returned0 := r; dust0 := d };
      case (#Err(m)) { return_errors := return_errors # m # " " };
    };
    switch (await* return_pool_balance_to_caller(caller, correlation_id, pool_id, pool, token1, leftover1, fee1)) {
      case (#Ok((r, d))) { returned1 := r; dust1 := d };
      case (#Err(m)) { return_errors := return_errors # m # " " };
    };
    note_pool_dust(pool_id, dust0, dust1);

    if (return_errors != "") {
      // Liquidity may have been added; the unreturned remainder is still in
      // this canister's pool account and the pool stays flagged busy until an
      // admin returns it, since the live balance now exceeds the resting level.
      return err("Added liquidity (used " # debug_show(used0) # " / " # debug_show(used1) # ") but returning the unused remainder failed: " # return_errors);
    };

    let liquidity_tx : [(Text, T3.Value)] = [
      ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("owner", Icrc3Log.principal(caller)),
      ("pool", Icrc3Log.principal(pool_id)), ("position_id", #Nat(position_id)), ("token0", Icrc3Log.principal(token0)), ("token1", Icrc3Log.principal(token1)),
      ("amount0", #Nat(amount0)), ("amount1", #Nat(amount1)), ("credited0", #Nat(credited0)), ("credited1", #Nat(credited1)),
      ("used0", #Nat(used0)), ("used1", #Nat(used1)), ("returned0", #Nat(returned0)), ("returned1", #Nat(returned1)),
    ];
    icrc3_add<system>("sneedlock_liquidity_add", switch (increase_error) {
      case (?m) { Array.append(liquidity_tx, [("increase_error", #Text(m))]) };
      case null { liquidity_tx };
    });
    log_info(caller, correlation_id, "Add liquidity complete for position " # debug_show(position_id) # ": used " # debug_show(used0) # " / " # debug_show(used1) # ", returned " # debug_show(returned0) # " / " # debug_show(returned1));
    #Ok({
      position_id;
      credited0; credited1;
      used0; used1;
      returned0; returned1;
      increase_error;
    });
  };

  /// Add liquidity to a locked ICPSwap position from the caller's backend
  /// wallet. Amounts are in base units; either may be zero (out-of-range
  /// positions take only one token). Tokens the pool does not use, because the
  /// price moved since the amounts were chosen, are returned to the caller's
  /// backend wallet. Only the current owner of the lock may add.
  public shared ({ caller }) func add_liquidity_to_locked_position(
    swap_canister_id : T.SwapCanisterId,
    position_id : T.PositionId,
    amount0 : Nat,
    amount1 : Nat
  ) : async T.AddLiquidityResult {
    let correlation_id = get_next_correlation_id();
    log_info(caller, correlation_id, "Add liquidity requested for position " # debug_show(position_id) # " on pool " # debug_show(swap_canister_id) # ": amount0=" # debug_show(amount0) # ", amount1=" # debug_show(amount1));

    func err(message : Text) : T.AddLiquidityResult {
      log_error(caller, correlation_id, message);
      #Err(message);
    };

    // Only into a genuine ICPSwap pool (the factory confirms it; locks made before that check may
    // sit on any pool). Checked first: the checks below then run after this await.
    switch (get_position_lock(caller, swap_canister_id, position_id)) {
      case (?l) {
        switch (await* pool_refusal(swap_canister_id, ?(l.token0, l.token1))) { case (?why) { return err(why) }; case null {} };
      };
      case null {};
    };
    if (not has_claimed_position_impl(caller, swap_canister_id, position_id)) {
      return err("Caller does not own position " # debug_show(position_id) # " on swap canister " # debug_show(swap_canister_id));
    };
    let lock = switch (get_position_lock(caller, swap_canister_id, position_id)) {
      case (?l) { l };
      case null { return err("Position " # debug_show(position_id) # " is not locked") };
    };
    if (lock.expiry <= NowAsNat64()) {
      return err("The lock on this position has expired; withdraw the position and add liquidity on ICPSwap directly");
    };
    if (amount0 == 0 and amount1 == 0) { return err("Nothing to add") };

    if (is_token_op_locked(caller)) { return err("A token operation is already in progress for this caller; please retry") };
    if (is_pool_op_locked(swap_canister_id)) { return err("Busy: another operation is in progress on this pool; please retry in a few seconds") };
    lock_token_op(caller);
    lock_pool_op(swap_canister_id);
    try {
      await* add_liquidity_internal(caller, correlation_id, swap_canister_id, position_id, lock.token0, lock.token1, amount0, amount1);
    } finally {
      unlock_pool_op(swap_canister_id);
      unlock_token_op(caller);
    };
  };

  // Claim history, paged (v2: the whole-history queries were removed, their replies grow).
  public query func get_claim_requests_page(q : T.ClaimRequestPageQuery) : async [ClaimRequest] {
    let take = switch (q.take) { case (?t) Nat.min(t, 500); case null 100 };
    let src = if (q.failed) failed_claim_requests else completed_claim_requests;
    let after = Array.filter<ClaimRequest>(src, func(r) { switch (q.prev) { case (?p) r.request_id > p; case null true } });
    let sorted = Array.sort<ClaimRequest>(after, func(a, b) { Nat.compare(a.request_id, b.request_id) });
    if (sorted.size() <= take) sorted else Array.tabulate<ClaimRequest>(take, func(i) { sorted[i] });
  };

  /// get_claim_requests_page for one owner (the principal that claimed), same paging.
  public query func get_claim_requests_page_for(owner : Principal, q : T.ClaimRequestPageQuery) : async [ClaimRequest] {
    let take = switch (q.take) { case (?t) Nat.min(t, 500); case null 100 };
    let src = if (q.failed) failed_claim_requests else completed_claim_requests;
    let after = Array.filter<ClaimRequest>(src, func(r) { r.caller == owner and (switch (q.prev) { case (?p) r.request_id > p; case null true }) });
    let sorted = Array.sort<ClaimRequest>(after, func(a, b) { Nat.compare(a.request_id, b.request_id) });
    if (sorted.size() <= take) sorted else Array.tabulate<ClaimRequest>(take, func(i) { sorted[i] });
  };

  // Query: Get claim request status by ID (searches completed and failed history).
  // Claims are synchronous now; the #Active variant is kept for interface compatibility.
  public query func get_claim_request_status(request_id : ClaimRequestId) : async ?{
    #Active : ClaimRequest;
    #Completed : ClaimRequest;
    #Failed : ClaimRequest;
  } {
    switch (Array.find<ClaimRequest>(completed_claim_requests, func (req) { req.request_id == request_id })) {
      case (?completed_req) { ?#Completed(completed_req) };
      case null {
        switch (Array.find<ClaimRequest>(failed_claim_requests, func (req) { req.request_id == request_id })) {
          case (?failed_req) { ?#Failed(failed_req) };
          case null { null };
        };
      };
    };
  };

  // Query: Get specific completed claim request by ID
  public query func get_completed_claim_request(request_id : ClaimRequestId) : async ?ClaimRequest {
    Array.find<ClaimRequest>(completed_claim_requests, func (req) { req.request_id == request_id });
  };

  // Query: Get specific failed claim request by ID
  public query func get_failed_claim_request(request_id : ClaimRequestId) : async ?ClaimRequest {
    Array.find<ClaimRequest>(failed_claim_requests, func (req) { req.request_id == request_id });
  };

  // Admin: Clear completed requests array
  public shared ({ caller }) func admin_clear_completed_claim_requests() : async Nat {
    if (not isAdmin(caller)) {
      Debug.trap("Only admin can clear completed requests");
    };
    admin_clear_completed_claim_requests_impl<system>(caller);
  };

  private func admin_clear_completed_claim_requests_impl<system>(caller : Principal) : Nat {

    let before_count = completed_claim_requests.size();
    completed_claim_requests := [];

    let correlation_id = get_next_correlation_id();
    log_info(caller, correlation_id, "Cleared completed claim requests, removed " # debug_show(before_count) # " entries");
    icrc3_config<system>(caller, correlation_id, "claim_history_cleared", #Nat(before_count), null);
    
    before_count;
  };

  // Admin: Clear failed requests array
  public shared ({ caller }) func admin_clear_failed_claim_requests() : async Nat {
    if (not isAdmin(caller)) {
      Debug.trap("Only admin can clear failed requests");
    };
    admin_clear_failed_claim_requests_impl<system>(caller);
  };

  private func admin_clear_failed_claim_requests_impl<system>(caller : Principal) : Nat {

    let before_count = failed_claim_requests.size();
    failed_claim_requests := [];

    let correlation_id = get_next_correlation_id();
    log_info(caller, correlation_id, "Cleared failed claim requests, removed " # debug_show(before_count) # " entries");
    icrc3_config<system>(caller, correlation_id, "failed_claim_history_cleared", #Nat(before_count), null);
    
    before_count;
  };


  // Admin: inspect this canister's unused balance held inside a swap pool.
  // Normally zero; a non-zero balance means a pool-side delivery failed after
  // a claim and the amount is waiting in the pool under this canister's account.
  public shared ({ caller }) func admin_get_pool_unused_balance(swap_canister_id : T.SwapCanisterId) : async { #Ok : { balance0 : Nat; balance1 : Nat }; #Err : Text } {
    if (not isAdmin(caller)) {
      Debug.trap("Only admin can query pool balances");
    };
    let swap_canister = actor (Principal.toText(swap_canister_id)) : actor {
      getUserUnusedBalance : (principal : Principal) -> async { #ok : { balance0 : Nat; balance1 : Nat }; #err : T.SwapCanisterError };
    };
    try {
      switch (await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) swap_canister.getUserUnusedBalance(this_canister_id())) {
        case (#ok(balances)) { #Ok(balances) };
        case (#err(err)) { #Err(debug_show(err)) };
      };
    } catch (e) {
      #Err(Error.message(e));
    };
  };

  // Admin: re-run a pool deposit for tokens that were transferred to the
  // pool's deposit subaccount for this canister but never credited (a failed
  // `deposit` during a liquidity addition). Credits this canister's pool
  // account; pay it out with admin_withdraw_stranded_to_owner (of its stranded record).
  public shared ({ caller }) func admin_pool_deposit(swap_canister_id : T.SwapCanisterId, token_ledger : T.TokenType, amount : Nat) : async { #Ok : Nat; #Err : Text } {
    if (not isAdmin(caller)) {
      Debug.trap("Only admin can run pool deposits");
    };
    await* admin_pool_deposit_impl<system>(caller, swap_canister_id, token_ledger, amount);
  };

  private func admin_pool_deposit_impl<system>(caller : Principal, swap_canister_id : T.SwapCanisterId, token_ledger : T.TokenType, amount : Nat) : async* { #Ok : Nat; #Err : Text } {
    let correlation_id = get_next_correlation_id();
    log_info(caller, correlation_id, "Admin re-running pool deposit of " # debug_show(amount) # " " # debug_show(token_ledger) # " into pool " # debug_show(swap_canister_id));
    let pool : IcpSwapPool = actor (Principal.toText(swap_canister_id));
    let ledger : Icrc1Ledger = actor (Principal.toText(token_ledger));
    try {
      let fee = await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) ledger.icrc1_fee();
      switch (await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) pool.deposit({ token = Principal.toText(token_ledger); amount; fee })) {
        case (#ok(credited)) {
          log_info(caller, correlation_id, "Pool credited " # debug_show(credited));
          icrc3_add<system>("sneedlock_admin_pool_deposit", [
            ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("pool", Icrc3Log.principal(swap_canister_id)), ("ledger", Icrc3Log.principal(token_ledger)),
            ("amount", #Nat(amount)), ("credited", #Nat(credited)),
          ]);
          #Ok(credited);
        };
        case (#err(e)) { let msg = "Pool deposit failed: " # debug_show(e); log_error(caller, correlation_id, msg); #Err(msg) };
      };
    } catch (e) {
      let msg = "Pool deposit call failed: " # Error.message(e);
      log_error(caller, correlation_id, msg);
      #Err(msg);
    };
  };


  /// Stranded records (spec/support_audit.md P1-14), ascending ids after `prev`; public, like
  /// their sneedlock_stranded blocks.
  public query func get_stranded(q : T.StrandedQuery) : async [T.Stranded] {
    let take = switch (q.take) { case (?t) Nat.min(t, 500); case null 100 };
    let out = Buffer.Buffer<T.Stranded>(take);
    if (take == 0) { return [] };
    var id = switch (q.prev) { case (?p) p + 1; case null 0 };
    while (id < next_stranded_id and out.size() < take) {
      switch (Map.get(stranded, nhash, id)) {
        case (?r) {
          let owner_ok = switch (q.owner) { case (?o) r.owner == o; case null true };
          let unpaid_ok = (not q.unpaid_only) or (switch (r.status) { case (#Paid(_)) false; case _ true });
          if (owner_ok and unpaid_ok) { out.add(r) };
        };
        case null {};
      };
      id += 1;
    };
    Buffer.toArray(out);
  };

  /// Admin: pay a stranded record to its recorded owner's Sneed wallet, at most its recorded
  /// amount, once. `amount` (null = the recorded amount) may only be lower, for an upper-bound
  /// record. A record still in the deposit subaccount is deposited into the pool first (that step
  /// is kept on the record, so a retry does not deposit twice). An #Uncertain record (a call with
  /// an unknown outcome, or an upper bound) is paid only with `outcome_checked` = true, after the
  /// admin has checked the pool. A pool call with an unknown outcome here leaves it #Uncertain.
  /// A paid record answers #Err with its payment. Logged as sneedlock_stranded_settle.
  public shared ({ caller }) func admin_withdraw_stranded_to_owner(stranded_id : Nat, amount : ?Nat, outcome_checked : Bool) : async { #Ok : T.Stranded; #Err : Text } {
    if (not isAdmin(caller)) { return #Err("Only admins can pay stranded records") };
    await* admin_withdraw_stranded_to_owner_impl<system>(caller, stranded_id, amount, outcome_checked);
  };

  /// The record and the amount a stranded payment would pay, or why it would be refused.
  /// Shared by admin_withdraw_stranded_to_owner and dao_admin (and its validator).
  private func stranded_check(stranded_id : Nat, amount : ?Nat, outcome_checked : Bool) : { #ok : (T.Stranded, Nat); #err : Text } {
    let rec = switch (Map.get(stranded, nhash, stranded_id)) { case (?r) r; case null { return #err("No stranded record " # Nat.toText(stranded_id)) } };
    switch (rec.status) {
      case (#Paid(p)) { return #err("Stranded record " # Nat.toText(stranded_id) # " was already paid: " # debug_show(p)) };
      case (#Uncertain) { if (not outcome_checked) { return #err("Stranded record " # Nat.toText(stranded_id) # " is uncertain (" # rec.reason # "); check the pool, then pass outcome_checked = true") } };
      case (#Open) {};
    };
    let pay = switch (amount) { case (?a) a; case null rec.amount };
    if (pay > rec.amount) { return #err("At most the recorded amount " # Nat.toText(rec.amount)) };
    #ok(rec, pay);
  };

  private func admin_withdraw_stranded_to_owner_impl<system>(caller : Principal, stranded_id : Nat, amount : ?Nat, outcome_checked : Bool) : async* { #Ok : T.Stranded; #Err : Text } {
    let correlation_id = get_next_correlation_id();
    let (rec, pay) = switch (stranded_check(stranded_id, amount, outcome_checked)) { case (#ok(r, p)) (r, p); case (#err(e)) { return #Err(e) } };
    if (Map.has(stranded_in_flight, nhash, stranded_id)) { return #Err("A payment of this record is in progress") };
    if (is_pool_op_locked(rec.pool)) { return #Err("Busy: another operation is in progress on this pool; please retry in a few seconds") };
    Map.set(stranded_in_flight, nhash, stranded_id, ());
    lock_pool_op(rec.pool);
    log_info(caller, correlation_id, "Admin paying stranded record " # Nat.toText(stranded_id) # ": " # Nat.toText(pay) # " to " # Principal.toText(rec.owner));
    let pool : IcpSwapPool = actor (Principal.toText(rec.pool));
    let ledger : Icrc1Ledger = actor (Principal.toText(rec.ledger));
    func fail(msg : Text, uncertain : Bool) : { #Ok : T.Stranded; #Err : Text } {
      if (uncertain) {
        switch (Map.get(stranded, nhash, stranded_id)) { case (?r) { Map.set(stranded, nhash, stranded_id, { r with status = #Uncertain; reason = r.reason # "; " # msg }) }; case null {} };
      };
      log_error(caller, correlation_id, "Stranded record " # Nat.toText(stranded_id) # ": " # msg);
      #Err(msg);
    };
    try {
      let fee = try { await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) ledger.icrc1_fee() } catch (e) { return fail("reading the ledger fee failed: " # Error.message(e), false) };
      var to_withdraw = pay;
      if (rec.held_in == #deposit_subaccount) {
        let deposited = try { await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) pool.deposit({ token = Principal.toText(rec.ledger); amount = pay; fee }) } catch (e) {
          return fail("pool deposit failed with unknown outcome: " # Error.message(e), true);
        };
        switch (deposited) {
          case (#err(e)) { return fail("pool deposit failed: " # debug_show(e), false) };
          case (#ok(credited)) {
            // now credited in the pool: the record says so before anything else can fail
            Map.set(stranded, nhash, stranded_id, { rec with held_in = #pool_account; amount = credited; status = #Open;
              reason = rec.reason # "; deposited " # Nat.toText(pay) # " (credited " # Nat.toText(credited) # ") by " # Principal.toText(caller) });
            icrc3_add<system>("sneedlock_admin_pool_deposit", [
              ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("pool", Icrc3Log.principal(rec.pool)), ("ledger", Icrc3Log.principal(rec.ledger)),
              ("amount", #Nat(pay)), ("credited", #Nat(credited)), ("stranded_id", #Nat(stranded_id)),
            ]);
            to_withdraw := credited;
          };
        };
      };
      if (to_withdraw <= fee) { return fail("the amount " # Nat.toText(to_withdraw) # " does not exceed the ledger fee " # Nat.toText(fee), false) };
      let args = { token = Principal.toText(rec.ledger); amount = to_withdraw; fee; subaccount = Blob.fromArray(PrincipalToSubaccount(rec.owner)) };
      let result = try { await (with timeout = UNTRUSTED_CALL_TIMEOUT_S) pool.withdrawToSubaccount(args) } catch (e) {
        return fail("pool withdrawal failed with unknown outcome: " # Error.message(e), true);
      };
      switch (result) {
        case (#err(e)) { fail("pool withdrawal failed: " # debug_show(e), false) };
        case (#ok(accepted)) {
          let cur = switch (Map.get(stranded, nhash, stranded_id)) { case (?r) r; case null rec };
          let paid : T.Stranded = { cur with status = #Paid({ at = NowAsNat64(); by = caller; amount = to_withdraw; accepted; correlation_id }) };
          Map.set(stranded, nhash, stranded_id, paid);
          icrc3_add<system>("sneedlock_stranded_settle", [
            ("cid", #Nat(correlation_id)), ("caller", Icrc3Log.principal(caller)), ("owner", Icrc3Log.principal(rec.owner)),
            ("pool", Icrc3Log.principal(rec.pool)), ("ledger", Icrc3Log.principal(rec.ledger)), ("stranded_id", #Nat(stranded_id)),
            ("amount", #Nat(to_withdraw)), ("accepted", #Nat(accepted)), ("to", Icrc3Log.account(this_canister_id(), ?Blob.fromArray(PrincipalToSubaccount(rec.owner)))),
          ]);
          log_info(caller, correlation_id, "Stranded record " # Nat.toText(stranded_id) # " paid: " # Nat.toText(to_withdraw) # " to the Sneed wallet of " # Principal.toText(rec.owner));
          #Ok(paid);
        };
      };
    } finally {
      unlock_pool_op(rec.pool);
      Map.delete(stranded_in_flight, nhash, stranded_id);
    };
  };

  ////////////////
  // upgrading
  ////////////////

  // save state to stable arrays
  system func preupgrade() {
    /// stableLocks
    stableLocks := get_fully_qualified_locks();

    /// stable_position_ownerships
    var list_stable_position_ownerships = List.nil<T.FullyQualifiedPosition>();
    let principal_iter : Iter.Iter<Principal> = state.principal_position_ownerships.keys();
    for (principal in principal_iter) {
      let allPositions = switch (state.principal_position_ownerships.get(principal)) {
        case (?_swapPositions) _swapPositions;
        case _ HashMap.HashMap<T.SwapCanisterId, T.Positions>(10, Principal.equal, Principal.hash);
      };

      let swapIter : Iter.Iter<TokenType> = allPositions.keys();
      for (swap in swapIter) {
        switch (allPositions.get(swap)) {
          case (?existingPositions) {
            let positionsIter : Iter.Iter<T.PositionId> = List.toIter<T.PositionId>(existingPositions);
            for (position_id in positionsIter) {
              list_stable_position_ownerships := List.push<T.FullyQualifiedPosition>((principal, swap, position_id), list_stable_position_ownerships);
            };
          };
          case _ {};
        };
      };
    };
    stable_position_ownerships := List.toArray<T.FullyQualifiedPosition>(list_stable_position_ownerships);

    /// stable_position_locks
    stable_position_locks := get_fully_qualified_position_locks();

    /// archived locks
    var archived_token_locks_list = List.nil<(T.LockId, ArchivedTokenLock)>();
    for ((lock_id, archived_lock) in archived_token_locks.entries()) {
      archived_token_locks_list := List.push((lock_id, archived_lock), archived_token_locks_list);
    };
    archived_token_locks_stable := List.toArray(archived_token_locks_list);

    var archived_position_locks_list = List.nil<(T.LockId, ArchivedPositionLock)>();
    for ((lock_id, archived_lock) in archived_position_locks.entries()) {
      archived_position_locks_list := List.push((lock_id, archived_lock), archived_position_locks_list);
    };
    archived_position_locks_stable := List.toArray(archived_position_locks_list);
  };

  private func get_fully_qualified_locks() : [T.FullyQualifiedLock] {
    var listStableLocks = List.nil<FullyQualifiedLock>();
    let principalIter : Iter.Iter<Principal> = state.principal_token_locks.keys();
    for (principal in principalIter) {
      let allLocks = switch (state.principal_token_locks.get(principal)) {
        case (?_tokenLocks) _tokenLocks;
        case _ HashMap.HashMap<TokenType, Locks>(10, Principal.equal, Principal.hash);
      };

      let tokenIter : Iter.Iter<TokenType> = allLocks.keys();
      for (token in tokenIter) {
        switch (allLocks.get(token)) {
          case (?existingLocks) {
            let locksIter : Iter.Iter<Lock> = List.toIter<Lock>(existingLocks);
            for (lock in locksIter) {
              listStableLocks := List.push<FullyQualifiedLock>((principal, token, lock), listStableLocks);
            };
          };
          case _ {};
        };
      };
    };

    List.toArray<T.FullyQualifiedLock>(listStableLocks);
  };


  private func get_fully_qualified_position_locks() : [T.FullyQualifiedPositionLock] {
    var list_stable_position_locks = List.nil<T.FullyQualifiedPositionLock>();
    let principalPositionLocksIter : Iter.Iter<Principal> = state.principal_position_locks.keys();
    for (principal in principalPositionLocksIter) {
      let allPositionLocks = switch (state.principal_position_locks.get(principal)) {
        case (?_positionLocks) _positionLocks;
        case _ HashMap.HashMap<T.SwapCanisterId, T.PositionLocks>(10, Principal.equal, Principal.hash);
      };

      let swapIter : Iter.Iter<T.SwapCanisterId> = allPositionLocks.keys();
      for (swap in swapIter) {
        switch (allPositionLocks.get(swap)) {
          case (?existingPositionLocks) {
            let positionLocksIter : Iter.Iter<T.PositionLock> = List.toIter<T.PositionLock>(existingPositionLocks);
            for (positionLock in positionLocksIter) {
              list_stable_position_locks := List.push<T.FullyQualifiedPositionLock>((principal, swap, positionLock), list_stable_position_locks);
            };
          };
          case _ {};
        };
      };
    };

    List.toArray<T.FullyQualifiedPositionLock>(list_stable_position_locks);
  };

  // initialize ephemeral state and empty stable arrays to save memory
  system func postupgrade() {
      backfill_lock_created_at();

      /// stableLocks
      let stableIter : Iter.Iter<FullyQualifiedLock> = stableLocks.vals();      
      for (lock in stableIter) {
        add_lock_for_principal(lock.0, lock.1, lock.2);
      };
      stableLocks := [];

      /// stable_position_ownerships
      let stablePositionIter : Iter.Iter<T.FullyQualifiedPosition> = stable_position_ownerships.vals();
      for (pos in stablePositionIter) {
        add_position_ownership_for_principal(pos.0, pos.1, pos.2);
      };
      stable_position_ownerships := [];

      /// stable_position_locks
      let stablePositionLocksIter : Iter.Iter<T.FullyQualifiedPositionLock> = stable_position_locks.vals();
      for (posLock in stablePositionLocksIter) {
        add_position_lock_for_principal(posLock.0, posLock.1, posLock.2);
      };
      stable_position_locks := [];

      /// archived locks
      for ((lock_id, archived_lock) in archived_token_locks_stable.vals()) {
        archived_token_locks.put(lock_id, archived_lock);
      };
      archived_token_locks_stable := [];

      for ((lock_id, archived_lock) in archived_position_locks_stable.vals()) {
        archived_position_locks.put(lock_id, archived_lock);
      };
      archived_position_locks_stable := [];

      /// ICRC-3 log: republish the certified tip, restart the spill timer and
      /// import the pre-log history once.
      Icrc3Log.certify(icrc3);
      activate_nfts<system>();
      activate_token_nfts<system>();
      ensure_icrc3_timer<system>();
      schedule_icrc3_import<system>();
  };



  // Start the ICRC-3 background work. On a fresh install this also writes the
  // first (log start) block; after an upgrade postupgrade does the same.
  ensure_icrc3_timer<system>();
  schedule_icrc3_import<system>();

  ////////////////
  // rate limits (src/RateLimit.mo): per-caller token buckets for the calls anyone can make that
  // add records here (locks, claim history). Peeked in inspect, taken in the method.
  ////////////////

  /// The rate-limited actions and their defaults: generous for a person, a wall for a script.
  /// "claim" covers claim_position_fees and request_claim_and_withdraw (one claim history).
  transient let RATE_LIMIT_DEFAULTS : [(Text, RateLimit.Rule)] = [
    ("create_lock", { capacity = 30; per_minute = 10 }),
    ("create_position_lock", { capacity = 30; per_minute = 10 }),
    ("claim", { capacity = 30; per_minute = 10 }),
    // update calls that call another canister for a read (the ICP ledger, Sneed Premium)
    ("payment_balance", { capacity = 60; per_minute = 30 }),
    ("effective_fee", { capacity = 60; per_minute = 30 }),
  ];
  /// Admin overrides of the defaults (admin_set_rate_limit); capacity 0 = no limit.
  stable var rate_limit_rules = Map.new<Text, RateLimit.Rule>();
  transient let rate_limiter = RateLimit.Limiter();

  private func rate_rule(action : Text) : RateLimit.Rule {
    switch (Map.get(rate_limit_rules, thash, action)) {
      case (?r) r;
      case null {
        for ((a, r) in RATE_LIMIT_DEFAULTS.vals()) { if (a == action) return r };
        { capacity = 0; per_minute = 0 };
      };
    };
  };
  /// For inspect: whether `caller` has a call of `action` left (does not consume one).
  private func rate_allows(caller : Principal, action : Text) : Bool = rate_limiter.allows(caller, action, rate_rule(action), Time.now());
  /// In the method: consumes one call of `action`; false when the caller is over the limit.
  private func rate_take(caller : Principal, action : Text) : Bool = rate_limiter.take(caller, action, rate_rule(action), Time.now());
  private func rate_limited_text(action : Text) : Text {
    let r = rate_rule(action);
    "Rate limited: at most " # Nat.toText(r.capacity) # " " # action # " calls at once, then " # Nat.toText(r.per_minute) # " a minute; try again shortly";
  };

  /// The rate limit of every limited action, as it applies now (defaults with admin overrides).
  public query func get_rate_limits() : async [(Text, RateLimit.Rule)] {
    Array.map<(Text, RateLimit.Rule), (Text, RateLimit.Rule)>(RATE_LIMIT_DEFAULTS, func((a, _)) { (a, rate_rule(a)) });
  };

  /// Admin: set the rate limit of one action (`rule = null` goes back to the default; capacity 0
  /// means no limit). Logged as a config-update block.
  public shared ({ caller }) func admin_set_rate_limit(action : Text, rule : ?RateLimit.Rule) : async { #Ok; #Err : Text } {
    if (not isAdmin(caller)) { return #Err("Only admins can set rate limits") };
    admin_set_rate_limit_impl<system>(caller, action, rule);
  };

  /// Why a rate-limit change would be refused (null = valid). Shared by admin_set_rate_limit and dao_admin.
  private func rate_limit_check(action : Text, rule : ?RateLimit.Rule) : ?Text {
    if (Array.find<(Text, RateLimit.Rule)>(RATE_LIMIT_DEFAULTS, func((a, _)) { a == action }) == null) {
      return ?("Unknown action; the limited actions are " # Text.join(", ", Iter.map<(Text, RateLimit.Rule), Text>(RATE_LIMIT_DEFAULTS.vals(), func((a, _)) { a })));
    };
    switch (rule) {
      case (?r) { if (r.capacity > 0 and (r.per_minute == 0 or r.capacity > 1_000_000 or r.per_minute > 1_000_000)) { return ?"per_minute must be 1..1,000,000 and capacity at most 1,000,000 (capacity 0 = no limit)" } };
      case null {};
    };
    null;
  };

  private func admin_set_rate_limit_impl<system>(caller : Principal, action : Text, rule : ?RateLimit.Rule) : { #Ok; #Err : Text } {
    switch (rate_limit_check(action, rule)) { case (?e) { return #Err(e) }; case null {} };
    let ruleV = func(r : RateLimit.Rule) : T3.Value { #Map([("capacity", #Nat(r.capacity)), ("per_minute", #Nat(r.per_minute))]) };
    let old = rate_rule(action);
    switch (rule) {
      case (?r) Map.set(rate_limit_rules, thash, action, r);
      case null Map.delete(rate_limit_rules, thash, action);
    };
    icrc3_config<system>(caller, get_next_correlation_id(), "rate_limit." # action, ruleV(rate_rule(action)), ?ruleV(old));
    #Ok;
  };

  ////////////////
  // DAO admin (the pattern of spec/dao_settings.md, for admin actions instead of settings)
  ////////////////
  // One generic nervous system function for the admin actions: SNS governance calls
  // dao_admin(action) when a proposal passes, and validate_dao_admin (its validator, called when
  // the proposal is made) renders exactly what will happen. Each arm runs the same code as its
  // admin method (the *_impl functions above), so the effect and the ICRC-3 blocks are the same,
  // with caller = governance. This lets the DAO do what admins do today, so that the admin list
  // can later be emptied. Arms are added by upgrade (a variant argument may grow).
  //
  // admin_return_token, admin_return_token_from_failed_request, admin_rescue_stuck_tokens and
  // admin_withdraw_pool_balance_to_user were removed (2026-11-02): they paid any amount to any
  // recipient. If one is needed again, it comes back by an upgrade proposal.

  public type DaoLockFees = {
    token_lock_fee : ?Nat64;
    position_lock_fee : ?Nat64;
    premium_token_lock_fee : ?Nat64;
    premium_position_lock_fee : ?Nat64;
  };

  public type DaoAdminAction = {
    // settings
    #set_max_lock_length_days : Nat64;
    #set_lock_fees_icp : DaoLockFees;
    #set_icp_fee_recipient : { recipient_principal : ?Principal; recipient_subaccount : ?Blob };
    #set_sneed_premium_canister_id : ?Principal;
    #set_admin_prices : SpecialLockPrices;
    #set_partner_prices : { partner : Principal; entry : SpecialLockPartner };
    #remove_partner_prices : Principal;
    #set_rate_limit : { action : Text; rule : ?RateLimit.Rule };
    // admins
    #add_admin : Principal;
    #remove_admin : Principal;
    // support
    #pool_deposit : { swap_canister_id : Principal; token_ledger : Principal; amount : Nat };
    #withdraw_stranded_to_owner : { stranded_id : Nat; amount : ?Nat; outcome_checked : Bool };
    #reconcile_token_lock : { lock_id : Nat; keep : Principal };
    #clear_completed_claim_requests;
    #clear_failed_claim_requests;
    // ICRC-3 log
    #set_icrc3_settings : T3.SettingsUpdate;
    #icrc3_spill_now;
    #set_icrc3_proposal_neuron : ?Blob;
    #icrc3_register_archives_now;
    #icrc3_reset_archive_registration : Principal;
    #icrc3_import_history;
    #icrc3_repair_archive_controllers;
  };

  transient let DAO_MAX_LOCK_DAYS : Nat64 = 36_500; // 100 years: a typo guard, not a policy
  transient let DAO_MAX_FEE_E8S : Nat = 1_000_000_000; // 10 ICP: a typo guard, not a policy

  private func dao_icp(e8s : Nat) : Text { DaoSettings.decimal(e8s, 8) # " ICP" };
  private func dao_opt_icp(o : ?Nat) : Text { switch (o) { case (?n) dao_icp(n); case null "none" } };
  private func dao_opt_p(o : ?Principal) : Text { switch (o) { case (?p) Principal.toText(p); case null "none" } };
  private func dao_account(owner : Principal, sub : ?Blob) : Text {
    switch (sub) {
      case (?s) Principal.toText(owner) # " subaccount " # hex_of(s);
      case null Principal.toText(owner) # " (default account)";
    };
  };
  private func hex_of(b : Blob) : Text {
    let r = DaoSettings.raw(#Account({ owner = Principal.fromText("aaaaa-aa"); subaccount = ?b }));
    Text.trimStart(r, #text "aaaaa-aa.");
  };
  private func dao_wallet(p : Principal) : Text {
    "the Sneed wallet of " # Principal.toText(p) # " (" # dao_account(this_canister_id(), ?Blob.fromArray(PrincipalToSubaccount(p))) # ")";
  };
  /// "1.5 AAA [150000000 base units of ledger …]", or the raw amount when the token is not known here.
  private func dao_amount(ledger : Principal, amount : Nat) : Text {
    let known : ?(Text, Nat) = if (ledger == Principal.fromText(ICP_LEDGER_ID)) { ?("ICP", 8) } else {
      switch (Map.get(ledger_symbols, phash, ledger), Map.get(ledger_decimals, phash, ledger)) {
        case (?s, ?d) ?(s, Nat8.toNat(d));
        case _ null;
      };
    };
    switch (known) {
      case (?(sym, d)) DaoSettings.decimal(amount, d) # " " # sym # " [" # Nat.toText(amount) # " base units of ledger " # Principal.toText(ledger) # "]";
      case null Nat.toText(amount) # " base units of ledger " # Principal.toText(ledger) # " (symbol and decimals not known to Sneed Lock)";
    };
  };
  /// A lock fee is 0 (free) or at least one ICP ledger fee, and at most 10 ICP.
  private func dao_fee_check(name : Text, n : Nat) : ?Text {
    if (n != 0 and n < Nat64.toNat(ICP_FEE)) return ?(name # ": 0 (free) or at least " # dao_icp(Nat64.toNat(ICP_FEE)));
    if (n > DAO_MAX_FEE_E8S) return ?(name # ": at most " # dao_icp(DAO_MAX_FEE_E8S));
    null;
  };
  private func dao_prices_text(p : SpecialLockPrices) : Text {
    "token lock fee " # dao_opt_icp(p.token_lock_fee_icp_e8s) # ", position lock fee " # dao_opt_icp(p.position_lock_fee_icp_e8s);
  };
  private func dao_prices_check(p : SpecialLockPrices) : ?Text {
    switch (validSpecialPrices(p)) { case (?e) return ?e; case null {} };
    for ((k, v) in specialPricesFields(p).vals()) {
      switch (v) { case (?n) { switch (dao_fee_check(k, n)) { case (?e) return ?e; case null {} } }; case null {} };
    };
    null;
  };
  private func dao_partner_text(e : SpecialLockPartner) : Text {
    "\"" # e.label_ # "\": " # dao_prices_text(e.prices) # ", " # (switch (e.expires_at) { case (?t) "expires " # dateText(Nat64.fromNat(Int.abs(t))); case null "no expiry" });
  };
  private func dao_rule_text(r : RateLimit.Rule) : Text {
    if (r.capacity == 0) "no limit" else "burst " # Nat.toText(r.capacity) # ", " # Nat.toText(r.per_minute) # " a minute";
  };
  private func dao_fee_recipient_text(p : ?Principal, s : ?Blob) : Text {
    switch (p) {
      case (?o) dao_account(o, s);
      case null "Sneed Lock itself: " # dao_account(this_canister_id(), s);
    };
  };

  /// What `action` will do, in plain words a voter can check, or why it would be refused.
  /// `submission`: the validator also refuses a proposal that would change nothing (a no-op, an
  /// empty history); at execution such a proposal simply does nothing.
  private func dao_plan(action : DaoAdminAction, submission : Bool) : { #ok : Text; #err : Text } {
    let L = "Sneed Lock: ";
    switch (action) {
      case (#set_max_lock_length_days d) {
        if (d < 1 or d > DAO_MAX_LOCK_DAYS) return #err("the maximum lock length must be 1 to " # Nat64.toText(DAO_MAX_LOCK_DAYS) # " days");
        let new_ns = d * day_ns;
        if (submission and new_ns == max_lock_length_ns) return #err("the maximum lock length is already " # Nat64.toText(d) # " days");
        #ok(L # "maximum lock length " # DaoSettings.duration(Nat64.toNat(max_lock_length_ns / second_ns)) # " → " # Nat64.toText(d) # " d [max_lock_length_ns: " # Nat64.toText(max_lock_length_ns) # " → " # Nat64.toText(new_ns) # "]. Existing locks keep their expiry.");
      };
      case (#set_lock_fees_icp f) {
        let rows : [(Text, Text, ?Nat64, Nat64)] = [
          ("token_lock_fee_icp_e8s", "token lock fee", f.token_lock_fee, token_lock_fee_icp_e8s),
          ("position_lock_fee_icp_e8s", "position lock fee", f.position_lock_fee, position_lock_fee_icp_e8s),
          ("premium_token_lock_fee_icp_e8s", "premium token lock fee", f.premium_token_lock_fee, premium_token_lock_fee_icp_e8s),
          ("premium_position_lock_fee_icp_e8s", "premium position lock fee", f.premium_position_lock_fee, premium_position_lock_fee_icp_e8s),
        ];
        let lines = Buffer.Buffer<Text>(4);
        var changes = 0;
        for ((key, label_, nv, cur) in rows.vals()) {
          switch (nv) {
            case (?n) {
              switch (dao_fee_check(key, Nat64.toNat(n))) { case (?e) return #err(e); case null {} };
              if (n != cur) changes += 1;
              lines.add(L # label_ # " " # DaoSettings.decimal(Nat64.toNat(cur), 8) # " → " # dao_icp(Nat64.toNat(n)) # " [" # key # ": " # Nat64.toText(cur) # " → " # Nat64.toText(n) # "]");
            };
            case null {};
          };
        };
        if (lines.size() == 0) return #err("no fee to set");
        if (submission and changes == 0) return #err("every fee already holds its new value");
        #ok(Text.join("\n", lines.vals()));
      };
      case (#set_icp_fee_recipient r) {
        switch (r.recipient_principal) { case (?p) if (Principal.isAnonymous(p)) return #err("the anonymous principal cannot receive the fees"); case null {} };
        switch (r.recipient_subaccount) { case (?s) if (s.size() != 32) return #err("a subaccount is 32 bytes"); case null {} };
        if (submission and r.recipient_principal == icp_fee_recipient_principal and r.recipient_subaccount == icp_fee_recipient_subaccount) return #err("the fee recipient is already that account");
        #ok(L # "ICP lock-fee recipient " # dao_fee_recipient_text(icp_fee_recipient_principal, icp_fee_recipient_subaccount) # " → " # dao_fee_recipient_text(r.recipient_principal, r.recipient_subaccount) # ". Every lock fee paid from then on goes to the new account.");
      };
      case (#set_sneed_premium_canister_id o) {
        if (submission and o == sneed_premium_canister_id) return #err("the Sneed Premium canister is already " # dao_opt_p(o));
        #ok(L # "Sneed Premium canister " # dao_opt_p(sneed_premium_canister_id) # " → " # dao_opt_p(o) # (if (o == null) ". With none, nobody gets premium lock fees." else ". Premium lock fees go to the members it reports."));
      };
      case (#set_admin_prices p) {
        switch (dao_prices_check(p)) { case (?e) return #err(e); case null {} };
        if (submission and p == special_admin_prices) return #err("the admin prices already hold those values");
        #ok(L # "admin prices (for admins who are people): " # dao_prices_text(special_admin_prices) # " → " # dao_prices_text(p));
      };
      case (#set_partner_prices { partner; entry }) {
        switch (SP.validatePartner(special_partner_prices, partner, entry, Time.now())) { case (?e) return #err(e); case null {} };
        switch (dao_prices_check(entry.prices)) { case (?e) return #err(e); case null {} };
        let old = Map.get(special_partner_prices, phash, partner);
        if (submission and old == ?entry) return #err("the partner already has exactly these prices");
        #ok(L # "partner prices of " # Principal.toText(partner) # ": " # (switch (old) { case (?o) dao_partner_text(o); case null "none" }) # " → " # dao_partner_text(entry));
      };
      case (#remove_partner_prices partner) {
        switch (Map.get(special_partner_prices, phash, partner)) {
          case (?o) #ok(L # "remove the partner prices of " # Principal.toText(partner) # " (" # dao_partner_text(o) # ")");
          case null #err("No partner prices for " # Principal.toText(partner));
        };
      };
      case (#set_rate_limit { action = a; rule }) {
        switch (rate_limit_check(a, rule)) { case (?e) return #err(e); case null {} };
        let old = rate_rule(a);
        let nw = switch (rule) { case (?r) r; case null { var r : RateLimit.Rule = { capacity = 0; per_minute = 0 }; for ((x, dr) in RATE_LIMIT_DEFAULTS.vals()) { if (x == a) r := dr }; r } };
        if (submission and old == nw and (rule == null) == (Map.get(rate_limit_rules, thash, a) == null)) return #err("the rate limit of " # a # " already is " # dao_rule_text(old));
        #ok(L # "rate limit of " # a # ": " # dao_rule_text(old) # " → " # dao_rule_text(nw) # (if (rule == null) " (the default)" else ""));
      };
      case (#add_admin p) {
        if (Principal.isAnonymous(p)) return #err("the anonymous principal cannot be an admin");
        if (Array.find<Principal>(admin_list, func(x) { x == p }) != null) return #err("Principal is already an admin");
        #ok(L # "add " # Principal.toText(p) # " to the admin list (" # Nat.toText(admin_list.size()) # " → " # Nat.toText(admin_list.size() + 1) # " admins). An admin can run every admin method without a proposal.");
      };
      case (#remove_admin p) {
        if (Array.find<Principal>(admin_list, func(x) { x == p }) == null) return #err("Principal is not in the admin list");
        let left = Array.filter<Principal>(admin_list, func(x) { x != p });
        #ok(L # "remove " # Principal.toText(p) # " from the admin list (" # Nat.toText(admin_list.size()) # " → " # Nat.toText(left.size()) # " admins; left: " #
          (if (left.size() == 0) "none" else Text.join(", ", Iter.map<Principal, Text>(left.vals(), Principal.toText))) # "). SNS governance and the controllers (SNS root) stay admins.");
      };
      case (#pool_deposit { swap_canister_id; token_ledger; amount }) {
        if (amount == 0) return #err("the amount must be above 0");
        #ok(L # "re-run the deposit of " # dao_amount(token_ledger, amount) # " at pool " # Principal.toText(swap_canister_id) #
          ": from Sneed Lock's deposit subaccount there into Sneed Lock's unused balance in the pool (the pool takes the ledger fee). Nothing leaves Sneed Lock's accounts; it is paid out with its stranded record.");
      };
      case (#withdraw_stranded_to_owner { stranded_id; amount; outcome_checked }) {
        switch (stranded_check(stranded_id, amount, outcome_checked)) {
          case (#err(e)) #err(e);
          case (#ok(rec, pay)) {
            let where_ = switch (rec.held_in) { case (#pool_account) "Sneed Lock's unused balance in pool "; case (#deposit_subaccount) "Sneed Lock's deposit subaccount (deposited first) at pool " };
            let status = switch (rec.status) { case (#Uncertain) "uncertain (outcome checked by the proposer)"; case _ "open" };
            #ok(L # "pay stranded record " # Nat.toText(stranded_id) # ": " # dao_amount(rec.ledger, pay) # " (recorded " # Nat.toText(rec.amount) # ", " # status # ") from " # where_ # Principal.toText(rec.pool) #
              " to its owner, into " # dao_wallet(rec.owner) # "; the pool takes the ledger fee. Recorded reason: " # rec.reason);
          };
        };
      };
      case (#reconcile_token_lock { lock_id; keep }) {
        let recs = token_lock_records(lock_id);
        if (recs.size() == 0) return #err("No live token lock " # Nat.toText(lock_id));
        if (recs.size() == 1) return #err("token lock " # Nat.toText(lock_id) # " is held by one party: nothing to reconcile");
        if (recs.size() > 2) return #err("token lock " # Nat.toText(lock_id) # " is held by " # Nat.toText(recs.size()) # " parties");
        let (p1, ledger, lock) = recs[0];
        let (p2, _, _) = recs[1];
        if (keep != p1 and keep != p2) return #err("The side to keep must be one of the lock's holders: " # Principal.toText(p1) # " or " # Principal.toText(p2));
        let other = if (keep == p1) p2 else p1;
        #ok(L # "reconcile token lock " # Nat.toText(lock_id) # " (" # dao_amount(ledger, lock.amount) # "), held by both " # Principal.toText(p1) # " and " # Principal.toText(p2) #
          ": when both wallets cover their locks and the ledger cannot decide, keep it with " # Principal.toText(keep) # " and release it from " # Principal.toText(other) #
          "; when the balances or the ledger decide, they win. Nothing is paid out.");
      };
      case (#clear_completed_claim_requests) {
        let n = completed_claim_requests.size();
        if (submission and n == 0) return #err("there are no completed claim requests to clear");
        #ok(L # "delete the " # Nat.toText(n) # " completed claim requests from the claim history (their ICRC-3 blocks stay)");
      };
      case (#clear_failed_claim_requests) {
        let n = failed_claim_requests.size();
        if (submission and n == 0) return #err("there are no failed claim requests to clear");
        #ok(L # "delete the " # Nat.toText(n) # " failed claim requests from the claim history (their ICRC-3 blocks stay; users no longer see them as failed claims)");
      };
      case (#set_icrc3_settings u) {
        switch (Icrc3Log.planSettings(icrc3, u)) {
          case (#Err(e)) #err(e);
          case (#Ok((_, changes))) {
            if (changes.size() == 0) { if (submission) return #err("every ICRC-3 setting already holds its new value") else return #ok(L # "ICRC-3 settings: nothing to change") };
            #ok(Text.join("\n", Iter.map<(Text, Nat, Nat), Text>(changes.vals(), func((k, o, n)) { L # "ICRC-3 setting " # k # " " # Nat.toText(o) # " → " # Nat.toText(n) })));
          };
        };
      };
      case (#icrc3_spill_now) {
        #ok(L # "move every live ICRC-3 block (" # Nat.toText(icrc3.live.count) # " now) to the archive canisters, creating archives as needed with the canister's cycles, then submit pending archive registrations");
      };
      case (#set_icrc3_proposal_neuron n) {
        switch (n) { case (?b) if (b.size() != 32) return #err("an SNS neuron id is a 32-byte subaccount, got " # Nat.toText(b.size()) # " bytes"); case null {} };
        if (submission and n == icrc3_sns.neuron) return #err("the proposal neuron is already that");
        let t = func(x : ?Blob) : Text { switch (x) { case (?b) hex_of(b); case null "none (no registration proposals)" } };
        #ok(L # "neuron that proposes archive registrations " # t(icrc3_sns.neuron) # " → " # t(n));
      };
      case (#icrc3_register_archives_now) {
        #ok(L # "submit the pending archive registration proposals now (with the configured proposal neuron, if any)");
      };
      case (#icrc3_reset_archive_registration c) {
        if (Array.find<Icrc3Sns.Registration>(icrc3_sns.registrations, func(r) { r.canister_id == c }) == null) return #err(Principal.toText(c) # " is not an archive with a registration");
        #ok(L # "forget the registration proposal of archive " # Principal.toText(c) # " so that a new one is submitted");
      };
      case (#icrc3_import_history) {
        if (submission and icrc3.history_imported) return #err("the history is already imported");
        #ok(L # "write the ICRC-3 log start and import blocks for the state from before the log, if not done yet");
      };
      case (#icrc3_repair_archive_controllers) {
        if (submission and icrc3.archives.size() == 0) return #err("there are no archives");
        #ok(L # "set the controllers of the " # Nat.toText(icrc3.archives.size()) # " ICRC-3 archives to Sneed Lock and SNS root " # Principal.toText(sneed_sns_root));
      };
    };
  };

  /// Execute a DAO decision (GNSF target). Sneed DAO governance only. Re-checks the action as
  /// the validator did, then runs the admin method's own code with caller = governance. Replies
  /// with the rendering and the result; any refusal or failure rejects (governance marks the
  /// proposal failed with the reason) while keeping what the logs recorded.
  public shared ({ caller }) func dao_admin(action : DaoAdminAction) : async Text {
    if (caller != sneed_governance) { Debug.trap("Only Sneed DAO governance can call dao_admin") };
    let cid = get_next_correlation_id();
    let rendering = switch (dao_plan(action, false)) {
      case (#ok r) r;
      case (#err e) {
        log_error(caller, cid, "dao_admin refused: " # e);
        throw Error.reject("Sneed Lock: " # e);
      };
    };
    log_info(caller, cid, "dao_admin: " # rendering);
    let text = func(r : { #Ok : Text; #Err : Text }) : { #ok : Text; #err : Text } { switch r { case (#Ok t) #ok(t); case (#Err e) #err(e) } };
    let unit = func(r : { #Ok; #Err : Text }) : { #ok : Text; #err : Text } { switch r { case (#Ok) #ok("done"); case (#Err e) #err(e) } };
    let unit2 = func(r : { #ok; #err : Text }) : { #ok : Text; #err : Text } { switch r { case (#ok) #ok("done"); case (#err e) #err(e) } };
    let count = func(r : { #Ok : Nat; #Err : Text }, what : Text) : { #ok : Text; #err : Text } { switch r { case (#Ok n) #ok(Nat.toText(n) # " " # what); case (#Err e) #err(e) } };
    let outcome : { #ok : Text; #err : Text } = switch (action) {
      case (#set_max_lock_length_days d) { set_max_lock_length_days_impl<system>(caller, d); #ok("done") };
      case (#set_lock_fees_icp f) text(admin_set_lock_fees_icp_impl<system>(caller, f.token_lock_fee, f.position_lock_fee, f.premium_token_lock_fee, f.premium_position_lock_fee));
      case (#set_icp_fee_recipient r) text(admin_set_icp_fee_recipient_impl<system>(caller, r.recipient_principal, r.recipient_subaccount));
      case (#set_sneed_premium_canister_id o) text(admin_set_sneed_premium_canister_id_impl<system>(caller, o));
      case (#set_admin_prices p) unit2(set_admin_prices_impl<system>(caller, p));
      case (#set_partner_prices { partner; entry }) unit2(set_partner_prices_impl<system>(caller, partner, entry));
      case (#remove_partner_prices p) unit2(remove_partner_prices_impl<system>(caller, p));
      case (#set_rate_limit { action = a; rule }) unit(admin_set_rate_limit_impl<system>(caller, a, rule));
      case (#add_admin p) text(admin_add_admin_impl<system>(caller, p));
      case (#remove_admin p) text(admin_remove_admin_impl<system>(caller, p));
      case (#pool_deposit { swap_canister_id; token_ledger; amount }) count(await* admin_pool_deposit_impl<system>(caller, swap_canister_id, token_ledger, amount), "credited");
      case (#withdraw_stranded_to_owner { stranded_id; amount; outcome_checked }) {
        switch (await* admin_withdraw_stranded_to_owner_impl<system>(caller, stranded_id, amount, outcome_checked)) {
          case (#Ok(r)) #ok(switch (r.status) { case (#Paid(p)) "paid " # Nat.toText(p.amount) # " (pool accepted " # Nat.toText(p.accepted) # ")"; case _ "done" });
          case (#Err(e)) #err(e);
        };
      };
      case (#reconcile_token_lock { lock_id; keep }) {
        switch (await* reconcile_token_lock_impl<system>(caller, lock_id, ?keep)) {
          case (#Ok(r)) #ok("kept by " # Principal.toText(r.owner) # " (" # r.evidence # ")");
          case (#Err(e)) #err(e);
        };
      };
      case (#clear_completed_claim_requests) #ok(Nat.toText(admin_clear_completed_claim_requests_impl<system>(caller)) # " cleared");
      case (#clear_failed_claim_requests) #ok(Nat.toText(admin_clear_failed_claim_requests_impl<system>(caller)) # " cleared");
      case (#set_icrc3_settings u) {
        switch (admin_set_icrc3_settings_impl<system>(caller, u)) { case (#Ok(_)) #ok("done"); case (#Err e) #err(e) };
      };
      case (#icrc3_spill_now) count(await* admin_icrc3_spill_now_impl<system>(caller), "blocks moved");
      case (#set_icrc3_proposal_neuron n) unit(admin_set_icrc3_proposal_neuron_impl<system>(caller, n));
      case (#icrc3_register_archives_now) count(await* admin_icrc3_register_archives_now_impl<system>(caller), "proposals submitted");
      case (#icrc3_reset_archive_registration c) {
        switch (admin_icrc3_reset_archive_registration_impl<system>(caller, c)) { case (#Ok(f)) #ok(if f "reset" else "not found"); case (#Err e) #err(e) };
      };
      case (#icrc3_import_history) count(admin_icrc3_import_history_impl<system>(caller), "blocks written");
      case (#icrc3_repair_archive_controllers) {
        let rs = await* admin_icrc3_repair_archive_controllers_impl<system>(caller);
        let bad = Array.filter<(Principal, { #Ok; #Err : Text })>(rs, func((_, r)) { r != #Ok });
        if (bad.size() == 0) #ok(Nat.toText(rs.size()) # " archives repaired") else #err(debug_show(bad));
      };
    };
    switch (outcome) {
      case (#ok(t)) { log_info(caller, cid, "dao_admin done: " # t); rendering # "\nResult: " # t };
      case (#err(e)) { log_error(caller, cid, "dao_admin failed: " # e); throw Error.reject(rendering # "\nFailed: " # e) };
    };
  };

  /// GNSF validator of dao_admin: exactly what the action will do, or why it would be refused.
  public query func validate_dao_admin(action : DaoAdminAction) : async DaoSettings.ValidationResult {
    switch (dao_plan(action, true)) {
      case (#ok r) #Ok(r);
      case (#err e) #Err(e);
    };
  };

  // An NFT batch of the ingress guard below: a few accounts, ids and a memo per item
  func nftBatchOk(arg : Blob, items : Nat) : Bool =
    items <= N.MAX_UPDATE_BATCH and arg.size() <= IngressGuard.SMALL_ARG + N.MAX_UPDATE_BATCH * (N.MAX_MEMO + 512);

  // get_api_doc (ICP service discoverability): a short Markdown guide for agents and integrators,
  // with the full reference at https://app.sneeddao.com/api-docs/. A static text: no state read.
  public query func get_api_doc() : async Text { ApiDoc.text };

  // Ingress guard (src/IngressGuard.mo): queries are never accepted as update calls, which
  // would go through consensus at our cost, and arguments are capped in size.
  system func inspect({ caller : Principal; arg : Blob; msg : {
    #get_api_doc : Any;
    #get_rate_limits : Any;
    #admin_set_rate_limit : Any;
    #dao_admin : Any;
    #validate_dao_admin : Any;
    #get_log_entries_for : Any;
    #get_payment_log_for : Any;
    #get_claim_requests_page_for : Any;
    #get_stranded : Any;
    #withdraw_payment_balance : Any;
    #admin_withdraw_stranded_to_owner : Any;
    #reconcile_token_lock : Any;
    #get_uncertain_token_locks : Any;
    #get_verified_pool : Any;
    #add_liquidity_to_locked_position : Any;
    #admin_add_admin : Any;
    #admin_clear_completed_claim_requests : Any;
    #admin_clear_failed_claim_requests : Any;
    #admin_get_payment_log : Any;
    #admin_get_payment_log_count : Any;
    #admin_get_payment_price_tiers : Any;
    #get_special_prices : Any;
    #get_special_prices_for : Any;
    #remove_partner_prices : Any;
    #set_admin_prices : Any;
    #set_partner_prices : Any;
    #admin_get_pool_unused_balance : Any;
    #admin_icrc3_import_history : Any;
    #admin_icrc3_register_archives_now : Any;
    #admin_icrc3_repair_archive_controllers : Any;
    #admin_icrc3_reset_archive_registration : Any;
    #admin_icrc3_spill_now : Any;
    #admin_pool_deposit : Any;
    #admin_remove_admin : Any;
    #admin_set_icp_fee_recipient : Any;
    #admin_set_icrc3_proposal_neuron : Any;
    #admin_set_icrc3_settings : Any;
    #admin_set_lock_fees_icp : Any;
    #admin_set_sneed_premium_canister_id : Any;
    #claim_position : Any;
    #claim_position_fees : Any;
    #clear_expired_locks : Any;
    #clear_expired_position_locks : Any;
    #emergency_unlock_all_pools : Any;
    #emergency_unlock_pool : Any;
    #validate_emergency_unlock_all_pools : Any;
    #validate_emergency_unlock_pool : Any;
    #create_lock : Any;
    #create_position_lock : Any;
    #extend_lock : Any;
    #getEffectiveLockFee : Any;
    #getPaymentBalance : Any;
    #getPaymentSubaccount : Any;
    #get_admin_list : Any;
    #get_claim_request_status : Any;
    #get_claim_requests_page : Any;
    #get_claimed_positions_for_principal : Any;
    #get_completed_claim_request : Any;
    #get_error_entries : Any;
    #get_error_id_range : Any;
    #get_failed_claim_request : Any;
    #get_info_entries : Any;
    #get_info_id_range : Any;
    #get_lock_by_id : Any;
    #get_lock_fee_stats : Any;
    #get_lock_fees_icp : Any;
    #get_lock_gas : Any;
    #get_lock_limits : Any;
    #get_lock_state : Any;
    #get_lock_states : Any;
    #get_lock_states_page : Any;
    #get_lock_type : Any;
    #get_my_claim_history : Any;
    #get_position_lock_by_id : Any;
    #get_position_nft : Any;
    #get_position_ownerships : Any;
    #get_summed_locks : Any;
    #get_token_lock_by_id : Any;
    #get_token_locks : Any;
    #has_expired_locks : Any;
    #has_expired_position_locks : Any;
    #icrc10_supported_standards : Any;
    #icrc37_approve_collection : () -> [N.ApproveCollectionArg];
    #icrc37_approve_tokens : () -> [N.ApproveTokenArg];
    #icrc37_get_collection_approvals : Any;
    #icrc37_get_token_approvals : Any;
    #icrc37_is_approved : Any;
    #icrc37_max_approvals_per_token_or_collection : Any;
    #icrc37_max_revoke_approvals : Any;
    #icrc37_metadata : Any;
    #icrc37_revoke_collection_approvals : () -> [N.RevokeCollectionApprovalArg];
    #icrc37_revoke_token_approvals : () -> [N.RevokeTokenApprovalArg];
    #icrc37_transfer_from : () -> [N.TransferFromArg];
    #icrc3_get_archives : Any;
    #icrc3_get_blocks : Any;
    #icrc3_get_tip_certificate : Any;
    #icrc3_log_status : Any;
    #icrc3_registration_status : Any;
    #icrc3_supported_block_types : Any;
    #icrc7_atomic_batch_transfers : Any;
    #icrc7_balance_of : Any;
    #icrc7_collection_metadata : Any;
    #icrc7_default_take_value : Any;
    #icrc7_description : Any;
    #icrc7_logo : Any;
    #icrc7_max_memo_size : Any;
    #icrc7_max_query_batch_size : Any;
    #icrc7_max_take_value : Any;
    #icrc7_max_update_batch_size : Any;
    #icrc7_name : Any;
    #icrc7_owner_of : Any;
    #icrc7_permitted_drift : Any;
    #icrc7_supply_cap : Any;
    #icrc7_symbol : Any;
    #icrc7_token_metadata : Any;
    #icrc7_tokens : Any;
    #icrc7_tokens_of : Any;
    #icrc7_total_supply : Any;
    #icrc7_transfer : () -> [N.TransferArg];
    #icrc7_tx_window : Any;
    #increase_dissolve_delay : Any;
    #request_claim_and_withdraw : Any;
    #set_max_lock_length_days : Any;
    #start_dissolving : Any;
    #stop_dissolving : Any;
    #transfer_position : Any;
    #transfer_position_ownership : Any;
    #transfer_token_lock_ownership : Any;
    #transfer_tokens : Any;
    #update_position_lock : Any;
    #withdraw_lock_gas : Any;
  } }) : Bool {
    switch (msg) {
      case (
        #get_api_doc _
        or #get_log_entries_for _
        or #get_payment_log_for _
        or #get_claim_requests_page_for _
        or #get_stranded _
        or #get_info_id_range _
        or #get_error_id_range _
        or #get_info_entries _
        or #get_error_entries _
        or #admin_get_payment_log _
        or #admin_get_payment_log_count _
        or #admin_get_payment_price_tiers _
        or #get_special_prices _
        or #get_special_prices_for _
        or #getPaymentSubaccount _
        or #get_admin_list _
        or #get_claim_request_status _
        or #get_claim_requests_page _
        or #get_claimed_positions_for_principal _
        or #get_completed_claim_request _
        or #get_failed_claim_request _
        or #get_lock_by_id _
        or #get_lock_fee_stats _
        or #get_lock_fees_icp _
        or #get_lock_gas _
        or #get_lock_limits _
        or #get_lock_state _
        or #get_lock_states _
        or #get_lock_states_page _
        or #get_lock_type _
        or #get_my_claim_history _
        or #get_position_lock_by_id _
        or #get_position_nft _
        or #get_position_ownerships _
        or #get_summed_locks _
        or #get_token_lock_by_id _
        or #get_token_locks _
        or #get_uncertain_token_locks _
        or #get_verified_pool _
        or #has_expired_locks _
        or #has_expired_position_locks _
        or #validate_emergency_unlock_all_pools _
        or #validate_emergency_unlock_pool _
        or #icrc10_supported_standards _
        or #icrc37_get_collection_approvals _
        or #icrc37_get_token_approvals _
        or #icrc37_is_approved _
        or #icrc37_max_approvals_per_token_or_collection _
        or #icrc37_max_revoke_approvals _
        or #icrc37_metadata _
        or #icrc3_get_archives _
        or #icrc3_get_blocks _
        or #icrc3_get_tip_certificate _
        or #icrc3_log_status _
        or #icrc3_registration_status _
        or #icrc3_supported_block_types _
        or #icrc7_atomic_batch_transfers _
        or #icrc7_balance_of _
        or #icrc7_collection_metadata _
        or #icrc7_default_take_value _
        or #icrc7_description _
        or #icrc7_logo _
        or #icrc7_max_memo_size _
        or #icrc7_max_query_batch_size _
        or #icrc7_max_take_value _
        or #icrc7_max_update_batch_size _
        or #icrc7_name _
        or #icrc7_owner_of _
        or #icrc7_permitted_drift _
        or #icrc7_supply_cap _
        or #icrc7_symbol _
        or #icrc7_token_metadata _
        or #icrc7_tokens _
        or #icrc7_tokens_of _
        or #icrc7_total_supply _
        or #icrc7_tx_window _
        or #get_rate_limits _
        or #validate_dao_admin _
      ) false;
      // dao_admin is called by SNS governance, inter-canister, which inspect never sees: by ingress
      // it is refused outright (there is no staging switch: its caller is governance exactly)
      case (#dao_admin _) false;
      // rate limits: a caller with no call left is refused here, before the call costs anything
      case (#create_lock _) rate_allows(caller, "create_lock") and arg.size() <= IngressGuard.SMALL_ARG;
      case (#create_position_lock _) rate_allows(caller, "create_position_lock") and arg.size() <= IngressGuard.SMALL_ARG;
      case (#claim_position_fees _ or #request_claim_and_withdraw _) rate_allows(caller, "claim") and arg.size() <= IngressGuard.SMALL_ARG;
      case (#getPaymentBalance _) rate_allows(caller, "payment_balance") and arg.size() <= IngressGuard.SMALL_ARG;
      case (#getEffectiveLockFee _) rate_allows(caller, "effective_fee") and arg.size() <= IngressGuard.SMALL_ARG;
      // ICRC-7/37 batches: at most icrc7_max_update_batch_size items (the memos inside are checked
      // per item by the method, against icrc7_max_memo_size)
      case (#icrc7_transfer f) nftBatchOk(arg, f().size());
      case (#icrc37_approve_tokens f) nftBatchOk(arg, f().size());
      case (#icrc37_approve_collection f) nftBatchOk(arg, f().size());
      case (#icrc37_revoke_token_approvals f) nftBatchOk(arg, f().size());
      case (#icrc37_revoke_collection_approvals f) nftBatchOk(arg, f().size());
      case (#icrc37_transfer_from f) nftBatchOk(arg, f().size());
      case _ arg.size() <= IngressGuard.SMALL_ARG;
    };
  };

};

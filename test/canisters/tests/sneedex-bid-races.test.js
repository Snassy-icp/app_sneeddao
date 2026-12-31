// Sneedex bids under interleaving. The price ledger (MockLedgerGated at the ICP ledger id) can
// hold its icrc1_fee answers and release them one at a time, so a test stops Sneedex at a fee
// await and runs other messages meanwhile.
//
// - Two confirmations of the same bid: the second must not get past the first (before, the
//   escrow lock was taken only after the increment check's fee await, so a second, low
//   confirmation resumed after a buyout, refunded the difference and lowered the winning
//   amount while the bid stayed Won).
// - A refund in flight while the offer completes: the refund re-checks the bid after its fee
//   await, an offer completes in one message with a confirmed pending bid only, and the
//   buyer gets the assets only for a Won bid.
//
// SNEEDEX_WASM=<build before the fix> npx vitest run tests/sneedex-bid-races.test.js: the double
// confirmation test fails there (both confirmations succeed and the won bid's amount drops to
// the low one). The refund-vs-completion race hinged on the self-call between reading the highest
// bid and completing the offer, which PocketIC cannot schedule other messages into on demand; the
// fix removes that self-call, and the second test checks the outcome stays right.
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { IDL } from '@icp-sdk/core/candid';
import { createPic, install, actorAs, account, admin, alice, bob, carol, user, ICP_LEDGER_ID, T, unwrap, errOf } from '../lib/pic.js';
import { ledgerIdl, ledgerInit } from '../lib/idl.js';
import { idlFactory as sneedexIdl, init as sneedexInit } from '../build/sneedex.did.js';

const SNEEDEX_WASM = process.env.SNEEDEX_WASM || 'sneedex';
const ICP_FEE = 10_000n;
const FEE_A = 1_000n;
const E8 = 100_000_000n;
const DAY = 86_400;

const gateIdl = ({ IDL: I }) => I.Service({
  set_hold_fee: I.Func([I.Bool], [], []),
  release_fee_calls: I.Func([I.Nat], [], []),
  held_fee_calls: I.Func([], [I.Nat], ['query']),
});

let pic, appSubnet, icpId, tokenAId, dexId;
let icp, gate, tokenA, dexAlice, dexBob, dexCarol, dexAny;
const icpAs = (p) => actorAs(pic, ledgerIdl, icpId, p);
const tokenAAs = (p) => actorAs(pic, ledgerIdl, tokenAId, p);
const nowNs = async () => BigInt(Math.round(await pic.getTime())) * 1_000_000n;
const inSeconds = async (s) => (await nowNs()) + BigInt(s) * 1_000_000_000n;
const settle = async (seconds = 5, rounds = 10) => { await pic.advanceTime(seconds * 1000); for (let i = 0; i < rounds; i++) await pic.tick(2); };
const balance = (ledger, owner, sub = null) => ledger.icrc1_balance_of(account(owner, sub));
const transfer = (ledger, to, amount) => ledger.icrc1_transfer({ from_subaccount: [], to, amount, fee: [], memo: [], created_at_time: [] });
const offerReq = (o = {}) => ({ min_bid_price: [E8], buyout_price: [], expiration: [], price_token_ledger: icpId, approved_bidders: [], min_bid_increment_fee_multiple: [], public_note: [], note_to_buyer: [], ...o });
const offer = async (id) => (await dexAny.queryOffer(id))[0];
const bid = async (id) => (await dexAny.queryBid(id))[0];
const bidState = async (id) => Object.keys((await bid(id)).state)[0];
const deferred = (who) => { const d = pic.createDeferredActor({ idlFactory: sneedexIdl, canisterId: dexId }); d.setPrincipal(who); return d; };
/// tick until `n` icrc1_fee calls are held (or give up)
const untilHeld = async (n, max = 40) => { for (let i = 0; i < max; i++) { if ((await gate.held_fee_calls()) >= n) return true; await pic.tick(1); } return false; };

/// An active offer of `amount` AAA tokens by alice, priced in ICP.
async function listTokens(amount, o = {}) {
  const id = unwrap(await dexAlice.createOffer(offerReq({ expiration: [await inSeconds(30 * DAY)], ...o })));
  unwrap(await dexAlice.addAsset({ offer_id: id, asset: { ICRC1Token: { ledger_canister_id: tokenAId, amount } } }));
  unwrap(await dexAlice.finalizeAssets(id));
  unwrap(await transfer(tokenAAs(alice), account(dexId, await dexAny.getOfferEscrowSubaccount(alice, id)), amount));
  unwrap(await dexAlice.escrowICRC1Tokens(id, 0n));
  unwrap(await dexAlice.activateOffer(id));
  return id;
}
async function fundBid(actor, who, offerId, deposit) {
  const bidId = unwrap(await actor.reserveBid(offerId));
  unwrap(await transfer(icpAs(who), account(dexId, await dexAny.getBidEscrowSubaccount(who, bidId)), deposit));
  return bidId;
}

beforeAll(async () => {
  ({ pic, appSubnet } = await createPic());
  icpId = await install(pic, { name: 'MockLedgerGated', initTypes: ledgerInit, initArgs: [{ fee: ICP_FEE, symbol: 'ICP', decimals: 8 }], targetCanisterId: ICP_LEDGER_ID });
  tokenAId = await install(pic, { name: 'MockLedger', initTypes: ledgerInit, initArgs: [{ fee: FEE_A, symbol: 'AAA', decimals: 8 }], targetSubnetId: appSubnet });
  dexId = await install(pic, { name: SNEEDEX_WASM, initTypes: sneedexInit({ IDL }), initArgs: [[]], cycles: 50n * T, targetSubnetId: appSubnet });
  icp = icpAs(admin); tokenA = tokenAAs(admin); gate = actorAs(pic, gateIdl, icpId, admin);
  dexAlice = actorAs(pic, sneedexIdl, dexId, alice); dexBob = actorAs(pic, sneedexIdl, dexId, bob); dexCarol = actorAs(pic, sneedexIdl, dexId, carol); dexAny = dexBob;
  await tokenA.mint(account(alice), 1_000n * E8);
  await icp.mint(account(bob), 1_000n * E8);
  await icp.mint(account(carol), 1_000n * E8);
  await pic.tick(2);
}, 180_000);
afterAll(async () => { await pic?.tearDown(); });

describe(`two confirmations of one bid (${SNEEDEX_WASM})`, () => {
  it('a second, low confirmation of a buyout bid neither refunds the difference nor lowers the price', async () => {
    const BUYOUT = 100n * E8;
    const id = await listTokens(1_000_000n, { buyout_price: [BUYOUT], min_bid_increment_fee_multiple: [1n] });
    // a first confirmed bid, so the next confirmations check the increment (and await the fee)
    const c0 = await fundBid(dexCarol, carol, id, E8);
    unwrap(await dexCarol.confirmBid(c0, E8));
    const b1 = await fundBid(dexBob, bob, id, BUYOUT);
    const bob0 = await balance(icp, bob);
    const alice0 = await balance(icp, alice);
    await gate.set_hold_fee(true);
    const high = await deferred(bob).confirmBid(b1, BUYOUT);
    await untilHeld(1); // the buyout confirmation waits at the increment check's fee
    const low = await deferred(bob).confirmBid(b1, E8 + ICP_FEE);
    for (let i = 0; i < 5; i++) await pic.tick(1); // the low one runs as far as it can
    await gate.release_fee_calls(1); // the buyout confirmation goes first, to the end
    for (let i = 0; i < 30; i++) await pic.tick(1);
    await gate.release_fee_calls(2); // then the low one
    await gate.set_hold_fee(false);
    const [r1, r2] = [await high(), await low()];
    await settle(10, 30); // deliveries and the seller's payment, before any check can stop the test
    expect(r1).toEqual({ ok: null });
    expect(r2).toHaveProperty('err');
    expect(['Won', 'ClaimedBySeller']).toContain(await bidState(b1));
    expect((await bid(b1)).amount).toBe(BUYOUT);
    expect(await balance(icp, bob)).toBe(bob0); // nothing came back to the buyer
    expect(await balance(icp, alice)).toBe(alice0 + BUYOUT - ICP_FEE); // the seller got the full price
  });
});

describe(`a refund in flight while the offer completes (${SNEEDEX_WASM})`, () => {
  it('a bid outbid while its refund waits cannot win, and the assets go only with a Won, paid bid', async () => {
    // fresh buyers, so nothing left from the test above lands here
    const dan = user('dan'), erin = user('erin');
    const dexDan = actorAs(pic, sneedexIdl, dexId, dan), dexErin = actorAs(pic, sneedexIdl, dexId, erin);
    await icp.mint(account(dan), 10n * E8);
    await icp.mint(account(erin), 10n * E8);
    const id = await listTokens(1_000_000n);
    const b1 = await fundBid(dexDan, dan, id, 2n * E8);
    unwrap(await dexDan.confirmBid(b1, 2n * E8));
    const c2 = await fundBid(dexErin, erin, id, 3n * E8);
    unwrap(await dexErin.confirmBid(c2, 3n * E8)); // bob is outbid: Lost, refund scheduled
    expect(await bidState(b1)).toBe('Lost');
    const alice0 = await balance(icp, alice);
    const bobA0 = await balance(tokenA, dan); const carolA0 = await balance(tokenA, erin); const bobIcp0 = await balance(icp, dan);
    // bob's refund stops at its fee await; meanwhile the seller accepts the highest bid
    await gate.set_hold_fee(true);
    const refund = await deferred(dan).refundBid(b1);
    await untilHeld(1);
    unwrap(await dexAlice.acceptBid(id));
    const done = (await offer(id)).state;
    await gate.set_hold_fee(false);
    expect(await bidState(c2)).toBe('Won');
    await refund();
    await settle(10, 30);
    // the offer went to carol's bid, the only confirmed pending one
    expect(done.Completed?.winning_bid_id ?? null).toBe(c2);
    expect(await bidState(b1)).toBe('Refunded');
    expect(await balance(tokenA, erin)).toBe(carolA0 + 1_000_000n - FEE_A); // the buyer who paid got the tokens
    expect(await balance(tokenA, dan)).toBe(bobA0);
    expect(await balance(icp, dan)).toBe(bobIcp0 + 2n * E8 - ICP_FEE); // bob got his bid back, once
    expect(await balance(icp, alice)).toBe(alice0 + 3n * E8 - ICP_FEE); // and the seller was paid
  });
});

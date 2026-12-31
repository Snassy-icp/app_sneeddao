// Rewards accrue to neurons, and a claim pays the caller only what the neurons it is
// directly listed on hold (plus its own principal balance). Before, the RLL guessed each
// neuron's owner from its permission list (the first principal with more than seven
// permission types, else the last one listed) and paid a hotkey everything that owner had.
// Anyone can list any principal on their own neuron, so a decoy neuron moved another
// principal's rewards to the decoy's creator, and a hotkey on one neuron took the owner's
// rewards from all of them.
//
// - Decoy, first-with-8+-types route: the attacker's neuron lists the victim with every
//   permission type and the attacker as a hotkey.
// - Decoy, last-listed route: nobody has more than seven types and the victim is listed last.
// - A hotkey on one of an owner's neurons claims that neuron's rewards only.
// - The legacy split: upgrading from the production build (rll_prepaging, commit ea66c7eb,
//   module hash c5e52913…) moves each principal's balance onto its neurons, pro rata to their
//   cast voting power, using the owner map as last imported (a decoy made later gets nothing);
//   cycles after the split credit neurons.
//
// RLL_WASM=rll_prepaging npx vitest run tests/rll-neuron-accrual.test.js runs the claim tests
// against the production code: the decoy and hotkey tests fail there (the attacker is paid).
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { IDL } from '@icp-sdk/core/candid';
import {
  createPic, install, actorAs, account, admin, user, SNEED_GOVERNANCE, T, unwrap, errOf, wasm,
} from '../lib/pic.js';
import { ledgerIdl, ledgerInit } from '../lib/idl.js';
import { rllGovernanceIdl, icpswapListIdl, neuronSpec, hex } from '../lib/idl-rll.js';
import { idlFactory as rllIdl } from '../build/rll.did.js';
import { Principal } from '@icp-sdk/core/principal';

const RLL_WASM = process.env.RLL_WASM || 'rll';
const ICPSWAP_LIST_ID = Principal.fromText('k37c6-riaaa-aaaag-qcyza-cai');
const FEE = 1_000n;

const victim = user('victim');
const pat = user('pat');
const attA = user('attacker-a'); // decoy: victim with every permission type
const attF = user('attacker-f'); // decoy: victim listed last, nobody above seven types
const attB = user('attacker-b'); // a vote-only hotkey on one of pat's neurons
const attLate = user('attacker-late'); // a decoy made after the last neuron import

// victim's real neurons V1, V2; pat's P1 (attB is its hotkey), P2; decoys D1, D2 (and D3 later)
const V1 = [0x51, 0x01], V2 = [0x51, 0x02], P1 = [0x52, 0x01], P2 = [0x52, 0x02];
const D1 = [0x5d, 0x01], D2 = [0x5d, 0x02], D3 = [0x5d, 0x03];

let pic, appSubnet, gov, list;
const ballot = (vote, vp) => ({ vote, cast_timestamp_seconds: 1n, voting_power: vp });
const nowS = async () => BigInt(Math.floor((await pic.getTime()) / 1000));
const advance = async (seconds, ticks = 6) => { await pic.advanceTime(seconds * 1000); await pic.tick(ticks); };
const listToken = (id, symbol) => ({ canisterId: id.toText(), decimals: 8n, fee: FEE, name: `${symbol} token`, symbol, standard: 'ICRC1' });

async function runCycle(rll) {
  unwrap(await rll.start_distribution_cycle());
  for (let i = 0; i < 60; i++) {
    await advance(16);
    if ((await rll.get_import_stage()).startsWith('idle (no timer)')) return;
  }
  throw new Error(`cycle did not finish: ${await rll.get_import_stage()}`);
}

beforeAll(async () => {
  ({ pic, appSubnet } = await createPic());
  await install(pic, { name: 'MockRllGovernance', targetCanisterId: SNEED_GOVERNANCE });
  await install(pic, { name: 'MockIcpSwapTokenList', targetCanisterId: ICPSWAP_LIST_ID });
  gov = actorAs(pic, rllGovernanceIdl, SNEED_GOVERNANCE, admin);
  list = actorAs(pic, icpswapListIdl, ICPSWAP_LIST_ID, admin);
  await gov.add_neuron(neuronSpec({ id: V1, owner: victim, stake: 600n }));
  await gov.add_neuron(neuronSpec({ id: V2, owner: victim, stake: 400n }));
  await gov.add_neuron(neuronSpec({ id: P1, owner: pat, hotkeys: [attB], stake: 100n }));
  await gov.add_neuron(neuronSpec({ id: P2, owner: pat, stake: 300n }));
  // the attacker's neuron, the victim given every permission type, the attacker kept as a hotkey
  await gov.add_neuron(neuronSpec({ id: D1, owner: victim, hotkeys: [attA], hotkeysFirst: true, stake: 1n }));
  // the attacker's neuron, nobody above seven types, the victim listed last
  await gov.add_neuron(neuronSpec({ id: D2, owner: null, hotkeys: [attF, victim], stake: 1n }));
  const now = await nowS();
  await gov.set_proposal({ id: 1n, title: 'One', deadline_seconds: now - 1000n, ballots: [
    [hex(V1), ballot(1, 600n)], [hex(V2), ballot(1, 400n)], [hex(P1), ballot(1, 100n)], [hex(P2), ballot(2, 300n)],
  ] });
}, 180_000);

afterAll(async () => { await pic?.tearDown(); });

describe(`claims (${RLL_WASM})`, () => {
  let tok, tokId, rll, as;
  beforeAll(async () => {
    tokId = await install(pic, { name: 'MockLedger', initTypes: ledgerInit, initArgs: [{ fee: FEE, symbol: 'AAA', decimals: 8 }], targetSubnetId: appSubnet });
    tok = actorAs(pic, ledgerIdl, tokId, admin);
    await list.set_list([listToken(tokId, 'AAA')]);
    const rllId = await install(pic, { name: RLL_WASM, cycles: 50n * T, targetSubnetId: appSubnet });
    rll = actorAs(pic, rllIdl, rllId, admin);
    as = (p) => actorAs(pic, rllIdl, rllId, p);
    await tok.mint(account(rllId), 1_400_000n);
    await runCycle(rll);
    expect(await rll.total_balance(tokId)).toBe(1_400_000n);
  }, 300_000);

  it('a decoy listing the victim with every permission type pays its creator nothing', async () => {
    expect(await as(attA).balances_of_hotkey()).toEqual([]);
    expect(errOf(await as(attA).claim_full_balance_of_hotkey(tokId, FEE))).toEqual({ InsufficientFunds: { balance: 0n } });
    expect(await tok.icrc1_balance_of(account(attA))).toBe(0n);
  });

  it('a decoy listing the victim last pays its creator nothing', async () => {
    expect(errOf(await as(attF).claim_full_balance_of_hotkey(tokId, FEE))).toEqual({ InsufficientFunds: { balance: 0n } });
    expect(await tok.icrc1_balance_of(account(attF))).toBe(0n);
  });

  it("a hotkey on one of an owner's neurons claims that neuron's rewards, not the owner's others", async () => {
    unwrap(await as(attB).claim_full_balance_of_hotkey(tokId, FEE));
    expect(await tok.icrc1_balance_of(account(attB))).toBe(100_000n - FEE);
    unwrap(await as(pat).claim_full_balance_of_hotkey(tokId, FEE));
    expect(await tok.icrc1_balance_of(account(pat))).toBe(300_000n - FEE);
  });

  it('the victim claims all of its rewards', async () => {
    unwrap(await as(victim).claim_full_balance_of_hotkey(tokId, FEE));
    expect(await tok.icrc1_balance_of(account(victim))).toBe(1_000_000n - FEE);
    expect(await rll.total_balance(tokId)).toBe(0n);
  });
});

describe('the legacy split, upgrading from the production build', () => {
  let tok, tokId, rllId, rll, as;
  beforeAll(async () => {
    tokId = await install(pic, { name: 'MockLedger', initTypes: ledgerInit, initArgs: [{ fee: FEE, symbol: 'CCC', decimals: 8 }], targetSubnetId: appSubnet });
    tok = actorAs(pic, ledgerIdl, tokId, admin);
    await list.set_list([listToken(tokId, 'CCC')]);
    rllId = await install(pic, { name: 'rll_prepaging', cycles: 50n * T, targetSubnetId: appSubnet });
    rll = actorAs(pic, rllIdl, rllId, admin);
    as = (p) => actorAs(pic, rllIdl, rllId, p);
    await tok.mint(account(rllId), 1_400_000n);
    await runCycle(rll); // the production code credits principals: victim 1_000_000, pat 400_000
    expect(await rll.balance_of(victim, tokId)).toBe(1_000_000n);
    expect(await rll.balance_of(pat, tokId)).toBe(400_000n);
    // a decoy made after the last neuron import (the main loop is stopped, nothing imports it)
    await gov.add_neuron(neuronSpec({ id: D3, owner: victim, hotkeys: [attLate], hotkeysFirst: true, stake: 1n }));
  }, 300_000);

  it('waits for the vote index, then moves every balance onto the neurons that earned it', async () => {
    await pic.upgradeCanister({ sender: admin, canisterId: rllId, wasm: wasm('rll'), arg: IDL.encode([], []) });
    expect((await rll.get_legacy_split_status()).done).toBe(false);
    await pic.tick(10);
    const st = await rll.get_legacy_split_status();
    expect(st).toMatchObject({ done: true, started: true, kept_owners: 0n });
    expect(st.moved.map(([t, a]) => [t.toText(), a])).toEqual([[tokId.toText(), 1_400_000n]]);
    expect(await rll.balance_of(victim, tokId)).toBe(0n);
    expect(await rll.balance_of(pat, tokId)).toBe(0n);
    const nb = Object.fromEntries((await rll.neuron_balances_of([V1, V2, P1, P2, D1, D2, D3].map((b) => Uint8Array.from(b))))
      .map(([id, bal]) => [hex(id), bal.map(([t, a]) => [t.toText(), a])]));
    expect(nb[hex(V1)]).toEqual([[tokId.toText(), 600_000n]]);
    expect(nb[hex(V2)]).toEqual([[tokId.toText(), 400_000n]]);
    expect(nb[hex(P1)]).toEqual([[tokId.toText(), 100_000n]]);
    expect(nb[hex(P2)]).toEqual([[tokId.toText(), 300_000n]]);
    for (const d of [D1, D2, D3]) expect(nb[hex(d)]).toEqual([]);
    // nothing owed changed
    expect(await rll.total_balance(tokId)).toBe(1_400_000n);
    const rec = (await rll.balance_reconciliation()).find((r) => r.token_id.toText() === tokId.toText());
    expect(rec).toMatchObject({ local_total: 1_400_000n, server_balance: 1_400_000n, remaining: 0n, underflow: 0n });
  });

  it('after the split, decoys get nothing and every neuron is claimed by its own principals', async () => {
    for (const a of [attA, attF, attLate]) {
      expect(errOf(await as(a).claim_full_balance_of_hotkey(tokId, FEE))).toEqual({ InsufficientFunds: { balance: 0n } });
    }
    expect(Object.fromEntries((await as(victim).balances_of_hotkey()).map(([t, a]) => [t.toText(), a]))).toEqual({ [tokId.toText()]: 1_000_000n });
    unwrap(await as(attB).claim_full_balance_of_hotkey(tokId, FEE));
    unwrap(await as(victim).claim_full_balance_of_hotkey(tokId, FEE));
    unwrap(await as(pat).claim_full_balance_of_hotkey(tokId, FEE));
    expect(await tok.icrc1_balance_of(account(attB))).toBe(100_000n - FEE);
    expect(await tok.icrc1_balance_of(account(victim))).toBe(1_000_000n - FEE);
    expect(await tok.icrc1_balance_of(account(pat))).toBe(300_000n - FEE);
    expect(await rll.total_balance(tokId)).toBe(0n);
  });

  it('later cycles credit each voting neuron its own share', async () => {
    await tok.mint(account(rllId), 1_400_000n);
    await runCycle(rll);
    const nb = Object.fromEntries((await rll.neuron_balances_of([V1, V2, P1, P2].map((b) => Uint8Array.from(b))))
      .map(([id, bal]) => [hex(id), bal.find(([t]) => t.toText() === tokId.toText())?.[1] ?? 0n]));
    // 1_400_000 by 600:400:100:300
    expect(nb).toEqual({ [hex(V1)]: 600_000n, [hex(V2)]: 400_000n, [hex(P1)]: 100_000n, [hex(P2)]: 300_000n });
    expect(await rll.balance_of(victim, tokId)).toBe(0n);
    expect(await rll.get_user_token_distribution(victim, tokId)).toBe(2_000_000n); // the per-principal history goes on
  });
});

// Runs last: it gives the victim's neurons to a new owner in the mock governance.
describe('the legacy split: rounding, and a principal without voting neurons', () => {
  let tok, tokId, rllId, rll, as, victimBal, patBal;
  const heir = user('heir');
  beforeAll(async () => {
    tokId = await install(pic, { name: 'MockLedger', initTypes: ledgerInit, initArgs: [{ fee: FEE, symbol: 'EEE', decimals: 8 }], targetSubnetId: appSubnet });
    tok = actorAs(pic, ledgerIdl, tokId, admin);
    await list.set_list([listToken(tokId, 'EEE')]);
    rllId = await install(pic, { name: 'rll_prepaging', cycles: 50n * T, targetSubnetId: appSubnet });
    rll = actorAs(pic, rllIdl, rllId, admin);
    as = (p) => actorAs(pic, rllIdl, rllId, p);
    await tok.mint(account(rllId), 1_400_007n);
    await runCycle(rll);
    victimBal = await rll.balance_of(victim, tokId);
    patBal = await rll.balance_of(pat, tokId);
    // pat's 1:3 split does not come out even
    expect(patBal % 4n).not.toBe(0n);
    // the victim's neurons pass to the heir; the next cycle's import records that (nothing to share)
    await gov.add_neuron(neuronSpec({ id: V1, owner: heir, stake: 600n }));
    await gov.add_neuron(neuronSpec({ id: V2, owner: heir, stake: 400n }));
    await runCycle(rll);
    expect(await rll.balance_of(victim, tokId)).toBe(victimBal);
  }, 300_000);

  it('gives the rounding remainder to the heaviest neuron, and leaves a principal without voting neurons its balance', async () => {
    await pic.upgradeCanister({ sender: admin, canisterId: rllId, wasm: wasm('rll'), arg: IDL.encode([], []) });
    await pic.tick(10);
    const st = await rll.get_legacy_split_status();
    expect(st).toMatchObject({ done: true, owners: 2n, kept_owners: 1n });
    expect(st.moved.map(([t, a]) => [t.toText(), a])).toEqual([[tokId.toText(), patBal]]);
    const nb = Object.fromEntries((await rll.neuron_balances_of([V1, V2, P1, P2].map((b) => Uint8Array.from(b))))
      .map(([id, bal]) => [hex(id), bal.find(([t]) => t.toText() === tokId.toText())?.[1] ?? 0n]));
    expect(nb).toEqual({ [hex(V1)]: 0n, [hex(V2)]: 0n, [hex(P1)]: patBal / 4n, [hex(P2)]: patBal - patBal / 4n });
    expect(await rll.balance_of(pat, tokId)).toBe(0n);
    // the victim keeps it all on its principal, claimable by the victim alone; the heir gets nothing of it
    expect(await rll.balance_of(victim, tokId)).toBe(victimBal);
    expect(errOf(await as(heir).claim_full_balance_of_hotkey(tokId, FEE))).toEqual({ InsufficientFunds: { balance: 0n } });
    unwrap(await as(victim).claim_full_balance_of_hotkey(tokId, FEE));
    expect(await tok.icrc1_balance_of(account(victim))).toBe(victimBal - FEE);
    expect(await rll.total_balance(tokId)).toBe(patBal);
  });
});

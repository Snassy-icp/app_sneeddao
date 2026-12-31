// sneed_guardian: calls that interleave with an op's execution, install arguments of closed ops,
// a named payer's member price, and expiry during execution.
//
// GUARDIAN_WASM=<build before the fix> npx vitest run tests/sneed-guardian-races.test.js shows the
// failures on the old code.
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { resolve } from 'node:path';
import { IDL } from '@icp-sdk/core/candid';
import { createPic, install, actorAs, account, admin, alice, bob, carol, user, T, unwrap, errOf, BUILD } from '../lib/pic.js';
import { ledgerIdl, ledgerInit, snsWasmIdl, premiumIdl } from '../lib/idl.js';
import { idlFactory as guardianIdl, init as guardianInit } from '../build/sneed_guardian.did.js';

const GUARDIAN_WASM = process.env.GUARDIAN_WASM || 'sneed_guardian';
const sha256 = (bytes) => Uint8Array.from(createHash('sha256').update(bytes).digest());
const ICP_FEE = 10_000n;
const ICP = 100_000_000n;
const NS = 1_000_000_000n;
const dao = user('dao');
const ledgerV1 = readFileSync(resolve(BUILD, 'MockLedger.wasm'));
const ledgerV2 = readFileSync(resolve(BUILD, 'MockLedgerV2.wasm'));
const V1 = sha256(ledgerV1); const V2 = sha256(ledgerV2);

const gatedIdl = ({ IDL }) => IDL.Service({ set_hold_to: IDL.Func([IDL.Vec(IDL.Principal)], [], []) });

let pic, icpId, snsWasmId, premiumId, guardianId, childId;
let icp, gated;
const as = (p) => actorAs(pic, guardianIdl, guardianId, p);
const opSub = (id) => { const s = new Uint8Array(32); s[0] = 0x6f; s[1] = 1; let n = BigInt(id); for (let i = 31; i >= 24; i--) { s[i] = Number(n % 256n); n /= 256n; } return s; };
const payFee = async (op) => { if (op.fee_e8s > 0n) unwrap(await actorAs(pic, ledgerIdl, icpId, alice).icrc1_transfer({ from_subaccount: [], to: account(guardianId, opSub(op.id)), amount: op.fee_e8s + ICP_FEE, fee: [], memo: [], created_at_time: [] })); };
const policy = (over = {}) => ({ guardians: [bob], vetoes_to_block: 0n, oks_required: 0n, window_ns: 0n, auto_upgrade: false, ...over });
const initArg = (over = {}) => ({ name: 'test guardian', approvers: [dao], threshold: 1n, archive_controllers: [admin], admins: [carol], sneed_premium: [], fee_destination: [account(carol)], icp_ledger: [], sns_wasm: [], ...over });
const nowNs = async () => BigInt(Math.round(await pic.getTime())) * 1_000_000n;
const stateOf = (o) => Object.keys(o.state)[0];

/// An approved, paid op ready to execute.
async function readyOp(kind, memo = '') {
  const op = unwrap(await as(alice).stage_op(childId, kind, memo, []));
  await payFee(op);
  unwrap(await as(dao).approve_op(op.id));
  return op;
}

/// Starts execute_op(id) and stops it at its fee sweep (the transfer to the fee destination waits).
async function executeHeld(id) {
  await gated.set_hold_to([carol]);
  const d = pic.createDeferredActor({ idlFactory: guardianIdl, canisterId: guardianId });
  d.setPrincipal(alice);
  const done = await d.execute_op(id);
  await pic.tick(10);
  return done;
}

beforeAll(async () => {
  ({ pic } = await createPic());
  icpId = await install(pic, { name: 'MockLedgerGated', initTypes: ledgerInit, initArgs: [{ fee: ICP_FEE, symbol: 'ICP', decimals: 8 }] });
  snsWasmId = await install(pic, { name: 'MockSnsWasm' });
  premiumId = await install(pic, { name: 'MockPremium' });
  guardianId = await install(pic, { name: GUARDIAN_WASM, initTypes: guardianInit({ IDL }), initArgs: [initArg({ icp_ledger: [icpId], sns_wasm: [snsWasmId], sneed_premium: [premiumId] })], cycles: 50n * T });
  childId = await install(pic, { name: 'MockLedger', initTypes: ledgerInit, initArgs: [{ fee: 1_000n, symbol: 'AAA', decimals: 8 }], controllers: [alice, guardianId], sender: alice, cycles: 5n * T });
  icp = actorAs(pic, ledgerIdl, icpId, admin);
  gated = actorAs(pic, gatedIdl, icpId, admin);
  const sw = actorAs(pic, snsWasmIdl, snsWasmId, admin);
  await sw.set_steps([{ ledger: V1, index: V1, archive: V1 }, { ledger: V2, index: V1, archive: V1 }]);
  await sw.set_wasm(V2, Uint8Array.from(ledgerV2));
  await actorAs(pic, premiumIdl, premiumId, admin).set_member(bob, (await nowNs()) + 365n * 86_400n * NS);
  await icp.mint(account(alice), 100n * ICP);
  unwrap(await as(admin).refresh_blessed());
  unwrap(await as(alice).register(childId, { ledger: null }, policy(), [], 'AAA ledger'));
}, 180_000);
afterAll(async () => { await pic?.tearDown(); });

describe('a status refresh across a policy change', () => {
  it('keeps the policy the op set, whichever finishes first', async () => {
    // the refresh's read straddles the op's change at some offset; try a range of them
    for (let delay = 0; delay < 6; delay++) {
      const want = user(`guardian${delay}`).toText();
      const op = await readyOp({ set_policy: policy({ guardians: [bob, user(`guardian${delay}`)] }) }, `delay ${delay}`);
      const done = await executeHeld(op.id);
      const dr = pic.createDeferredActor({ idlFactory: guardianIdl, canisterId: guardianId });
      dr.setPrincipal(carol); // an admin: no refresh gap
      const refresh = await dr.refresh_status(childId);
      for (let i = 0; i < delay; i++) await pic.tick();
      await gated.set_hold_to([]);
      await pic.tick(20);
      expect(stateOf(unwrap(await done()))).toBe('executed');
      await refresh();
      const child = (await as(admin).get_child(childId))[0];
      expect(child.policy.guardians.map((p) => p.toText()), `refresh ${delay} rounds before the op resumed`).toContain(want);
    }
  });
});

describe('an op that expires while it executes', () => {
  it('ends as executed, not expired, when its time runs out during the execution', async () => {
    const op = await readyOp({ set_policy: policy({ guardians: [bob, user('late')] }) }, 'late');
    const done = await executeHeld(op.id);
    await pic.advanceTime(31 * 86_400 * 1000); // past the 30-day op ttl
    await pic.tick();
    expect(errOf(await as(alice).cancel_op(op.id))).toMatch(/being executed/);
    await gated.set_hold_to([]);
    await pic.tick(20);
    const r = await done();
    expect(r, 'the op ran').toHaveProperty('Ok');
    expect(stateOf((await as(admin).get_op(op.id))[0])).toBe('executed');
    expect((await as(admin).get_child(childId))[0].policy.guardians.map((p) => p.toText())).toContain(user('late').toText());
  });
});

describe('install arguments', () => {
  const ARG = new Uint8Array(262_144).fill(7);

  it('a cancelled op keeps only the hash and size of its argument', async () => {
    const op = unwrap(await as(alice).stage_op(childId, { install: { hash: V2, arg: [ARG] } }, 'big arg', []));
    unwrap(await as(alice).cancel_op(op.id));
    const stored = (await as(admin).get_op(op.id))[0];
    expect(stored.kind.install.arg).toEqual([]);
    const s = (await as(admin).list_op_summaries({ open: false, child: [], before: [op.id + 1n], limit: 1n })).items[0];
    expect(s.kind.install.arg_size).toEqual([262_144n]);
    expect(Buffer.from(s.kind.install.arg_sha256[0]).toString('hex')).toBe(Buffer.from(sha256(ARG)).toString('hex'));
  });

  it('the open ops together hold at most 8 MiB of arguments', async () => {
    let refused = null;
    for (let i = 0; i < 40 && !refused; i++) {
      const r = await as(user(`stager${Math.floor(i / 10)}`)).stage_op(childId, { install: { hash: V2, arg: [ARG] } }, `fill ${i}`, []);
      if ('Err' in r) refused = { i, err: r.Err };
    }
    expect(refused, 'a stage was refused').not.toBeNull();
    expect(refused.i).toBe(32);
    expect(refused.err).toMatch(/upgrade-argument bytes/);
  });
});

describe('a named payer', () => {
  it('does not lend a member\'s price to someone else', async () => {
    const own = unwrap(await as(bob).stage_op(childId, { set_policy: policy() }, 'member, own', []));
    expect(own.fee_e8s).toBe(ICP / 2n);
    const lent = unwrap(await as(user('stranger')).stage_op(childId, { set_policy: policy() }, 'member named as payer', [bob]));
    expect(lent.payer.toText()).toBe(bob.toText());
    expect(lent.fee_e8s).toBe(ICP);
  });
});

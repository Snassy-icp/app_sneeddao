// sneed_attestations hardening: governance replies that are out of range, attestations from builders
// a DAO doesn't list, repeated known-builder calls from canisters, and a full registry.
//
// ATT_WASM=<build before the fix> npx vitest run tests/attestations-hardening.test.js shows every
// test fail on the old code.
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { IDL } from '@icp-sdk/core/candid';
import { createPic, install, actorAs, admin, alice, bob, user, T, wasm } from '../lib/pic.js';
import { sha256 } from '../lib/icrc3.js';
import { idlFactory as attIdl } from '../build/sneed_attestations.did.js';

const ATT_WASM = process.env.ATT_WASM || 'sneed_attestations';

const InstallMode = IDL.Variant({ install: IDL.Null, reinstall: IDL.Null, upgrade: IDL.Null });
const snsIdl = ({ IDL }) => IDL.Service({
  put_upgrade: IDL.Func([IDL.Nat64, IDL.Principal, IDL.Vec(IDL.Nat8), IDL.Opt(IDL.Vec(IDL.Nat8)), IDL.Bool], [], []),
  set_state: IDL.Func([IDL.Nat64, IDL.Nat64, IDL.Nat64, IDL.Nat64, IDL.Opt(IDL.Text)], [], []),
  set_times: IDL.Func([IDL.Nat64, IDL.Nat64, IDL.Nat64, IDL.Opt(IDL.Nat64)], [], []),
  set_rendering: IDL.Func([IDL.Nat64, IDL.Text], [], []),
  execute_upgrade: IDL.Func([IDL.Nat64, IDL.Vec(IDL.Nat8)], [IDL.Opt(IDL.Text)], []),
  call_raw: IDL.Func([IDL.Principal, IDL.Text, IDL.Vec(IDL.Nat8)], [IDL.Variant({ ok: IDL.Vec(IDL.Nat8), err: IDL.Text })], []),
  install: IDL.Func([IDL.Principal, IDL.Vec(IDL.Nat8), InstallMode], [IDL.Opt(IDL.Text)], []),
});

const attSvc = attIdl({ IDL });
const KnownArgsT = attSvc._fields.find(([n]) => n === 'set_known_builders')[1].argTypes;
const payload = (builders) => new Uint8Array(IDL.encode(KnownArgsT, [{ builders }]));

const V1 = wasm('MockAttTarget');
const V2 = wasm('MockAttTargetV2');
const h = (b) => new Uint8Array(sha256(b));
const fake = (n) => new Uint8Array(32).fill(n);
const MAX64 = 18_446_744_073_709_551_615n;
const NO_HASH = 'canister: x (no module hash in this rendering)';

let pic, appSubnet, attId, att, snsId, sns, sns2Id, sns2;

const cfg = (over = {}) => {
  const keys = ['paused', 'tick_s', 'max_in_flight', 'max_calls_per_tick', 'calls_per_hour_per_dao', 'max_backoff_s', 'poll_open_s', 'poll_executing_s',
    'max_watch_s', 'max_read_failures', 'max_subjects', 'max_attestations', 'max_builders_per_subject', 'max_versions_per_builder', 'max_steps', 'max_asset_entries',
    'max_asset_pages', 'max_known_builders', 'max_known_lists', 'min_cycles', 'sns_wasm', 'archive_controllers'];
  return Object.fromEntries(keys.map((k) => [k, k in over ? [over[k]] : []]));
};
const src = () => ({ repo: 'https://github.com/Snassy-icp/app_sneeddao', commit: 'ab'.repeat(20), recipe: 'tools/release-build.sh sneed_x', environment: [] });
const pSubject = (governance, id, step = 0) => ({ proposal: { governance, proposal_id: BigInt(id), step: BigInt(step) } });
const wasmArt = (target, proposed, raw) => ({ wasm: { target, proposed_sha256: proposed, built_raw_sha256: raw, built_gz_sha256: [], embedded: [], upgrade_arg_sha256: [] } });
const attestInput = (subject, artifact) => ({ subject, artifact, source: src(), verdict: { match: null }, log_url: [] });
const ok = (r) => { if ('ok' in r) return r.ok; throw new Error(`expected ok, got ${JSON.stringify(r, (_, v) => (typeof v === 'bigint' ? v.toString() : v))}`); };
const as = (p) => actorAs(pic, attIdl, attId, p);
const status = async (gov, id) => (await att.get_proposal_status(gov, BigInt(id)))[0];
const logLength = async () => (await att.icrc3_get_blocks([{ start: 0n, length: 0n }])).log_length;
const j = (v) => JSON.stringify(v, (_, x) => (typeof x === 'bigint' ? x.toString() : x));

async function settle(seconds = 11, rounds = 30) {
  await pic.advanceTime(seconds * 1000);
  await pic.tick(rounds);
}

async function target(controllers, code = V1) {
  const id = await pic.createCanister({ sender: admin, cycles: 2n * T, controllers: [...controllers, admin], targetSubnetId: appSubnet });
  await pic.installCode({ sender: admin, canisterId: id, wasm: code, arg: IDL.encode([], []) });
  return id;
}

beforeAll(async () => {
  ({ pic, appSubnet } = await createPic());
  const on = { targetSubnetId: appSubnet, cycles: 20n * T };
  attId = await install(pic, { name: ATT_WASM, idl: 'sneed_attestations', ...on });
  snsId = await install(pic, { name: 'MockAttSnsGov', ...on });
  sns2Id = await install(pic, { name: 'MockAttSnsGov', ...on });
  att = actorAs(pic, attIdl, attId, admin);
  sns = actorAs(pic, snsIdl, snsId, admin);
  sns2 = actorAs(pic, snsIdl, sns2Id, admin);
  ok(await att.admin_set_config(cfg({ tick_s: 10n, poll_open_s: 60n, poll_executing_s: 30n })));
  ok(await att.admin_set_rate_limit('attest', [{ capacity: 1000n, per_minute: 1000n }]));
  ok(await att.admin_set_rate_limit('new_subject', [{ capacity: 1000n, per_minute: 1000n }]));
  // alice is the known builder of snsId
  expect(await sns.call_raw(attId, 'set_known_builders', payload([{ builder: alice, note: [] }]))).toHaveProperty('ok');
}, 300_000);
afterAll(async () => { await pic?.tearDown(); });

describe('governance timestamps out of range', () => {
  it('a decided time or voting period near the Nat64 maximum is read, not a trap that stops the work', async () => {
    const t = await target([sns2Id]);
    // proposal 1: decided at the largest Nat64 (decided + 1 h overflows)
    await sns2.put_upgrade(1n, t, h(V1), [], false);
    await sns2.set_state(1n, MAX64, 0n, 0n, []);
    // proposal 2: no wait-for-quiet deadline and creation + voting period beyond Nat64
    await sns2.put_upgrade(2n, t, h(V1), [], false);
    await sns2.set_times(2n, MAX64 - 10n, 100n, []);
    // proposal 3 of the same DAO is ordinary
    await sns2.put_upgrade(3n, t, h(V1), [], false);
    for (const id of [1, 2, 3]) ok(await as(bob).attest(attestInput(pSubject(sns2Id, id), wasmArt(t, h(V1), h(V1)))));
    for (let i = 0; i < 4; i++) await settle(61);
    const s1 = await status(sns2Id, 1);
    const s2 = await status(sns2Id, 2);
    const s3 = await status(sns2Id, 3);
    expect(s1.read.length, `proposal 1 never read: ${j(s1.read_error)}`).toBe(1);
    expect(s1.read[0].status).toBe('adopted');
    expect(s2.read.length, `proposal 2 never read: ${j(s2.read_error)}`).toBe(1);
    expect(s2.read[0].status).toBe('open');
    expect(s3.read.length).toBe(1);
    expect(s3.read[0].status).toBe('open');
  });
});

describe('the hash a live module is compared with', () => {
  // a proposal whose payload names no hash: the comparison falls back to the builders' hashes
  async function proposalWithoutHash(id, code) {
    const t = await target([snsId]);
    await sns.put_upgrade(BigInt(id), t, h(code), [], false);
    await sns.set_rendering(BigInt(id), NO_HASH);
    return t;
  }
  const liveOf = async (id) => (await status(snsId, id)).steps[0].live_check[0]?.result;

  it('a builder the DAO does not list cannot make the live check pass', async () => {
    const t = await proposalWithoutHash(10, V2);
    ok(await as(user('mallory')).attest(attestInput(pSubject(snsId, 10), wasmArt(t, h(V2), h(V2)))));
    await settle();
    expect(await sns.execute_upgrade(10n, V2)).toEqual([]);
    for (let i = 0; i < 3; i++) await settle(61);
    const r = await liveOf(10);
    expect(r, 'the live check ran').toBeDefined();
    expect(r).not.toHaveProperty('live_match');
    expect(j(r)).toMatch(/no proposed hash/);
  });

  it('a builder the DAO does not list cannot keep the known builders\' hash from being checked', async () => {
    const t = await proposalWithoutHash(11, V2);
    ok(await as(alice).attest(attestInput(pSubject(snsId, 11), wasmArt(t, h(V2), h(V2)))));
    ok(await as(user('mallory')).attest(attestInput(pSubject(snsId, 11), wasmArt(t, fake(7), fake(7)))));
    await settle();
    expect(await sns.execute_upgrade(11n, V2)).toEqual([]);
    for (let i = 0; i < 3; i++) await settle(61);
    expect(await liveOf(11)).toEqual({ live_match: null });
  });
});

describe('set_known_builders from canisters', () => {
  it('the same list again writes no block, and changes are rate limited', async () => {
    const list = payload([{ builder: bob, note: [] }]);
    expect(await sns2.call_raw(attId, 'set_known_builders', list)).toHaveProperty('ok');
    const before = await logLength();
    for (let i = 0; i < 5; i++) expect(await sns2.call_raw(attId, 'set_known_builders', list)).toHaveProperty('ok');
    expect(await logLength()).toBe(before);
    // changing it over and over: a few at once, then refused until the bucket refills
    const results = [];
    for (let i = 0; i < 10; i++) results.push(await sns2.call_raw(attId, 'set_known_builders', payload([{ builder: user(`b${i}`), note: [] }])));
    const refused = results.filter((r) => 'err' in r);
    expect(refused.length).toBeGreaterThan(0);
    expect(refused[0].err).toMatch(/Rate limited/);
    expect(await logLength()).toBeLessThanOrEqual(before + 3n);
    // and one more after a minute
    await pic.advanceTime(61_000);
    await pic.tick();
    expect(await sns2.call_raw(attId, 'set_known_builders', list)).toHaveProperty('ok');
  });
});

describe('a full registry', () => {
  it('fresh principals cannot fill the last tenth of the subjects: the DAO\'s known builder still attests', async () => {
    const st = await att.get_stats();
    const cap = st.subjects + 10n;
    ok(await att.admin_set_config(cfg({ max_subjects: cap })));
    // ten fresh principals try to take every remaining subject
    for (let i = 0; i < 10; i++) await as(user(`sybil${i}`)).attest(attestInput(pSubject(snsId, 2000 + i), wasmArt(snsId, fake(1), fake(2))));
    const after = await att.get_stats();
    expect(after.subjects).toBeLessThan(cap);
    // the DAO's known builder can still open a new subject
    ok(await as(alice).attest(attestInput(pSubject(snsId, 3000), wasmArt(snsId, fake(1), fake(2)))));
    // and a refused attestation leaves no empty subject behind
    const n = (await att.get_stats()).subjects;
    expect((await as(user('sybil99')).attest(attestInput(pSubject(snsId, 3001), wasmArt(snsId, fake(1), fake(2))))).err).toMatch(/full|maximum/);
    expect((await att.get_stats()).subjects).toBe(n);
    ok(await att.admin_set_config(cfg({ max_subjects: 20_000n })));
  });
});

// sneed_mon: a check is charged, the fees are withdrawn while its messages are on their way, and
// Sneed Notifications takes none of them, so the check is refunded. The refund must not make the
// fee accounting go below zero (on the old code every accounting call trapped from then on).
//
// MON_WASM=sneed_mon_before npx vitest run tests/sneed-mon-fee-refund.test.js shows the failure.
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { IDL } from '@icp-sdk/core/candid';
import { createPic, install, actorAs, admin, bob, unwrap, account, principalToSubaccount } from '../lib/pic.js';
import { ledgerIdl, ledgerInit } from '../lib/idl.js';
import { idlFactory as monIdl } from '../build/sneed_mon.did.js';
import { idlFactory as notifIdl } from '../build/sneed_notifications.did.js';

const MON_WASM = process.env.MON_WASM || 'sneed_mon';
const DAY = 86_400n;
const MIN = 60_000;
const PRICE = 18_000n; // an hourly check

const permission = ({ IDL }) => IDL.Record({ principal: IDL.Opt(IDL.Principal), permission_type: IDL.Vec(IDL.Int32) });
const snsIdl = ({ IDL }) => IDL.Service({
  set_name: IDL.Func([IDL.Text], [], []),
  set_neurons: IDL.Func([IDL.Vec(IDL.Record({ id: IDL.Vec(IDL.Nat8), permissions: IDL.Vec(permission({ IDL })) }))], [], []),
  add_proposal: IDL.Func([IDL.Nat64, IDL.Text, IDL.Nat64, IDL.Nat64, IDL.Vec(IDL.Vec(IDL.Nat8))], [], []),
});
const snswIdl = ({ IDL }) => IDL.Service({ set_instances: IDL.Func([IDL.Vec(IDL.Tuple(IDL.Principal, IDL.Principal))], [], []) });
const hangIdl = ({ IDL }) => IDL.Service({ release: IDL.Func([], [], []), stats: IDL.Func([], [IDL.Record({ calls: IDL.Nat, spins: IDL.Nat, hanging: IDL.Bool })], ['query']) });

let pic, monId, notifId, icpId, snsA, snswId, hangId, appId;
let mon, icp, a;
const NB = new Uint8Array([1, 1]);
const nowS = async () => BigInt(Math.floor((await pic.getTime()) / 1000));
const later = async (minutes) => { await pic.advanceTime(minutes * MIN); await pic.tick(2); };
async function drain() {
  for (let i = 0; i < 60 && (await mon.get_status()).running; i++) { await pic.advanceTime(1_500); await pic.tick(2); }
}
async function round() { await drain(); unwrap(await mon.admin_run_now()); await drain(); }

beforeAll(async () => {
  ({ pic } = await createPic());
  notifId = await install(pic, { name: 'sneed_notifications' });
  snswId = await install(pic, { name: 'MockForumSnsW' });
  snsA = await install(pic, { name: 'MockMonSns' });
  const nnsId = await install(pic, { name: 'MockMonNns' });
  icpId = await install(pic, { name: 'MockLedger', initTypes: ledgerInit, initArgs: [{ fee: 10_000n, symbol: 'ICP', decimals: 8 }] });
  hangId = await install(pic, { name: 'MockHang' });
  monId = await install(pic, { name: MON_WASM });
  mon = actorAs(pic, monIdl, monId, admin);
  icp = actorAs(pic, ledgerIdl, icpId, admin);
  a = actorAs(pic, snsIdl, snsA, admin);
  await actorAs(pic, snswIdl, snswId, admin).set_instances([[snsA, snsA]]);
  await a.set_name('Alpha DAO');
  const cfg = await mon.get_config();
  unwrap(await mon.admin_set_config({ ...cfg.core, notifications: [notifId], sns_wasm: snswId }));
  unwrap(await mon.admin_set_billing({ ...cfg.billing, icp_ledger: icpId, fee_destination: [] }));
  unwrap(await mon.admin_set_tuning({ ...cfg.tuning, nns_governance: nnsId }));
  appId = unwrap(await mon.admin_register_with_notifications());
  unwrap(await actorAs(pic, notifIdl, notifId, bob).allow_app(appId, true));
  await icp.mint(account(monId, principalToSubaccount(bob)), 2_000_000n);
  unwrap(await actorAs(pic, monIdl, monId, bob).credit_deposit());
  await a.set_neurons([{ id: NB, permissions: [{ principal: [bob], permission_type: [4, 3] }] }]);
  unwrap(await actorAs(pic, monIdl, monId, bob).watch({ sns: snsA }));
}, 180_000);
afterAll(async () => { await pic?.tearDown(); });

describe('a refunded check after the fees were withdrawn', () => {
  it('keeps the accounting whole: fees in flight are not withdrawable, and nothing traps', async () => {
    // one ordinary check: its fee is collected
    const t = await nowS();
    await a.add_proposal(1n, 'First', t - 10n, t + 4n * DAY, [NB]);
    await later(60);
    await round();
    const acc1 = await mon.get_accounting();
    expect(acc1.fees_available_e8s).toBe(PRICE);
    // the next check's messages go to a Sneed Notifications that holds them, then takes none
    unwrap(await mon.admin_set_notifications_canister([hangId]));
    unwrap(await mon.admin_set_app_id([appId]));
    await a.add_proposal(2n, 'Second', t - 10n, t + 4n * DAY, [NB]);
    await later(60);
    // the timer's round (or one run now) reaches the held call
    const held = async () => (await actorAs(pic, hangIdl, hangId, admin).stats()).calls > 0n;
    for (let i = 0; i < 30 && !(await held()); i++) { await pic.advanceTime(1_500); await pic.tick(2); }
    if (!(await held())) { unwrap(await mon.admin_run_now()); for (let i = 0; i < 30 && !(await held()); i++) await pic.tick(); }
    expect((await actorAs(pic, hangIdl, hangId, admin).stats()).calls).toBe(1n);
    // the admin withdraws every fee available while the check is in flight
    const acc2 = await mon.get_accounting();
    unwrap(await mon.admin_withdraw_fees(acc2.fees_available_e8s, account(admin)));
    await actorAs(pic, hangIdl, hangId, admin).release();
    await drain();
    // the check was refunded, and the accounting still answers and balances
    expect((await actorAs(pic, monIdl, monId, bob).get_my_balance()).balance_e8s).toBe(2_000_000n - 10_000n - PRICE);
    const acc3 = await mon.get_accounting();
    expect(acc3.fees_available_e8s).toBe(0n);
    const main = await icp.icrc1_balance_of(account(monId));
    expect(main).toBe(acc3.obligations_e8s);
    // and rounds go on
    unwrap(await mon.admin_set_notifications_canister([notifId]));
    unwrap(await mon.admin_set_app_id([appId]));
    await round();
    expect((await mon.get_accounting()).fees_available_e8s).toBe(PRICE);
  });
});

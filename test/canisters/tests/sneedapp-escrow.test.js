// sneedapp: a mint's publisher share sits in the publisher's revenue subaccount while the canister
// is created and installed, and goes back to the buyer if the install fails. A withdrawal by the
// publisher during that time must not take it.
//
// SNEEDAPP_WASM=sneedapp_before npx vitest run tests/sneedapp-escrow.test.js shows the failure.
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { Principal } from '@icp-sdk/core/principal';
import { createPic, install, actorAs, account, admin, alice, carol, user, principalToSubaccount, ICP_LEDGER_ID, T, unwrap, wasm } from '../lib/pic.js';
import { ledgerIdl, ledgerInit } from '../lib/idl.js';
import { idlFactory as factoryIdl } from '../build/sneedapp.did.js';

const SNEEDAPP_WASM = process.env.SNEEDAPP_WASM || 'sneedapp';
const CMC_ID = Principal.fromText('rkp4c-7iaaa-aaaaa-aaaca-cai');
const ICP_FEE = 10_000n;
const ICP = 100_000_000n;
const treasury = user('treasury');
const BROKEN = Uint8Array.from([0, 97, 115, 109, 1, 0, 0, 0, 255]); // a wasm whose install fails

let pic, icpId, factoryId, icp, f, fAlice;
const depositAccount = (p) => account(factoryId, principalToSubaccount(p));
const bal = (acc) => icp.icrc1_balance_of(acc);

beforeAll(async () => {
  ({ pic } = await createPic());
  icpId = await install(pic, { name: 'MockLedger', initTypes: ledgerInit, initArgs: [{ fee: ICP_FEE, symbol: 'ICP', decimals: 8 }], targetCanisterId: ICP_LEDGER_ID });
  await install(pic, { name: 'MockCmc', targetCanisterId: CMC_ID });
  factoryId = await install(pic, { name: SNEEDAPP_WASM, cycles: 100n * T });
  icp = actorAs(pic, ledgerIdl, icpId, admin);
  f = actorAs(pic, factoryIdl, factoryId, admin);
  fAlice = actorAs(pic, factoryIdl, factoryId, alice);
  await f.setFeeDestination(account(treasury));
  // alice: a verified third-party publisher whose app's wasm cannot be installed
  unwrap(await fAlice.createPublisher({ name: 'Alice Labs', description: '', websiteUrl: [], logoUrl: [], links: [], defaultPaymentAccount: account(alice) }));
  await f.setPublisherDaoCut(1n, 2500n);
  const numId = unwrap(await fAlice.addApp(1n, { appId: 'demo', name: 'Demo', description: '', iconUrl: [], mintPriceE8s: ICP, premiumMintPriceE8s: ICP, viewUrl: [], manageUrl: [], mintUrl: [], families: [] }));
  await fAlice.addAppVersion('demo', { major: 1n, minor: 0n, patch: 0n, wasmHash: '', wasmUrl: [], sourceUrl: [], releaseNotes: '', releaseDate: 0n });
  await fAlice.uploadAppVersionWasm('demo', 1n, 0n, 0n, BROKEN);
  unwrap(await fAlice.setAppEnabled(numId, true));
  await f.verifyPublisher(1n);
  await f.setCanisterCreationCycles(1n * T);
}, 120_000);
afterAll(async () => { await pic?.tearDown(); });

describe('a failed mint and a publisher withdrawal at the same time', () => {
  it('the publisher never takes the share of a mint in progress; the buyer gets it back', async () => {
    // the publisher withdraws at different points of the mint
    for (let delay = 0; delay < 12; delay++) {
      const buyer = user(`buyer${delay}`);
      await icp.mint(depositAccount(buyer), ICP);
      const aliceBefore = await bal(account(alice));
      const dm = pic.createDeferredActor({ idlFactory: factoryIdl, canisterId: factoryId });
      dm.setPrincipal(buyer);
      const mint = await dm.mintCanister('demo', [], [], []);
      for (let i = 0; i < delay; i++) await pic.tick();
      const dw = pic.createDeferredActor({ idlFactory: factoryIdl, canisterId: factoryId });
      dw.setPrincipal(alice);
      const withdraw = await dw.withdrawPublisherFunds(1n);
      const [rm, rw] = [await mint(), await withdraw()];
      await pic.tick(10);
      expect(rm, `delay ${delay}: the mint fails (the wasm cannot be installed)`).toHaveProperty('Err');
      // the buyer's deposit is back (less ledger fees), nothing is owed to them on the side
      const back = await bal(depositAccount(buyer));
      const credits = await f.get_refund_credits_for(buyer);
      expect(credits, `delay ${delay}: no refund credit (the refund did not fail)`).toEqual([]);
      expect(back, `delay ${delay}: the buyer's deposit is back`).toBe(ICP - 4n * ICP_FEE);
      // and the publisher got nothing from this mint
      expect((await bal(account(alice))) - aliceBefore, `delay ${delay}: withdrawal ${JSON.stringify(rw, (_, v) => (typeof v === 'bigint' ? v.toString() : v))}`).toBe(0n);
    }
  }, 600_000);
});

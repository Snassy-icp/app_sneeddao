// The forum votes (posts, threads, polls) and retracts only with the neurons the caller is
// itself listed on. Before, SnsUtil.get_reachable_neurons guessed each listed neuron's owner
// from its permission list (the first principal with more than seven permission types, else
// the last one listed) and added all of that owner's neurons. Anyone may list any principal on
// a neuron of their own, so a decoy neuron voted with, and retracted the votes of, another
// principal's neurons.
//
// FORUM_WASM=sneed_sns_forum_prod npx vitest run tests/forum-direct-neurons.test.js runs it
// against the production build: the decoy tests fail there.
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { Principal } from '@icp-sdk/core/principal';
import { createPic, install, actorAs, admin, alice, bob, user, SNEED_SNS_ROOT, unwrap, errOf, nowNs } from '../lib/pic.js';
import { idlFactory as forumIdl } from '../build/sneed_sns_forum.did.js';

const FORUM_WASM = process.env.FORUM_WASM || 'sneed_sns_forum';
const SNS_W = Principal.fromText('qaa6y-5yaaa-aaaaa-aaafa-cai');
const rateLimitIdl = ({ IDL: I }) => I.Service({ admin_set_rate_limit: I.Func([I.Text, I.Opt(I.Record({ capacity: I.Nat, per_minute: I.Nat }))], [I.Variant({ ok: I.Null, err: I.Reserved })], []) });
const directoryIdl = ({ IDL: I }) => I.Service({ set_instances: I.Func([I.Vec(I.Tuple(I.Principal, I.Principal))], [], []) });
const govIdl = ({ IDL: I }) => I.Service({
  add_neuron: I.Func([I.Vec(I.Nat8), I.Principal, I.Vec(I.Principal), I.Nat64, I.Nat64], [], []),
  add_neuron_with_permissions: I.Func([I.Vec(I.Nat8), I.Vec(I.Tuple(I.Principal, I.Vec(I.Int32))), I.Nat64, I.Nat64], [], []),
});

const whale = alice;
const hotkey = bob; // a vote-only hotkey on one of the whale's neurons
const attA = user('decoy-8-types'); // decoy: the whale listed with every permission type
const attF = user('decoy-last'); // decoy: nobody above seven types, the whale listed last
const nid = (n) => new Uint8Array(32).fill(n);
const W1 = nid(0x31), W2 = nid(0x32), DA = nid(0x3a), DF = nid(0x3f);
const ALL = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10];
const NEURON = (id) => ({ id });

let pic, f, fas, TH, P, P_HOT, POLL;
const score = async (id) => { const p = (await f.get_post(id))[0]; return [p.upvote_score, p.downvote_score]; };

beforeAll(async () => {
  ({ pic } = await createPic());
  await install(pic, { name: 'MockForumSnsW', targetCanisterId: SNS_W });
  const govId = await install(pic, { name: 'MockForumGovernance' });
  await actorAs(pic, directoryIdl, SNS_W, admin).set_instances([[SNEED_SNS_ROOT, govId]]);
  const gov = actorAs(pic, govIdl, govId, admin);
  const forumId = await install(pic, { name: FORUM_WASM });
  for (const a of ['thread', 'post', 'edit', 'poll', 'tip', 'vote', 'react']) {
    await actorAs(pic, rateLimitIdl, forumId, admin).admin_set_rate_limit(a, [{ capacity: 0n, per_minute: 0n }]).catch(() => {});
  }
  f = actorAs(pic, forumIdl, forumId, admin);
  fas = (p) => actorAs(pic, forumIdl, forumId, p);
  // the whale's neurons (W1 has the hotkey), and the two decoys, each with a little stake of its own
  await gov.add_neuron(W1, whale, [hotkey], 1_000_000n, 200n);
  await gov.add_neuron(W2, whale, [], 2_000_000n, 200n);
  await gov.add_neuron_with_permissions(DA, [[attA, [3, 4]], [whale, ALL]], 1n, 200n);
  await gov.add_neuron_with_permissions(DF, [[attF, [0, 1, 2, 3, 4, 5, 6]], [whale, [3, 4]]], 1n, 200n);
  const F = unwrap(await f.create_forum({ title: 'Sneed', description: 'd', sns_root_canister_id: [] }));
  const TOP = unwrap(await f.create_topic({ forum_id: F, parent_topic_id: [], title: 'General', description: 'g' }));
  TH = unwrap(await fas(whale).create_thread({ topic_id: TOP, title: ['First'], body: 'opening text' }));
  P = unwrap(await fas(whale).create_post(TH, [], [], 'a post'));
  P_HOT = unwrap(await fas(whale).create_post(TH, [], [], 'another post'));
  const end = (await nowNs(pic)) + 24n * 3_600_000_000_000n;
  POLL = unwrap(await fas(whale).create_poll({ thread_id: TH, post_id: [], title: 'Which?', body: 'Pick one', options: [{ title: 'A', body: [] }, { title: 'B', body: [] }], vp_power: [], end_timestamp: end, allow_vote_changes: [true] }));
}, 180_000);
afterAll(async () => { await pic?.tearDown(); });

describe(`decoy neurons (${FORUM_WASM})`, () => {
  it("a decoy listing the whale with every permission type votes only with the decoy's own power", async () => {
    unwrap(await fas(attA).vote_on_post(P, { downvote: null }));
    expect(await score(P)).toEqual([0n, 1n]);
    unwrap(await fas(attA).vote_on_post_with_neurons(P, { downvote: null }, [NEURON(W1), NEURON(W2)]));
    expect(await score(P)).toEqual([0n, 1n]);
  });

  it('a decoy listing the whale last votes only with its own power, on threads and polls too', async () => {
    unwrap(await fas(attF).vote_on_post(P, { downvote: null }));
    expect(await score(P)).toEqual([0n, 2n]);
    unwrap(await fas(attF).vote_on_thread(TH, { downvote: null }));
    expect(await f.get_thread_votes_for_neurons(TH, [NEURON(W1), NEURON(W2)])).toEqual([]);
    expect((await f.get_thread_votes_for_neurons(TH, [NEURON(DF)])).length).toBe(1);
    await fas(attF).vote_on_poll_with_neurons(POLL, 1n, [NEURON(W1), NEURON(W2)]); // refused or a no-op: either way no whale vote
    const votes = await f.get_poll_votes(POLL);
    expect(votes.filter((v) => [W1, W2].some((w) => w.every((b, i) => b === v.neuron_id.id[i])))).toEqual([]);
  });

  it("a decoy cannot retract the whale's votes", async () => {
    unwrap(await fas(whale).vote_on_post(P, { upvote: null }));
    expect(await score(P)).toEqual([3_000_002n, 0n]); // with the decoys it is listed on, too
    for (const a of [attA, attF]) {
      await fas(a).retract_vote(P);
      await fas(a).retract_vote_with_neurons(P, [NEURON(W1), NEURON(W2)]);
    }
    expect(await score(P)).toEqual([3_000_000n, 0n]); // only the decoys' own votes are gone
  });

  it("a hotkey on one of the whale's neurons votes with that neuron only", async () => {
    unwrap(await fas(hotkey).vote_on_post(P_HOT, { upvote: null }));
    expect(await score(P_HOT)).toEqual([1_000_000n, 0n]);
  });

  it('the whale votes with all of its neurons (and the decoys it is listed on)', async () => {
    unwrap(await fas(whale).vote_on_post(P_HOT, { downvote: null }));
    expect(await score(P_HOT)).toEqual([0n, 3_000_002n]);
  });
});

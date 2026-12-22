// Rehearsal of test.mjs on local forks with a stand-in for HyperCore. Nothing touches mainnet.
//   node mainnet/rehearse.mjs [full | rescue-early | rescue-open | stuck-orders]
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';

const scenario = process.argv[2] || 'full';
const base = 8600 + 10 * (process.pid % 90);
const [HYPER, ELYSIUM, API] = [base, base + 1, base + 2].map(p => `http://127.0.0.1:${p}`);
process.env.HYPER_RPC = HYPER;
process.env.ELY_RPC = ELYSIUM;
process.env.HL_API = API;
const { ADDR, rpc, encode, calldata, word, addrOf, keccak, sleep, balance } = await import('./lib.mjs');

const H = 10n ** 18n;
const OWNER = '0x1234567890AbcdEF1234567890aBcdef12345678';
const WRITER = '0x3333333333333333333333333333333333333333';
const HYPE_SYSTEM = '0x2222222222222222222222222222222222222222';
const HYPE_SPOT_ASSET = 10107;
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'perpsly-')).replaceAll('\\', '/');

const children = [];
const anvil = (port, fork, id) => children.push(spawn('anvil',
  ['--port', port, '--fork-url', fork, '--chain-id', id, '--block-time', '1', '--silent'], { windowsHide: true }));
anvil(base, 'https://rpc.hyperliquid.xyz/evm', 999);
anvil(base + 1, 'https://rpc.montramarkets.xyz', 99901);

const hex = x => '0x' + x.toString(16);
const topic = signature => keccak('0x' + Buffer.from(signature).toString('hex'));
const precompile = p => '0x' + p.padStart(40, '0');
const code = name =>
  JSON.parse(fs.readFileSync(new URL(`../out/Fakes.sol/${name}.json`, import.meta.url))).deployedBytecode.object;
const setBalance = (url, a, v) => rpc(url, 'anvil_setBalance', [a, hex(v)]);
const setCode = (url, a, name) => rpc(url, 'anvil_setCode', [a, code(name)]);
/// Store the answer a fake contract gives to one exact call.
const answer = (to, question, reply) => rpc(HYPER, 'eth_sendTransaction',
  [{ from: OWNER, to, data: calldata('set(bytes,bytes)', question, reply), gas: '0x7a120' }]);

// The stand-in exchange
const PRICE = { 159: 66.1, 10002: 134.4 };
const DECIMALS = { 159: 2, 10002: 3 };
const core = {
  exists: false,
  usdc: 0n,
  hype: 0n,
  agent: null,
  mode: 'default',
  pos: { 159: { szi: 0n, lev: 10, iso: false }, 10002: { szi: 0n, lev: 10, iso: false } },
};
let vault = null;
let returnVault = null;

async function publish() {
  if (!vault) return;
  const spot = (token, amount) => answer(precompile('801'),
    encode('f(address,uint64)', vault, token), encode('f(uint64,uint64,uint64)', amount, 0, 0));
  await answer(precompile('810'), encode('f(address)', vault), encode('f(bool)', core.exists));
  await spot(0, core.usdc);
  await spot(150, core.hype);
  for (const [perp, x] of Object.entries(core.pos)) {
    await answer(precompile('813'), encode('f(address,uint32)', vault, perp),
      encode('f(int64,uint64,int64,uint32,bool)', '--', x.szi, 0, 0, x.lev, x.iso));
  }
}

function fill(b) {
  const asset = Number(word(b, 0));
  const buy = word(b, 1) === 1n;
  const px = word(b, 2);
  const sz = word(b, 3);
  const reduceOnly = word(b, 4) === 1n;
  const usd = px * sz / 10n ** 8n;
  if (usd < 10n * 10n ** 8n && !reduceOnly) return console.log('   [exchange] rejected: below $10');
  // the exchange's own price rule: at most 5 significant figures
  const digits = String(Number(px) / 1e8).replace('.', '').replace(/^0+|0+$/g, '').length;
  if (digits > 5) return console.log('   [exchange] rejected: bad price', Number(px) / 1e8);
  if (asset === HYPE_SPOT_ASSET) {
    core.usdc += buy ? -usd : usd;
    core.hype += buy ? sz : -sz;
    return;
  }
  if (scenario === 'stuck-orders') return console.log('   [exchange] silently drops the order');
  const perp = asset >= 100000 ? asset - 100000 : asset;
  const size = sz / 10n ** BigInt(8 - DECIMALS[perp]);
  core.pos[perp].szi += buy ? size : -size;
}

/// Carry out one CoreWriter action: a version byte, a 3 byte action id, then the arguments.
async function act(data) {
  const id = parseInt(data.slice(4, 10), 16);
  const b = '0x' + data.slice(10);
  if (id === 1) fill(b);
  if (id === 6) {
    core.hype -= word(b, 2);
    await setBalance(HYPER, vault, await balance(HYPER, vault) + word(b, 2) * 10n ** 10n);
  }
  if (id === 9) core.agent = addrOf(b, 0);
  if (id === 16) core.mode = 'unifiedAccount';
  await publish();
}

const server = http.createServer(async (request, response) => {
  let text = '';
  for await (const chunk of request) text += chunk;
  const body = JSON.parse(text);
  let reply;
  if (request.url === '/exchange') {
    const { asset, leverage, isCross } = body.action;
    if (core.agent) {
      Object.assign(core.pos[asset >= 100000 ? asset - 100000 : asset], { lev: leverage, iso: !isCross });
      await publish();
      reply = { status: 'ok', response: { type: 'default' } };
    } else reply = { status: 'err', response: 'no agent' };
  } else if (body.type === 'userRole') reply = { role: core.agent === body.user.toLowerCase() ? 'agent' : 'missing' };
  else if (body.type === 'userAbstraction') reply = core.mode;
  else {
    const live = await fetch('https://api.hyperliquid.xyz/info',
      { method: 'POST', headers: { 'content-type': 'application/json' }, body: text });
    reply = await live.json();
  }
  response.setHeader('content-type', 'application/json');
  response.end(JSON.stringify(reply));
});
server.listen(base + 2, '127.0.0.1');

// The script under test
const run = (...args) => new Promise(resolve => {
  const env = { ...process.env, REHEARSAL: '1', REHEARSAL_DIR: dir, REHEARSAL_OWNER: OWNER };
  if (scenario === 'rescue-open') env.REHEARSAL_STOP = 'close';
  const child = spawn(process.execPath, ['mainnet/test.mjs', ...args], { env, windowsHide: true });
  for (const stream of [child.stdout, child.stderr]) stream.on('data', d => process.stdout.write(d));
  child.on('close', resolve);
});
const state = () => {
  try {
    return JSON.parse(fs.readFileSync(dir + '/state.json'));
  } catch {
    return {};
  }
};

// Carries what the bridges and HyperCore would carry
let next;
let finished = false;
async function relay() {
  const INBOX_MESSAGE = topic('InboxMessageDelivered(uint256,bytes)');
  const RAW_ACTION = topic('RawAction(address,bytes)');
  const RECEIVED = topic('Received(address,uint256)');
  while (!finished) {
    const top = Number(await rpc(HYPER, 'eth_blockNumber', []));
    const s = state();
    if (s.tradeVault && !vault) {
      vault = s.tradeVault;
      returnVault = s.returnVault;
      await publish();
    }
    if (top >= next) {
      const filter = { fromBlock: hex(next), toBlock: hex(top), address: [WRITER, ADDR.inbox, HYPE_SYSTEM] };
      const logs = await rpc(HYPER, 'eth_getLogs', [filter]);
      next = top + 1;
      for (const l of logs) {
        const ours = l.topics[1] && vault && '0x' + l.topics[1].slice(26) === vault;
        if (l.topics[0] === RAW_ACTION && ours) {
          await act('0x' + l.data.slice(130, 130 + Number(word(l.data, 1)) * 2));
        } else if (l.topics[0] === RECEIVED && ours) {
          core.hype += word(l.data, 0) / 10n ** 10n;
          await publish();
        } else if (l.topics[0] === INBOX_MESSAGE) {
          const message = '0x' + l.data.slice(130);
          const deposit = Number(word(l.data, 1)) === 52; // address and amount, packed
          const to = deposit ? '0x' + message.slice(2, 42) : addrOf(message, 0);
          const value = deposit ? BigInt('0x' + message.slice(42, 106)) : word(message, 1);
          if (![s.bot?.toLowerCase(), returnVault].includes(to)) continue;
          await setBalance(ELYSIUM, to, await balance(ELYSIUM, to) + value);
        }
      }
    }
    await sleep(300);
  }
}

async function ready(url) {
  const body = '{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber","params":[]}';
  for (let i = 0; ; i++) {
    try {
      return await (await fetch(url, { method: 'POST', headers: { 'content-type': 'application/json' }, body })).json();
    } catch {
      if (i > 60) throw new Error('anvil did not start');
      await sleep(300);
    }
  }
}

let ok = false;
try {
  await ready(HYPER);
  await ready(ELYSIUM);
  for (const p of ['800', '801', '807', '80a', '810', '813']) await setCode(HYPER, precompile(p), 'FakeAnswers');
  await setCode(ELYSIUM, ADDR.arbsys, 'FakeArbSys');
  await rpc(HYPER, 'anvil_impersonateAccount', [OWNER]);
  await setBalance(HYPER, OWNER, 10n * H);
  for (const p of [159, 10002]) {
    await answer(precompile('807'), encode('f(uint32)', p),
      encode('f(uint64)', Math.round(PRICE[p] * 10 ** (6 - DECIMALS[p]))));
    await answer(precompile('80a'), encode('f(uint32)', p),
      encode('f((string,uint32,uint8,uint8,bool))', `(m${p},1,${DECIMALS[p]},10,false)`));
  }
  await sleep(1500);
  next = Number(await rpc(HYPER, 'eth_blockNumber', []));
  const relaying = relay().catch(e => {
    console.log('RELAY', e);
    process.exitCode = 1;
  });
  const elysiumBefore = await balance(ELYSIUM, OWNER);
  const hyperBefore = await balance(HYPER, OWNER);

  await run(); // takes the address, then asks for HYPE
  await setBalance(HYPER, state().bot, 6n * H / 10n);
  await run(); // deploys, then asks for activation
  core.exists = true;
  core.usdc = 10n ** 8n;
  await publish();
  // under load the fork can take a while to show it, and the script would stop and ask again
  const exists = { to: precompile('810'), data: encode('f(address)', vault) };
  for (let i = 0; BigInt(await rpc(HYPER, 'eth_call', [exists, 'latest'])) !== 1n; i++) {
    if (i === 60) throw new Error('the activation never showed up on the fork');
    await sleep(500);
  }
  await sleep(1500);
  if (scenario === 'rescue-early') await run('return');
  else {
    let exited = false;
    const running = run().then(() => { exited = true; }); // setup, then waits ten minutes
    while (!exited && !state().done?.configure) await sleep(1000);
    if (exited) throw new Error('the script stopped before the ten minute wait');
    await rpc(HYPER, 'evm_increaseTime', [660]);
    await running;
    if (scenario !== 'full') await run('return');
    else {
      // the next day: the bridge has paid out
      await setCode(HYPER, ADDR.outbox, 'FakeAnswers');
      await answer(ADDR.outbox, calldata('isSpent(uint256)', 0), encode('f(bool)', true));
      await setBalance(HYPER, vault, await balance(HYPER, vault) + H / 10n);
      await sleep(1500);
      await run();
    }
  }
  await run('status');

  const onHyper = Number(await balance(HYPER, OWNER) - hyperBefore) / 1e18;
  const total = Number(await balance(ELYSIUM, OWNER) - elysiumBefore) / 1e18 + onHyper;
  console.log(`\nREHEARSAL ${scenario}: 0.6 HYPE in, ${total.toFixed(4)} HYPE back (${onHyper.toFixed(4)} of it on HyperEVM)`);
  console.log(`Left on the exchange: ${Number(core.usdc) / 1e8} USDC and ${Number(core.hype) / 1e8} HYPE`);
  ok = total > 0.55 && Object.values(core.pos).every(x => x.szi === 0n);
  finished = true;
  await relaying;
} finally {
  console.log(ok ? 'REHEARSAL OK' : 'REHEARSAL FAILED');
  server.close();
  server.closeAllConnections();
  for (const child of children) child.kill();
  fs.rmSync(dir, { recursive: true, force: true });
  process.exitCode ||= ok ? 0 : 1;
}

// Mainnet test of the vault, run by the project owner.
//   node mainnet/test.mjs          run the next step (asks before each one)
//   node mainnet/test.mjs status   show where the funds are
//   node mainnet/test.mjs return   close positions and send everything back to the owner
import fs from 'node:fs';
import readline from 'node:readline/promises';
import {
  NET, ADDR, sleep, cast, keccak, calldata, encode, word, addrOf, rpc, balance, hasCode, view, info, exchange, exitOf,
  confirmedCount, claimData, relayQuote, build,
} from './lib.mjs';

const REHEARSAL = process.env.REHEARSAL === '1';
if (REHEARSAL && Object.values(NET).some(u => !u.startsWith('http://127.0.0.1:'))) {
  throw new Error('A rehearsal only runs on local forks');
}
const DIR = new URL(process.env.REHEARSAL_DIR ? `file:///${process.env.REHEARSAL_DIR}/` : './data/', import.meta.url);
const FILE = new URL('state.json', DIR);

const hype = x => BigInt(Math.round(x * 1e6)) * 10n ** 12n;
const NEED = hype(0.6);
const TO_ELYSIUM = hype(0.38); // 0.05 for gas, the rest goes through Relay
const TO_RELAY = hype(0.33);
const TO_VAULT = hype(0.1);
const SLOW = hype(0.1);
const USDC = 0;
const HYPE = 150;

// Markets under test. `asset` is the API number, `perp` is the index the contract uses.
const M = [
  { name: 'HYPE', dex: '', perp: 159, asset: 159, sz: 2, lev: 5, long: true, share: 50 },
  { name: 'xyz:NVDA', dex: 'xyz', perp: 10002, asset: 110002, sz: 3, lev: 3, long: true, share: 50 },
];
const fmt = (x, d = 18, p = 4) => (Number(x) / 10 ** d).toFixed(p);
const say = s => console.log(s);

// State on disk. It holds the throwaway bot key, so it is ignored by git and never printed.
let S = fs.existsSync(FILE) ? JSON.parse(fs.readFileSync(FILE, 'utf8')) : { done: {}, log: [] };
const save = () => {
  fs.mkdirSync(DIR, { recursive: true });
  const t = new URL('state.tmp', DIR);
  fs.writeFileSync(t, JSON.stringify(S, null, 1), { mode: 0o600 });
  // Windows refuses the rename for a moment while a virus scanner reads the file
  for (let i = 0; ; i++) {
    try {
      return fs.renameSync(t, FILE);
    } catch (e) {
      if (i === 40 || !['EPERM', 'EACCES', 'EBUSY'].includes(e.code)) throw e;
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
    }
  }
};
const note = (what, extra = {}) => {
  S.log.push({ at: new Date().toISOString(), what, ...extra });
  save();
};
class Stop extends Error {}
const stop = m => {
  throw new Stop(m);
};

const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
let current;
const ask = async q => {
  if (!REHEARSAL) return (await rl.question(q + ' ')).trim();
  say(q + ' [rehearsal]');
  if (q.startsWith('Your address')) return process.env.REHEARSAL_OWNER;
  return current && current === process.env.REHEARSAL_STOP ? 'n' : 'y';
};
const agree = async q => {
  if (!/^y(es)?$/i.test(await ask(q + ' [y/N]'))) stop('Stopped. Nothing else was sent.');
};

// Transactions sent by the bot
const ERRORS = [
  'NotAllowed()', 'WrongStage()', 'NotActivated()', 'NotIsolated(uint32)', 'BadMarket()', 'BadPrice()', 'DayLimit()',
  'AlreadyDeployed()', 'BadOrder()', 'NotPool()', 'TooEarly()', 'TooSmall()',
];
const CHAIN = { hyper: 999, ely: 99901 };
let selectors;
const explain = m => {
  const s = m.match(/0x[0-9a-f]{8}/i)?.[0];
  if (s) selectors ??= Object.fromEntries(ERRORS.map(e => [cast('sig', e), e]));
  return s && selectors[s] ? `${m} = ${selectors[s]}` : m;
};
/// Signs first and sends after, so that asking twice can never pay twice.
async function submit(net, { from, to, data, value }) {
  const url = NET[net];
  S.nonces ??= {};
  for (let i = 0; ; i++) {
    // a server that lags would hand out a nonce that is already used
    const nonce = Math.max(Number(await rpc(url, 'eth_getTransactionCount', [from, 'latest'])), S.nonces[net] ?? 0);
    const estimate = BigInt(await rpc(url, 'eth_estimateGas', [{ from, to, data, value }]));
    const gas = data === '0x' ? estimate * 12n / 10n : estimate * 13n / 10n + 50000n;
    const price = BigInt(await rpc(url, 'eth_gasPrice', []));
    const raw = cast('mktx', to, data, '--value', BigInt(value).toString(), '--private-key', S.botKey, '--nonce', nonce,
      '--gas-limit', gas, '--gas-price', price * 2n + price / 10n, '--priority-gas-price', price / 10n, '--chain', CHAIN[net]);
    const hash = keccak(raw);
    const error = await rpc(url, 'eth_sendRawTransaction', [raw]).then(() => null, e => e);
    // an error can also mean that the answer got lost, so the network has the last word
    const receipt = await until(() => rpc(url, 'eth_getTransactionReceipt', [hash]), error ? 20 : 180, 1000);
    if (receipt || !error) {
      if (receipt) S.nonces[net] = nonce + 1;
      return receipt;
    }
    if (i === 3 || !/nonce too low/i.test(error.message)) throw error;
  }
}
async function send(net, to, data, value = 0n, what) {
  const url = NET[net];
  const call = { from: S.bot, to, data, value: '0x' + value.toString(16) };
  // a server that lags may not know the previous transaction yet, so a refusal has to repeat itself
  for (let i = 0; ; i++) {
    try {
      await rpc(url, 'eth_call', [call, 'latest']);
      break;
    } catch (e) {
      if (i === 2) stop(`${what}: the network would reject this transaction, so it was not sent.\n  ${explain(e.message)}`);
      await sleep(2000);
    }
  }
  const r = await submit(net, call) ?? stop(`${what}: sent, but not confirmed after three minutes. Check the bot's address before you run the test again.`);
  if (BigInt(r.status) !== 1n) stop(`${what}: transaction ${r.transactionHash} failed`);
  note(what, { net, tx: r.transactionHash, gas: Number(BigInt(r.gasUsed)) });
  say(`  ✓ ${what} (${r.transactionHash})`);
  return r;
}
async function until(f, sec = 60, every = 2000) {
  const t = Date.now();
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() - t > sec * 1000) return null;
    await sleep(every);
  }
}

// Reads
const precompile = (a, sig, ...x) =>
  rpc(NET.hyper, 'eth_call', [{ to: '0x' + a.padStart(40, '0'), data: encode(sig, ...x) }, 'latest']);
const free = async t => {
  const r = await precompile('801', 'f(address,uint64)', S.tradeVault, t);
  return word(r, 0) - word(r, 1); // 8 decimals
};
const pos = async m => {
  const r = await precompile('813', 'f(address,uint32)', S.tradeVault, m.perp);
  return { szi: BigInt.asIntN(64, word(r, 0)), lev: Number(word(r, 3)), iso: word(r, 4) === 1n };
};
const oracle = async m => Number(word(await precompile('807', 'f(uint32)', m.perp), 0)) / 10 ** (6 - m.sz);
const active = async a => word(await precompile('810', 'f(address)', a), 0) === 1n;
const role = async a => (await info({ type: 'userRole', user: a })).role;
const chainNow = async () => Number(BigInt((await rpc(NET.hyper, 'eth_getBlockByNumber', ['latest', false])).timestamp));

/// A price 0.8% past the oracle, rounded towards it to the 5 significant figures the exchange accepts.
function limit(px, buy, maxDec) {
  const raw = px * (buy ? 1.008 : 0.992);
  const k = 10 ** Math.max(0, Math.min(maxDec, 4 - Math.floor(Math.log10(raw))));
  return BigInt(Math.round((buy ? Math.floor(raw * k) : Math.ceil(raw * k)) / k * 1e8));
}
const lot = (x, d, up) =>
  BigInt(up ? Math.ceil(x * 10 ** d - 1e-9) : Math.floor(x * 10 ** d + 1e-9)) * 10n ** BigInt(8 - d);

// Relay, as the bot will use it
const ORDER = '(uint256,uint256,uint256,uint256,uint32)';
const usdcHeld = async () => word(await view(NET.ely, ADDR.usdc, 'balanceOf(address)', S.returnVault), 0);
async function relay(key, usd) {
  S.relays ??= {};
  if (S.relays[key] && await usdcHeld() > 0n) {
    note(`Relay ${key}: refunded`, { after: Math.round((Date.now() - S.relays[key].at) / 1000) });
    say('  Relay sent the last transfer back. Trying again.');
    delete S.relays[key];
  }
  if (!S.relays[key]) {
    const q = await relayQuote(S.returnVault, S.tradeVault, BigInt(Math.round(usd * 1e6)));
    const ours = await view(NET.ely, S.route, `orderId(address,address,${ORDER})`, S.returnVault, S.tradeVault, q.order);
    if (ours !== q.id) stop('Relay changed its order format: the contract would build a different order. Nothing was sent. This is an important result.');
    const before = await active(S.tradeVault) ? await free(USDC) : 0n;
    const r = await send('ely', S.returnVault, calldata(`relay(${ORDER})`, q.order), 0n, `${usd} USDC to the exchange through Relay`);
    S.relays[key] = { at: Date.now(), before: before.toString(), tx: r.transactionHash, id: q.id };
    save();
  }
  const x = S.relays[key];
  if (x.arrived) return;
  const got = await until(async () => {
    if (!await active(S.tradeVault)) return null;
    const now = await free(USDC);
    return now > BigInt(x.before) ? now - BigInt(x.before) : null;
  }, REHEARSAL ? 40 : 180, 500);
  if (!got) stop('Relay has not delivered within 3 minutes. It refunds what it cannot deliver. Run again in a few minutes.');
  x.arrived = Math.round((Date.now() - x.at) / 1000);
  note(`Relay ${key}: arrived`, { seconds: x.arrived, usdc: fmt(got, 8, 4) });
  say(`  ✓ ${fmt(got, 8, 2)} USDC arrived after ${x.arrived} s`);
}

// Actions shared by the test and by `return`
async function convert(toUsdc, sz, what) {
  const before = await free(USDC);
  const px = limit(await oracle(M[0]), !toUsdc, 6);
  await send('hyper', S.tradeVault, calldata('convert(bool,uint64,uint64)', toUsdc, px, sz), 0n, what);
  if (!await until(async () => (await free(USDC)) !== before, 45)) {
    stop(`${what}: the exchange did not fill the order within 45 s. Run again or use "return".`);
  }
}
async function trade(i, open, sz) {
  const m = M[i];
  const buy = open === m.long;
  const before = (await pos(m)).szi;
  const what = `${open ? 'Open' : 'Close'} ${m.name}`;
  const px = limit(await oracle(m), buy, 6 - m.sz);
  await send('hyper', S.tradeVault, calldata(`${open ? 'open' : 'close'}(uint256,uint64,uint64)`, i, px, sz), 0n, what);
  const p = await until(async () => {
    const now = await pos(m);
    return now.szi !== before && now;
  }, 45);
  if (!p) {
    note(what + ': NOT FILLED');
    stop(`${what}: the exchange did not fill the order within 45 s. This is an important result. Use "return" to recover the funds.`);
  }
  note(what + ': filled', { szi: p.szi.toString(), isolated: p.iso, lev: p.lev });
  say(`  ✓ position ${fmt(p.szi, m.sz, m.sz)} ${m.name}, ${p.iso ? 'isolated' : 'CROSS'} ${p.lev}x`);
  return p;
}
async function closeAll() {
  for (const [i, m] of M.entries()) {
    for (let t = 0; t < 3; t++) {
      const p = (await pos(m)).szi;
      if (p === 0n) break;
      await trade(i, false, (p < 0n ? -p : p) * 10n ** BigInt(8 - m.sz));
    }
    if ((await pos(m)).szi !== 0n) stop(`${m.name}: only part of the position was closed. Run "return" again.`);
  }
}
async function fromCore(amount) {
  const before = await balance(NET.hyper, S.tradeVault);
  await send('hyper', S.tradeVault, calldata('homeFromCore(uint64)', amount), 0n,
    `Move ${fmt(amount, 8)} HYPE from the exchange to the contract`);
  if (!await until(async () => (await balance(NET.hyper, S.tradeVault)) > before, 60)) {
    stop('HYPE did not come back from the exchange within 60 s. Run again in a moment.');
  }
}
async function coreHome() {
  const usd = Number(await free(USDC)) / 1e8;
  const px = await oracle(M[0]);
  const sz = lot(usd / (px * 1.009), 2, false);
  if (Number(sz) / 1e8 * px > 10.2) await convert(false, sz, 'Convert USDC to HYPE');
  else if (usd > 0.5) say(`  ${usd.toFixed(2)} USDC stays behind: it is below the minimum order ($10).`);
  await sleep(REHEARSAL ? 500 : 3000);
  const h = await free(HYPE);
  if (h > 200000n) await fromCore(h - 100000n); // 0.001 HYPE stays to pay for the transfer
}
async function evmHome() {
  const b = await balance(NET.hyper, S.tradeVault);
  if (b < hype(0.002)) return;
  const before = await balance(NET.ely, S.returnVault);
  const t = Date.now();
  const gasPrice = BigInt(await rpc(NET.ely, 'eth_gasPrice', [])) * 2n;
  await send('hyper', S.tradeVault, calldata('homeToElysium(uint256,uint256)', b, gasPrice), 0n,
    `Send ${fmt(b)} HYPE to Elysium`);
  if (!await until(async () => (await balance(NET.ely, S.returnVault)) > before, 600, 5000)) {
    stop('The funds have been on their way to Elysium for more than 10 minutes. Run again later.');
  }
  const seconds = Math.round((Date.now() - t) / 1000);
  note('Arrived on Elysium', { seconds });
  say(`  ✓ arrived after ${seconds} s`);
}
const sweep = async () => {
  if (await balance(NET.ely, S.returnVault) === 0n && await usdcHeld() === 0n) return;
  await send('ely', S.returnVault, calldata('sweep()'), 0n, `Return to your address ${S.owner} (Elysium)`);
};
async function botHome(net) {
  const b = await balance(NET[net], S.bot);
  const gasPrice = BigInt(await rpc(NET[net], 'eth_gasPrice', [])) * 2n;
  const fee = gasPrice * (net === 'ely' ? 200000n : 21000n);
  if (b <= fee * 2n) return;
  await send(net, S.owner, '0x', b - fee * 2n,
    `Return what is left in the bot wallet (${net === 'ely' ? 'Elysium' : 'HyperEVM'})`);
}

// Deployment
const artifact = (file, name) =>
  JSON.parse(fs.readFileSync(new URL(`../out/${file}/${name}.json`, import.meta.url), 'utf8')).bytecode.object;
const SALT = '0x' + '0'.repeat(63) + '1';
const create2 = init =>
  '0x' + keccak('0xff' + ADDR.create2.slice(2) + SALT.slice(2) + keccak(init).slice(2)).slice(26);
const CONFIG = '((address,address,uint16,(uint32,bool,uint8,uint8)[],(uint8,uint8,uint16,uint8,uint8),bytes32))';
const configArg = () => {
  const markets = M.map(m => `(${m.perp},${m.long},${m.lev},${m.share})`).join(',');
  return `(${S.owner},0x0000000000000000000000000000000000000001,0,[${markets}],(20,20,25,4,1),0x${'0'.repeat(64)})`;
};
async function put(net, init, what) {
  const a = create2(init);
  if (!await hasCode(NET[net], a)) await send(net, ADDR.create2, SALT + init.slice(2), 0n, what);
  if (!await until(() => hasCode(NET[net], a), 20)) stop(`${what}: there is no code at ${a}`);
  return a;
}

const STEPS = [
  {
    id: 'address',
    title: 'Your address and the bot key',
    text: `The script creates a throwaway bot key and stores it on this computer only.
You give the address the funds return to. Use your own wallet (Rabby, MetaMask), not an exchange address.
Never enter a private key or a seed phrase here.`,
    async run() {
      const a = await ask('Your address (0x...):');
      if (!/^0x[0-9a-fA-F]{40}$/.test(a)) stop('This is not an address. It should be 0x followed by 40 characters.');
      const c = cast('to-check-sum-address', a);
      if (/[a-f]/.test(a) && /[A-F]/.test(a) && a !== c) stop('The address has a typo: its checksum does not match.');
      if (await hasCode(NET.ely, c)) stop('There is a contract at this address on Elysium. Use a plain wallet.');
      await agree(`The funds will return to ${c}. Is this your wallet?`);
      const key = () => '0x' + Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString('hex');
      S.owner = c;
      S.botKey = key();
      S.agentKey = key();
      S.bot = cast('wallet', 'address', '--private-key', S.botKey);
      S.agent = cast('wallet', 'address', '--private-key', S.agentKey);
      save();
    },
  },
  {
    id: 'fund',
    title: 'Fund the bot',
    async run() {
      const b = await balance(NET.hyper, S.bot);
      if (b < NEED) {
        stop(`Send the missing ${fmt(NEED - b, 18, 3)} HYPE on HyperEVM (chain id 999) to the bot:

    ${S.bot}

Then run the script again. Use this address for this test only.`);
      }
      S.start = b.toString();
      note('Bot funded', { hype: fmt(b) });
      say(`  ✓ the bot holds ${fmt(b)} HYPE`);
    },
  },
  {
    id: 'elysium',
    title: 'HYPE to Elysium',
    text: 'The bot sends 0.38 HYPE to Elysium over the official bridge. This takes about a minute.',
    async run() {
      if (await balance(NET.ely, S.bot) >= hype(0.37)) return;
      if (!S.deposited) {
        await send('hyper', ADDR.inbox, calldata('depositEth()'), TO_ELYSIUM, 'Deposit 0.38 HYPE to Elysium');
        S.deposited = Date.now();
        save();
      }
      if (!await until(async () => (await balance(NET.ely, S.bot)) >= hype(0.37), 600, 5000)) {
        stop('The deposit has not arrived yet. Run again in a few minutes.');
      }
      note('Deposit arrived', { seconds: Math.round((Date.now() - S.deposited) / 1000) });
    },
  },
  {
    id: 'deploy',
    title: 'Deploy the contracts',
    text: 'Deploys the test contracts on both networks. Anyone can see them, but they are not announced anywhere.',
    async run() {
      const ret = artifact('ReturnVault.sol', 'ReturnVault');
      const trading = artifact('TradeVault.sol', 'TradeVault') + encode('f(address)', ADDR.inbox).slice(2);
      const route = artifact('RelayRoute.sol', 'RelayRoute')
        + encode('f(address,address,address,address)', ADDR.depository, ADDR.pool, ADDR.solver, ADDR.refunder).slice(2);
      const args = encode('f(address,address,address,address,address,address)',
        create2(ret), create2(trading), S.owner, S.bot, '0x' + '0'.repeat(40), create2(route));
      const factory = artifact('PerpslyFactory.sol', 'PerpslyFactory') + args.slice(2);
      await put('ely', ret, 'Elysium: return vault');
      S.route = await put('ely', route, 'Elysium: Relay route');
      await put('hyper', trading, 'HyperEVM: trade vault');
      S.factory = await put('hyper', factory, 'HyperEVM: factory');
      if (await put('ely', factory, 'Elysium: factory') !== S.factory) stop('The factory addresses differ');

      const here = await view(NET.hyper, S.factory, 'addressesOf' + CONFIG, configArg());
      const there = await view(NET.ely, S.factory, 'addressesOf' + CONFIG, configArg());
      if (here !== there) stop('The vault addresses differ between the networks');
      S.returnVault = addrOf(here, 0);
      S.tradeVault = addrOf(here, 1);
      save();
      for (const [net, a] of [['hyper', S.tradeVault], ['ely', S.returnVault]]) {
        if (await hasCode(NET[net], a)) continue;
        await send(net, S.factory, calldata('deploy' + CONFIG, configArg()), 0n,
          `${net === 'ely' ? 'Elysium' : 'HyperEVM'}: vault of this test`);
      }

      // The way home must lead to the owner before any funds arrive here
      const peer = addrOf(await view(NET.hyper, S.tradeVault, 'peer()'), 0);
      const back = addrOf(await view(NET.ely, S.returnVault, 'peer()'), 0);
      const owner = addrOf(await view(NET.ely, S.factory, 'owner()'), 0);
      if (peer !== S.returnVault || back !== S.tradeVault || owner !== S.owner.toLowerCase()) {
        stop('The return path check failed. Do not send any more funds.');
      }
      say(`  ✓ vault: ${S.tradeVault}\n  ✓ return path checked: the funds can only go to ${S.owner}`);
    },
  },
  {
    id: 'activate',
    title: 'Activate the account through Relay',
    text: 'The return vault swaps some HYPE for 2.50 USDC and sends it to the exchange account. Hyperliquid keeps 1 USDC to activate it.',
    async run() {
      if (!S.funded) {
        await send('ely', S.returnVault, '0x', TO_RELAY, '0.33 HYPE to the return vault');
        S.funded = true;
        save();
      }
      await relay('activation', 2.5);
      say('  ✓ the vault account is active');
    },
  },
  {
    id: 'configure',
    title: 'Isolated margin and leverage',
    text: 'A throwaway key sets isolated margin and leverage, and the contract checks the result. The account holds about 1.50 USDC.',
    async run() {
      for (const dex of ['', 'xyz']) {
        const { universe } = await info({ type: 'meta', ...(dex && { dex }) });
        for (const m of M.filter(x => x.dex === dex)) {
          const listed = universe[m.perp % 10000];
          if (listed.name !== m.name || listed.szDecimals !== m.sz) {
            stop(`The market numbering changed: ${m.name} is now ${listed.name}`);
          }
        }
      }
      if (Number(word(await view(NET.hyper, S.tradeVault, 'stage()'), 0)) < 2) await configure();
      const gone = async () => (await role(S.agent)) !== 'agent';
      if (!await until(gone, 60)) {
        await send('hyper', S.tradeVault, calldata('revokeAgent()'), 0n, 'Revoke the key again');
        if (!await until(gone, 60)) {
          stop('The key still works. The test stops here: this is a serious result. Use "return".');
        }
      }
      note('Key revoked');
      say('  ✓ the throwaway key no longer works');
    },
  },
  {
    id: 'probe',
    title: 'A small transfer first',
    text: `Sends 0.1 HYPE to the vault and 0.05 HYPE of it to the exchange, and checks that it can come back.
Waits 10 minutes after the key was revoked.`,
    async run() {
      const at = Number(word(await view(NET.hyper, S.tradeVault, 'liveAt()'), 0));
      for (let left; (left = at - await chainNow()) > 0;) {
        process.stdout.write(`\r  ${Math.ceil(left / 60)} min left `);
        await sleep(REHEARSAL ? 1000 : 10000);
      }
      say('');
      if (!S.probed) {
        await send('hyper', S.tradeVault, '0x', TO_VAULT, '0.1 HYPE to the vault');
        S.probed = true;
        save();
      }
      if (await free(HYPE) < 4000000n) {
        await send('hyper', S.tradeVault, calldata('toCore(uint256)', hype(0.05).toString()), 0n, '0.05 HYPE to the exchange');
        if (!await until(async () => (await free(HYPE)) >= 4000000n, 60)) {
          stop('0.05 HYPE did not reach the exchange account. The rest is safe in the contract, use "return".');
        }
      }
      await fromCore(2000000n);
      say('  ✓ transfers to the exchange and back work');
    },
  },
  {
    id: 'margin',
    title: 'Margin through Relay',
    text: 'The return vault sends 16 USDC to the exchange account, the way trading fees will travel.',
    async run() {
      await relay('margin', 16);
      say(`  ✓ the account holds ${fmt(await free(USDC), 8, 2)} USDC`);
    },
  },
  {
    id: 'open',
    title: 'Open two positions',
    text: 'The contract opens a 5x HYPE long and a 3x NVDA long, about $12 each. They can lose money.',
    async run() {
      for (const [i, m] of M.entries()) {
        if ((await pos(m)).szi !== 0n) continue;
        const p = await trade(i, true, lot(12 / await oracle(m), m.sz, true));
        if (!p.iso) stop(`${m.name} opened as cross margin. This is a serious result, use "return".`);
      }
    },
  },
  {
    id: 'close',
    title: 'Close the positions and return',
    text: 'Closes both positions, converts USDC to HYPE and sends everything to Elysium. 0.1 HYPE then takes the slow bridge, the rest returns to you.',
    async run() {
      await closeAll();
      await coreHome();
      await evmHome();
      if (!S.slowTx) {
        if (await balance(NET.ely, S.returnVault) < SLOW) stop('There is not enough HYPE on Elysium for the bridge test. Use "return".');
        const r = await send('ely', S.returnVault, calldata('bridge(uint256)', SLOW.toString()), 0n,
          '0.1 HYPE to HyperEVM over the official bridge');
        S.slowTx = r.transactionHash;
        S.slowAt = Date.now();
        save();
      }
      await sweep();
      say('  The bridge takes about a day. Run the script again tomorrow at about this time or later.');
    },
  },
  {
    id: 'bridge',
    title: 'Claim from the slow bridge',
    async run() {
      const x = await exitOf(S.slowTx);
      const spent = async () => word(await view(NET.hyper, ADDR.outbox, 'isSpent(uint256)', x.position), 0) === 1n;
      if (!await spent()) {
        const hours = +((Date.now() - S.slowAt) / 3600e3).toFixed(1);
        const n = await confirmedCount();
        if (n <= x.position) stop(`The bridge is not done yet (${hours} h so far, usually 24 to 27 h). Run again later.`);
        await agree('The funds are ready to claim. Claim them?');
        await send('hyper', ADDR.outbox, await claimData(x, n), 0n, 'Claim 0.1 HYPE on HyperEVM');
        note('Bridge finished', { hours });
      }
      await evmHome();
      await sweep();
      await botHome('hyper');
      await botHome('ely');
    },
  },
];

async function configure() {
  if (await role(S.agent) !== 'agent') {
    await send('hyper', S.tradeVault, calldata('startSetup(address)', S.agent), 0n, 'Register the throwaway key');
    if (!await until(async () => (await role(S.agent)) === 'agent', 60)) {
      stop('The exchange did not register the key within 60 s. Run again; if it repeats, it is an important result.');
    }
  }
  const mode = await info({ type: 'userAbstraction', user: S.tradeVault });
  note('Account mode', { mode });
  say(`  account mode: ${JSON.stringify(mode)}`);
  for (const m of M) {
    const ok = async () => {
      const p = await pos(m);
      return p.iso && p.lev === m.lev;
    };
    if (await ok()) continue;
    const r = await exchange({ type: 'updateLeverage', asset: m.asset, isCross: false, leverage: m.lev }, S.agentKey);
    note(`Leverage ${m.name}`, { response: JSON.stringify(r).slice(0, 200) });
    if (r.status !== 'ok') stop(`${m.name}: the exchange rejected the leverage: ${JSON.stringify(r.response)}`);
    if (!await until(ok, 45)) stop(`${m.name}: the contract does not see isolated ${m.lev}x. This is an important result.`);
    say(`  ✓ ${m.name}: the contract sees isolated ${m.lev}x`);
  }
  await send('hyper', S.tradeVault, calldata('finishSetup()'), 0n, 'The contract confirms the settings and drops the key');
}

async function status() {
  if (!S.bot) return say('The test has not started yet.');
  const b = async (net, a) => fmt(await balance(NET[net], a));
  say(`Your address: ${S.owner}`);
  say(`Bot ${S.bot}: ${await b('hyper', S.bot)} HYPE on HyperEVM, ${await b('ely', S.bot)} on Elysium`);
  if (S.tradeVault) {
    say(`Vault ${S.tradeVault}: ${await b('hyper', S.tradeVault)} HYPE in the contract`);
    if (await active(S.tradeVault)) {
      say(`  on the exchange: ${fmt(await free(HYPE), 8)} HYPE, ${fmt(await free(USDC), 8, 2)} USDC free`);
      for (const m of M) {
        const p = await pos(m);
        if (p.szi) say(`  position ${m.name}: ${fmt(p.szi, m.sz, m.sz)}`);
      }
    }
    say(`Return vault on Elysium ${S.returnVault}: ${await b('ely', S.returnVault)} HYPE, ${fmt(await usdcHeld(), 6, 2)} USDC`);
  }
  say(`Steps done: ${STEPS.filter(s => S.done[s.id]).length} of ${STEPS.length}`);
}

async function returnAll() {
  if (!S.bot) return say('There is nothing to return.');
  await status();
  await agree('\nClose the positions and send everything to your address? This ends the test.');
  if (S.tradeVault && await hasCode(NET.hyper, S.tradeVault)) {
    if (await balance(NET.ely, S.bot) > 0n) await sweep(); // what never left Elysium
    const live = Number(word(await view(NET.hyper, S.tradeVault, 'liveAt()'), 0));
    if (live && await chainNow() >= live) {
      await closeAll();
      await coreHome();
    }
    await evmHome();
    await sweep();
  }
  await botHome('hyper');
  S.ended = true;
  save();
  if (S.slowTx && !S.done.bridge) return say('0.1 HYPE is still in the slow bridge. Run the plain command tomorrow to claim it.');
  await botHome('ely');
  say('\nEverything was sent back. The results are in mainnet/data/state.json.');
}

async function next() {
  if (S.ended && !(S.slowTx && !S.done.bridge)) return say('The test is over and the funds were sent back.');
  for (const [i, step] of STEPS.entries()) {
    if (S.done[step.id] || (S.ended && step.id !== 'bridge')) continue;
    current = step.id;
    say(`\nStep ${i + 1} of ${STEPS.length}: ${step.title}`);
    if (step.text) say(step.text);
    if (step.text && step.id !== 'address') await agree('Run this step?');
    await step.run();
    S.done[step.id] = new Date().toISOString();
    save();
    if (step.id === 'close') break;
  }
  if (S.done.bridge) say('\nThe test is complete. The results are in mainnet/data/state.json.');
}

try {
  const command = process.argv[2];
  if (command === 'status') await status();
  else if (command === 'return') await returnAll();
  else if (command) say('Unknown command. Use status, return or no command.');
  else {
    // before any money moves, and never between the deployments and their use
    if (!S.done.deploy) build();
    await next();
  }
} catch (e) {
  say('\n' + (e instanceof Stop ? e.message : 'Error: ' + explain(e.message)));
  if (!(e instanceof Stop)) say('Nothing is lost: "node mainnet/test.mjs status" shows where the funds are.');
  process.exitCode = e instanceof Stop ? 0 : 1;
} finally {
  rl.close();
}

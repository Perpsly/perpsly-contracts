// Small helpers without npm packages: Foundry's cast does the ABI work and the signing.
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

export const NET = {
  hyper: process.env.HYPER_RPC || 'https://rpc.hyperliquid.xyz/evm',
  ely: process.env.ELY_RPC || 'https://rpc.montramarkets.xyz',
  api: process.env.HL_API || 'https://api.hyperliquid.xyz',
  relay: process.env.RELAY_API || 'https://api.relay.link',
};
export const ADDR = {
  inbox: '0xce59f8B65ad41C9DAE4c07A0571a39824bD92cff', // Elysium's inbox on HyperEVM
  outbox: '0xeC6B106DfA14428FE5Eec2a4065a7be599f02728', // and its exit
  create2: '0x4e59b44847b379578588920cA78FbF26c0B4956C',
  arbsys: '0x0000000000000000000000000000000000000064',
  node: '0x00000000000000000000000000000000000000C8',
  // Elysium: what RelayRoute is built on
  usdc: '0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65',
  pool: '0xD329B88Ba62483918C3F6C9421178345cf9EeBC2', // USDC/WHYPE
  depository: '0x4cD00E387622C35bDDB9b4c962C136462338BC31', // Relay's
  solver: '0xF70da97812CB96acDF810712Aa562db8dfA3dbEF', // Relay's
  refunder: '0x0729e2a4716D9f7dD17858d5D504426D228697f7', // Relay's
};
export const sleep = ms => new Promise(r => setTimeout(r, ms));

export function cast(...args) {
  const r = spawnSync('cast', args.map(String), { encoding: 'utf8', windowsHide: true });
  if (r.error) throw new Error('Could not run cast (Foundry): ' + r.error.message);
  // never echo the arguments: they can hold the bot's key
  if (r.status !== 0) throw new Error((r.stderr || r.stdout).trim().slice(0, 500));
  return r.stdout.trim();
}
/** Build what is about to be deployed. An old build of one contract does not fit a new build of another. */
export function build() {
  const cwd = fileURLToPath(new URL('..', import.meta.url));
  for (const args of [['build'], ['build', 'mainnet']]) {
    const r = spawnSync('forge', args, { cwd, encoding: 'utf8', windowsHide: true });
    if (r.error) throw new Error('Could not run forge (Foundry): ' + r.error.message);
    if (r.status !== 0) throw new Error((r.stderr || r.stdout).trim().slice(0, 1500));
  }
}
export const keccak = hex => cast('keccak', hex);
export const calldata = (sig, ...a) => cast('calldata', sig, ...a);
export const encode = (sig, ...a) => cast('abi-encode', sig, ...a);
export const word = (hex, i) => BigInt('0x' + hex.slice(2 + i * 64, 66 + i * 64));
export const addrOf = (hex, i) => '0x' + hex.slice(2 + i * 64 + 24, 66 + i * 64);

/// Answers that will not change by asking again. Everything else may come from a server that lags.
const FINAL = /revert|insufficient funds|nonce too low|already (known|imported)|not (found|supported|available).*method|method.*not (found|supported|available)/i;

/** A public endpoint has many servers behind it, and some of them do not know the latest block yet. */
export async function rpc(url, method, params) {
  for (let t = 0; ; t++) {
    try {
      const r = await fetch(url, { method: 'POST', headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }), signal: AbortSignal.timeout(20000) });
      const j = await r.json();
      if (j.error) throw Object.assign(new Error(j.error.message + (j.error.data ? ' ' + JSON.stringify(j.error.data).slice(0, 200) : '')), { final: j.error.code === 3 || FINAL.test(j.error.message) });
      return j.result;
    } catch (e) {
      if (e.final || t >= 6) throw e;
      await sleep(/rate limit|busy/i.test(e.message) ? 5000 : 1500 * (t + 1));
    }
  }
}
export const balance = async (url, a) => BigInt(await rpc(url, 'eth_getBalance', [a, 'latest']));
export const hasCode = async (url, a) => (await rpc(url, 'eth_getCode', [a, 'latest'])).length > 2;
export const view = async (url, to, sig, ...a) => rpc(url, 'eth_call', [{ to, data: calldata(sig, ...a) }, 'latest']);

export async function until(f, sec = 60, every = 2000) {
  const t = Date.now();
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() - t > sec * 1000) return null;
    await sleep(every);
  }
}

const CHAIN = { hyper: 999, ely: 99901 };
/// Signs first and sends after, so that asking twice can never pay twice. `nonces` remembers what was used,
/// because a server that lags would hand out the last one again.
export async function submit(net, { from, to, data, value }, key, nonces) {
  const url = NET[net];
  for (let i = 0; ; i++) {
    const nonce = Math.max(Number(await rpc(url, 'eth_getTransactionCount', [from, 'latest'])), nonces[net] ?? 0);
    const estimate = BigInt(await rpc(url, 'eth_estimateGas', [{ from, to, data, value }]));
    const gas = data === '0x' ? estimate * 12n / 10n : estimate * 13n / 10n + 50000n;
    const price = BigInt(await rpc(url, 'eth_gasPrice', []));
    const raw = cast('mktx', to, data, '--value', BigInt(value).toString(), '--private-key', key, '--nonce', nonce,
      '--gas-limit', gas, '--gas-price', price * 2n + price / 10n, '--priority-gas-price', price / 10n, '--chain', CHAIN[net]);
    const hash = keccak(raw);
    const error = await rpc(url, 'eth_sendRawTransaction', [raw]).then(() => null, e => e);
    // an error can also mean that the answer got lost, so the network has the last word
    const receipt = await until(() => rpc(url, 'eth_getTransactionReceipt', [hash]), error ? 20 : 180, 1000);
    if (receipt || !error) {
      if (receipt) nonces[net] = nonce + 1;
      return receipt;
    }
    if (i === 3 || !/nonce too low/i.test(error.message)) throw error;
  }
}

export async function info(body) {
  for (let t = 0; ; t++) {
    try {
      const r = await fetch(NET.api + '/info', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body), signal: AbortSignal.timeout(20000) });
      if (!r.ok) throw Object.assign(new Error('Hyperliquid API: ' + r.status + ' ' + (await r.text()).slice(0, 200)), { final: r.status < 500 && r.status !== 429 });
      return await r.json();
    } catch (e) {
      if (e.final || t >= 5) throw e;
      await sleep(1500 * (t + 1));
    }
  }
}

/// A Relay order for exactly `amount` (1e6) of USDC from Elysium to spot USDC on HyperCore.
export async function relayQuote(vault, account, amount) {
  const headers = { 'content-type': 'application/json' };
  if (process.env.RELAY_API_KEY) headers['x-api-key'] = process.env.RELAY_API_KEY;
  const r = await fetch(NET.relay + '/quote', { method: 'POST', headers, signal: AbortSignal.timeout(20000),
    body: JSON.stringify({ user: vault, recipient: account, refundTo: vault, originChainId: 99901, destinationChainId: 1337,
      originCurrency: ADDR.usdc, destinationCurrency: '0x6d1e7cde53ba9467b783cb7c530ce054', amount: amount.toString(),
      tradeType: 'EXACT_INPUT' }) });
  const j = await r.json();
  if (!j.protocol?.v2?.orderData) throw new Error('Relay gave no quote: ' + r.status + ' ' + JSON.stringify(j).slice(0, 200));
  const { orderId, orderData: o } = j.protocol.v2;
  const p = o.output.payments[0];
  return { id: orderId, order: `(${BigInt(o.salt)},${amount},${p.minimumAmount},${p.expectedAmount},${o.output.deadline})` };
}

// Hyperliquid L1 action signature (the same scheme as the official Python SDK)
function pack(v) {
  if (typeof v === 'boolean') return Buffer.from([v ? 0xc3 : 0xc2]);
  if (typeof v === 'number') {
    if (v < 0 || !Number.isInteger(v)) throw new Error('msgpack');
    if (v < 128) return Buffer.from([v]);
    if (v < 256) return Buffer.from([0xcc, v]);
    if (v < 65536) { const b = Buffer.alloc(3); b[0] = 0xcd; b.writeUInt16BE(v, 1); return b; }
    if (v < 2 ** 32) { const b = Buffer.alloc(5); b[0] = 0xce; b.writeUInt32BE(v, 1); return b; }
    const b = Buffer.alloc(9); b[0] = 0xcf; b.writeBigUInt64BE(BigInt(v), 1); return b;
  }
  if (typeof v === 'string') { const s = Buffer.from(v); if (s.length > 31) throw new Error('msgpack'); return Buffer.concat([Buffer.from([0xa0 | s.length]), s]); }
  const e = Object.entries(v);
  return Buffer.concat([Buffer.from([0x80 | e.length]), ...e.flatMap(([k, x]) => [pack(k), pack(x)])]);
}
export function signL1(action, nonce, key, mainnet = true) {
  const n = Buffer.alloc(9); n.writeBigUInt64BE(BigInt(nonce), 0); // 8 bytes of nonce, then 0: no vault address
  const connectionId = keccak('0x' + Buffer.concat([pack(action), n]).toString('hex'));
  const t = s => keccak('0x' + Buffer.from(s).toString('hex'));
  const domain = keccak(encode('f(bytes32,bytes32,bytes32,uint256,address)',
    t('EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)'), t('Exchange'), t('1'), 1337, '0x' + '0'.repeat(40)));
  const msg = keccak(encode('f(bytes32,bytes32,bytes32)', t('Agent(string source,bytes32 connectionId)'), t(mainnet ? 'a' : 'b'), connectionId));
  const sig = cast('wallet', 'sign', '--no-hash', keccak('0x1901' + domain.slice(2) + msg.slice(2)), '--private-key', key);
  return { r: '0x' + sig.slice(2, 66), s: '0x' + sig.slice(66, 130), v: parseInt(sig.slice(130, 132), 16) };
}
export async function exchange(action, key, base = NET.api, mainnet = true) {
  const nonce = Date.now();
  const r = await fetch(base + '/exchange', { method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ action, nonce, signature: signL1(action, nonce, key, mainnet), vaultAddress: null }), signal: AbortSignal.timeout(20000) });
  const t = await r.text();
  try { return JSON.parse(t); } catch { return { status: 'err', response: t.slice(0, 300) }; }
}

// Claiming a withdrawal from Elysium on HyperEVM
const L2TOL1 = () => keccak('0x' + Buffer.from('L2ToL1Tx(address,address,uint256,uint256,uint256,uint256,uint256,uint256,bytes)').toString('hex'));
const ROOT = () => keccak('0x' + Buffer.from('SendRootUpdated(bytes32,bytes32)').toString('hex'));
export async function exitOf(txHash) {
  const rc = await rpc(NET.ely, 'eth_getTransactionReceipt', [txHash]);
  const topic = L2TOL1();
  const l = rc?.logs.find(x => x.address.toLowerCase() === ADDR.arbsys && x.topics[0] === topic);
  if (!l) throw new Error('The transaction holds no bridge withdrawal');
  const len = Number(word(l.data, 6));
  return { to: '0x' + l.topics[1].slice(26), position: Number(BigInt(l.topics[3])), caller: addrOf(l.data, 0), arbBlock: word(l.data, 1),
    ethBlock: word(l.data, 2), time: word(l.data, 3), value: word(l.data, 4), data: '0x' + l.data.slice(2 + 7 * 64, 2 + 7 * 64 + len * 2) };
}
/// How many exits the newest confirmed Elysium state covers.
export async function confirmedCount(maxBack = 12000) {
  const top = Number(await rpc(NET.hyper, 'eth_blockNumber', [])), topic = ROOT();
  for (let to = top; to > top - maxBack; to -= 1000) {
    const logs = await rpc(NET.hyper, 'eth_getLogs', [{ address: ADDR.outbox, topics: [topic], fromBlock: '0x' + (to - 999).toString(16), toBlock: '0x' + to.toString(16) }]);
    if (logs.length) {
      const b = await rpc(NET.ely, 'eth_getBlockByHash', [logs.at(-1).topics[2], false]);
      return Number(BigInt(b.sendCount));
    }
    await sleep(1500);
  }
  return 0;
}
export async function claimData(x, size) {
  const p = await rpc(NET.ely, 'eth_call', [{ to: ADDR.node, data: calldata('constructOutboxProof(uint64,uint64)', size, x.position) }, 'latest']);
  const n = Number(word(p, 3)), proof = Array.from({ length: n }, (_, i) => '0x' + p.slice(2 + (4 + i) * 64, 2 + (5 + i) * 64));
  return calldata('executeTransaction(bytes32[],uint256,address,address,uint256,uint256,uint256,uint256,bytes)',
    '[' + proof.join(',') + ']', x.position, x.caller, x.to, x.arbBlock, x.ethBlock, x.time, x.value, x.data);
}

// Deploys Perpsly on Elysium and HyperEVM. Run by the project owner.
//   node deploy/deploy.mjs OWNER OPERATOR LAUNCHER          deploy whatever is missing, then check everything
//   node deploy/deploy.mjs OWNER OPERATOR LAUNCHER --plan   only show the addresses and the cost
//
// OWNER may pause, replace the bot and announce a new route. OPERATOR is the bot. LAUNCHER is the wallet
// PERPSLY will launch from: its address there is fixed here, before the token exists.
// The wallet that pays has no rights afterwards: every contract goes through the public CREATE2 deployer.
import fs from 'node:fs';
import readline from 'node:readline/promises';
import { NET, ADDR, addrOf, balance, build, calldata, cast, encode, hasCode, keccak, rpc, submit, until, view, word } from '../mainnet/lib.mjs';

const REHEARSAL = process.env.REHEARSAL === '1';
if (REHEARSAL && [NET.hyper, NET.ely].some(u => !u.startsWith('http://127.0.0.1:'))) {
  throw new Error('A rehearsal only runs on local forks');
}
const MONTRA = {
  factory: '0x38D3ef3A06D18fA3286Fb5dEAfe611be725fcD15',
  lens: '0xb4c202910C40C3A83F6C55683460790AaEc487d4',
  router: '0xc6E9a8E1a99023B67067B8A3605403b8d7B3A157',
};
const SALT = '0x' + '0'.repeat(63) + '1';
const PERPSLY_SALT = keccak('0x' + Buffer.from('perpsly').toString('hex'));
const SHAPE = 0; // the only pool shape Montra offers for HYPE
const KEEP = 2n * 10n ** 16n; // stays in the paying wallet, for the last step of the mainnet test
const NAMES = { ely: 'Elysium', hyper: 'HyperEVM' };

const say = s => console.log(s);
const die = m => {
  console.error('\n' + m);
  process.exit(1);
};
const fmt = x => (Number(x) / 1e18).toFixed(4);
const same = (a, b) => a.toLowerCase() === b.toLowerCase();
const checksum = a => cast('to-check-sum-address', a);

const flags = process.argv.slice(2).filter(a => a.startsWith('--'));
const given = process.argv.slice(2).filter(a => !a.startsWith('--'));
if (given.length !== 3 || given.some(a => !/^0x[0-9a-fA-F]{40}$/.test(a) || /^0x0{40}$/.test(a))) {
  die('Give three addresses: OWNER OPERATOR LAUNCHER');
}
const [owner, operator, launcher] = given.map(checksum);
// a typo in a mixed case address shows in its checksum
given.forEach((a, i) => {
  if (a !== a.toLowerCase() && a !== [owner, operator, launcher][i]) die(`${a} has a typo: its checksum is wrong`);
});
if (same(owner, operator)) die('The owner and the bot must be different wallets');

say('Building');
build();
const code = name =>
  JSON.parse(fs.readFileSync(new URL(`../out/${name}.sol/${name}.json`, import.meta.url), 'utf8')).bytecode.object;
const create2 = init =>
  checksum('0x' + keccak('0xff' + ADDR.create2.slice(2) + SALT.slice(2) + keccak(init).slice(2)).slice(26));

// PERPSLY's address follows from the wallet, the salt and the shape
const terms = addrOf(await view(NET.ely, MONTRA.factory, 'terms()'), 0);
const perpsly = checksum(addrOf(await view(NET.ely, terms, 'predictToken(address,bytes32,uint8)', launcher, PERPSLY_SALT, SHAPE), 0));
if (await hasCode(NET.ely, perpsly)) die(`There already is a token at PERPSLY's address ${perpsly}`);

const init = {
  fee: code('FeeVault') + encode('f(address,address)', MONTRA.router, MONTRA.lens).slice(2),
  trade: code('TradeVault') + encode('f(address)', ADDR.inbox).slice(2),
  route: code('RelayRoute')
    + encode('f(address,address,address,address)', ADDR.depository, ADDR.pool, ADDR.solver, ADDR.refunder).slice(2),
};
const at = Object.fromEntries(Object.entries(init).map(([k, v]) => [k, create2(v)]));
init.factory = code('PerpslyFactory') + encode('f(address,address,address,address,address,address)',
  at.fee, at.trade, owner, operator, perpsly, at.route).slice(2);
at.factory = create2(init.factory);
const JOBS = [
  ['ely', 'fee', 'fee vault'], ['ely', 'route', 'Relay route'], ['ely', 'factory', 'factory'],
  ['hyper', 'trade', 'trading vault'], ['hyper', 'factory', 'factory'],
];

say(`
Owner              ${owner}
Bot                ${operator}
PERPSLY launcher   ${launcher}
PERPSLY will be    ${perpsly}
Factory            ${at.factory}  (the same on both networks)
`);

const missing = [];
for (const job of JOBS) if (!await hasCode(NET[job[0]], at[job[1]])) missing.push(job);
const state = new URL(process.env.DEPLOY_STATE ? `file:///${process.env.DEPLOY_STATE}` : '../mainnet/data/state.json', import.meta.url);
const { bot: payer, botKey: key } = JSON.parse(fs.readFileSync(state, 'utf8'));
if (missing.length) {
  const need = { ely: 0n, hyper: 0n };
  for (const [net, k] of missing) {
    const data = SALT + init[k].slice(2);
    // a factory cannot be measured before the vaults it reads are there
    const gas = net === 'ely' && k === 'factory' ? 6_000_000n
      : BigInt(await rpc(NET[net], 'eth_estimateGas', [{ from: payer, to: ADDR.create2, data }]));
    need[net] += gas * 14n / 10n * BigInt(await rpc(NET[net], 'eth_gasPrice', [])) * 22n / 10n;
  }
  say(`Paid by ${payer}`);
  for (const net of ['ely', 'hyper']) {
    const have = await balance(NET[net], payer);
    say(`  ${NAMES[net].padEnd(9)} at most ${fmt(need[net])} HYPE, it holds ${fmt(have)}`);
    if (have < need[net] + (net === 'hyper' ? KEEP : 0n)) die(`Not enough HYPE on ${NAMES[net]}`);
  }
  if (flags.includes('--plan')) process.exit(0);
  if (!REHEARSAL) {
    const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
    const reply = await rl.question(`\nDeploy ${missing.length} contracts? They cannot be changed afterwards. [y/N] `);
    rl.close();
    if (!/^y(es)?$/i.test(reply.trim())) die('Stopped. Nothing was sent.');
  }
}
const nonces = {};
for (const [net, k, what] of flags.includes('--plan') ? [] : missing) {
  const r = await submit(net, { from: payer, to: ADDR.create2, data: SALT + init[k].slice(2), value: '0x0' }, key, nonces);
  if (!r || BigInt(r.status) !== 1n) die(`${NAMES[net]}: the ${what} was not deployed. Run the script again`);
  if (!await until(() => hasCode(NET[net], at[k]), 30)) die(`${NAMES[net]}: there is no code for the ${what}`);
  say(`  ✓ ${NAMES[net]}: ${what} ${at[k]}`);
}
if (missing.length && flags.includes('--plan')) process.exit(0);

// What is on the networks has to be what was meant
let wrong = 0;
const check = (what, ok) => {
  say(`  ${ok ? '✓' : '✗ WRONG:'} ${what}`);
  if (!ok) wrong++;
};
say('\nChecking');
const read = async (net, to, name) => checksum(addrOf(await view(NET[net], to, `${name}()`), 0));
for (const net of ['ely', 'hyper']) {
  for (const [name, value] of [['owner', owner], ['operator', operator], ['feeVaultImpl', at.fee], ['tradeVaultImpl', at.trade], ['route', at.route]]) {
    check(`${NAMES[net]}: ${name} is ${value}`, same(await read(net, at.factory, name), value));
  }
  check(`${NAMES[net]}: not paused`, word(await view(NET[net], at.factory, 'paused()'), 0) === 0n);
}
const burner = await read('ely', at.factory, 'burner');
check(`PERPSLY burner ${burner} buys ${perpsly}`, same(await read('ely', burner, 'token'), perpsly));
check('and answers to the factory', same(await read('ely', burner, 'factory'), at.factory));
for (const [name, value] of [['depository', ADDR.depository], ['pool', ADDR.pool], ['solver', ADDR.solver], ['refunder', ADDR.refunder]]) {
  check(`route: ${name} is ${value}`, same(await read('ely', at.route, name), value));
}
check('trading vault uses the official bridge', same(await read('hyper', at.trade, 'inbox'), ADDR.inbox));
check('the vaults that are copied belong to nobody',
  same(await read('ely', at.fee, 'peer'), at.fee) && same(await read('hyper', at.trade, 'peer'), at.trade));
if (wrong) die(`${wrong} checks failed. Do not use these contracts`);

// Block the factory appeared in, where the bot and the site start reading
let lo = 0;
let hi = Number(await rpc(NET.ely, 'eth_blockNumber', []));
lo = Math.max(0, hi - 400_000);
while (lo < hi) {
  const mid = (lo + hi) >> 1;
  const there = (await rpc(NET.ely, 'eth_getCode', [at.factory, '0x' + mid.toString(16)])).length > 2;
  if (there) hi = mid; else lo = mid + 1;
}
const result = { factory: at.factory, block: lo, burner, feeVault: at.fee, tradeVault: at.trade, route: at.route,
  owner, operator, perpsly: { token: perpsly, launcher, salt: PERPSLY_SALT } };
const out = new URL(process.env.DEPLOY_OUT ? `file:///${process.env.DEPLOY_OUT}` : './mainnet.json', import.meta.url);
fs.writeFileSync(out, JSON.stringify(result, null, 2) + '\n');
say(`\nAll checks passed. Factory ${at.factory}, Elysium block ${lo}`);

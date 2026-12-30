// Rehearsal of deploy.mjs on local forks. Nothing touches mainnet.
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const base = 9600 + 4 * (process.pid % 90);
const [HYPER, ELYSIUM] = [base, base + 1].map(p => `http://127.0.0.1:${p}`);
process.env.HYPER_RPC = HYPER;
process.env.ELY_RPC = ELYSIUM;
const { rpc, sleep, cast } = await import('../mainnet/lib.mjs');
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'perpsly-deploy-')).replaceAll('\\', '/');
const forks = [[base, 'https://rpc.hyperliquid.xyz/evm', 999], [base + 1, 'https://rpc.montramarkets.xyz', 99901]]
  .map(([port, fork, id]) => spawn('anvil', ['--port', port, '--fork-url', fork, '--chain-id', id, '--silent'], { windowsHide: true }));
const OWNER = '0x1234567890AbcdEF1234567890aBcdef12345678';
const BOT = '0x000000000000000000000000000000000000B07a';
const TEAM = '0x00000000000000000000000000000000000007EA';
const args = [OWNER, BOT, TEAM].map(a => a.toLowerCase());
let last = '';
const run = (...more) => {
  const r = spawnSync('node', ['deploy/deploy.mjs', ...args, ...more], { encoding: 'utf8', windowsHide: true, env: {
    ...process.env, REHEARSAL: '1', DEPLOY_STATE: `${dir}/state.json`, DEPLOY_OUT: `${dir}/out.json` } });
  console.log(r.stdout + r.stderr);
  last = r.stdout + r.stderr;
  return r.status;
};
let failed = 0;
const expect = (what, ok) => {
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${what}`);
  if (!ok) failed++;
};
try {
  for (const url of [HYPER, ELYSIUM]) for (let i = 0; i < 40; i++) { try { await rpc(url, 'eth_chainId', []); break; } catch { await sleep(500); } }
  // a fork answers calls only once it has a block of its own
  await Promise.all([HYPER, ELYSIUM].map(url => rpc(url, 'evm_mine', [])));
  const key = '0x' + '5c'.repeat(32);
  const bot = cast('wallet', 'address', '--private-key', key);
  fs.writeFileSync(`${dir}/state.json`, JSON.stringify({ bot, botKey: key }));
  const fund = (net, x) => rpc(net, 'anvil_setBalance', [bot, '0x' + BigInt(Math.round(x * 1e18)).toString(16)]);
  await fund(HYPER, 0.126);
  await fund(ELYSIUM, 0.0001);
  expect('stops when the wallet is short', run() === 1 && last.includes('Not enough HYPE on Elysium'));
  await fund(ELYSIUM, 0.0476);
  expect('shows the plan and sends nothing', run('--plan') === 0 && Number(await rpc(ELYSIUM, 'eth_getTransactionCount', [bot, 'latest'])) === 0);
  expect('deploys with what the test wallet holds today', run() === 0);
  const out = JSON.parse(fs.readFileSync(`${dir}/out.json`));
  const before = Number(await rpc(ELYSIUM, 'eth_getTransactionCount', [bot, 'latest']));
  expect('a second run only checks', run() === 0 && Number(await rpc(ELYSIUM, 'eth_getTransactionCount', [bot, 'latest'])) === before);
  const code = async b => (await rpc(ELYSIUM, 'eth_getCode', [out.factory, '0x' + b.toString(16)])).length > 2;
  expect('the block it reports is the first with the factory', await code(out.block) && !await code(out.block - 1));
  for (const url of [HYPER, ELYSIUM]) console.log('left', Number(BigInt(await rpc(url, 'eth_getBalance', [bot, 'latest']))) / 1e18);
} finally {
  forks.forEach(f => f.kill());
}
process.exit(failed ? 1 : 0);

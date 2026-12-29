// Runs both halves against live nodes with eth_call: nothing is signed, sent or spent.
//   forge build dryrun --offline && node dryrun/run.mjs
import fs from 'node:fs';
const code = n => JSON.parse(fs.readFileSync(new URL(`../out/DryRun.sol/${n}.json`, import.meta.url))).bytecode.object;
const call = async (rpc, from, hype, data) => {
  const params = [{ from, value: '0x' + (BigInt(hype * 1e6) * 10n ** 12n).toString(16), data, gas: '0x1c9c380' }, 'latest'];
  const j = await (await fetch(rpc, { method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'eth_call', params }), signal: AbortSignal.timeout(30000) })).json();
  if (j.error) throw new Error(JSON.stringify(j.error).slice(0, 400));
  return j.result.slice(2).match(/.{64}/g).map(x => BigInt('0x' + x));
};
const n = (x, d) => Number(x) / 10 ** d;
// `from` only lends its balance to the simulation: Montra's pool manager and wrapped HYPE
const res = await Promise.allSettled([
  call('https://rpc.montramarkets.xyz', '0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1', 100, code('DryRunElysium')),
  call('https://rpc.hyperliquid.xyz/evm', '0x5555555555555555555555555555555555555555', 3, code('DryRunHyper')),
]);
const [e, h] = res;
console.log('Elysium', e.status === 'rejected' ? 'FAILED ' + e.reason.message : {
  'fees collected (HYPE)': n(e.value[0], 18), 'sent over ArbSys (HYPE)': n(e.value[1], 18), 'sent as 6 USDC through Relay (HYPE)': n(e.value[7], 18), 'buyback money, none before profit (HYPE)': n(e.value[2], 18),
  'for PERPSLY (HYPE)': n(e.value[5], 18), 'for the creator (HYPE)': n(e.value[6], 18),
  'tokens bought for 100 HYPE': n(e.value[3], 18), 'pool price (tokens per HYPE)': n(e.value[4], 18) });
console.log('HyperEVM', h.status === 'rejected' ? 'FAILED ' + h.reason.message : {
  'HYPE oracle': n(h.value[0], 8), 'NVDA oracle': n(h.value[1], 8), 'SP500 oracle': n(h.value[2], 8),
  'default leverage': Number(h.value[3]), 'exposure of an empty vault': n(h.value[4], 6), 'inbox ticket': Number(h.value[5]), 'HYPE left in vault': n(h.value[6], 18) });
process.exitCode = res.some(r => r.status === 'rejected') ? 1 : 0;

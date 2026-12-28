/** Supabase 免費專案一週內資料庫請求太少會被暫停；Vercel Cron 每天來這裡查幾次資料庫。 */

import { CloudError } from './supabase.mjs';

// 官方說法是「每天幾次請求」通常就夠，Hobby 方案的 Cron 一天只能跑一次，所以一次查 5 回。
const PINGS = 5;

export async function keepalive(config, fetchImpl = fetch) {
  let at = null;
  for (let i = 0; i < PINGS; i += 1) {
    const res = await fetchImpl(`${config.url}/rest/v1/rpc/cadence_keepalive`, {
      headers: { apikey: config.key },
    });
    // 失敗要回非 2xx，Vercel 的 Cron 紀錄才看得出來。
    if (!res.ok) throw new CloudError(502, `Supabase 沒有正常回應（HTTP ${res.status}）`);
    at = await res.json();
  }
  return { ok: true, pings: PINGS, at };
}

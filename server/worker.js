// LCStrengthen 匿名使用统计。
// 每次冷启动最多上报一次：随机安装 ID + 版本 + 日期，不存 IP、不存机型。
// 返回 { day, today, total }：today = 当天去重安装数，total = 累计去重安装数。

const CORS = {
  'access-control-allow-origin': '*',
  'access-control-allow-headers': 'content-type',
  'access-control-allow-methods': 'GET,POST,OPTIONS',
};

function json(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8', ...CORS },
  });
}

// 统一按 UTC+8 切日，避免同一晚的两次启动被算到两天。
function todayCST() {
  return new Date(Date.now() + 8 * 3600 * 1000).toISOString().slice(0, 10);
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (request.method === 'OPTIONS') return new Response(null, { headers: CORS });
    if (url.pathname === '/health') return json({ ok: true });

    if (url.pathname !== '/ping' && url.pathname !== '/today') {
      return json({ error: 'not found' }, 404);
    }

    const day = (url.searchParams.get('d') || todayCST()).slice(0, 10);
    if (!/^\d{4}-\d{2}-\d{2}$/.test(day)) return json({ error: 'bad day' }, 400);

    const install = (url.searchParams.get('id') || '').trim();
    const version = (url.searchParams.get('v') || '').trim().slice(0, 32);
    const hasInstall = /^[A-Za-z0-9-]{8,64}$/.test(install);

    // /today 允许不带 id，只读当天数字（供设置页刷新）
    if (url.pathname === '/ping') {
      if (!hasInstall) return json({ error: 'bad id' }, 400);
      const now = Math.floor(Date.now() / 1000);
      await env.DB.batch([
        env.DB.prepare(
          'INSERT OR IGNORE INTO pings(day, install, version, first_seen) VALUES(?,?,?,?)'
        ).bind(day, install, version, now),
        env.DB.prepare(
          'INSERT INTO installs(install, first_day, last_day, version) VALUES(?,?,?,?) ' +
          'ON CONFLICT(install) DO UPDATE SET last_day=excluded.last_day, version=excluded.version'
        ).bind(install, day, day, version),
      ]);
    } else if (install && hasInstall) {
      // 只带 id 的 /today 也顺手记一次活跃，便于客户端只发一个请求
      const now = Math.floor(Date.now() / 1000);
      await env.DB.batch([
        env.DB.prepare(
          'INSERT OR IGNORE INTO pings(day, install, version, first_seen) VALUES(?,?,?,?)'
        ).bind(day, install, version, now),
        env.DB.prepare(
          'INSERT INTO installs(install, first_day, last_day, version) VALUES(?,?,?,?) ' +
          'ON CONFLICT(install) DO UPDATE SET last_day=excluded.last_day, version=excluded.version'
        ).bind(install, day, day, version),
      ]);
    }

    const today = await env.DB.prepare('SELECT COUNT(*) AS n FROM pings WHERE day=?').bind(day).first();
    const total = await env.DB.prepare('SELECT COUNT(*) AS n FROM installs').first();
    return json({ day, today: (today && today.n) || 0, total: (total && total.n) || 0 });
  },
};

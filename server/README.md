# 使用统计后端（Cloudflare Worker + D1）

一个 GET 就完成“记一次活跃 + 读当天人数”，没有第三方依赖、不存 IP。

## 已创建的资源

| 资源 | 值 |
| --- | --- |
| D1 数据库 | `lcstrengthen-stats` |
| database_id | `5488d84b-9d40-48c5-8f90-a1eb53c8f8a7` |
| 表 | `pings(day, install, version, first_seen)`、`installs(install, first_day, last_day, version)` |

## 接口

```
GET /ping?id=<安装UUID>&v=<版本>&d=<YYYY-MM-DD>
→ {"day":"2026-12-01","today":12,"total":34}

GET /today?v=<版本>
→ 同上（不带 id 时只读数字，不记活跃）
```

- `today` = 当天去重安装数（DAU）
- `total` = 累计去重安装数
- 日期缺省按 UTC+8 切日；客户端会显式带上本地日期

## 部署（二选一）

### A. wrangler（推荐）

```bash
cd server
npx wrangler login          # 或 export CLOUDFLARE_API_TOKEN=...
npx wrangler deploy
```

首次部署后把输出的 `https://lcstrengthen-stats.<子域>.workers.dev` 填进
`Sources/LCGridKit.m` 的 `LGStatsEndpoint`。

### B. 控制台

Workers & Pages → Create → Worker → 粘贴 `worker.js` → Deploy →
Settings → Bindings → 添加 D1 database，变量名 `DB`，选 `lcstrengthen-stats`。

## 查数

```sql
-- 最近 14 天 DAU
SELECT day, COUNT(*) AS dau FROM pings GROUP BY day ORDER BY day DESC LIMIT 14;
-- 版本分布
SELECT version, COUNT(*) FROM installs GROUP BY version;
```

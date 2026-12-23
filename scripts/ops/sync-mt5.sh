#!/bin/bash
# sync-mt5.sh — MT5 五表从 B 增量同步（数据源=B，10 分钟 cron；账户表 UPSERT）
# 背景：C↔B 隧道 RTT~220ms、带宽~80KB/s，全量同步需 7-27 分钟且会 TRUNCATE 大表；
#       改为按 id 增量，仅在首次/重建时全量。
# 凭据：来自 SYNC_MT5_ENV_FILE（默认 /opt/sync-mt5.env，chmod 600）或环境变量
#       B_PGPASSWORD / L_PGPASSWORD / B_HOST，严禁写入本脚本或提交到仓库。
set -e

ENV_FILE="${SYNC_MT5_ENV_FILE:-/opt/sync-mt5.env}"
if [ -f "$ENV_FILE" ]; then
  # shellcheck disable=SC1090
  source "$ENV_FILE"
fi

: "${B_HOST:=10.10.0.2}"
: "${PGBIN:=/www/server/pgsql/bin}"
export PATH="$PATH:$PGBIN"

if [ -z "${B_PGPASSWORD:-}" ] || [ -z "${L_PGPASSWORD:-}" ]; then
  echo "ERROR: B_PGPASSWORD / L_PGPASSWORD 未配置（检查 $ENV_FILE 或环境变量）" >&2
  exit 2
fi

LOCK=/var/run/sync-mt5.lock
exec 9>"$LOCK"
flock -n 9 || { echo "$(date '+%F %T') another sync-mt5 running, skip"; exit 0; }

L_PSQL() { PGPASSWORD="$L_PGPASSWORD" psql -U root -h localhost -d quant_zc "$@"; }
B_PSQL() { PGPASSWORD="$B_PGPASSWORD" psql -U root -h "$B_HOST" -d quant_zc "$@"; }

# B 端服务端 COPY TO PROGRAM 生成 gzip，经单条 psql base64 取回，避免明文 CSV 跨 80KB/s 隧道
fetch_csv() {
  local t="$1" where="$2" gz="/tmp/sync_${1}.csv.gz" csv="/tmp/sync_${1}.csv"
  B_PSQL -c "COPY (SELECT * FROM $t $where) TO PROGRAM 'gzip -1 -c > $gz'" >/dev/null
  B_PSQL -Atc "SELECT encode(pg_read_binary_file('$gz'), 'base64')" | base64 -d > "$gz"
  gunzip -c "$gz" > "$csv"
  rm -f "$gz"
}

# 1) 账户表仅 2 行且含可变配置：临时表 + UPSERT
#    禁止 TRUNCATE fin_mt5_accounts CASCADE —— 外键会级联清空其余四张 MT5 表
fetch_csv fin_mt5_accounts ""
L_PSQL <<SQL
CREATE TEMP TABLE _sync_mt5_accounts (LIKE fin_mt5_accounts);
\copy _sync_mt5_accounts FROM '/tmp/sync_fin_mt5_accounts.csv'
INSERT INTO fin_mt5_accounts
SELECT * FROM _sync_mt5_accounts
ON CONFLICT (id) DO UPDATE SET
  login=EXCLUDED.login, server=EXCLUDED.server, password=EXCLUDED.password,
  strategy=EXCLUDED.strategy, status=EXCLUDED.status, sort_order=EXCLUDED.sort_order,
  created_at=EXCLUDED.created_at, updated_at=EXCLUDED.updated_at,
  dashboard_visible=EXCLUDED.dashboard_visible;
SQL
rm -f /tmp/sync_fin_mt5_accounts.csv

# 2) 追加型表按 id 增量，绝不 TRUNCATE 大表
for t in fin_mt5_snapshots fin_mt5_deals fin_mt5_quotes fin_mt5_equity_samples; do
  MAX_ID=$(L_PSQL -Atc "SELECT COALESCE(max(id),0) FROM $t")
  CNT=$(B_PSQL -Atc "SELECT count(*) FROM $t WHERE id > $MAX_ID")
  if [ "$CNT" -eq 0 ]; then
    echo "$(date '+%F %T') $t up to date (max_id=$MAX_ID)"
    continue
  fi
  fetch_csv "$t" "WHERE id > $MAX_ID ORDER BY id"
  L_PSQL -c "\copy $t FROM '/tmp/sync_${t}.csv'" >/dev/null
  rm -f "/tmp/sync_${t}.csv"
  echo "$(date '+%F %T') $t +$CNT rows (max_id=$MAX_ID -> $(L_PSQL -Atc "SELECT max(id) FROM $t"))"
done

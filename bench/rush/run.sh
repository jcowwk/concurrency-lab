#!/bin/bash
# 쿠폰 발급 몰림 벤치마크: 원자 UPDATE(upd) vs Redis Lua(lua) vs 원자 UPDATE + 소진 플래그(flag)
#
# 사용법 (저장소 어디서든):
#   bash bench/rush/run.sh                         # 전체 (약 17분)
#   REPS=1 VUS_LIST=100 DUR=5s bash bench/rush/run.sh   # 짧게 확인
#   BRANCHES="lua flag" bash bench/rush/run.sh     # 일부만
#
# 준비물: Docker Desktop 실행 중, k6, Java 21, 포트 5432/6380/8080 비어 있음
# 저장소 작업 트리는 건드리지 않음: 각 방식은 git archive로 work/ 아래에 풀어서 빌드
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
WORK=$HERE/work
OUT=${OUT:-$WORK/results-$(date +%Y%m%d-%H%M).tsv}
REPS=${REPS:-3}
VUS_LIST=${VUS_LIST:-"100 500 1000"}
DUR=${DUR:-30s}
BRANCHES=${BRANCHES:-"upd lua flag"}
PSQL="docker exec bench-pg psql -U lab -d concurrency_lab -tA -c"
mkdir -p "$WORK"

# ── 1. 방식별 빌드 ─────────────────────────────────────────────
build() {  # $1=이름 $2=브랜치
  rm -rf "$WORK/$1" && mkdir -p "$WORK/$1"
  git -C "$REPO" archive "$2" | tar -x -C "$WORK/$1"
  if [ "$1" = flag ]; then
    cp "$HERE/flag-variant/CouponIssueService.java" \
       "$WORK/flag/src/main/java/com/example/concurrencylab/coupon/service/CouponIssueService.java"
  fi
  (cd "$WORK/$1" && ./gradlew -q bootJar -x test) || { echo "build failed: $1"; exit 1; }
}
for b in $BRANCHES; do
  case $b in
    upd|flag) build "$b" solution/atomic-update ;;
    lua)      build "$b" main ;;
  esac
done

# ── 2. DB / Redis (pg_stat_statements로 요청당 DB 쿼리 수 측정) ──
docker rm -f bench-pg bench-redis >/dev/null 2>&1
docker run -d --name bench-pg -e POSTGRES_DB=concurrency_lab -e POSTGRES_USER=lab -e POSTGRES_PASSWORD=lab \
  -p 5432:5432 postgres:16-alpine -c shared_preload_libraries=pg_stat_statements >/dev/null
docker run -d --name bench-redis -p 6380:6379 redis:7-alpine redis-server --appendonly yes >/dev/null
for i in $(seq 1 30); do docker exec bench-pg pg_isready -U lab -d concurrency_lab >/dev/null 2>&1 && break; sleep 1; done
sleep 2
$PSQL "create extension if not exists pg_stat_statements;" >/dev/null

# ── 3. 측정 ───────────────────────────────────────────────────
echo -e "branch\tvus\trep\treq_s\tp50_ms\tp95_ms\tp99_ms\tmax_ms\tok200\trej409\terr5xx\tdb_calls\tdb_calls_per_req\tissued_count\tissue_rows" > "$OUT"

wait_app() {
  for i in $(seq 1 90); do
    curl -s -o /dev/null -X POST -H 'Content-Type: application/json' \
      -d '{"name":"ping","totalQuantity":1}' http://localhost:8080/api/coupons && return 0
    sleep 1
  done
  return 1
}

run_id=100
for vus in $VUS_LIST; do
  for b in $BRANCHES; do
    echo "=== $b vus=$vus $(date +%T)"
    java -Xmx1g -jar "$WORK/$b/build/libs/concurrency-lab-0.0.1-SNAPSHOT.jar" \
      --spring.jpa.show-sql=false --logging.level.root=warn \
      --logging.level.org.hibernate.SQL=warn --logging.level.org.hibernate.orm.jdbc.bind=warn \
      > "$WORK/app-$b-$vus.log" 2>&1 &
    APP=$!
    wait_app || { echo "app did not start"; kill $APP; exit 1; }
    run_id=$((run_id+1))
    k6 run --quiet -e VUS=50 -e DURATION=10s -e RUN=$run_id "$HERE/k6-bench.js" > /dev/null 2>&1   # 워밍업
    for rep in $(seq 1 "$REPS"); do
      run_id=$((run_id+1))
      $PSQL "select pg_stat_statements_reset();" > /dev/null
      J=$WORK/k6-$b-$vus-$rep.json
      cid=$(k6 run --quiet --summary-export="$J" -e VUS=$vus -e DURATION=$DUR -e RUN=$run_id "$HERE/k6-bench.js" 2>&1 \
            | grep -o 'COUPON_ID=[0-9]*' | cut -d= -f2)
      calls=$($PSQL "select coalesce(sum(calls),0) from pg_stat_statements where query not ilike '%pg_stat%' and dbid=(select oid from pg_database where datname='concurrency_lab');")
      issued=$($PSQL "select issued_count from coupon where id=$cid;")
      rows=$($PSQL "select count(*) from coupon_issue where coupon_id=$cid;")
      python3 -I - "$J" "$b" "$vus" "$rep" "$calls" "$issued" "$rows" >> "$OUT" <<'PY'
import json, sys
j, b, vus, rep, calls, issued, rows = sys.argv[1:]
m = json.load(open(j))["metrics"]
d = m["http_req_duration"]
reqs = m["http_reqs"]["count"]
def c(k): return int(m.get(k, {}).get("count", 0))
print("\t".join(map(str, [b, vus, rep, round(m["http_reqs"]["rate"], 1),
    round(d["p(50)"], 1), round(d["p(95)"], 1), round(d["p(99)"], 1), round(d["max"], 1),
    c("status_200"), c("status_409"), c("status_5xx"),
    calls, round(int(calls) / reqs, 2) if reqs else 0, issued, rows])))
PY
      tail -1 "$OUT"
    done
    kill $APP; wait $APP 2>/dev/null; sleep 3
  done
done

# ── 4. 정리 ───────────────────────────────────────────────────
docker rm -f bench-pg bench-redis >/dev/null 2>&1
echo "DONE → $OUT"

#!/bin/bash
# 락 방식 4가지 비교: 재고 100개에 300명 동시 발급(CouponConcurrencyTest)의 처리 시간
#
#   docker compose up -d
#   bash bench/locks/run.sh            # 방식마다 3회
#   REPS=1 bash bench/locks/run.sh     # 짧게 확인
#
# 각 방식은 커밋된 브랜치를 work/ 에 풀어서 테스트한다(작업 트리는 건드리지 않음).
# SQL 로그는 모두 끈다. 매번 새 JVM 이라 워밍업이 안 된 시간이며, 준비(쿠폰 생성)와 결과 확인도 포함된다.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
WORK=$HERE/work
REPS=${REPS:-3}
DB_PORT=${DB_PORT:-5432}
REDIS_PORT=${REDIS_PORT:-6380}
METHODS="optimistic pessimistic atomic lua"
mkdir -p "$WORK"
OUT=$WORK/results-$(date +%Y%m%d-%H%M%S).tsv

for p in "$DB_PORT" "$REDIS_PORT"; do
  nc -z localhost "$p" 2>/dev/null || { echo "포트 $p 에 연결할 수 없습니다. docker compose up -d 를 먼저 실행하세요."; exit 1; }
done
if [ "$DB_PORT" = 5432 ] && nc -z localhost 8080 2>/dev/null; then
  echo "8080 에 앱이 켜져 있습니다. 같은 DB 를 쓰므로 Ctrl+C 로 끄고 다시 실행하세요."; exit 1
fi

export SPRING_APPLICATION_JSON='{"spring":{"datasource":{"url":"jdbc:postgresql://localhost:'$DB_PORT'/concurrency_lab"},"data":{"redis":{"port":'$REDIS_PORT'}},"jpa":{"show-sql":false}},"logging":{"level":{"org.hibernate.SQL":"warn","org.hibernate.orm.jdbc.bind":"warn"}}}'

branch() {
  case $1 in
    optimistic)  echo solution/optimistic-lock ;;
    pessimistic) echo solution/pessimistic-lock ;;
    atomic)      echo solution/atomic-update ;;
    lua)         echo main ;;
  esac
}

echo "빌드 중..."
for m in $METHODS; do
  rm -rf "${WORK:?}/$m" && mkdir -p "$WORK/$m"
  git -C "$REPO" archive "$(branch "$m")" | tar -x -C "$WORK/$m"
  (cd "$WORK/$m" && ./gradlew -q --console=plain testClasses) || { echo "빌드 실패: $m"; exit 1; }
done

printf 'method\trep\tseconds\tresult\n' | tee "$OUT"
for rep in $(seq 1 "$REPS"); do
  for m in $METHODS; do
    (cd "$WORK/$m" && ./gradlew -q --console=plain cleanTest test --tests '*CouponConcurrencyTest') > "$WORK/$m-$rep.log" 2>&1
    python3 -I - "$WORK/$m/build/test-results/test" "$m" "$rep" <<'PY' | tee -a "$OUT"
import glob, sys, xml.etree.ElementTree as ET
d, m, rep = sys.argv[1:]
for f in glob.glob(d + '/*CouponConcurrencyTest.xml'):
    for c in ET.parse(f).getroot().iter('testcase'):
        if '300' in c.get('name') or '초과' in c.get('name'):
            bad = c.find('failure') is not None or c.find('error') is not None
            print(m, rep, c.get('time'), 'FAIL' if bad else '100/100', sep='\t')
            sys.exit()
print(m, rep, '-', 'NO_RESULT', sep='\t')
PY
  done
done
echo "DONE → $OUT"

// 쿠폰 발급 몰림 벤치마크 (concurrency-lab main의 k6-coupon-issue.js 기반, 상태 코드 집계 추가)
import http from 'k6/http';
import { Counter } from 'k6/metrics';

const BASE = __ENV.BASE || 'http://localhost:8080';
const STOCK = Number(__ENV.STOCK || 100);
const RUN = __ENV.RUN || '0';

const ok200 = new Counter('status_200');
const rej409 = new Counter('status_409');
const err5xx = new Counter('status_5xx');
const other = new Counter('status_other');

export const options = {
  vus: Number(__ENV.VUS || 100),
  duration: __ENV.DURATION || '30s',
  summaryTrendStats: ['avg', 'p(50)', 'p(95)', 'p(99)', 'max'],
};

export function setup() {
  const res = http.post(`${BASE}/api/coupons`, JSON.stringify({ name: `bench-${RUN}`, totalQuantity: STOCK }), {
    headers: { 'Content-Type': 'application/json' },
  });
  return { couponId: Number(res.body) };
}

export default function (data) {
  // 실행(RUN)마다 userId 범위를 달리해 이전 실행과 겹치지 않게 함
  const userId = Number(RUN) * 1e9 + __VU * 1e6 + __ITER;
  const res = http.post(
    `${BASE}/api/coupons/issue`,
    JSON.stringify({ couponId: data.couponId, userId }),
    { headers: { 'Content-Type': 'application/json' }, timeout: '60s' },
  );
  if (res.status === 200) ok200.add(1);
  else if (res.status === 409) rej409.add(1);
  else if (res.status >= 500 || res.status === 0) err5xx.add(1);
  else other.add(1);
}

export function teardown(data) {
  console.log(`COUPON_ID=${data.couponId}`);
}

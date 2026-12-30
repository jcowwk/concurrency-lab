package com.example.concurrencylab.coupon.service;

import com.example.concurrencylab.coupon.domain.Coupon;
import com.example.concurrencylab.coupon.domain.CouponIssue;
import com.example.concurrencylab.coupon.repository.CouponIssueRepository;
import com.example.concurrencylab.coupon.repository.CouponRepository;
import org.springframework.dao.DataIntegrityViolationException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.transaction.support.TransactionTemplate;

import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

// 벤치마크용 변형: 원자 UPDATE + 앱 메모리 소진 플래그
// 한 번 UPDATE 0건(소진)을 본 쿠폰은 이후 요청을 트랜잭션/DB 진입 전에 거절한다.
// 단일 인스턴스 가정. 여러 인스턴스면 인스턴스마다 한 번씩 소진을 확인하게 되고(정합성은 DB가 보장),
// 취소 등으로 재고가 복구되는 경우엔 플래그 해제가 필요하다.
@Service
public class CouponIssueService {

    private final CouponRepository couponRepository;
    private final CouponIssueRepository couponIssueRepository;
    private final TransactionTemplate tx;
    private final Set<Long> soldOut = ConcurrentHashMap.newKeySet();

    public CouponIssueService(CouponRepository couponRepository,
                              CouponIssueRepository couponIssueRepository,
                              PlatformTransactionManager txManager) {
        this.couponRepository = couponRepository;
        this.couponIssueRepository = couponIssueRepository;
        this.tx = new TransactionTemplate(txManager);
    }

    @Transactional
    public Long createCoupon(String name, int totalQuantity) {
        return couponRepository.save(new Coupon(name, totalQuantity)).getId();
    }

    public void issue(Long couponId, Long userId) {
        if (soldOut.contains(couponId)) {
            throw new IllegalStateException("쿠폰이 모두 소진되었습니다. couponId=" + couponId);
        }
        tx.executeWithoutResult(status -> issueInTx(couponId, userId));
    }

    private void issueInTx(Long couponId, Long userId) {
        if (!couponRepository.existsById(couponId)) {
            throw new IllegalArgumentException("존재하지 않는 쿠폰: " + couponId);
        }
        if (couponIssueRepository.existsByCouponIdAndUserId(couponId, userId)) {
            throw new IllegalStateException("이미 발급받은 쿠폰입니다. userId=" + userId);
        }
        int updated = couponRepository.increaseIssuedCountIfAvailable(couponId);
        if (updated == 0) {
            soldOut.add(couponId);
            throw new IllegalStateException("쿠폰이 모두 소진되었습니다. couponId=" + couponId);
        }
        try {
            couponIssueRepository.saveAndFlush(new CouponIssue(couponId, userId));
        } catch (DataIntegrityViolationException e) {
            throw new IllegalStateException("이미 발급받은 쿠폰입니다. userId=" + userId);
        }
    }
}

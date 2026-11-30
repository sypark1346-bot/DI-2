-- =====================================================================
-- analysis.sql : 비즈니스 질문 5개와 답
-- schema.sql → marts.sql 실행 후 실행한다.
-- 모든 분석은 마트 테이블만 사용한다. (원천 테이블을 다시 JOIN하지 않는다)
-- =====================================================================

-- ---------------------------------------------------------------------
-- Q1. 월별 매출은 어떻게 변하고 있는가? (전월 대비 증감률)
--   사용 기법 : CTE, date_trunc, 윈도우 함수 LAG
-- ---------------------------------------------------------------------
WITH monthly AS (
  SELECT
    date_trunc('month', order_date) AS month,
    SUM(order_count) AS orders,
    SUM(revenue) AS revenue
  FROM project_name.dataset_name.daily_sales
  GROUP BY month
)
SELECT
  month,
  orders,
  revenue,
  LAG(revenue) OVER (ORDER BY month) AS prev_revenue,
  ROUND(
    (revenue - LAG(revenue) OVER (ORDER BY month))
    / LAG(revenue) OVER (ORDER BY month) * 100
  , 1) AS growth_pct,
  SUM(revenue) OVER (ORDER BY month) AS cumulative_revenue
FROM monthly
ORDER BY month;

-- 인사이트
-- · 월 매출은 51만 ~ 85만 원 사이에서 움직이며, 2024년 1월(85만 원)이 최고다.
-- · 12월은 전월 대비 -32.4%로 꺾였다가 1월에 +61.6%로 회복했다.
-- · 2월(-78.0%)은 데이터가 2월 11일까지만 있어 실제 감소로 보기 어렵다.
-- 제안 액션
-- · 12월 하락 원인을 확인하고 다음 연말에는 12월 초 프로모션을 기획한다.

-- ---------------------------------------------------------------------
-- Q2. 매출 상위 3개 상품은 무엇이고, 취소·반품은 얼마나 있었는가?
--   사용 기법 : ORDER BY + LIMIT
-- ---------------------------------------------------------------------
SELECT
  product_name,
  category,
  revenue,
  returned_orders
FROM project_name.dataset_name.product_mart
ORDER BY revenue DESC
LIMIT 3;

-- 인사이트
-- · 1위 캔버스 스니커즈(56.3만 원), 2위 여름 샌들(55.1만 원), 3위 양말 세트(50.1만 원)다.
-- · 상위 3개 중 반품이 있는 상품은 1위 캔버스 스니커즈(1건)뿐이다.
-- 제안 액션
-- · 캔버스 스니커즈의 반품 사유를 확인하고 상세 페이지의 사이즈 안내를 보강한다.

-- ---------------------------------------------------------------------
-- Q3. 어떤 카테고리가 매출을 이끄는가? (팔린 상품 1종당 평균 매출 포함)
--   사용 기법 : GROUP BY, 0/1 플래그 SUM으로 개수 세기
-- ---------------------------------------------------------------------
SELECT
  category,
  SUM(total_qty) AS total_qty,
  SUM(revenue) AS revenue,
  SUM(revenue) / SUM(ever_sold) AS avg_revenue_per_sold_product
FROM project_name.dataset_name.product_mart
GROUP BY category
ORDER BY revenue DESC;

-- 인사이트
-- · 매출 1위는 Sandals(100.8만 원), 판매수량 1위는 Sneakers(9개)로 서로 다르다.
-- · Accessory는 운동화 끈이 한 번도 팔리지 않아, 팔린 상품만 분모로 두면 1종당 50.1만 원이다.
-- 제안 액션
-- · 객단가가 높은 Sandals는 메인 노출을 늘리고, Sneakers는 묶음 구성으로 객단가를 높인다.

-- ---------------------------------------------------------------------
-- Q4. 고객 세그먼트별 매출 기여도는 어떤가?
--   사용 기법 : CTE, GROUP BY, 윈도우 함수 SUM() OVER ()
-- ---------------------------------------------------------------------
WITH seg AS (
  SELECT
    segment,
    COUNT(*) AS customer_count,
    SUM(total_spent) AS total_revenue,
    ROUND(AVG(total_spent), 0) AS avg_spent
  FROM project_name.dataset_name.customer_mart
  GROUP BY segment
)
SELECT
  segment,
  customer_count,
  total_revenue,
  avg_spent,
  ROUND(total_revenue / SUM(total_revenue) OVER () * 100, 1) AS revenue_share_pct
FROM seg
ORDER BY total_revenue DESC;

-- 인사이트
-- · 핵심 고객 6명(전체의 40%)이 매출의 76.2%를 차지한다.
-- · 이탈 위험 고객(이서연)은 평균 구매액이 24.7만 원으로 높아 재방문 유도 가치가 크다.
-- 제안 액션
-- · 핵심 고객 대상 전용 혜택(우선 배송, 전용 쿠폰)을 운영해 이탈을 막는다.

-- ---------------------------------------------------------------------
-- Q5. 마지막 구매 후 경과일(recency)에 따라 구매액이 달라지는가?
--   사용 기법 : CASE WHEN 구간화, IS NULL 처리
-- ---------------------------------------------------------------------
SELECT
  CASE
    WHEN recency_days IS NULL THEN '주문 없음'
    WHEN recency_days <= 30 THEN '0~30일'
    WHEN recency_days <= 90 THEN '31~90일'
    ELSE '91일 이상'
  END AS recency_group,
  COUNT(*) AS customer_count,
  ROUND(AVG(total_spent), 0) AS avg_spent
FROM project_name.dataset_name.customer_mart
GROUP BY recency_group
ORDER BY recency_group;

-- 인사이트
-- · 최근 90일 안에 구매한 고객의 평균 구매액은 30만 원대지만, 91일 이상은 13.3만 원으로 떨어진다.
-- · 주문 없음 고객(임하은)은 장바구니까지 담았다가 취소했으므로 장바구니 이탈 캠페인 대상이다.
-- 제안 액션
-- · 마지막 구매 후 90일이 되는 고객에게 재구매 쿠폰을 자동 발송한다.

-- ---------------------------------------------------------------------
-- (부록) 등급이 있는 고객만 보는 뷰
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW project_name.dataset_name.v_graded_customers AS
SELECT *
FROM project_name.dataset_name.customers
WHERE grade IS NOT NULL;

SELECT * FROM project_name.dataset_name.v_graded_customers;

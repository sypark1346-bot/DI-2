-- =====================================================================
-- marts.sql : 분석용 마트 테이블 생성
-- 먼저 schema.sql을 실행한 뒤 실행한다.
-- 공통 규칙 : 취소(Cancelled)·반품(Returned) 주문은 매출에서 제외한다.
-- =====================================================================

-- ---------------------------------------------------------------------
-- [C8] customer_mart : 고객 1명 = 1행
--   주문 지표(주문수·총매출·최근 주문일) + 웹 지표(웹 구매 여부·첫 방문 월)
--   recency_days 기준일 : 2024-03-01
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE project_name.dataset_name.customer_mart AS
WITH order_stats AS (
  SELECT
    customer_id,
    COUNT(*) AS order_count,
    SUM(amount) AS total_spent,
    MAX(order_date) AS last_order_date
  FROM project_name.dataset_name.orders
  WHERE
    status NOT IN ('Cancelled', 'Returned')
    AND amount IS NOT NULL
  GROUP BY
    customer_id
), web_stats AS (
  SELECT
    customer_id,
    MAX(CASE WHEN event_type = 'purchase' THEN 1 ELSE 0 END) AS web_purchased,
    date_trunc('month', DATE(MIN(event_at))) /* BigQuery: DATE_TRUNC(DATE(MIN(event_at)), MONTH) */ AS cohort_month
  FROM project_name.dataset_name.events
  GROUP BY
    customer_id
)
SELECT
  c.customer_id,
  c.name,
  c.country,
  c.grade,
  COALESCE(os.order_count, 0) AS order_count,
  COALESCE(os.total_spent, 0) AS total_spent,
  os.last_order_date,
  date_diff('day', os.last_order_date, DATE '2024-03-01') /* BigQuery: DATE_DIFF(DATE '2024-03-01', os.last_order_date, DAY) */ AS recency_days,
  CASE WHEN COALESCE(os.order_count, 0) > 0 THEN 1 ELSE 0 END AS ever_purchased,
  COALESCE(ws.web_purchased, 0) AS web_purchased,
  ws.cohort_month
FROM project_name.dataset_name.customers AS c
LEFT JOIN order_stats AS os
  ON c.customer_id = os.customer_id
LEFT JOIN web_stats AS ws
  ON c.customer_id = ws.customer_id;

-- ---------------------------------------------------------------------
-- [C9] customer_mart에 세그먼트 컬럼 추가
--   CASE WHEN은 위에서부터 검사하므로 순서가 곧 우선순위다.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE project_name.dataset_name.customer_mart AS
SELECT
  *,
  CASE
    WHEN total_spent >= 300000 AND recency_days <= 90 THEN '핵심 고객'
    WHEN order_count = 0 THEN '미구매'
    WHEN recency_days > 120 THEN '이탈 위험'
    ELSE '일반 고객'
  END AS segment
FROM project_name.dataset_name.customer_mart;

-- ---------------------------------------------------------------------
-- [C12] daily_sales : 날짜 1일 = 1행 (주문수·매출)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE project_name.dataset_name.daily_sales AS
SELECT
  order_date,
  COUNT(*) AS order_count,
  SUM(amount) AS revenue
FROM project_name.dataset_name.orders
WHERE
  status NOT IN ('Cancelled', 'Returned')
  AND amount IS NOT NULL
GROUP BY
  order_date
ORDER BY
  order_date NULLS LAST;

-- ---------------------------------------------------------------------
-- [C21] product_mart : 상품 1개 = 1행
--   판매수량·매출·주문수 + 취소반품 주문수 + 판매 여부(0/1)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE project_name.dataset_name.product_mart AS
WITH sales AS (
  SELECT
    oi.product_id,
    SUM(oi.quantity) AS total_qty,
    SUM(oi.quantity * oi.unit_price) AS revenue,
    COUNT(DISTINCT oi.order_id) AS order_count
  FROM project_name.dataset_name.order_items AS oi
  JOIN project_name.dataset_name.orders AS o
    ON oi.order_id = o.order_id
  WHERE
    o.status NOT IN ('Cancelled', 'Returned')
  GROUP BY
    oi.product_id
),
returned AS (
  SELECT
    oi.product_id,
    COUNT(DISTINCT oi.order_id) AS returned_orders
  FROM project_name.dataset_name.order_items AS oi
  JOIN project_name.dataset_name.orders AS o
    ON oi.order_id = o.order_id
  WHERE
    o.status IN ('Cancelled', 'Returned')
  GROUP BY
    oi.product_id
)
SELECT
  p.product_id,
  p.product_name,
  p.category,
  p.price,
  COALESCE(s.total_qty, 0) AS total_qty,
  COALESCE(s.revenue, 0) AS revenue,
  COALESCE(s.order_count, 0) AS order_count,
  COALESCE(r.returned_orders, 0) AS returned_orders,
  CASE WHEN COALESCE(s.order_count, 0) = 0 THEN 0 ELSE 1 END AS ever_sold
FROM project_name.dataset_name.products AS p
LEFT JOIN sales AS s
  ON p.product_id = s.product_id
LEFT JOIN returned AS r
  ON p.product_id = r.product_id;

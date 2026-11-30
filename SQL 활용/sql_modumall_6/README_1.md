# 모두몰 데이터 분석 (SQL 포트폴리오)

## 1. 프로젝트 소개

신발 쇼핑몰 '모두몰'의 고객·주문·상품·웹 행동 데이터를 SQL로 분석한 프로젝트다.
원천 테이블 5개를 바탕으로 분석용 마트 테이블 3개를 만들고, 마트만으로 비즈니스 질문 5개에 답했다.

- 분석 기간 : 2023-09-02 ~ 2024-02-11
- 실행 환경 : DuckDB (BigQuery 문법은 주석으로 함께 표기)
- 매출 기준 : 취소(Cancelled)·반품(Returned) 주문은 제외한다.
- 최근성(recency) 기준일 : 2024-03-01

## 2. 폴더 구성

| 파일 | 내용 |
|---|---|
| `schema.sql` | 원천 테이블 5개 생성 및 샘플 데이터 입력 |
| `marts.sql` | `customer_mart`, `daily_sales`, `product_mart` 생성 |
| `analysis.sql` | 비즈니스 질문 5개의 쿼리와 결과 해석 |
| `er_diagram.mermaid` | 테이블 관계도 |

실행 순서는 `schema.sql` → `marts.sql` → `analysis.sql`이다.

## 3. 데이터 구조

```mermaid
erDiagram
    customers ||--o{ orders : "1:N 주문한다"
    orders ||--o{ order_items : "1:N 포함한다"
    products ||--o{ order_items : "1:N 판매된다"
    customers ||--o{ events : "1:N 행동한다"

    customers {
        STRING customer_id PK
        STRING name
        STRING country
        DATE signup_date
        STRING grade
    }
    orders {
        STRING order_id PK
        STRING customer_id FK
        DATE order_date
        STRING status
        DECIMAL amount
    }
    order_items {
        STRING order_id FK
        STRING product_id FK
        INT64 quantity
        DECIMAL unit_price
    }
    products {
        STRING product_id PK
        STRING product_name
        STRING category
        DECIMAL price
    }
    events {
        INT64 event_id PK
        STRING customer_id FK
        STRING event_type
        STRING page
        TIMESTAMP event_at
    }
```

```
customers (customer_id PK)
    │ 1:N
orders (order_id PK, customer_id FK)
    │ 1:N
order_items (order_id FK, product_id FK) ── N:1 ── products (product_id PK)

events (customer_id) ── 고객 행동 로그
[파생] customer_mart, daily_sales, product_mart
```

| 마트 | 단위 | 주요 컬럼 |
|---|---|---|
| `customer_mart` | 고객 1명 = 1행 | order_count, total_spent, recency_days, segment |
| `daily_sales` | 날짜 1일 = 1행 | order_count, revenue |
| `product_mart` | 상품 1개 = 1행 | total_qty, revenue, returned_orders, ever_sold |

## 4. 분석 질문

| # | 질문 | 사용 기법 | 인사이트 | 제안 액션 |
|---|---|---|---|---|
| Q1 | 월별 매출은 어떻게 변하고 있는가? | CTE, 윈도우(LAG, 누적 SUM) | 12월에 전월 대비 -32.4%로 꺾였다가 1월에 +61.6%로 회복했다. | 12월 하락 원인을 확인하고 다음 연말에는 12월 초 프로모션을 기획한다. |
| Q2 | 매출 상위 3개 상품과 취소·반품 현황은? | 정렬, LIMIT | 매출 1위 캔버스 스니커즈만 반품이 1건 있다. | 캔버스 스니커즈의 반품 사유를 확인하고 상세 페이지의 사이즈 안내를 보강한다. |
| Q3 | 어떤 카테고리가 매출을 이끄는가? | 집계(GROUP BY), 0/1 플래그 SUM | 판매수량 1위는 Sneakers, 매출 1위는 Sandals로 서로 다르다. | 객단가가 높은 Sandals는 메인 노출을 늘리고, Sneakers는 묶음 구성으로 객단가를 높인다. |
| Q4 | 고객 세그먼트별 매출 기여도는? | CTE, 집계, 윈도우(SUM OVER) | 핵심 고객 6명(40%)이 매출의 76.2%를 차지한다. | 핵심 고객 대상 전용 혜택(우선 배송, 전용 쿠폰)을 운영해 이탈을 막는다. |
| Q5 | 마지막 구매 후 경과일에 따라 구매액이 달라지는가? | CASE WHEN 구간화, NULL 처리 | 91일 이상 지난 고객의 평균 구매액은 13.3만 원으로 90일 이내 고객의 절반 이하다. | 마지막 구매 후 90일이 되는 고객에게 재구매 쿠폰을 자동 발송한다. |

## 5. 핵심 발견

**① 매출은 소수의 핵심 고객에 집중되어 있다.**
핵심 고객 6명(전체의 40%)이 총매출 362.7만 원 중 76.2%를 차지한다. 핵심 고객 유지가 가장 중요한 과제다.

| 세그먼트 | 고객 수 | 총매출 | 매출 비중 |
|---|---|---|---|
| 핵심 고객 | 6 | 2,763,000 | 76.2% |
| 일반 고객 | 7 | 617,000 | 17.0% |
| 이탈 위험 | 1 | 247,000 | 6.8% |
| 미구매 | 1 | 0 | 0.0% |

**② 최근에 구매한 고객일수록 구매액이 크다.**
최근 90일 안에 구매한 고객의 평균 구매액은 30만 원대지만, 91일 이상 지난 고객은 13.3만 원으로 떨어진다. 구매 후 90일 전후로 재구매를 유도하는 것이 효과적이다.

**③ 판매수량 1위와 매출 1위 카테고리가 다르다.**
판매수량은 Sneakers(9개)가 가장 많지만 매출은 Sandals(100.8만 원)가 가장 크다. 카테고리 성과는 수량과 매출을 함께 봐야 한다.

**④ 월 매출은 등락이 크다.**
12월에 전월 대비 -32.4%로 꺾였다가 1월에 +61.6%로 회복해 최고 매출(85만 원)을 기록했다. 2월은 데이터가 11일까지만 있어 비교에서 제외해야 한다.

**⑤ 바로 실행할 수 있는 캠페인 대상이 있다.**
- 이탈 위험 고객(이서연) : 평균 구매액이 24.7만 원으로 높아 재방문 쿠폰 대상이다.
- 미구매 고객(임하은) : 장바구니까지 담았다가 주문을 취소했으므로 장바구니 이탈 캠페인 대상이다.
- 운동화 끈(P10) : 한 번도 팔리지 않아 묶음 판매나 노출 위치 점검이 필요하다.

## 6. 사용한 SQL 기법

- `JOIN`, `LEFT JOIN`, `COALESCE`로 원천 테이블을 결합하고 결측값을 처리했다.
- `WITH`(CTE)로 단계를 나눠 마트와 분석 쿼리를 읽기 쉽게 구성했다.
- `CASE WHEN`으로 고객 세그먼트와 최근성 구간을 만들었다.
- 윈도우 함수 `LAG`, `SUM() OVER`로 전월 대비 증감률, 누적 매출, 매출 비중을 구했다.
- `CREATE VIEW`로 자주 쓰는 조회 조건을 저장했다.

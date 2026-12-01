-- =====================================================================
-- recommendation.sql : 아마존 리뷰 데이터 기반 SQL 추천 시스템 5가지
-- 실행 환경 : DuckDB (amazon.csv와 같은 폴더에서 위에서부터 차례대로 실행한다)
-- 데이터     : 인도 아마존(amazon.in) 상품·리뷰 데이터, 가격 단위는 인도 루피(₹)
-- 전제       : 주문 데이터가 아니므로 "리뷰를 남겼다 = 구매했다"로 가정하고,
--              판매량 대신 rating_count(평점 남긴 사람 수)를 구매량의 대리 지표로 쓴다.
-- =====================================================================


-- =====================================================================
-- 0. 공통 전처리
-- =====================================================================

-- 0-1. 원본 불러오기 + 상품 테이블
--   · 가격·리뷰 수의 ₹, 쉼표를 지우고 숫자로 변환한다.
--   · rating에 섞인 '|' 같은 값은 TRY_CAST로 NULL 처리한다.
--   · 중복된 product_id를 상품당 1행으로 정리한다. (1,465행 → 1,351개)
CREATE OR REPLACE TABLE raw AS
SELECT * FROM read_csv('amazon.csv', header = true, all_varchar = true);

CREATE OR REPLACE TABLE products AS
SELECT product_id,
       ANY_VALUE(product_name)                                         AS product_name,
       ANY_VALUE(category)                                             AS category_full,
       ANY_VALUE(split_part(category, '|', 2))                         AS main_cat,
       ANY_VALUE(COALESCE(NULLIF(split_part(category, '|', 3), ''), split_part(category, '|', 2))) AS sub_cat,
       ANY_VALUE(TRY_CAST(replace(replace(discounted_price, '₹', ''), ',', '') AS DOUBLE)) AS price,
       ANY_VALUE(TRY_CAST(replace(replace(actual_price, '₹', ''), ',', '') AS DOUBLE))     AS actual_price,
       ANY_VALUE(TRY_CAST(replace(discount_percentage, '%', '') AS INT))                   AS discount_pct,
       ANY_VALUE(TRY_CAST(rating AS DOUBLE))                           AS rating,
       ANY_VALUE(TRY_CAST(replace(rating_count, ',', '') AS INT))      AS rating_count
FROM raw
GROUP BY product_id;

-- 0-2. 고객-상품 테이블 : user_id 칸의 '고객1,고객2,...'를 한 행에 한 명씩 펼친다.
CREATE OR REPLACE TABLE user_reviews AS
SELECT DISTINCT trim(u) AS user_id, r.product_id
FROM raw r, unnest(string_split(r.user_id, ',')) AS t(u);

-- 확인 : 상품 1,351개 / 고객 9,050명 / 고객-상품 쌍 10,604개
SELECT (SELECT COUNT(*) FROM products)                    AS 상품_수,
       (SELECT COUNT(DISTINCT user_id) FROM user_reviews) AS 고객_수,
       (SELECT COUNT(*) FROM user_reviews)                AS 고객_상품_쌍;

-- 데이터 특징 : 고객 1명이 리뷰한 상품 수 → 약 90%가 1개뿐이다.
SELECT n AS 리뷰한_상품수, COUNT(*) AS 고객수,
       ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER (), 1) AS 비율_pct
FROM (SELECT user_id, COUNT(*) AS n FROM user_reviews GROUP BY 1)
GROUP BY 1 ORDER BY 1;


-- =====================================================================
-- 추천 시스템 1. 이 가격에 이 평점? 가성비 끝판왕
--   기능 : 카테고리 내 가성비 지수 추천 시스템
--   테마 : 싼 상품은 품질이 걱정되고, 좋은 상품은 비싼 고객의 고민을 해결한다.
--          많이 팔린 인기 제품 중에서 리뷰 수·평점으로 품질을 평가하고, 가격까지 고려해
--          가격 대비 품질이 가장 뛰어난 상품을 추천한다.
--   기법 : CTE, 베이지안 평균, 윈도우 함수 PERCENT_RANK 2단계, QUALIFY
--   공식 : 품질 점수 = (리뷰 수 백분위 + 보정 평점 백분위) / 2
--          가성비 지수 = 품질 점수 × 저렴함 백분위
-- =====================================================================
CREATE OR REPLACE TABLE value_all AS
WITH base AS (               -- 1) 4단계 카테고리 만들기 (없으면 3단계로 대체)
  SELECT *,
         COALESCE(NULLIF(split_part(category_full, '|', 4), ''), sub_cat) AS leaf_cat
  FROM products
  WHERE rating IS NOT NULL AND rating_count IS NOT NULL AND price IS NOT NULL
),
scored AS (                  -- 2) 리뷰 수를 반영한 보정 평점 (베이지안 평균)
  SELECT *,
         (rating_count * rating + m * C) / (rating_count + m) AS adj_rating
  FROM base,
       (SELECT AVG(rating) AS C, MEDIAN(rating_count) AS m FROM base)
),
popular AS (                 -- 3) 구매율 높은 물건: 카테고리 안 리뷰 수 상위 50%
  SELECT *,
         PERCENT_RANK() OVER (PARTITION BY leaf_cat ORDER BY rating_count) AS pop_pct,
         COUNT(*)       OVER (PARTITION BY leaf_cat)                       AS n_in_cat
  FROM scored
),
ranked AS (                  -- 4) 인기 제품끼리 리뷰 수·평점·가격을 다시 백분위로
  SELECT *,
         PERCENT_RANK() OVER (PARTITION BY leaf_cat ORDER BY rating_count ASC) AS review_pct,  -- 리뷰 많을수록 1
         PERCENT_RANK() OVER (PARTITION BY leaf_cat ORDER BY adj_rating ASC)   AS rating_pct,  -- 평점 높을수록 1
         PERCENT_RANK() OVER (PARTITION BY leaf_cat ORDER BY price DESC)       AS cheap_pct    -- 쌀수록 1
  FROM popular
  WHERE pop_pct >= 0.5 AND n_in_cat >= 8
),
final AS (                   -- 5) 품질 점수 × 저렴함 = 가성비 지수
  SELECT *,
         (review_pct + rating_pct) / 2      AS quality_pct,
         (review_pct + rating_pct) / 2 * cheap_pct AS value_index
  FROM ranked
),
dedup AS (                   -- 6) 평점이 같고 리뷰 수가 거의 같으면(백 단위 반올림) 색상만 다른 변형 상품 → 1개만
  SELECT * FROM final
  QUALIFY ROW_NUMBER() OVER (PARTITION BY leaf_cat, rating, ROUND(rating_count, -2) ORDER BY value_index DESC, price) = 1
)
SELECT leaf_cat,
       LEFT(product_name, 40)   AS product_name,
       price, rating, rating_count,
       ROUND(quality_pct, 2)    AS quality_pct,
       ROUND(cheap_pct, 2)      AS cheap_pct,
       ROUND(value_index, 3)    AS value_index,
       ROW_NUMBER() OVER (PARTITION BY leaf_cat ORDER BY value_index DESC, rating_count DESC) AS rnk
FROM dedup;

CREATE OR REPLACE TABLE rec1 AS
SELECT * FROM value_all WHERE rnk <= 3;     -- 세부 종류별 Top 3 = 추천 결과

-- 결과 1-1 : 세부 종류별 가성비 1위 (상위 10개)
SELECT leaf_cat, product_name, price, rating, rating_count, value_index
FROM rec1 WHERE rnk = 1
ORDER BY value_index DESC LIMIT 10;

-- 결과 1-2 : 예시 - 인기 스마트폰의 가성비 지수
SELECT rnk, product_name, price, rating, rating_count, quality_pct, cheap_pct, value_index
FROM value_all WHERE leaf_cat = 'Smartphones'
ORDER BY rnk;

-- 인사이트
-- · 39개 세부 종류에서 116개 상품이 추천된다.
-- · 스마트폰 1위는 Redmi 9A Sport(6,499루피, 평점 4.1)다. 리뷰가 31만 개로 압도적이고
--   인기 스마트폰 중 가격도 가장 낮은 편이라 "많이 사고, 평점 좋고, 싼" 조건을 모두 만족한다.
-- · 같은 세부 종류끼리 비교하므로 349루피 이어폰과 14,999루피 TV가 각자 공정하게 평가된다.
-- 한계 및 제안 액션
-- · 4단계 카테고리가 없는 상품(건전지, 포스트잇 등)은 3단계로 대체해 소모품이 일부 섞인다.
-- · 카테고리별 "가성비 픽" 기획전이나 메인 배너에 사용한다.


-- =====================================================================
-- 추천 시스템 2. 아직 모르는 사람이 더 많은 꿀템
--   기능 : 리뷰 텍스트 기반 숨은 보석 추천 시스템
--   테마 : 리뷰 수가 많은 인기 상품에만 추천이 몰리는 문제를 해결한다.
--          리뷰 본문의 긍정·부정 키워드를 분석해 리뷰 수는 적지만
--          실제 구매자의 칭찬이 많은 상품을 찾아낸다.
--   기법 : regexp_replace, string_split + unnest, generate_subscripts,
--          윈도우 함수 LAG(부정어 처리), VALUES로 만든 감성 사전 JOIN
-- =====================================================================

-- Step 1. 상품별 감성 점수
CREATE OR REPLACE TABLE sentiment AS
WITH reviews_text AS (       -- 1) 상품별 리뷰 텍스트 (제목 + 본문), 소문자·영문만 남기기
  SELECT product_id,
         len(string_split(ANY_VALUE(review_id), ','))                        AS n_reviews,
         string_split(regexp_replace(lower(ANY_VALUE(review_title) || ' ' || ANY_VALUE(review_content)),
                                     '[^a-z ]', ' ', 'g'), ' ')              AS words
  FROM raw
  GROUP BY product_id
),
tokens AS (                  -- 2) 단어 단위로 펼치기 + 단어 위치(pos) 기억
  SELECT product_id, n_reviews,
         unnest(words)               AS word,
         generate_subscripts(words, 1) AS pos
  FROM reviews_text
),
tokens_ctx AS (              -- 3) 바로 앞 단어 가져오기 (부정어 처리용)
  SELECT *,
         LAG(word, 1) OVER (PARTITION BY product_id ORDER BY pos) AS prev1,
         LAG(word, 2) OVER (PARTITION BY product_id ORDER BY pos) AS prev2
  FROM tokens
  WHERE word <> ''
),
sentiment_dict AS (          -- 4) 감성 사전 (긍정 +1 / 부정 -1)
  SELECT * FROM (VALUES
    ('good', 1), ('nice', 1), ('great', 1), ('best', 1), ('excellent', 1), ('awesome', 1),
    ('amazing', 1), ('perfect', 1), ('love', 1), ('worth', 1), ('durable', 1), ('sturdy', 1),
    ('recommend', 1), ('satisfied', 1), ('happy', 1), ('superb', 1),
    ('bad', -1), ('poor', -1), ('worst', -1), ('waste', -1), ('broken', -1), ('defective', -1),
    ('damaged', -1), ('stopped', -1), ('disappointed', -1), ('useless', -1), ('fake', -1),
    ('return', -1), ('cheap', -1), ('problem', -1)
  ) AS t(word, polarity)
),
scored_words AS (            -- 5) 앞 1~2단어에 부정어가 있으면 점수 뒤집기 (not good → -1)
  SELECT t.product_id, t.n_reviews,
         CASE WHEN t.prev1 IN ('not', 'no', 'never', 'don', 'didn', 'doesn', 'isn', 'wasn')
                OR t.prev2 IN ('not', 'no', 'never', 'don', 'didn', 'doesn', 'isn', 'wasn')
              THEN -d.polarity ELSE d.polarity END AS score
  FROM tokens_ctx t
  JOIN sentiment_dict d ON t.word = d.word
),
sentiment AS (               -- 6) 상품별 감성 점수 집계
  SELECT product_id,
         SUM(CASE WHEN score > 0 THEN 1 ELSE 0 END) AS pos_cnt,
         SUM(CASE WHEN score < 0 THEN 1 ELSE 0 END) AS neg_cnt,
         SUM(CASE WHEN score > 0 THEN 1 ELSE 0 END) * 1.0 / COUNT(*) AS pos_ratio  -- 감성 단어 중 긍정 비율
  FROM scored_words
  GROUP BY product_id
)
SELECT * FROM sentiment;

-- 부정어 처리가 필요한 이유 : 'not good' 같은 표현이 실제로 많이 나온다.
WITH w AS (
  SELECT product_id, unnest(words) AS word, generate_subscripts(words, 1) AS pos
  FROM (SELECT product_id,
               string_split(regexp_replace(lower(review_title || ' ' || review_content), '[^a-z ]', ' ', 'g'), ' ') AS words
        FROM raw)
), ctx AS (
  SELECT *, LAG(word) OVER (PARTITION BY product_id ORDER BY pos) AS prev FROM w WHERE word <> ''
)
SELECT prev || ' ' || word AS 표현, COUNT(*) AS 등장_횟수
FROM ctx
WHERE prev IN ('not', 'no', 'never')
  AND word IN ('good', 'worth', 'satisfied', 'happy', 'recommend', 'great', 'nice', 'durable')
GROUP BY 1 ORDER BY 2 DESC;

-- Step 2. 숨은 보석 찾기
CREATE OR REPLACE TABLE rec2 AS
WITH hidden AS (                  -- 7) 숨은 정도: 같은 카테고리 안에서 리뷰 수가 적은 편인 상품
  SELECT *,
         PERCENT_RANK() OVER (PARTITION BY sub_cat ORDER BY rating_count) AS popularity_pct,
         AVG(rating)    OVER (PARTITION BY sub_cat)                       AS cat_avg_rating,
         MEDIAN(rating_count) OVER ()                                     AS global_median_cnt
  FROM products
  WHERE rating IS NOT NULL AND rating_count IS NOT NULL
)
SELECT h.sub_cat,
       LEFT(h.product_name, 40)      AS product_name,
       h.price, h.rating, h.rating_count,
       ROUND(h.popularity_pct, 2)    AS popularity_pct,
       s.pos_cnt, s.neg_cnt,
       ROUND(s.pos_ratio, 2)         AS pos_ratio,
       RANK() OVER (ORDER BY s.pos_ratio DESC, s.pos_cnt DESC) AS rnk
FROM hidden h
JOIN sentiment s USING (product_id)
WHERE h.popularity_pct <= 0.3          -- 카테고리 내 리뷰 수 하위 30% = 덜 알려진 상품
  AND h.rating_count >= 30             -- 너무 적으면 신뢰 불가
  AND h.rating_count < h.global_median_cnt  -- 전체 기준으로도 리뷰 수가 중간 이하
  AND h.rating >= h.cat_avg_rating     -- 카테고리 평균 이상 평점
  AND s.pos_cnt + s.neg_cnt >= 10      -- 감성 단어가 충분히 나온 상품만
QUALIFY rnk <= 10
ORDER BY rnk;

-- 결과 2
SELECT * FROM rec2 ORDER BY rnk;

-- 인사이트
-- · Top 10은 모두 리뷰가 수백 개 수준으로 덜 알려졌지만 리뷰 속 감성 단어가 전부 긍정이다.
--   예) WeCool 셀카봉 : 리뷰 245개, 긍정 22 · 부정 0
-- · 리뷰에 'not good'이 207번 나온다. 부정어 처리를 안 했다면 모두 칭찬으로 잘못 셌을 것이다.
-- 한계 및 제안 액션
-- · 상품당 리뷰 본문이 최대 8개뿐이고, 사전이 단순해 반어법·문맥은 반영하지 못한다.
-- · 신상품·작은 판매자 상품을 노출하는 "발견" 영역에 사용해 인기 상품 쏠림을 줄인다.


-- =====================================================================
-- 추천 시스템 3. 믿고 쓰는 그 브랜드, 이런 것도 있어요
--   기능 : 선호 브랜드 확장 추천 시스템
--   테마 : 한 번 만족한 브랜드는 다른 상품도 믿고 사는 심리를 활용한다.
--          고객의 최애 브랜드 상품 중 아직 사지 않은 카테고리의 상품을 추천한다.
--   기법 : split_part, regexp_replace, CASE 표기 통일, HAVING,
--          ROW_NUMBER + QUALIFY, NOT EXISTS
-- =====================================================================
CREATE OR REPLACE TABLE rec3 AS
WITH user_reviews AS (       -- 1) 고객-상품 테이블: user_id 목록을 한 명씩 펼치기
  SELECT DISTINCT trim(u) AS user_id, r.product_id
  FROM raw r, unnest(string_split(r.user_id, ',')) AS t(u)
),
brand_raw AS (               -- 2) 상품명 첫 단어 → 소문자·특수문자 제거
  SELECT *,
         regexp_replace(lower(split_part(trim(product_name), ' ', 1)), '[^a-z0-9]', '', 'g') AS brand0
  FROM products
),
brand_clean AS (             -- 3) 같은 브랜드의 다른 표기 통일 + 보정 평점
  SELECT *,
         CASE WHEN brand0 IN ('amazon', 'amazonbasics')  THEN 'amazonbasics'
              WHEN brand0 IN ('mi', 'redmi', 'xiaomi')   THEN 'xiaomi'
              ELSE brand0 END                                       AS brand,
         (rating_count * rating + m * C) / (rating_count + m)       AS adj_rating
  FROM brand_raw,
       (SELECT AVG(rating) AS C, MEDIAN(rating_count) AS m FROM products WHERE rating IS NOT NULL)
  WHERE rating IS NOT NULL AND rating_count IS NOT NULL
),
valid_brand AS (             -- 4) 상품 3개 이상 + 2개 이상 카테고리에 걸친 브랜드만 (확장할 게 있어야 함)
  SELECT brand
  FROM brand_clean
  GROUP BY brand
  HAVING COUNT(*) >= 3 AND COUNT(DISTINCT sub_cat) >= 2
),
fav_brand AS (               -- 5) 고객별 최애 브랜드 (많이 산 순 → 동점이면 평점 높은 순)
  SELECT ur.user_id, b.brand, COUNT(*) AS n_bought
  FROM user_reviews ur
  JOIN brand_clean b USING (product_id)
  WHERE b.brand IN (SELECT brand FROM valid_brand)
  GROUP BY ur.user_id, b.brand
  QUALIFY ROW_NUMBER() OVER (PARTITION BY ur.user_id
                             ORDER BY COUNT(*) DESC, AVG(b.adj_rating) DESC) = 1
),
candidates AS (              -- 6) 같은 브랜드 상품 중, 고객이 이미 산 카테고리는 제외
  SELECT f.user_id, f.brand, c.*  EXCLUDE (brand),
         ROW_NUMBER() OVER (PARTITION BY f.user_id, c.sub_cat
                            ORDER BY c.adj_rating DESC) AS rank_in_cat
  FROM fav_brand f
  JOIN brand_clean c ON f.brand = c.brand
  WHERE NOT EXISTS (
    SELECT 1
    FROM user_reviews ur2
    JOIN products p2 USING (product_id)
    WHERE ur2.user_id = f.user_id AND p2.sub_cat = c.sub_cat
  )
)
SELECT user_id, brand,
       sub_cat                   AS rec_category,
       LEFT(product_name, 40)    AS product_name,
       price, rating, rating_count,
       ROW_NUMBER() OVER (PARTITION BY user_id ORDER BY adj_rating DESC) AS rnk
FROM candidates
WHERE rank_in_cat = 1             -- 7) 카테고리마다 대표 상품 1개만 → 다양한 카테고리로 확장
QUALIFY rnk <= 5;

-- 결과 3-1 : 규모 → 5,211명(58%) 고객이 추천을 받고, 브랜드 69개가 쓰인다.
SELECT COUNT(DISTINCT user_id) AS 추천받은_고객수, COUNT(*) AS 추천_건수, COUNT(DISTINCT brand) AS 브랜드_수
FROM rec3;

-- 결과 3-2 : 예시 - 샤오미 보조배터리를 산 고객
SELECT rnk, brand, rec_category, product_name, price, rating
FROM rec3
WHERE user_id = (SELECT user_id FROM rec3 WHERE brand = 'xiaomi' ORDER BY user_id LIMIT 1)
ORDER BY rnk;

-- 결과 3-3 : 최애 브랜드 Top 10
SELECT brand, COUNT(DISTINCT user_id) AS 추천받은_고객수, COUNT(DISTINCT rec_category) AS 확장된_카테고리수
FROM rec3 GROUP BY 1 ORDER BY 2 DESC LIMIT 10;

-- 인사이트
-- · 샤오미 보조배터리 구매 고객에게 같은 브랜드의 케이블, 태블릿, 보안 카메라, TV,
--   공기청정기가 추천된다. 모두 고객이 아직 사지 않은 카테고리다.
-- · mi / redmi / xiaomi를 하나로 통일하지 않았다면 이렇게 다양한 추천이 나오지 않는다.
-- 한계 및 제안 액션
-- · 상품명 첫 단어가 브랜드가 아닌 경우가 일부 있다. 실제로는 브랜드 컬럼을 따로 관리해야 한다.
-- · 구매 완료 페이지나 재방문 시 "좋아하는 브랜드의 다른 상품" 영역에 사용한다.


-- =====================================================================
-- 추천 시스템 4. 당신의 쇼핑 패턴에 꼭 맞는 상품
--   기능 : 고객 프로필 매칭 추천 시스템 (보완재)
--   테마 : 고객마다 관심 분야, 평소 쓰는 금액, 할인 반응이 다르다는 점에 주목한다.
--          산 물건과 함께 쓸 수 있는 상품 중 프로필과 가장 잘 맞는 상품을 추천한다.
--   기법 : 리스트 함수(string_split, list_slice, len), 상관 서브쿼리,
--          로그 평균 EXP(AVG(LN())), 가중합 점수, NOT EXISTS 2중 제외
--   공식 : match = 0.5 × 관련성 + 0.2 × 가격 적합도 + 0.1 × 할인 적합도 + 0.2 × 품질
--          · 관련성 = 산 상품과 카테고리 경로가 앞에서부터 같은 단계 수 / 경로 길이
--          · 형제 카테고리(마지막 단계만 다름)는 대체재로 보고 제외한다. (스마트폰 ↔ 피처폰)
--          · 가격 적합도 = LEAST(1, 평소 가격 / 상품 가격) → 평소보다 비쌀 때만 감점
-- =====================================================================
CREATE OR REPLACE TABLE rec4 AS
WITH user_reviews AS (       -- 1) 고객-상품 테이블
  SELECT DISTINCT trim(u) AS user_id, r.product_id
  FROM raw r, unnest(string_split(r.user_id, ',')) AS t(u)
),
items AS (                   -- 2) 상품 정보 + 카테고리 경로 리스트 + 품질 백분위
  SELECT *,
         string_split(category_full, '|') AS cat_path,
         PERCENT_RANK() OVER (ORDER BY (rating_count * rating + m * C) / (rating_count + m)) AS quality
  FROM products,
       (SELECT AVG(rating) AS C, MEDIAN(rating_count) AS m FROM products WHERE rating IS NOT NULL)
  WHERE rating IS NOT NULL AND rating_count IS NOT NULL AND price IS NOT NULL
),
history AS (                 -- 3) 고객이 산 상품들의 카테고리 경로
  SELECT ur.user_id, i.product_id, i.cat_path
  FROM user_reviews ur JOIN items i USING (product_id)
),
spend_pref AS (              -- 4) 프로필: 평소 가격대(로그 평균) + 평소 할인율
  SELECT ur.user_id,
         EXP(AVG(LN(i.price))) AS usual_price,
         AVG(i.discount_pct)   AS usual_discount
  FROM user_reviews ur JOIN items i USING (product_id)
  GROUP BY ur.user_id
),
relatedness AS (             -- 5) 산 상품과 후보 상품의 카테고리 경로가 몇 단계까지 같은가
  SELECT h.user_id, c.product_id,
         MAX(
           (SELECT COUNT(*)
            FROM range(1, LEAST(len(h.cat_path), len(c.cat_path)) + 1) AS t(k)
            WHERE list_slice(h.cat_path, 1, k) = list_slice(c.cat_path, 1, k))
           * 1.0 / GREATEST(len(h.cat_path), len(c.cat_path))
         ) AS related_score                                  -- 1에 가까울수록 산 물건과 가까운 상품
  FROM history h
  JOIN items c ON c.cat_path[2] = h.cat_path[2]              -- 같은 중분류 안에서만 비교
             AND c.category_full <> array_to_string(h.cat_path, '|')   -- 완전히 같은 종류는 제외
  GROUP BY h.user_id, c.product_id
),
siblings AS (                -- 5-1) 형제 카테고리 = 대체재 (스마트폰↔피처폰, 오버이어↔온이어 헤드폰)
  SELECT DISTINCT h.user_id, c.product_id
  FROM history h
  JOIN items c
    ON len(c.cat_path) = len(h.cat_path)
   AND list_slice(c.cat_path, 1, len(c.cat_path) - 1) = list_slice(h.cat_path, 1, len(h.cat_path) - 1)
),
candidates AS (              -- 6) 이미 산 상품과 같은 종류는 제외
  SELECT r.*, i.product_name, i.sub_cat, i.category_full, i.price, i.discount_pct, i.rating, i.quality,
         s.usual_price, s.usual_discount
  FROM relatedness r
  JOIN items i USING (product_id)
  JOIN spend_pref s USING (user_id)
  WHERE NOT EXISTS (          -- 이미 산 것과 같은 종류 제외
    SELECT 1 FROM history h2
    WHERE h2.user_id = r.user_id AND array_to_string(h2.cat_path, '|') = i.category_full
  )
    AND NOT EXISTS (          -- 대체재(형제 카테고리) 제외 → 함께 쓸 물건(보완재)만 남김
    SELECT 1 FROM siblings sb
    WHERE sb.user_id = r.user_id AND sb.product_id = r.product_id
  )
),
matched AS (                 -- 7) 매칭 점수 = 관련성 + 가격 적합도 + 할인 적합도 + 품질
  SELECT *,
         LEAST(1, usual_price / price)                              AS price_fit,     -- 평소보다 비싸질수록만 감점
         1 - ABS(discount_pct - usual_discount) / 100.0            AS discount_fit,
         0.5 * related_score
       + 0.2 * LEAST(1, usual_price / price)
       + 0.1 * (1 - ABS(discount_pct - usual_discount) / 100.0)
       + 0.2 * quality                                             AS match_score
  FROM candidates
),
diversified AS (             -- 8) 같은 세부 종류는 1개만 (다양성)
  SELECT * FROM matched
  QUALIFY ROW_NUMBER() OVER (PARTITION BY user_id, category_full ORDER BY match_score DESC) = 1
)
SELECT user_id, ROUND(usual_price) AS usual_price,
       split_part(category_full, '|', -1) AS rec_type,
       LEFT(product_name, 40) AS product_name, price, discount_pct, rating,
       ROUND(related_score, 2) AS related, ROUND(price_fit, 2) AS price_fit, ROUND(discount_fit, 2) AS discount_fit,
       ROUND(quality, 2) AS quality, ROUND(match_score, 3) AS match_score,
       ROW_NUMBER() OVER (PARTITION BY user_id ORDER BY match_score DESC) AS rnk
FROM diversified
QUALIFY rnk <= 5;

-- 결과 4-1 : 규모 → 8,405명(93%) 고객이 추천을 받는다.
SELECT COUNT(DISTINCT user_id) AS 추천받은_고객수, COUNT(*) AS 추천_건수 FROM rec4;

-- 결과 4-2 : 예시 - Redmi 스마트폰을 산 고객
SELECT rnk, rec_type, product_name, price, related, price_fit, discount_fit, quality, match_score
FROM rec4
WHERE user_id = (SELECT ur.user_id FROM user_reviews ur JOIN products p USING (product_id)
                 WHERE p.product_name LIKE '%Redmi 9 Activ%' ORDER BY ur.user_id LIMIT 1)
ORDER BY rnk;

-- 결과 4-3 : 예시 - boAt 헤드폰을 산 고객
SELECT rnk, rec_type, product_name, price, related, price_fit, discount_fit, quality, match_score
FROM rec4
WHERE user_id = (SELECT ur.user_id FROM user_reviews ur JOIN products p USING (product_id)
                 WHERE p.product_name LIKE '%Rockerz 550%' ORDER BY ur.user_id LIMIT 1)
ORDER BY rnk;

-- 인사이트
-- · 스마트폰 구매 고객에게 거치대, 터치펜, 충전기, 보조배터리, 차량용 충전기가 추천된다.
--   형제 카테고리를 제외해 피처폰 같은 대체재는 나오지 않는다.
-- · 헤드폰 구매 고객에게는 보관 케이스, 이어팁, 분배 잭 같은 액세서리가 추천된다.
-- 한계 및 제안 액션
-- · 7%(645명)는 추천을 받지 못한다. 스마트워치·모니터처럼 같은 중분류에 다른 종류가 없거나,
--   USB 메모리·외장하드처럼 남은 상품이 모두 대체재인 경우다. 범위를 넓히면 관련성이 크게
--   떨어지므로 억지로 추천하지 않았고, 이 고객들에게는 1·2번 추천으로 대체할 수 있다.
-- · 가중치는 설계자가 정한 값이므로 실제 도입 시 A/B 테스트로 조정한다.
-- · 구매 완료 직후 "함께 쓰면 좋은 상품" 영역에서 교차 판매에 사용한다.


-- =====================================================================
-- 추천 시스템 5. 이것도 같이 비교해보세요
--   기능 : 상품 간 유사도 기반 추천 시스템 (대체재)
--   테마 : 구매 직전 다른 선택지와 비교하고 싶은 고객을 위해, 같은 세부 종류 안에서
--          가격이 비슷하고 상품명 구성이 유사한 상품을 상세 페이지의 대안으로 제시한다.
--   기법 : 상품명 토큰화(unnest), self JOIN, LEFT JOIN 기반 Jaccard 유사도,
--          QUALIFY 2단계 중복 제거
--   공식 : sim = 0.4 × 상품명 Jaccard + 0.4 × 가격 근접도 + 0.2 × 품질
-- =====================================================================
CREATE OR REPLACE TABLE rec5 AS
WITH items AS (              -- 1) 상품 정보 + 품질 백분위 + 브랜드
  SELECT *,
         CASE WHEN regexp_replace(lower(split_part(trim(product_name), ' ', 1)), '[^a-z0-9]', '', 'g')
                   IN ('mi', 'redmi', 'xiaomi') THEN 'xiaomi'
              WHEN regexp_replace(lower(split_part(trim(product_name), ' ', 1)), '[^a-z0-9]', '', 'g')
                   IN ('amazon', 'amazonbasics') THEN 'amazonbasics'
              ELSE regexp_replace(lower(split_part(trim(product_name), ' ', 1)), '[^a-z0-9]', '', 'g')
         END AS brand,
         PERCENT_RANK() OVER (ORDER BY (rating_count * rating + m * C) / (rating_count + m)) AS quality
  FROM products,
       (SELECT AVG(rating) AS C, MEDIAN(rating_count) AS m FROM products WHERE rating IS NOT NULL)
  WHERE rating IS NOT NULL AND rating_count IS NOT NULL AND price IS NOT NULL
),
name_tokens AS (             -- 2) 상품명을 단어로 쪼개기 (짧은 단어·불용어 제외)
  SELECT DISTINCT product_id, token
  FROM (
    SELECT product_id,
           unnest(string_split(regexp_replace(lower(product_name), '[^a-z0-9 ]', ' ', 'g'), ' ')) AS token
    FROM items
  )
  WHERE length(token) >= 3
    AND token NOT IN ('with', 'for', 'and', 'the', 'black', 'white', 'blue', 'red', 'grey', 'green')
),
token_cnt AS (
  SELECT product_id, COUNT(*) AS n_tokens FROM name_tokens GROUP BY product_id
),
pairs AS (                   -- 3) 같은 세부 카테고리(전체 경로 동일) 안에서만 상품 쌍 만들기
  SELECT a.product_id AS base_id, b.product_id AS rec_id
  FROM items a
  JOIN items b
    ON a.category_full = b.category_full
   AND a.product_id <> b.product_id
),
name_sim AS (                -- 4) 상품명 Jaccard 유사도 = 겹치는 단어 수 / 전체 단어 수
  SELECT p.base_id, p.rec_id,
         COUNT(tb.token) * 1.0 / (ca.n_tokens + cb.n_tokens - COUNT(tb.token)) AS name_jaccard
  FROM pairs p
  JOIN token_cnt ca ON ca.product_id = p.base_id
  JOIN token_cnt cb ON cb.product_id = p.rec_id
  LEFT JOIN name_tokens ta ON ta.product_id = p.base_id
  LEFT JOIN name_tokens tb ON tb.product_id = p.rec_id AND tb.token = ta.token
  GROUP BY p.base_id, p.rec_id, ca.n_tokens, cb.n_tokens
),
scored AS (                  -- 5) 유사도 점수 = 상품명 + 가격 근접도 + 품질
  SELECT s.base_id, s.rec_id, s.name_jaccard,
         LEAST(a.price, b.price) / GREATEST(a.price, b.price)            AS price_sim,
         b.quality,
         0.4 * s.name_jaccard
       + 0.4 * LEAST(a.price, b.price) / GREATEST(a.price, b.price)
       + 0.2 * b.quality                                                  AS sim_score
  FROM name_sim s
  JOIN items a ON a.product_id = s.base_id
  JOIN items b ON b.product_id = s.rec_id
  WHERE NOT (a.brand = b.brand AND s.name_jaccard >= 0.6)   -- 같은 브랜드 + 이름 거의 동일 = 색상·용량 변형 → 제외
),
deduped AS (                -- 6) 추천 목록 정리
  SELECT s.*, b.brand AS rec_brand
  FROM scored s
  JOIN items b ON b.product_id = s.rec_id
  -- 6-1) 리뷰 수·평점이 완전히 같으면 색상만 다른 변형 상품 (아마존은 변형끼리 리뷰를 공유) → 1개만
  QUALIFY ROW_NUMBER() OVER (PARTITION BY s.base_id, b.rating_count, b.rating ORDER BY s.sim_score DESC) = 1
),
diversified AS (             -- 6-2) 한 브랜드는 최대 2개까지 → 여러 브랜드를 비교할 수 있게
  SELECT * FROM deduped
  QUALIFY ROW_NUMBER() OVER (PARTITION BY base_id, rec_brand ORDER BY sim_score DESC) <= 2
)
SELECT d.base_id,
       LEFT(a.product_name, 35) AS base_product, a.price AS base_price,
       LEFT(b.product_name, 40) AS rec_product,  b.price AS rec_price, b.rating,
       ROUND(d.name_jaccard, 2) AS name_sim, ROUND(d.price_sim, 2) AS price_sim,
       ROUND(d.quality, 2) AS quality, ROUND(d.sim_score, 3) AS sim_score,
       ROW_NUMBER() OVER (PARTITION BY d.base_id ORDER BY d.sim_score DESC) AS rnk
FROM diversified d
JOIN items a ON a.product_id = d.base_id
JOIN items b ON b.product_id = d.rec_id
WHERE d.sim_score >= 0.4          -- 7) 너무 안 비슷하면 추천하지 않음
QUALIFY rnk <= 5;

-- 결과 5-1 : 규모 → 상품 1,351개 중 1,178개(87%)에 비교 상품이 생긴다.
SELECT COUNT(DISTINCT base_id) AS 대안이_있는_상품수, COUNT(*) AS 추천_건수 FROM rec5;

-- 결과 5-2 : 예시 - Mi 32인치 TV 상세 페이지
SELECT base_product, base_price, rnk, rec_product, rec_price, rating, name_sim, price_sim, quality, sim_score
FROM rec5
WHERE base_product LIKE 'Mi 80 cm (32 inches) HD Ready Andro%'
ORDER BY rnk;

-- 결과 5-3 : 예시 - Redmi 9A Sport 상세 페이지
SELECT base_product, base_price, rnk, rec_product, rec_price, rating, name_sim, price_sim, quality, sim_score
FROM rec5
WHERE base_id = (SELECT product_id FROM products
                 WHERE product_name LIKE 'Redmi 9A Sport (Coral Green, 2GB%' ORDER BY product_id LIMIT 1)
ORDER BY rnk;

-- 인사이트
-- · Mi 32인치 TV에는 OnePlus, Mi 5A, Redmi, 삼성, LG의 같은 32인치·비슷한 가격대 TV가 나온다.
-- · 색상만 다른 변형 상품(리뷰 수·평점 동일)을 1개로 정리하고 브랜드당 2개로 제한해,
--   여러 브랜드를 비교할 수 있게 했다.
-- 한계 및 제안 액션
-- · 상품명 단어만 비교하므로 사양(용량, 화면 크기)을 정확히 비교하지는 못한다.
-- · 상품 상세 페이지의 "비슷한 상품 비교" 영역에 사용한다. 구매 이력이 필요 없어
--   신규 고객에게도 바로 적용된다.


-- =====================================================================
-- 종합 : 다섯 시스템의 역할 분담
--   · 처음 방문(이력 없음)   → 1 가성비, 2 숨은 꿀템 : 검증된 상품과 새로운 상품 노출
--   · 상세 페이지에서 고민 중 → 5 비교해보세요       : 대체재 제시
--   · 구매 완료 후            → 4 쇼핑 패턴 맞춤     : 보완재 제시 (교차 판매)
--   · 재방문                  → 3 브랜드 확장        : 브랜드 신뢰를 다른 카테고리로 확장
-- 실제 도입 시에는 A/B 테스트로 추천 영역의 클릭률·구매 전환율을 비교해 검증한다.
-- =====================================================================

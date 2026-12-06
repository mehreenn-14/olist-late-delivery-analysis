-- =====================================================================
-- analysis.sql  |  Late Deliveries, Lost Customers  |  PostgreSQL 14+
-- Run AFTER setup.sql:   psql -d olist -f analysis.sql
--
-- Every query has a comment naming the business question it answers.
-- Every number quoted in the report traces back to a query below.
--
-- ---------------------------------------------------------------------
-- METRIC DEFINITIONS (applied identically in every query via the views)
-- ---------------------------------------------------------------------
--  Population      Orders with status 'delivered' AND a delivery date
--                  (cancelled / unavailable / in-transit orders have no
--                  outcome to judge, so they are out of scope).
--  Late order      delivery DATE > estimated delivery DATE (day level, so
--                  arriving on the promised day is on time).
--  Days late       delivered::date - estimated::date (negative = early).
--  Late by >3 days Sensitivity variant: days_late > 3.
--  Month           Month the order was PURCHASED.
--  Revenue         SUM(order_items.price). Freight is reported separately.
--  Customer        customer_unique_id (customer_id changes on every order).
--  First order     A customer's earliest delivered order.
--  Repeat customer Placed another delivered order on a LATER CALENDAR DAY
--                  within 180 days of the first order's purchase date
--                  (same-day orders are treated as a split basket).
--  Review score    One review per order: the latest if there are several.
--                  Orders with no review are excluded from review metrics
--                  (never scored as zero).
-- =====================================================================

\set ON_ERROR_STOP on
\pset pager off

-- ---------------------------------------------------------------------
-- 0. SHARED VIEWS: collapse every "many" table to one row per order BEFORE
--    joining, so no join can multiply rows or inflate revenue.
-- ---------------------------------------------------------------------
DROP VIEW IF EXISTS first_order_cohort CASCADE;
DROP VIEW IF EXISTS order_facts CASCADE;
DROP VIEW IF EXISTS order_sellers CASCADE;
DROP VIEW IF EXISTS order_categories CASCADE;

CREATE VIEW order_facts AS
WITH item_totals AS (                       -- order_items: 1 row per item -> 1 per order
    SELECT order_id,
           SUM(price)         AS revenue,
           SUM(freight_value) AS freight,
           COUNT(*)           AS n_items
    FROM order_items
    GROUP BY order_id
),
latest_review AS (                          -- order_reviews: up to 2 per order -> 1
    SELECT DISTINCT ON (order_id) order_id, review_score
    FROM order_reviews
    ORDER BY order_id, review_creation_date DESC, review_answer_timestamp DESC NULLS LAST
)
SELECT o.order_id,
       c.customer_unique_id,
       c.customer_state,
       o.order_purchase_timestamp,
       o.order_delivered_customer_date,
       o.order_estimated_delivery_date,
       (o.order_estimated_delivery_date::date - o.order_purchase_timestamp::date)  AS promised_days,
       (o.order_delivered_customer_date::date - o.order_purchase_timestamp::date)  AS actual_days,
       (o.order_delivered_customer_date::date - o.order_estimated_delivery_date::date) AS days_late,
       (o.order_delivered_customer_date::date >  o.order_estimated_delivery_date::date) AS is_late,
       (o.order_delivered_customer_date::date >  o.order_estimated_delivery_date::date + 3) AS is_late_3d,
       it.revenue, it.freight, it.n_items,
       r.review_score
FROM orders o
JOIN customers   c  ON c.customer_id = o.customer_id
JOIN item_totals it ON it.order_id   = o.order_id
LEFT JOIN latest_review r ON r.order_id = o.order_id
WHERE o.order_status = 'delivered'
  AND o.order_delivered_customer_date IS NOT NULL;

-- One row per (order, seller): an order with two sellers appears twice, once each.
CREATE VIEW order_sellers AS
SELECT DISTINCT order_id, seller_id FROM order_items;

-- One row per (order, English category); untranslated or missing -> fallback.
CREATE VIEW order_categories AS
SELECT DISTINCT i.order_id,
       COALESCE(t.product_category_name_english, p.product_category_name, 'unknown') AS category
FROM order_items i
JOIN products p ON p.product_id = i.product_id
LEFT JOIN product_category_translation t ON t.product_category_name = p.product_category_name;

-- One row per customer whose first delivered order was placed before 2018-03-01,
-- so every customer had a full 180 days to come back before the data ends.
-- came_back = placed another delivered order on a later calendar day within 180 days.
CREATE VIEW first_order_cohort AS
WITH ranked AS (
    SELECT f.*, ROW_NUMBER() OVER (PARTITION BY customer_unique_id
                                   ORDER BY order_purchase_timestamp, order_id) AS order_no
    FROM order_facts f
),
first_orders AS (
    SELECT * FROM ranked
    WHERE order_no = 1 AND order_purchase_timestamp < DATE '2018-03-01'
),
repeat_orders AS (
    SELECT fo.customer_unique_id,
           COUNT(*)       AS repeat_orders,
           SUM(r.revenue) AS repeat_revenue
    FROM first_orders fo
    JOIN ranked r ON r.customer_unique_id = fo.customer_unique_id
                 AND r.order_no > 1
                 AND r.order_purchase_timestamp::date >  fo.order_purchase_timestamp::date
                 AND r.order_purchase_timestamp       <= fo.order_purchase_timestamp + INTERVAL '180 days'
    GROUP BY fo.customer_unique_id
)
SELECT fo.customer_unique_id,
       fo.days_late, fo.is_late, fo.review_score,
       fo.revenue                                AS first_order_revenue,
       (ro.customer_unique_id IS NOT NULL)       AS came_back,
       COALESCE(ro.repeat_revenue, 0)            AS repeat_revenue
FROM first_orders fo
LEFT JOIN repeat_orders ro USING (customer_unique_id);

-- Q0 [Integrity] Do the views keep exactly one row per order and the same revenue
-- as the raw items table? (Expect: rows = distinct orders = 96470; both revenue
-- totals identical.)
SELECT (SELECT COUNT(*)                 FROM order_facts) AS view_rows,
       (SELECT COUNT(DISTINCT order_id) FROM order_facts) AS distinct_orders,
       (SELECT SUM(revenue)             FROM order_facts) AS revenue_in_view,
       (SELECT SUM(i.price) FROM order_items i
         JOIN orders o USING (order_id)
         WHERE o.order_status = 'delivered'
           AND o.order_delivered_customer_date IS NOT NULL) AS revenue_from_raw_items;

-- Q0b [Integrity] Cohort view must have one row per customer (no duplicates).
SELECT COUNT(*) AS cohort_rows, COUNT(DISTINCT customer_unique_id) AS distinct_customers
FROM first_order_cohort;

-- =====================================================================
-- A. HOW BIG IS THE PROBLEM?
-- =====================================================================

-- Q1 How many delivered orders arrive late, and how late?
SELECT COUNT(*)                                                       AS delivered_orders,
       COUNT(*) FILTER (WHERE is_late)                                AS late_orders,
       ROUND(100.0 * AVG(is_late::int), 2)                            AS late_pct,
       COUNT(*) FILTER (WHERE is_late_3d)                             AS late_over_3d_orders,
       ROUND(100.0 * AVG(is_late_3d::int), 2)                         AS late_over_3d_pct,
       ROUND(AVG(days_late) FILTER (WHERE is_late), 1)                AS avg_days_late_when_late,
       ROUND(AVG(-days_late) FILTER (WHERE NOT is_late), 1)           AS avg_days_early_when_on_time
FROM order_facts;

-- Q2 What is the monthly late share, smoothed with a 3-month rolling average?
-- Months with fewer than 500 delivered orders are dropped (too noisy).
WITH monthly AS (
    SELECT date_trunc('month', order_purchase_timestamp)::date AS month,
           COUNT(*)                         AS orders,
           COUNT(*) FILTER (WHERE is_late)  AS late_orders
    FROM order_facts
    GROUP BY 1
    HAVING COUNT(*) >= 500
)
SELECT month, orders, late_orders,
       ROUND(100.0 * late_orders / orders, 1) AS late_pct,
       ROUND(100.0 * SUM(late_orders) OVER w / SUM(orders) OVER w, 1) AS rolling_3m_late_pct
FROM monthly
WINDOW w AS (ORDER BY month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW)
ORDER BY month;

-- Q2b How much of all lateness happens in a few bad months?
-- A "spike month" is one with late share above 10%.
WITH monthly AS (
    SELECT date_trunc('month', order_purchase_timestamp)::date AS month,
           COUNT(*)                        AS orders,
           COUNT(*) FILTER (WHERE is_late) AS late_orders
    FROM order_facts
    GROUP BY 1
    HAVING COUNT(*) >= 500
),
flagged AS (
    SELECT *, (100.0 * late_orders / orders > 10) AS spike_month FROM monthly
)
SELECT spike_month,
       COUNT(*)                                                    AS months,
       SUM(orders)                                                 AS orders,
       SUM(late_orders)                                            AS late_orders,
       ROUND(100.0 * SUM(late_orders) / SUM(orders), 1)            AS late_pct,
       ROUND(100.0 * SUM(late_orders) / SUM(SUM(late_orders)) OVER (), 1) AS pct_of_all_late,
       STRING_AGG(to_char(month, 'YYYY-MM'), ', ' ORDER BY month)  AS which_months
FROM flagged
GROUP BY spike_month
ORDER BY spike_month DESC;

-- Q3 Is it getting better or worse? Month-over-month change in late share (LAG).
WITH monthly AS (
    SELECT date_trunc('month', order_purchase_timestamp)::date AS month,
           ROUND(100.0 * AVG(is_late::int), 1) AS late_pct
    FROM order_facts
    GROUP BY 1
    HAVING COUNT(*) >= 500
)
SELECT month, late_pct,
       LAG(late_pct) OVER (ORDER BY month)                   AS prev_month_pct,
       ROUND(late_pct - LAG(late_pct) OVER (ORDER BY month), 1) AS change_pct_points
FROM monthly
ORDER BY month;

-- Q4 Does the answer change if "late" is defined differently? (Definition sensitivity.)
WITH defs (definition, min_days_late) AS (
    VALUES ('any day after estimate (main definition)', 1),
           ('more than 3 days late',                    4),
           ('a week or more late',                      7),
           ('two weeks or more late',                  14)
)
SELECT d.definition,
       COUNT(*) FILTER (WHERE f.days_late >= d.min_days_late)                       AS late_orders,
       ROUND(100.0 * AVG((f.days_late >= d.min_days_late)::int), 2)                 AS late_pct,
       ROUND(AVG(f.review_score) FILTER (WHERE f.days_late >= d.min_days_late), 2)  AS avg_score_if_late,
       ROUND(AVG(f.review_score) FILTER (WHERE f.days_late <  d.min_days_late), 2)  AS avg_score_if_not_late
FROM order_facts f
CROSS JOIN defs d
GROUP BY d.definition, d.min_days_late
ORDER BY d.min_days_late;

-- =====================================================================
-- B. WHERE IS IT CONCENTRATED?
-- =====================================================================

-- Q5 Which customer states have the worst late share? (>= 500 orders, ranked.)
SELECT customer_state,
       COUNT(*)                                  AS orders,
       COUNT(*) FILTER (WHERE is_late)           AS late_orders,
       ROUND(100.0 * AVG(is_late::int), 1)       AS late_pct,
       ROUND(AVG(actual_days), 1)                AS avg_delivery_days,
       RANK() OVER (ORDER BY AVG(is_late::int) DESC) AS worst_rank
FROM order_facts
GROUP BY customer_state
HAVING COUNT(*) >= 500
ORDER BY worst_rank;

-- Q6 Which product categories have the worst late share? (>= 300 orders, ranked.)
-- An order with items from two categories counts once in each.
SELECT oc.category,
       COUNT(*)                                  AS orders,
       ROUND(100.0 * AVG(f.is_late::int), 1)     AS late_pct,
       RANK() OVER (ORDER BY AVG(f.is_late::int) DESC) AS worst_rank
FROM order_categories oc
JOIN order_facts f USING (order_id)
GROUP BY oc.category
HAVING COUNT(*) >= 300
ORDER BY worst_rank
LIMIT 10;

-- Q7 Inside the 3 worst states, which categories produce the most late orders?
-- (ROW_NUMBER within each state.)
WITH worst_states AS (
    SELECT customer_state
    FROM order_facts
    GROUP BY customer_state
    HAVING COUNT(*) >= 500
    ORDER BY AVG(is_late::int) DESC
    LIMIT 3
),
state_cat AS (
    SELECT f.customer_state, oc.category,
           COUNT(*) FILTER (WHERE f.is_late) AS late_orders,
           COUNT(*)                          AS orders
    FROM order_facts f
    JOIN order_categories oc USING (order_id)
    WHERE f.customer_state IN (SELECT customer_state FROM worst_states)
    GROUP BY f.customer_state, oc.category
),
ranked AS (
    SELECT *, ROW_NUMBER() OVER (PARTITION BY customer_state ORDER BY late_orders DESC) AS rn
    FROM state_cat
)
SELECT customer_state, rn AS rank_in_state, category, late_orders, orders,
       ROUND(100.0 * late_orders / orders, 1) AS late_pct
FROM ranked
WHERE rn <= 3
ORDER BY customer_state, rn;

-- Q8 Which individual sellers cause the most late orders, and how much of the
-- total do the worst ten account for? (Running total with a window.)
-- Counts are order-seller pairs; denominator is the sum over all sellers.
WITH seller_stats AS (
    SELECT os.seller_id,
           COUNT(*)                         AS orders,
           COUNT(*) FILTER (WHERE f.is_late) AS late_orders
    FROM order_sellers os
    JOIN order_facts f USING (order_id)
    GROUP BY os.seller_id
),
ranked AS (
    SELECT *,
           ROW_NUMBER() OVER (ORDER BY late_orders DESC, seller_id) AS rn,
           SUM(late_orders) OVER (ORDER BY late_orders DESC, seller_id) AS cum_late,
           SUM(late_orders) OVER ()                                   AS total_late
    FROM seller_stats
)
SELECT rn AS rank, LEFT(seller_id, 8) AS seller, orders, late_orders,
       ROUND(100.0 * late_orders / orders, 1)  AS late_pct,
       ROUND(100.0 * cum_late / total_late, 1) AS cumulative_pct_of_all_late
FROM ranked
WHERE rn <= 10
ORDER BY rn;

-- Q9 How concentrated is lateness across sellers? Late orders by seller decile
-- (decile 1 = the 10% of sellers with the most late orders).
WITH seller_stats AS (
    SELECT os.seller_id,
           COUNT(*) FILTER (WHERE f.is_late) AS late_orders
    FROM order_sellers os
    JOIN order_facts f USING (order_id)
    GROUP BY os.seller_id
),
deciles AS (
    SELECT *, NTILE(10) OVER (ORDER BY late_orders DESC, seller_id) AS decile
    FROM seller_stats
)
SELECT decile,
       COUNT(*)                                                   AS sellers,
       SUM(late_orders)                                           AS late_orders,
       ROUND(100.0 * SUM(late_orders) / SUM(SUM(late_orders)) OVER (), 1) AS pct_of_all_late
FROM deciles
GROUP BY decile
ORDER BY decile;

-- Q9b Volume-adjusted watch list: sellers with 50+ orders whose late share is at
-- least double the marketplace average. How many are there, and how much of all
-- lateness do they cause? (Decile view in Q9 is partly just "biggest sellers".)
WITH seller_stats AS (
    SELECT os.seller_id,
           COUNT(*)                          AS orders,
           COUNT(*) FILTER (WHERE f.is_late) AS late_orders
    FROM order_sellers os
    JOIN order_facts f USING (order_id)
    GROUP BY os.seller_id
),
overall AS (
    SELECT SUM(late_orders)::numeric / SUM(orders) AS late_rate,
           SUM(late_orders)                        AS total_late
    FROM seller_stats
),
flagged AS (
    SELECT s.*
    FROM seller_stats s CROSS JOIN overall o
    WHERE s.orders >= 50 AND s.late_orders::numeric / s.orders >= 2 * o.late_rate
)
SELECT COUNT(*)                                                     AS sellers_flagged,
       (SELECT COUNT(*) FROM seller_stats WHERE orders >= 50)       AS sellers_with_50_plus_orders,
       SUM(orders)                                                  AS their_orders,
       SUM(late_orders)                                             AS their_late_orders,
       ROUND(100.0 * SUM(late_orders) / SUM(orders), 1)             AS their_late_pct,
       ROUND(100.0 * (SELECT late_rate FROM overall), 1)            AS marketplace_late_pct,
       ROUND(100.0 * SUM(late_orders) / (SELECT total_late FROM overall), 1) AS pct_of_all_late_orders
FROM flagged;

-- Q10 Is distance the issue? Late share when seller and customer are in the same
-- state vs different states. (Joins orders, customers, order_items, sellers.)
-- An order shipped from sellers in both groups counts in both.
WITH order_route AS (
    SELECT DISTINCT o.order_id,
           (s.seller_state = c.customer_state) AS same_state
    FROM orders o
    JOIN customers   c ON c.customer_id = o.customer_id
    JOIN order_items i ON i.order_id    = o.order_id
    JOIN sellers     s ON s.seller_id   = i.seller_id
)
SELECT CASE WHEN r.same_state THEN 'same state' ELSE 'different state' END AS route,
       COUNT(*)                                  AS orders,
       ROUND(100.0 * AVG(f.is_late::int), 1)     AS late_pct,
       ROUND(AVG(f.actual_days), 1)              AS avg_delivery_days,
       ROUND(AVG(f.review_score), 2)             AS avg_review_score
FROM order_route r
JOIN order_facts f USING (order_id)
GROUP BY r.same_state
ORDER BY r.same_state DESC;

-- =====================================================================
-- C. WHAT DOES IT DO TO CUSTOMERS?
-- =====================================================================

-- Q11 Do late orders get worse reviews than on-time orders?
SELECT CASE WHEN is_late THEN 'late' ELSE 'on time' END AS delivery,
       COUNT(review_score)                                            AS reviewed_orders,
       ROUND(AVG(review_score), 2)                                    AS avg_score,
       ROUND(100.0 * AVG((review_score <= 2)::int), 1)                AS pct_1_or_2_stars,
       ROUND(100.0 * AVG((review_score = 5)::int), 1)                 AS pct_5_stars
FROM order_facts
WHERE review_score IS NOT NULL
GROUP BY is_late
ORDER BY is_late;

-- Q12 How does the review score fall as lateness increases?
WITH bucketed AS (
    SELECT review_score,
           CASE WHEN days_late <= 0  THEN '1. on time or early'
                WHEN days_late <= 3  THEN '2. late 1-3 days'
                WHEN days_late <= 7  THEN '3. late 4-7 days'
                WHEN days_late <= 14 THEN '4. late 8-14 days'
                ELSE                      '5. late 15+ days' END AS lateness
    FROM order_facts
    WHERE review_score IS NOT NULL
)
SELECT lateness,
       COUNT(*)                                       AS reviewed_orders,
       ROUND(AVG(review_score), 2)                    AS avg_score,
       ROUND(100.0 * AVG((review_score = 1)::int), 1) AS pct_1_star
FROM bucketed
GROUP BY lateness
ORDER BY lateness;

-- Q13 COHORT: do customers whose FIRST order was late come back less often?
-- (View first_order_cohort: first delivered order before 2018-03-01, 180-day window.)
WITH bucketed AS (
    SELECT CASE WHEN days_late <= 0 THEN '1. first order on time'
                WHEN days_late <= 3 THEN '2. late 1-3 days'
                WHEN days_late <= 7 THEN '3. late 4-7 days'
                ELSE                     '4. late 8+ days' END AS first_order_delivery,
           came_back
    FROM first_order_cohort
)
SELECT first_order_delivery,
       COUNT(*)                                AS customers,
       COUNT(*) FILTER (WHERE came_back)       AS returned_within_180d,
       ROUND(100.0 * AVG(came_back::int), 2)   AS repeat_rate_pct
FROM bucketed
GROUP BY first_order_delivery
UNION ALL
SELECT '0. ALL customers', COUNT(*), COUNT(*) FILTER (WHERE came_back),
       ROUND(100.0 * AVG(came_back::int), 2)
FROM bucketed
ORDER BY first_order_delivery;

-- Q13b Is the late vs on-time repeat-rate gap bigger than chance? Two-proportion
-- z-test and 95% confidence interval on the gap (|z| > 1.96 = significant at 5%).
WITH g AS (
    SELECT is_late, COUNT(*) AS n, SUM(came_back::int) AS x
    FROM first_order_cohort
    GROUP BY is_late
),
s AS (
    SELECT MAX(n) FILTER (WHERE NOT is_late) AS n0, MAX(x) FILTER (WHERE NOT is_late) AS x0,
           MAX(n) FILTER (WHERE is_late)     AS n1, MAX(x) FILTER (WHERE is_late)     AS x1
    FROM g
),
p AS (
    SELECT n0, n1, x0::float8 / n0 AS p0, x1::float8 / n1 AS p1,
           (x0 + x1)::float8 / (n0 + n1) AS pooled
    FROM s
)
SELECT n0 AS on_time_customers, n1 AS late_customers,
       ROUND((100 * p0)::numeric, 2)        AS on_time_repeat_pct,
       ROUND((100 * p1)::numeric, 2)        AS late_repeat_pct,
       ROUND((100 * (p0 - p1))::numeric, 2) AS gap_pct_points,
       ROUND(((p0 - p1) / SQRT(pooled * (1 - pooled) * (1.0 / n0 + 1.0 / n1)))::numeric, 2) AS z_score,
       ROUND((100 * ((p0 - p1) - 1.96 * SQRT(p0 * (1 - p0) / n0 + p1 * (1 - p1) / n1)))::numeric, 2) AS gap_ci_low,
       ROUND((100 * ((p0 - p1) + 1.96 * SQRT(p0 * (1 - p0) / n0 + p1 * (1 - p1) / n1)))::numeric, 2) AS gap_ci_high
FROM p;

-- Q14 Is lateness itself the cause, or just a bad experience in general? Repeat rate
-- by first-order review score AND late/on-time (same cohort as Q13).
-- If lateness mattered beyond the score, late would stay lower within each score.
SELECT review_score,
       CASE WHEN is_late THEN 'late' ELSE 'on time' END AS first_order,
       COUNT(*)                                          AS customers,
       ROUND(100.0 * AVG(came_back::int), 2)             AS repeat_rate_pct
FROM first_order_cohort
WHERE review_score IS NOT NULL
GROUP BY review_score, is_late
ORDER BY review_score DESC, is_late;

-- =====================================================================
-- D. WHAT DOES IT COST?
-- =====================================================================

-- Q15 How many orders and how much revenue are affected by late delivery?
SELECT COUNT(*) FILTER (WHERE is_late)                              AS late_orders,
       ROUND(SUM(revenue) FILTER (WHERE is_late), 2)                AS late_revenue,
       ROUND(SUM(revenue), 2)                                       AS total_revenue,
       ROUND(100.0 * SUM(revenue) FILTER (WHERE is_late) / SUM(revenue), 2) AS late_share_of_revenue_pct,
       ROUND(AVG(revenue) FILTER (WHERE is_late), 2)                AS avg_late_order_value,
       ROUND(AVG(revenue) FILTER (WHERE NOT is_late), 2)            AS avg_on_time_order_value,
       ROUND(SUM(freight) FILTER (WHERE is_late), 2)                AS freight_on_late_orders
FROM order_facts;

-- Q16 ESTIMATE: how much repeat revenue is at risk because first orders arrive late?
-- ASSUMPTIONS (stated, adjustable in the VALUES list):
--   1. Same cohort and 180-day window as Q13.
--   2. Revenue at risk = late first-order customers x (on-time repeat rate - late
--      repeat rate) x average 180-day repeat revenue of customers who came back.
--   3. The raw gap overstates the effect of lateness (Q14: review score explains
--      part of it; Q13b: the gap is within chance), so 100%, 50% and 25% of the
--      gap are shown as scenarios.
WITH rates AS (
    SELECT COUNT(*) FILTER (WHERE is_late)                                     AS late_customers,
           AVG(came_back::int) FILTER (WHERE NOT is_late)                      AS repeat_rate_on_time,
           AVG(came_back::int) FILTER (WHERE is_late)                          AS repeat_rate_late,
           AVG(repeat_revenue) FILTER (WHERE came_back)                        AS avg_repeat_revenue
    FROM first_order_cohort
),
scenarios (share_of_gap_caused_by_lateness) AS (
    VALUES (1.00), (0.50), (0.25)
)
SELECT s.share_of_gap_caused_by_lateness                                AS assumed_causal_share,
       r.late_customers,
       ROUND(100 * r.repeat_rate_on_time, 2)                            AS repeat_rate_on_time_pct,
       ROUND(100 * r.repeat_rate_late, 2)                               AS repeat_rate_late_pct,
       ROUND(r.avg_repeat_revenue, 2)                                   AS avg_repeat_revenue,
       ROUND(r.late_customers
             * (r.repeat_rate_on_time - r.repeat_rate_late)
             * s.share_of_gap_caused_by_lateness
             * r.avg_repeat_revenue, 0)                                 AS repeat_revenue_at_risk
FROM rates r
CROSS JOIN scenarios s
ORDER BY s.share_of_gap_caused_by_lateness DESC;

-- Q17 How much of the unhappy-customer problem is lateness? Late orders are what
-- share of orders, vs what share of 1-star and 1-2 star reviews?
SELECT COUNT(*)                                                                AS reviewed_orders,
       ROUND(100.0 * AVG(is_late::int), 1)                                     AS late_pct_of_all_orders,
       ROUND(100.0 * AVG(is_late::int) FILTER (WHERE review_score = 1), 1)     AS late_pct_of_1_star,
       ROUND(100.0 * AVG(is_late::int) FILTER (WHERE review_score <= 2), 1)    AS late_pct_of_1_2_star,
       COUNT(*) FILTER (WHERE review_score <= 2)                               AS bad_reviews,
       COUNT(*) FILTER (WHERE review_score <= 2 AND is_late)                   AS bad_reviews_on_late_orders
FROM order_facts
WHERE review_score IS NOT NULL;

-- =====================================================================
-- E. HOW IS IT CHANGING, AND WHAT CAN THE COMPANY CONTROL?
-- =====================================================================

-- Q18 Do late share and review score move together month by month? (LAG on both.)
WITH monthly AS (
    SELECT date_trunc('month', order_purchase_timestamp)::date AS month,
           ROUND(100.0 * AVG(is_late::int), 1)  AS late_pct,
           ROUND(AVG(review_score), 2)          AS avg_score
    FROM order_facts
    GROUP BY 1
    HAVING COUNT(*) >= 500
)
SELECT month, late_pct, avg_score,
       ROUND(late_pct - LAG(late_pct) OVER (ORDER BY month), 1)   AS late_pct_change,
       ROUND(avg_score - LAG(avg_score) OVER (ORDER BY month), 2) AS score_change
FROM monthly
ORDER BY month;

-- Q19 Are the delivery promises realistic? Promised vs actual days, by state.
SELECT customer_state,
       COUNT(*)                                   AS orders,
       ROUND(AVG(promised_days), 1)               AS avg_promised_days,
       ROUND(AVG(actual_days), 1)                 AS avg_actual_days,
       ROUND(AVG(promised_days - actual_days), 1) AS avg_buffer_days,
       ROUND(100.0 * AVG(is_late::int), 1)        AS late_pct
FROM order_facts
GROUP BY customer_state
HAVING COUNT(*) >= 500
ORDER BY late_pct DESC;

-- Q20 WHAT-IF: if every delivery promise were padded by N days, how much of the
-- late problem would disappear? (Pure arithmetic on existing delivery dates.)
SELECT n AS extra_promise_days,
       COUNT(*) FILTER (WHERE f.days_late > n)                       AS late_orders,
       ROUND(100.0 * AVG((f.days_late > n)::int), 2)                 AS late_pct,
       ROUND(AVG(f.promised_days + n), 1)                            AS avg_promised_days
FROM order_facts f
CROSS JOIN generate_series(0, 10, 2) AS n
GROUP BY n
ORDER BY n;

-- =====================================================================
-- F. PERFORMANCE: TUNE THE SLOWEST QUERY
-- =====================================================================
-- Timing every statement above (psql \timing) showed Q10 (the 4-table route
-- query) is the slowest at roughly 0.6 s. The plan below shows why: it must
-- re-compute the order_facts view (4-table join, an item aggregate and a
-- DISTINCT ON sort of all reviews) every time it runs, and several steps spill
-- to disk because work_mem is only 4MB.
--
-- Things tried (see docs/performance_notes.md for the timings):
--   1. Index on order_reviews to avoid the sort      -> only ~6% faster
--   2. Rewrite Q10 to reuse order_facts' customer    -> SLOWER (view computed twice)
--   3. Materialize order_facts once + unique index   -> 2.5x faster (kept)

-- F1 BEFORE: plan and timing of the original Q10 against the plain view.
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
WITH order_route AS (
    SELECT DISTINCT o.order_id,
           (s.seller_state = c.customer_state) AS same_state
    FROM orders o
    JOIN customers   c ON c.customer_id = o.customer_id
    JOIN order_items i ON i.order_id    = o.order_id
    JOIN sellers     s ON s.seller_id   = i.seller_id
)
SELECT CASE WHEN r.same_state THEN 'same state' ELSE 'different state' END AS route,
       COUNT(*) AS orders,
       ROUND(100.0 * AVG(f.is_late::int), 1) AS late_pct,
       ROUND(AVG(f.actual_days), 1) AS avg_delivery_days,
       ROUND(AVG(f.review_score), 2) AS avg_review_score
FROM order_route r
JOIN order_facts f USING (order_id)
GROUP BY r.same_state
ORDER BY r.same_state DESC;

-- F2 THE FIX: compute the shared definition once and index it. The materialized
-- view is built FROM the order_facts view, so the metric definitions stay in
-- one place. (Refresh with REFRESH MATERIALIZED VIEW if the data changes.)
DROP MATERIALIZED VIEW IF EXISTS order_facts_mat;
CREATE MATERIALIZED VIEW order_facts_mat AS SELECT * FROM order_facts;
CREATE UNIQUE INDEX idx_order_facts_mat_order ON order_facts_mat (order_id);
ANALYZE order_facts_mat;

-- F3 AFTER: identical query and identical results, reading the materialized view.
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
WITH order_route AS (
    SELECT DISTINCT o.order_id,
           (s.seller_state = c.customer_state) AS same_state
    FROM orders o
    JOIN customers   c ON c.customer_id = o.customer_id
    JOIN order_items i ON i.order_id    = o.order_id
    JOIN sellers     s ON s.seller_id   = i.seller_id
)
SELECT CASE WHEN r.same_state THEN 'same state' ELSE 'different state' END AS route,
       COUNT(*) AS orders,
       ROUND(100.0 * AVG(f.is_late::int), 1) AS late_pct,
       ROUND(AVG(f.actual_days), 1) AS avg_delivery_days,
       ROUND(AVG(f.review_score), 2) AS avg_review_score
FROM order_route r
JOIN order_facts_mat f USING (order_id)
GROUP BY r.same_state
ORDER BY r.same_state DESC;

-- F4 PROOF OF CORRECTNESS: the view and the materialized copy must agree exactly.
-- (Expect 0 rows in each direction.)
SELECT 'in view, not in copy' AS direction, COUNT(*) AS rows
FROM (SELECT * FROM order_facts EXCEPT SELECT * FROM order_facts_mat) a
UNION ALL
SELECT 'in copy, not in view', COUNT(*)
FROM (SELECT * FROM order_facts_mat EXCEPT SELECT * FROM order_facts) b;

-- =====================================================================
-- 05_funnel.sql — order fulfilment funnel (with time-window constraints)
-- =====================================================================
-- Funnel: purchase → payment approved → handed to carrier → delivered
--
-- Common interview challenge: "isn't a funnel just a few counts?"
-- The difficulty is in three places:
--
--   Difficulty 1: when status and timestamps contradict, which do you trust?
--   Difficulty 2: an order still in transit isn't churn. How do you tell
--                 "not yet complete" from "failed"?
--   Difficulty 3: should the funnel have a time window? ("delivered within
--                 7 days" vs "eventually delivered" are two different metrics)
--
-- Many can build an unconditional funnel; few proactively handle
-- right-censoring — that's where you pull ahead.
-- =====================================================================

SET search_path TO raw, public;


-- ---------------------------------------------------------------------
-- Difficulty 1 evidence: status vs timestamp contradiction
-- ---------------------------------------------------------------------
-- Quantify how bad the contradiction is before deciding which to trust.
-- Choosing without quantifying is guessing.

SELECT
    order_status,
    count(*) AS n,
    count(*) FILTER (WHERE order_delivered_customer_date IS NOT NULL)
        AS has_delivery_ts,
    count(*) FILTER (WHERE order_delivered_customer_date IS NULL)
        AS no_delivery_ts,
    CASE
        WHEN order_status = 'delivered'
         AND count(*) FILTER (WHERE order_delivered_customer_date IS NULL) > 0
        THEN 'status=delivered but no delivery timestamp'
        WHEN order_status <> 'delivered'
         AND count(*) FILTER (WHERE order_delivered_customer_date IS NOT NULL) > 0
        THEN 'status<>delivered but has delivery timestamp'
        ELSE 'OK'
    END AS conflict
FROM orders
GROUP BY order_status
ORDER BY n DESC;

-- My decision: **trust the timestamp**.
-- Reason: status is an operational field that can be edited by hand; the
-- timestamp is the product of a system event. But this decision must go in
-- the README, because someone else could choose the opposite, and the two
-- reports' "delivery rate" would then disagree — which is exactly what a
-- metric-definition document is for.


-- ---------------------------------------------------------------------
-- Funnel body: no-time-window version ("eventual conversion")
-- ---------------------------------------------------------------------
WITH base AS (
    SELECT
        order_id,
        order_status,
        order_purchase_timestamp      AS t_purchase,
        order_approved_at             AS t_approved,
        order_delivered_carrier_date  AS t_carrier,
        order_delivered_customer_date AS t_delivered,
        order_estimated_delivery_date AS t_promised
    FROM orders
    -- Exclude the dataset's incomplete first/last months so tail orders
    -- aren't misread as "not complete"
    WHERE order_purchase_timestamp >= '2017-01-01'
      AND order_purchase_timestamp <  '2018-08-01'
),
flags AS (
    SELECT
        *,
        -- Each step requires the previous to be complete (monotonic
        -- timestamps), otherwise you get "delivered but never paid" holes
        (t_approved  IS NOT NULL AND t_approved  >= t_purchase) AS did_approve,
        (t_carrier   IS NOT NULL AND t_carrier   >= t_purchase) AS did_ship,
        (t_delivered IS NOT NULL AND t_delivered >= t_purchase) AS did_deliver
    FROM base
),
funnel AS (
    SELECT 1 AS step_no, '1. purchased'      AS step, count(*) AS users FROM flags
    UNION ALL
    SELECT 2, '2. payment approved', count(*) FROM flags WHERE did_approve
    UNION ALL
    SELECT 3, '3. handed to carrier', count(*) FROM flags WHERE did_approve AND did_ship
    UNION ALL
    SELECT 4, '4. delivered', count(*) FROM flags WHERE did_approve AND did_ship AND did_deliver
)
SELECT
    step,
    users,
    -- conversion vs the previous step
    round(100.0 * users / NULLIF(lag(users) OVER (ORDER BY step_no), 0), 2)
        AS step_conv_pct,
    -- overall conversion vs the first step
    round(100.0 * users / first_value(users) OVER (ORDER BY step_no), 2)
        AS overall_conv_pct,
    -- drop-off at this step
    lag(users) OVER (ORDER BY step_no) - users AS dropped
FROM funnel
ORDER BY step_no;


-- ---------------------------------------------------------------------
-- ⭐ Difficulty 3: time-windowed funnel
-- ---------------------------------------------------------------------
-- "96% eventually delivered" and "62% delivered within 15 days" are
-- completely different business stories. The former says fulfilment can
-- complete; the latter says the customer experience is poor. Reporting only
-- the former hides the problem.

WITH base AS (
    SELECT
        order_id,
        order_purchase_timestamp      AS t_purchase,
        order_approved_at             AS t_approved,
        order_delivered_carrier_date  AS t_carrier,
        order_delivered_customer_date AS t_delivered
    FROM orders
    WHERE order_purchase_timestamp >= '2017-01-01'
      AND order_purchase_timestamp <  '2018-08-01'
),
windows AS (
    SELECT w AS window_days FROM (VALUES (1), (3), (7), (15), (30), (60)) AS t(w)
)
SELECT
    w.window_days AS window_days,
    count(*)      AS orders,
    round(100.0 * count(*) FILTER (
        WHERE b.t_approved IS NOT NULL
          AND b.t_approved <= b.t_purchase + (w.window_days || ' day')::interval
    ) / count(*), 2) AS payment_approved_pct,
    round(100.0 * count(*) FILTER (
        WHERE b.t_carrier IS NOT NULL
          AND b.t_carrier <= b.t_purchase + (w.window_days || ' day')::interval
    ) / count(*), 2) AS shipped_pct,
    round(100.0 * count(*) FILTER (
        WHERE b.t_delivered IS NOT NULL
          AND b.t_delivered <= b.t_purchase + (w.window_days || ' day')::interval
    ) / count(*), 2) AS delivered_pct
FROM base b
CROSS JOIN windows w
GROUP BY w.window_days
ORDER BY w.window_days;

-- 👉 Put this table in the README with one line:
--    "Final delivery rate X%, but 7-day delivery rate only Y% — fulfilment
--     completes, but customers wait Z days on average. An experience
--     problem, not a capacity problem."


-- ---------------------------------------------------------------------
-- Duration distribution of each stage
-- ---------------------------------------------------------------------
-- Looking only at the mean gets skewed by outliers; you must look at
-- percentiles. p50 is the typical experience, p95 is the worst experience —
-- and the worst is where complaints come from.

WITH durations AS (
    SELECT
        extract(EPOCH FROM (order_approved_at - order_purchase_timestamp))/3600
            AS h_to_approve,
        extract(EPOCH FROM (order_delivered_carrier_date - order_approved_at))/86400
            AS d_to_ship,
        extract(EPOCH FROM (order_delivered_customer_date - order_delivered_carrier_date))/86400
            AS d_in_transit,
        extract(EPOCH FROM (order_delivered_customer_date - order_purchase_timestamp))/86400
            AS d_total,
        extract(EPOCH FROM (order_delivered_customer_date - order_estimated_delivery_date))/86400
            AS d_vs_promise
    FROM orders
    WHERE order_delivered_customer_date IS NOT NULL
      AND order_approved_at            IS NOT NULL
      AND order_delivered_carrier_date IS NOT NULL
      -- Exclude timestamp-inversion dirty data (quantified in 02)
      AND order_approved_at            >= order_purchase_timestamp
      AND order_delivered_carrier_date >= order_approved_at
      AND order_delivered_customer_date>= order_delivered_carrier_date
)
SELECT
    'payment (hours)' AS stage,
    round(percentile_cont(0.50) WITHIN GROUP (ORDER BY h_to_approve)::numeric, 2) AS p50,
    round(percentile_cont(0.90) WITHIN GROUP (ORDER BY h_to_approve)::numeric, 2) AS p90,
    round(percentile_cont(0.95) WITHIN GROUP (ORDER BY h_to_approve)::numeric, 2) AS p95,
    round(avg(h_to_approve)::numeric, 2)                                          AS mean
FROM durations
UNION ALL
SELECT 'handling→ship (days)',
    round(percentile_cont(0.50) WITHIN GROUP (ORDER BY d_to_ship)::numeric, 2),
    round(percentile_cont(0.90) WITHIN GROUP (ORDER BY d_to_ship)::numeric, 2),
    round(percentile_cont(0.95) WITHIN GROUP (ORDER BY d_to_ship)::numeric, 2),
    round(avg(d_to_ship)::numeric, 2)
FROM durations
UNION ALL
SELECT 'in transit (days)',
    round(percentile_cont(0.50) WITHIN GROUP (ORDER BY d_in_transit)::numeric, 2),
    round(percentile_cont(0.90) WITHIN GROUP (ORDER BY d_in_transit)::numeric, 2),
    round(percentile_cont(0.95) WITHIN GROUP (ORDER BY d_in_transit)::numeric, 2),
    round(avg(d_in_transit)::numeric, 2)
FROM durations
UNION ALL
SELECT 'end-to-end (days)',
    round(percentile_cont(0.50) WITHIN GROUP (ORDER BY d_total)::numeric, 2),
    round(percentile_cont(0.90) WITHIN GROUP (ORDER BY d_total)::numeric, 2),
    round(percentile_cont(0.95) WITHIN GROUP (ORDER BY d_total)::numeric, 2),
    round(avg(d_total)::numeric, 2)
FROM durations
UNION ALL
SELECT 'vs promise (days, neg=early)',
    round(percentile_cont(0.50) WITHIN GROUP (ORDER BY d_vs_promise)::numeric, 2),
    round(percentile_cont(0.90) WITHIN GROUP (ORDER BY d_vs_promise)::numeric, 2),
    round(percentile_cont(0.95) WITHIN GROUP (ORDER BY d_vs_promise)::numeric, 2),
    round(avg(d_vs_promise)::numeric, 2)
FROM durations;

-- Look at the "vs promise" row: if p50 is a large negative number, the
-- platform's promised date has a big buffer. An interesting ops finding —
-- conservative promises boost the on-time metric, but showing "expect 30
-- days" may lose customers at the order step.


-- ---------------------------------------------------------------------
-- Fulfilment delay → bad reviews: linking the funnel to satisfaction
-- ---------------------------------------------------------------------
-- This step connects an "ops metric" to "customer experience" — where the
-- analyst's value shows.
WITH delivered AS (
    SELECT
        o.order_id,
        (o.order_delivered_customer_date::date
       - o.order_estimated_delivery_date::date) AS days_late
    FROM orders o
    WHERE o.order_delivered_customer_date IS NOT NULL
      AND o.order_estimated_delivery_date IS NOT NULL
),
joined AS (
    -- ⚠️ one order can have multiple review rows; dedupe to order grain first
    SELECT
        d.order_id,
        d.days_late,
        avg(r.review_score) AS review_score
    FROM delivered d
    JOIN order_reviews r ON r.order_id = d.order_id
    WHERE r.review_score IS NOT NULL
    GROUP BY d.order_id, d.days_late
)
SELECT
    CASE
        WHEN days_late <= -10 THEN 'a. 10+ days early'
        WHEN days_late <   0  THEN 'b. early'
        WHEN days_late =   0  THEN 'c. on time'
        WHEN days_late <=  3  THEN 'd. 1-3 days late'
        WHEN days_late <=  7  THEN 'e. 4-7 days late'
        ELSE                       'f. 7+ days late'
    END                                        AS delivery_bucket,
    count(*)                                   AS orders,
    round(avg(review_score)::numeric, 3)       AS avg_score,
    round(100.0 * count(*) FILTER (WHERE review_score <= 2) / count(*), 2)
                                               AS bad_review_pct
FROM joined
GROUP BY 1
ORDER BY 1;

-- Expect a very steep drop: once delivery is late, the bad-review rate
-- multiplies. That's a conclusion you can hand straight to the business:
-- "reducing the delay rate by 1pp is expected to prevent N bad reviews."


-- =====================================================================
-- 📝 Conclusions
-- =====================================================================
-- 1. Final delivery rate ____%, but 7-day delivery rate only ____%
-- 2. Biggest drop-off step: __________, losing ____ orders
-- 3. End-to-end duration p50 = ___ days, p95 = ___ days
-- 4. Orders 7+ days late have a bad-review rate ___x that of on-time orders
-- 5. Key trade-off: when status and timestamp conflict I chose to trust ______, because ______
-- 6. Limitations:
--    - no browsing/cart data, so the "visit → order" front half isn't possible
--    - excluded orders after 2018-08 to avoid right-censoring, slightly understating recent performance
-- =====================================================================

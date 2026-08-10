-- =====================================================================
-- 04_cohort_retention.sql — cohort retention analysis
-- =====================================================================
-- Three technical difficulties in this file (all common interview topics):
--
--   Difficulty 1: use the wrong user ID → retention is identically 0, silently
--   Difficulty 2: months with no activity vanish → holes in the matrix,
--                 the plotted curve comes out broken
--   Difficulty 3: cohorts have different observation lengths → comparing
--                 them directly is wrong
--
-- The first two, 90% of people hit on their first attempt.
-- The third, very few think to raise proactively — that's where you stand out.
-- =====================================================================

SET search_path TO raw, public;


-- ---------------------------------------------------------------------
-- ⚠️ Difficulty 1 demo: the cost of the wrong ID
-- ---------------------------------------------------------------------
-- Run this first and see what the wrong version looks like. The contrast
-- is persuasive in the README.

-- Wrong version: using customer_id (order-level ID)
SELECT
    'WRONG: customer_id' AS version,
    count(*)                                        AS user_count,
    count(*) FILTER (WHERE order_cnt > 1)           AS repeat_users,
    round(100.0 * count(*) FILTER (WHERE order_cnt > 1) / count(*), 2)
                                                    AS repeat_rate_pct
FROM (
    SELECT customer_id, count(*) AS order_cnt
    FROM orders
    WHERE order_status NOT IN ('canceled', 'unavailable')
    GROUP BY customer_id
) t

UNION ALL

-- Correct version: using customer_unique_id (person-level ID)
SELECT
    'CORRECT: customer_unique_id',
    count(*),
    count(*) FILTER (WHERE order_cnt > 1),
    round(100.0 * count(*) FILTER (WHERE order_cnt > 1) / count(*), 2)
FROM (
    SELECT c.customer_unique_id, count(*) AS order_cnt
    FROM orders o
    JOIN customers c ON c.customer_id = o.customer_id
    WHERE o.order_status NOT IN ('canceled', 'unavailable')
    GROUP BY c.customer_unique_id
) t;

-- The wrong version's repeat rate is 0.00%, because each customer_id maps
-- to exactly one order. This bug throws no exception, no warning, and the
-- SQL is perfectly valid — it just quietly tells you "we have no returning
-- customers," and you report that upward.


-- ---------------------------------------------------------------------
-- Base layer: user-level order facts
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_user_orders AS
SELECT
    c.customer_unique_id                                    AS user_id,
    o.order_id,
    o.order_purchase_timestamp                              AS order_ts,
    date_trunc('month', o.order_purchase_timestamp)::date   AS order_month
FROM orders o
JOIN customers c ON c.customer_id = o.customer_id
WHERE o.order_status NOT IN ('canceled', 'unavailable');
-- Definition note: cancelled orders excluded here, consistent with
-- definition B in 03. The definition must be consistent across files, or
-- two reports' user counts won't match and you'll be caught flat-footed.


-- ---------------------------------------------------------------------
-- Cohort main query (handling difficulties 2 and 3)
-- ---------------------------------------------------------------------
WITH first_purchase AS (
    -- Each user's first-purchase month = their cohort
    SELECT
        user_id,
        min(order_month) AS cohort_month
    FROM v_user_orders
    GROUP BY user_id
),
activity AS (
    -- Each user's activity in each cohort period
    SELECT DISTINCT
        f.cohort_month,
        u.user_id,
        -- Month difference: use age + extract, not plain subtraction, to
        -- avoid year-boundary errors
        (extract(YEAR  FROM age(u.order_month, f.cohort_month)) * 12
       + extract(MONTH FROM age(u.order_month, f.cohort_month)))::int
            AS period_number
    FROM v_user_orders u
    JOIN first_purchase f ON f.user_id = u.user_id
),
cohort_size AS (
    SELECT cohort_month, count(*) AS n_users
    FROM first_purchase
    GROUP BY cohort_month
),
-- ⭐ Fix for difficulties 2 + 3: build a (cohort × period) grid, but each
--    cohort only generates up to ITS OWN observation ceiling, then LEFT
--    JOIN the real data.
--
--    This single step solves two problems at once:
--      - mid-series periods with no activity → the cell exists, value 0
--        (a real "nobody came back this period")
--      - periods that haven't happened yet   → the cell simply isn't
--        generated (rather than fabricating a 0)
--
--    Many people generate a uniform 0..N grid and then judge each cell,
--    which needs an extra is_observed flag and is easy to get wrong.
--    Baking the ceiling into generate_series means unobserved cells never
--    exist in the first place — harder to get wrong.
data_bounds AS (
    -- Observation cut-off, used to decide which cells haven't reached their time
    SELECT max(order_month) AS max_month
    FROM v_user_orders
),
grid AS (
    SELECT
        cs.cohort_month,
        p.period_number,
        cs.n_users AS cohort_users,
        -- Total number of periods this cohort can be observed for
        -- (for downstream judgment of whether the sample is sufficient)
        (extract(YEAR  FROM age(b.max_month, cs.cohort_month)) * 12
       + extract(MONTH FROM age(b.max_month, cs.cohort_month)))::int
            AS max_observable_period
    FROM cohort_size cs
    CROSS JOIN data_bounds b
    CROSS JOIN LATERAL (
        SELECT generate_series(
            0,
            -- ⭐ ceiling computed per cohort: the 2018-07 cohort only reaches
            --    M1, so no fake "M2..M6 zero retention" appears
            (extract(YEAR  FROM age(b.max_month, cs.cohort_month)) * 12
           + extract(MONTH FROM age(b.max_month, cs.cohort_month)))::int
        ) AS period_number
    ) p
)
SELECT
    g.cohort_month,
    g.cohort_users,
    g.period_number,
    g.max_observable_period,
    count(a.user_id)                                                  AS active_users,
    round(100.0 * count(a.user_id) / g.cohort_users, 2)               AS retention_pct
FROM grid g
LEFT JOIN activity a
       ON a.cohort_month   = g.cohort_month
      AND a.period_number  = g.period_number
GROUP BY g.cohort_month, g.cohort_users, g.period_number, g.max_observable_period
ORDER BY g.cohort_month, g.period_number;

-- Sanity check that the grid is truly complete: if the two counts below are
-- equal, there are no gaps.
--   expected cells = Σ (each cohort's max_observable_period + 1)
-- Putting this check in the README shows "I didn't just write it, I verified it."


-- ---------------------------------------------------------------------
-- Pivot into matrix form (easy to screenshot / paste into the README)
-- ---------------------------------------------------------------------
WITH first_purchase AS (
    SELECT user_id, min(order_month) AS cohort_month
    FROM v_user_orders GROUP BY user_id
),
activity AS (
    SELECT DISTINCT
        f.cohort_month,
        u.user_id,
        (extract(YEAR  FROM age(u.order_month, f.cohort_month)) * 12
       + extract(MONTH FROM age(u.order_month, f.cohort_month)))::int AS p
    FROM v_user_orders u
    JOIN first_purchase f USING (user_id)
),
cohort_size AS (
    SELECT cohort_month, count(*) AS n FROM first_purchase GROUP BY cohort_month
),
bounds AS (
    SELECT max(order_month) AS max_month FROM v_user_orders
),
sized AS (
    SELECT
        cs.cohort_month,
        cs.n,
        -- highest period this cohort can be observed at
        (extract(YEAR  FROM age(b.max_month, cs.cohort_month)) * 12
       + extract(MONTH FROM age(b.max_month, cs.cohort_month)))::int AS max_p
    FROM cohort_size cs CROSS JOIN bounds b
)
SELECT
    to_char(s.cohort_month, 'YYYY-MM') AS cohort,
    s.n                                AS users,
    s.max_p                            AS observable_periods,
    -- ⭐ Key: cells where period > max_p return NULL, not 0.
    -- A 0 gets charted as "retention dropped to zero," a fake cliff; NULL is skipped.
    -- This detail separates "can write SQL" from "knows how downstream charts read my output."
    CASE WHEN s.max_p >= 0 THEN round(100.0 * count(*) FILTER (WHERE a.p = 0) / s.n, 1) END AS "M0",
    CASE WHEN s.max_p >= 1 THEN round(100.0 * count(*) FILTER (WHERE a.p = 1) / s.n, 2) END AS "M1",
    CASE WHEN s.max_p >= 2 THEN round(100.0 * count(*) FILTER (WHERE a.p = 2) / s.n, 2) END AS "M2",
    CASE WHEN s.max_p >= 3 THEN round(100.0 * count(*) FILTER (WHERE a.p = 3) / s.n, 2) END AS "M3",
    CASE WHEN s.max_p >= 4 THEN round(100.0 * count(*) FILTER (WHERE a.p = 4) / s.n, 2) END AS "M4",
    CASE WHEN s.max_p >= 5 THEN round(100.0 * count(*) FILTER (WHERE a.p = 5) / s.n, 2) END AS "M5",
    CASE WHEN s.max_p >= 6 THEN round(100.0 * count(*) FILTER (WHERE a.p = 6) / s.n, 2) END AS "M6"
FROM sized s
LEFT JOIN activity a ON a.cohort_month = s.cohort_month
GROUP BY s.cohort_month, s.n, s.max_p
HAVING s.n >= 50   -- cohorts with tiny samples have very noisy retention; don't show
ORDER BY s.cohort_month;

-- ⚠️ The bottom-right of the matrix is a block of NULLs — that's correct,
--    not a miscalculation. The most recent cohorts haven't lived to M6, so
--    M6 has no value. If your bottom-right is a block of 0s, it's wrong,
--    and nobody will tell you.


-- ---------------------------------------------------------------------
-- Bonus: RFM segmentation
-- ---------------------------------------------------------------------
-- Retention answers "are they still here"; RFM answers "how much are they
-- worth." You need both.
WITH snapshot AS (
    SELECT max(order_ts) AS as_of FROM v_user_orders
),
rfm_base AS (
    SELECT
        u.user_id,
        (SELECT as_of FROM snapshot)::date - max(u.order_ts)::date AS recency_days,
        count(DISTINCT u.order_id)                                 AS frequency,
        round(sum(g.gmv_b_valid), 2)                               AS monetary
    FROM v_user_orders u
    JOIN v_order_gmv  g ON g.order_id = u.order_id
    GROUP BY u.user_id
),
rfm_scored AS (
    SELECT
        *,
        -- Lower R is better, so score in descending order
        ntile(5) OVER (ORDER BY recency_days DESC) AS r_score,
        -- Most users have F=1, so ntile would cut it awkwardly; use business
        -- thresholds instead of quantiles. This trade-off is worth mentioning.
        CASE WHEN frequency >= 4 THEN 5
             WHEN frequency  = 3 THEN 4
             WHEN frequency  = 2 THEN 3
             ELSE 1 END                            AS f_score,
        ntile(5) OVER (ORDER BY monetary)          AS m_score
    FROM rfm_base
)
SELECT
    CASE
        WHEN r_score >= 4 AND f_score >= 3 THEN 'Champions'
        WHEN r_score >= 4 AND f_score <  3 THEN 'New / Promising'
        WHEN r_score <  3 AND f_score >= 3 THEN 'At Risk (loyal)'
        WHEN r_score <  3 AND m_score >= 4 THEN 'High-value Lapsed'
        ELSE 'Regular'
    END                                    AS segment,
    count(*)                               AS users,
    round(100.0 * count(*) / sum(count(*)) OVER (), 2) AS user_pct,
    round(sum(monetary), 2)                AS total_value,
    round(100.0 * sum(monetary) / sum(sum(monetary)) OVER (), 2) AS value_pct,
    round(avg(monetary), 2)                AS avg_value,
    round(avg(recency_days), 0)            AS avg_recency_days
FROM rfm_scored
GROUP BY 1
ORDER BY total_value DESC;

-- Compare user_pct with value_pct — if 10% of users drive 40% of value,
-- that's an action you can hand straight to the ops team.


-- =====================================================================
-- 📝 Conclusions
-- =====================================================================
-- 1. Overall repeat rate: ____% (customer_unique_id basis)
-- 2. Median second-month retention (M1): ____%
-- 3. Best/worst cohorts: ______ / ______, my hypothesis: __________________
-- 4. RFM shows ___% of users drive ___% of GMV
-- 5. Limitations:
--    - dataset spans only ~2 years; long-term retention can't be verified
--    - the most recent N cohorts are not fully observed; M4+ isn't usable for cross-comparison
--    - can't distinguish "churn" from "naturally low-frequency purchasing" (furniture is inherently low-frequency)
-- =====================================================================

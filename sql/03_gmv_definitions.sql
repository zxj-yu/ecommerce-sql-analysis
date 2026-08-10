-- =====================================================================
-- 03_gmv_definitions.sql — metric definitions: four ways to compute "GMV"
-- =====================================================================
-- ⭐ This is the section to emphasise most.
--
-- Scenario: the boss asks "what was GMV last month?"
-- Report a number straight away and you're a data-fetching tool.
-- A senior analyst asks three questions first:
--
--   1. Do cancelled orders count?
--   2. Does shipping count?
--   3. Do voucher discounts get deducted?
--
-- The combinations of these answers can move the same "GMV" by 10%+.
-- Worse: if finance uses definition A, ops uses B, and the board sees C,
-- the three of them argue for an hour, each thinking the others miscalculated.
--
-- Approach here: don't pick one "right answer" — implement all four,
-- quantify the differences, and state which decision each one serves.
-- =====================================================================

SET search_path TO raw, public;


-- ---------------------------------------------------------------------
-- Definitions
-- ---------------------------------------------------------------------
--
-- | Def | Name          | Incl.cancelled | Incl.freight | Deduct voucher | Serves           |
-- |-----|---------------|----------------|--------------|----------------|------------------|
-- | A   | Gross         | yes            | yes          | no             | external scale   |
-- | B   | Valid GMV     | no             | yes          | no             | ops KPI (default)|
-- | C   | Goods GMV     | no             | no           | no             | assortment       |
-- | D   | Cash collected| no             | yes          | yes            | finance / cash   |
--
-- Key insight: **none of them is "right"**. Which to use depends on what
-- decision the number feeds. If asked in an interview "which is correct,"
-- the correct answer is to ask back "what is the number used for."


-- ---------------------------------------------------------------------
-- Metric layer: compute all definitions once
-- ---------------------------------------------------------------------
-- The engineering point: express the definitions as a reusable view, not
-- scattered across every query. A definition change then happens in one
-- place and all downstream reports stay consistent. This is what dbt /
-- metric platforms solve — and pure SQL can express the same idea.

CREATE OR REPLACE VIEW v_order_gmv AS
WITH item_agg AS (
    -- Aggregate to order grain first, avoiding blow-up when joining payments
    SELECT
        order_id,
        sum(price)                 AS goods_amount,
        sum(freight_value)         AS freight_amount,
        count(*)                   AS item_count
    FROM order_items
    GROUP BY order_id
),
pay_agg AS (
    SELECT
        order_id,
        sum(payment_value)                                        AS paid_amount,
        sum(payment_value) FILTER (WHERE payment_type = 'voucher') AS voucher_amount
    FROM order_payments
    GROUP BY order_id
)
SELECT
    o.order_id,
    o.customer_id,
    o.order_status,
    o.order_purchase_timestamp,
    date_trunc('month', o.order_purchase_timestamp)::date AS order_month,

    -- Is this a "valid order"? Definitions B/C/D all exclude these two statuses
    (o.order_status NOT IN ('canceled', 'unavailable'))   AS is_valid_order,

    COALESCE(i.goods_amount,   0) AS goods_amount,
    COALESCE(i.freight_amount, 0) AS freight_amount,
    COALESCE(p.paid_amount,    0) AS paid_amount,
    COALESCE(p.voucher_amount, 0) AS voucher_amount,
    COALESCE(i.item_count,     0) AS item_count,

    -- ---- the four GMV definitions ----
    -- A: gross (incl. cancelled, incl. freight)
    COALESCE(i.goods_amount, 0) + COALESCE(i.freight_amount, 0)
        AS gmv_a_gross,

    -- B: valid (exclude cancelled, incl. freight)
    CASE WHEN o.order_status NOT IN ('canceled', 'unavailable')
         THEN COALESCE(i.goods_amount, 0) + COALESCE(i.freight_amount, 0)
         ELSE 0 END
        AS gmv_b_valid,

    -- C: goods only (exclude cancelled, exclude freight)
    CASE WHEN o.order_status NOT IN ('canceled', 'unavailable')
         THEN COALESCE(i.goods_amount, 0)
         ELSE 0 END
        AS gmv_c_goods,

    -- D: cash collected (exclude cancelled, deduct vouchers)
    CASE WHEN o.order_status NOT IN ('canceled', 'unavailable')
         THEN COALESCE(p.paid_amount, 0) - COALESCE(p.voucher_amount, 0)
         ELSE 0 END
        AS gmv_d_cash

FROM orders o
LEFT JOIN item_agg i ON i.order_id = o.order_id
LEFT JOIN pay_agg  p ON p.order_id = o.order_id;

-- Why LEFT JOIN and not INNER JOIN?
-- Because cancelled orders may have no line items / payment records. INNER
-- JOIN would silently drop them, so definition A (which should include
-- cancelled orders) would no longer live up to its name. This case — where
-- "the join type changed the metric definition" — is well worth discussing.


-- ---------------------------------------------------------------------
-- Analysis 1: total difference across the four definitions
-- ---------------------------------------------------------------------
SELECT
    round(sum(gmv_a_gross), 2)  AS a_gross,
    round(sum(gmv_b_valid), 2)  AS b_valid,
    round(sum(gmv_c_goods), 2)  AS c_goods,
    round(sum(gmv_d_cash),  2)  AS d_cash,

    -- relative deviation from B
    round(100.0 * (sum(gmv_a_gross) - sum(gmv_b_valid)) / sum(gmv_b_valid), 2)
        AS a_vs_b_pct,
    round(100.0 * (sum(gmv_c_goods) - sum(gmv_b_valid)) / sum(gmv_b_valid), 2)
        AS c_vs_b_pct,
    round(100.0 * (sum(gmv_d_cash)  - sum(gmv_b_valid)) / sum(gmv_b_valid), 2)
        AS d_vs_b_pct
FROM v_order_gmv;

-- 👉 Put this result in the README.
--    "One GMV, four reasonable definitions, differing by X%" is a selling point in itself.


-- ---------------------------------------------------------------------
-- Analysis 2: decompose the difference
-- ---------------------------------------------------------------------
-- Saying "it differs by X%" isn't enough — be able to explain what that X% is made of.
SELECT
    'cancelled / unavailable order amount' AS component,
    round(sum(gmv_a_gross) FILTER (WHERE NOT is_valid_order), 2) AS amount,
    count(*) FILTER (WHERE NOT is_valid_order)                   AS order_cnt
FROM v_order_gmv

UNION ALL
SELECT 'total freight (valid orders)',
       round(sum(freight_amount) FILTER (WHERE is_valid_order), 2),
       count(*) FILTER (WHERE is_valid_order AND freight_amount > 0)
FROM v_order_gmv

UNION ALL
SELECT 'voucher discounts (valid orders)',
       round(sum(voucher_amount) FILTER (WHERE is_valid_order), 2),
       count(*) FILTER (WHERE is_valid_order AND voucher_amount > 0)
FROM v_order_gmv;


-- ---------------------------------------------------------------------
-- Analysis 3: does the definition change the trend judgment?
-- ---------------------------------------------------------------------
-- ⭐ The sharpest question.
-- If the four definitions differ by a constant ratio overall, the choice
-- doesn't really matter. But if their MONTH-OVER-MONTH growth rates differ,
-- the choice directly changes the business conclusion — e.g. "did we grow
-- or decline this month."

WITH monthly AS (
    SELECT
        order_month,
        sum(gmv_a_gross) AS a,
        sum(gmv_b_valid) AS b,
        sum(gmv_c_goods) AS c,
        sum(gmv_d_cash)  AS d
    FROM v_order_gmv
    -- The dataset's first/last months are incomplete and create fake
    -- spikes/drops, so exclude them
    WHERE order_purchase_timestamp >= '2017-01-01'
      AND order_purchase_timestamp <  '2018-09-01'
    GROUP BY order_month
),
growth AS (
    SELECT
        order_month,
        round(100.0 * (a - lag(a) OVER w) / NULLIF(lag(a) OVER w, 0), 2) AS mom_a,
        round(100.0 * (b - lag(b) OVER w) / NULLIF(lag(b) OVER w, 0), 2) AS mom_b,
        round(100.0 * (c - lag(c) OVER w) / NULLIF(lag(c) OVER w, 0), 2) AS mom_c,
        round(100.0 * (d - lag(d) OVER w) / NULLIF(lag(d) OVER w, 0), 2) AS mom_d
    FROM monthly
    WINDOW w AS (ORDER BY order_month)
)
SELECT
    order_month,
    mom_a, mom_b, mom_c, mom_d,
    -- Max divergence: how far apart the four growth rates are in the same month
    round(greatest(mom_a, mom_b, mom_c, mom_d)
        - least(mom_a, mom_b, mom_c, mom_d), 2) AS max_divergence_pp,
    -- 🚨 Danger: some definitions say up, others say down
    CASE WHEN greatest(mom_a, mom_b, mom_c, mom_d) > 0
          AND least(mom_a, mom_b, mom_c, mom_d) < 0
         THEN 'definitions disagree on direction'
         ELSE '' END AS flag
FROM growth
WHERE mom_a IS NOT NULL
ORDER BY order_month;

-- If the last column ever fires, you have a very persuasive interview point:
-- "In month X, definition A shows growth while definition D shows decline.
--  So the team must agree on a definition before discussing — otherwise the
--  meeting is an argument about definitions."


-- ---------------------------------------------------------------------
-- Analysis 4: effect of the definition on category ranking
-- ---------------------------------------------------------------------
-- Does incl. vs excl. freight change the category ranking?
-- It does — heavy, low-price categories (e.g. furniture) have a high
-- freight share, so their rank is lifted when freight is included. If an
-- assortment decision is based on the wrong definition, such categories'
-- value is overstated.

WITH cat_gmv AS (
    SELECT
        COALESCE(t.product_category_name_english, p.product_category_name, '(unknown)')
            AS category,
        sum(i.price)                     AS goods_only,
        sum(i.price + i.freight_value)   AS with_freight
    FROM order_items i
    JOIN orders   o ON o.order_id   = i.order_id
    JOIN products p ON p.product_id = i.product_id
    LEFT JOIN product_category_translation t
           ON t.product_category_name = p.product_category_name
    WHERE o.order_status NOT IN ('canceled', 'unavailable')
    GROUP BY 1
),
ranked AS (
    SELECT
        category,
        round(goods_only, 2)   AS goods_only,
        round(with_freight, 2) AS with_freight,
        rank() OVER (ORDER BY goods_only   DESC) AS rank_goods_only,
        rank() OVER (ORDER BY with_freight DESC) AS rank_with_freight,
        round(100.0 * (with_freight - goods_only) / goods_only, 1) AS freight_pct
    FROM cat_gmv
)
SELECT
    category,
    goods_only,
    with_freight,
    freight_pct        AS freight_share_pct,
    rank_goods_only    AS rank_def_c,
    rank_with_freight  AS rank_def_b,
    rank_goods_only - rank_with_freight AS rank_shift
FROM ranked
WHERE rank_goods_only <= 20 OR rank_with_freight <= 20
ORDER BY abs(rank_goods_only - rank_with_freight) DESC, with_freight DESC;

-- Categories with a non-zero rank_shift are the empirical proof that "the
-- definition choice changes the assortment decision."


-- =====================================================================
-- 📝 Conclusions
-- =====================================================================
-- 1. Total difference across the four definitions: ____%
-- 2. The difference comes mainly from: __________________
-- 3. Any month where "definitions disagree on direction"? which month? ______
-- 4. I recommend the team default to definition ___, because: __________________
-- 5. Limitation: this doesn't handle refunds (no refunds table in the
--    dataset). In a real business, definition D would further deduct refunds,
--    widening the spread.
-- =====================================================================

-- =====================================================================
-- 07_query_optimization.sql — query optimization: three real cases
-- =====================================================================
-- How to use: each case has a [SLOW] and a [FAST] version. Run
-- EXPLAIN (ANALYZE, BUFFERS) on each and save the before/after output as
-- screenshots in docs/.
--
-- ⚠️ Before experimenting, always run:
--     ANALYZE;
--   With stale statistics, the planner makes decisions on wrong row
--   estimates and every plan difference you observe may be fake.
--
-- ⚠️ Before each measurement, mitigate cache effects, or run 3 times and
--   take the stable value. The first run is cold cache, the second is warm;
--   a 10x difference is normal. Claiming "I optimized 10x" from a cold-vs-warm
--   comparison will be exposed on the spot.
-- =====================================================================

SET search_path TO raw, public;
\timing on


-- ═════════════════════════════════════════════════════════════════════
-- Case 1: correlated subquery → window function
-- ═════════════════════════════════════════════════════════════════════
-- Business question: find the top 3 sellers by average price in each category.
--
-- [SLOW] ranks with a correlated subquery.
-- Problem: every outer row triggers the inner query (N+1 pattern),
--          complexity O(n²). Double the data, quadruple the time.

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
WITH seller_cat AS (
    SELECT
        p.product_category_name AS category,
        i.seller_id,
        avg(i.price)            AS avg_price
    FROM order_items i
    JOIN products   p ON p.product_id = i.product_id
    WHERE p.product_category_name IS NOT NULL
    GROUP BY 1, 2
)
SELECT s.category, s.seller_id, s.avg_price
FROM seller_cat s
WHERE (
    -- 🐌 rescans all sellers in the same category for every row
    SELECT count(*)
    FROM seller_cat s2
    WHERE s2.category  = s.category
      AND s2.avg_price > s.avg_price
) < 3
ORDER BY s.category, s.avg_price DESC;


-- [FAST] window function, ranking in a single pass.
-- Complexity O(n log n) (sort-dominated), and scans the base table once.

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
WITH seller_cat AS (
    SELECT
        p.product_category_name AS category,
        i.seller_id,
        avg(i.price)            AS avg_price
    FROM order_items i
    JOIN products   p ON p.product_id = i.product_id
    WHERE p.product_category_name IS NOT NULL
    GROUP BY 1, 2
),
ranked AS (
    SELECT
        *,
        -- ⚡ one window computation ranks every group
        row_number() OVER (PARTITION BY category ORDER BY avg_price DESC) AS rn
    FROM seller_cat
)
SELECT category, seller_id, avg_price
FROM ranked
WHERE rn <= 3
ORDER BY category, avg_price DESC;

-- 📌 The causal chain to make clear when discussing this:
-- "In the plan, the slow version has a SubPlan node with loops = the outer
--  row count — direct evidence of N+1. The window-function version becomes
--  a single WindowAgg, loops=1. Runtime drops from X ms to Y ms. The point
--  isn't 'window functions are faster' but 'the repeated per-row scan was eliminated.'"


-- ═════════════════════════════════════════════════════════════════════
-- Case 2: wrapping a column in a function kills the index
-- ═════════════════════════════════════════════════════════════════════
-- Business question: count orders in March 2018.
--
-- [SLOW] wraps a function around the indexed column.
-- The index stores the value of order_purchase_timestamp, not of
-- to_char(...), so the B-tree can't locate — full table scan only.

EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*)
FROM orders
WHERE to_char(order_purchase_timestamp, 'YYYY-MM') = '2018-03';   -- 🐌 index dead

-- Same problem, another common form
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*)
FROM orders
WHERE date_trunc('month', order_purchase_timestamp) = '2018-03-01';  -- 🐌


-- [FAST] rewrite as a range (sargable) condition so the index can be used.
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*)
FROM orders
WHERE order_purchase_timestamp >= '2018-03-01'
  AND order_purchase_timestamp <  '2018-04-01';                   -- ⚡ Index Scan

-- Note the boundary style: use >= and < rather than BETWEEN.
-- BETWEEN '2018-03-01' AND '2018-03-31' misses every order after 00:00 on
-- March 31 — a silent data-loss bug. A day lost per month, ~3% annualized.

-- [Option 3] If the business truly must query by date_trunc, build an
-- expression index. But weigh it: another index = more write cost and storage.
-- CREATE INDEX idx_orders_month
--     ON orders (date_trunc('month', order_purchase_timestamp));


-- ═════════════════════════════════════════════════════════════════════
-- Case 3: filter after join → filter before join (predicate pushdown)
-- ═════════════════════════════════════════════════════════════════════
-- Business question: category GMV for delivered orders in Q1 2018.
--
-- [SLOW] joins all tables first, then filters.
-- The intermediate result has 110k rows; 90% is discarded after the join —
-- wasted work.
-- (Modern planners sometimes push this down automatically, sometimes not —
--  especially with OUTER JOINs or when the filter spans multiple tables.
--  Don't count on it to save you.)

EXPLAIN (ANALYZE, BUFFERS)
SELECT
    p.product_category_name,
    sum(i.price + i.freight_value) AS gmv,
    count(DISTINCT o.order_id)     AS orders
FROM order_items i
JOIN orders   o ON o.order_id   = i.order_id
JOIN products p ON p.product_id = i.product_id
JOIN customers c ON c.customer_id = o.customer_id
WHERE o.order_status = 'delivered'
  AND o.order_purchase_timestamp >= '2018-01-01'
  AND o.order_purchase_timestamp <  '2018-04-01'
GROUP BY 1
ORDER BY gmv DESC
LIMIT 10;


-- [FAST] shrink the order set in a CTE first, then join line items.
-- Also: the customers table is never used in this query (not in SELECT or
-- WHERE) — a leftover redundant join. Such "zombie joins" are extremely
-- common in real codebases.

EXPLAIN (ANALYZE, BUFFERS)
WITH target_orders AS MATERIALIZED (
    -- MATERIALIZED forces this small result set to compute first,
    -- preventing the planner from inlining the CTE back into the slow shape
    SELECT order_id
    FROM orders
    WHERE order_status = 'delivered'
      AND order_purchase_timestamp >= '2018-01-01'
      AND order_purchase_timestamp <  '2018-04-01'
)
SELECT
    p.product_category_name,
    sum(i.price + i.freight_value) AS gmv,
    count(DISTINCT i.order_id)     AS orders
FROM target_orders t
JOIN order_items i ON i.order_id   = t.order_id
JOIN products    p ON p.product_id = i.product_id
GROUP BY 1
ORDER BY gmv DESC
LIMIT 10;

-- 📌 How to present this case:
-- "I look at actual rows on each plan node. The slow version still has 110k
--  rows after the Hash Join, dropping to 10k after the filter — so 90% of the
--  join work is wasted. Pushing the filter before the join shrinks the
--  intermediate result by an order of magnitude. I also removed an unused
--  customers join — the kind of redundant join that's very common in
--  long-lived reporting SQL."


-- ═════════════════════════════════════════════════════════════════════
-- Appendix: a template for recording optimization experiments
-- ═════════════════════════════════════════════════════════════════════
-- Reporting only "from X s to Y s" isn't enough; the interviewer will ask
-- "why." Record each case with this structure and you can withstand follow-ups:
--
--   1. Symptom   : which query is slow, and how slow
--   2. Evidence  : which node is the bottleneck (look at actual time and rows)
--   3. Root cause: why (N+1 / dead index / oversized intermediate / bad estimate)
--   4. Fix       : what to change, and why it addresses point 3
--   5. Result    : before/after time, scanned blocks (BUFFERS)
--   6. Cost      : what this optimization sacrificed (readability? write perf? storage?)
--
-- Point 6 scores most. Optimizations without a cost are rare; naming the cost
-- shows you're genuinely weighing trade-offs, not reciting "20 rules of SQL optimization."
--
-- ---------------------------------------------------------------------
-- Useful diagnostic queries
-- ---------------------------------------------------------------------

-- Check whether the planner's row estimates are accurate (estimate vs actual
-- off by 10x+ means the statistics have a problem).
-- In the EXPLAIN ANALYZE output, compare rows=... with actual rows=...

-- Check whether indexes are actually used
SELECT
    schemaname,
    relname       AS table_name,
    indexrelname  AS index_name,
    idx_scan      AS times_used,
    pg_size_pretty(pg_relation_size(indexrelid)) AS index_size,
    CASE WHEN idx_scan = 0
         THEN 'never used — consider dropping'
         ELSE '' END AS note
FROM pg_stat_user_indexes
WHERE schemaname = 'raw'
ORDER BY idx_scan ASC, pg_relation_size(indexrelid) DESC;

-- Check table and index space usage
SELECT
    relname AS object,
    pg_size_pretty(pg_total_relation_size(relid))   AS total_size,
    pg_size_pretty(pg_relation_size(relid))         AS table_size,
    pg_size_pretty(pg_indexes_size(relid))          AS indexes_size,
    n_live_tup                                      AS live_rows
FROM pg_stat_user_tables
WHERE schemaname = 'raw'
ORDER BY pg_total_relation_size(relid) DESC;

\timing off


-- =====================================================================
-- 📝 Conclusions
-- =====================================================================
-- Case 1 (correlated subquery → window fn): ___ ms → ___ ms, ___x faster
--   bottleneck node: ___________  root cause: ___________
--
-- Case 2 (dead index): ___ ms → ___ ms
--   plan change: Seq Scan → ___________
--   scanned blocks: ___ → ___
--
-- Case 3 (predicate pushdown): ___ ms → ___ ms
--   intermediate result: ___ rows → ___ rows
--
-- Unused index I removed: ___________, because: ___________
-- =====================================================================

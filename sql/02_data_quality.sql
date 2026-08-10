-- =====================================================================
-- 02_data_quality.sql — data-quality validation
-- =====================================================================
-- Why is this the FIRST analysis file, not the last?
--
-- Because "compute first, discover the data is broken later" is the most
-- common source of rework for an analyst. Saying in an interview "I spent
-- half a day understanding the data's traps first" says more about your
-- working habits than any pretty chart.
--
-- This file answers four questions:
--   Q1 Is the grain right (any key I assumed unique but isn't)?
--   Q2 Is the linkage complete (any orphan records)?
--   Q3 Is the time logic right (any "delivered before ordered" impossibilities)?
--   Q4 Do the amounts reconcile (line-item total vs payment total)?
-- =====================================================================

SET search_path TO raw, public;


-- ---------------------------------------------------------------------
-- Q1. Grain check: which keys are actually not unique?
-- ---------------------------------------------------------------------
-- Method: compare count(*) vs count(distinct key) for each candidate key.
-- If they differ, your assumed grain is wrong — joining on it inflates rows.

WITH grain_checks AS (
    SELECT 'customers.customer_id'      AS candidate_key,
           count(*)                     AS total_rows,
           count(DISTINCT customer_id)  AS distinct_keys
    FROM customers

    UNION ALL
    SELECT 'customers.customer_unique_id',
           count(*), count(DISTINCT customer_unique_id)
    FROM customers

    UNION ALL
    SELECT 'orders.order_id',
           count(*), count(DISTINCT order_id)
    FROM orders

    UNION ALL
    SELECT 'order_reviews.review_id',
           count(*), count(DISTINCT review_id)
    FROM order_reviews

    UNION ALL
    SELECT 'order_reviews.order_id',
           count(*), count(DISTINCT order_id)
    FROM order_reviews

    UNION ALL
    SELECT 'geolocation.zip_prefix',
           count(*), count(DISTINCT geolocation_zip_code_prefix)
    FROM geolocation
)
SELECT
    candidate_key,
    total_rows,
    distinct_keys,
    total_rows - distinct_keys AS dup_rows,
    CASE WHEN total_rows = distinct_keys
         THEN 'unique — safe to use as a join key'
         ELSE 'NOT unique — a direct join inflates rows; aggregate or add a predicate first'
    END AS verdict
FROM grain_checks
ORDER BY dup_rows DESC;

-- Expected findings:
--   customer_unique_id distinct < row count → there are repeat customers
--       (good news, but also: counting "users" by customer_id overstates)
--   review_id not unique → one review tied to multiple orders
--   geolocation zip prefix badly non-unique → never join it directly


-- ---------------------------------------------------------------------
-- Q1b. Quantifying the customer_id trap
-- ---------------------------------------------------------------------
-- The single most valuable finding in this dataset — put it in the README.

SELECT
    count(*)                                              AS customer_id_count,
    count(DISTINCT customer_unique_id)                    AS real_person_count,
    round(100.0 * (count(*) - count(DISTINCT customer_unique_id))
          / count(*), 2)                                  AS inflation_pct
FROM customers;

-- Reading: use customer_id as the user count and you overstate by inflation_pct.
-- Worse: run retention on customer_id and the repeat rate is identically 0,
-- because every person gets a brand-new ID on their second order.
-- This bug throws no error — it just quietly hands you a wrong conclusion.


-- ---------------------------------------------------------------------
-- Q2. Referential integrity: orphan records
-- ---------------------------------------------------------------------
-- Use NOT EXISTS, not NOT IN: if the subquery contains a NULL, NOT IN
-- returns an empty set — a classic silent bug.

SELECT 'orders with no customer'   AS issue, count(*) AS n
FROM orders o
WHERE NOT EXISTS (SELECT 1 FROM customers c WHERE c.customer_id = o.customer_id)

UNION ALL
SELECT 'orders with no line items', count(*)
FROM orders o
WHERE NOT EXISTS (SELECT 1 FROM order_items i WHERE i.order_id = o.order_id)

UNION ALL
SELECT 'orders with no payment', count(*)
FROM orders o
WHERE NOT EXISTS (SELECT 1 FROM order_payments p WHERE p.order_id = o.order_id)

UNION ALL
SELECT 'products with no category translation', count(*)
FROM products p
WHERE p.product_category_name IS NOT NULL
  AND NOT EXISTS (
      SELECT 1 FROM product_category_translation t
      WHERE t.product_category_name = p.product_category_name
  );

-- Key judgment: for the orders with no line items, what is their status?
-- If they're all canceled/unavailable, that's a reasonable business fact,
-- not a data problem. Telling those two apart is the analyst's job.

SELECT
    o.order_status,
    count(*) AS orders_without_items
FROM orders o
WHERE NOT EXISTS (SELECT 1 FROM order_items i WHERE i.order_id = o.order_id)
GROUP BY o.order_status
ORDER BY orders_without_items DESC;


-- ---------------------------------------------------------------------
-- Q3. Time-logic validation
-- ---------------------------------------------------------------------
-- Business rule: purchase <= approved <= shipped <= delivered.
-- Any violation is a data (or system-clock) problem that pollutes duration metrics.

SELECT
    count(*) FILTER (WHERE order_approved_at < order_purchase_timestamp)
        AS approved_before_purchase,
    count(*) FILTER (WHERE order_delivered_carrier_date < order_approved_at)
        AS shipped_before_approved,
    count(*) FILTER (WHERE order_delivered_customer_date < order_delivered_carrier_date)
        AS delivered_before_shipped,
    count(*) FILTER (WHERE order_delivered_customer_date < order_purchase_timestamp)
        AS delivered_before_purchase
FROM orders;

-- Null rate of each timestamp — the missingness pattern is a business signal
SELECT
    order_status,
    count(*) AS n,
    round(100.0 * count(*) FILTER (WHERE order_approved_at IS NULL)
          / count(*), 1) AS pct_null_approved,
    round(100.0 * count(*) FILTER (WHERE order_delivered_carrier_date IS NULL)
          / count(*), 1) AS pct_null_carrier,
    round(100.0 * count(*) FILTER (WHERE order_delivered_customer_date IS NULL)
          / count(*), 1) AS pct_null_delivered
FROM orders
GROUP BY order_status
ORDER BY n DESC;

-- Look at pct_null_delivered on the status='delivered' row. If it isn't 0,
-- the status field and the timestamps contradict each other — so which do
-- you trust in the funnel analysis? That trade-off must be stated in the README.


-- ---------------------------------------------------------------------
-- Q4. Amount consistency: line items vs payments
-- ---------------------------------------------------------------------
-- The order amount from the two sources should match. The difference is vouchers.
-- Aggregate each to order grain BEFORE joining, or order_items (many rows) x
-- order_payments (many rows) causes a Cartesian blow-up.

WITH items_amt AS (
    SELECT order_id,
           sum(price)                     AS item_price,
           sum(freight_value)             AS item_freight,
           sum(price + freight_value)     AS item_total
    FROM order_items
    GROUP BY order_id
),
pay_amt AS (
    SELECT order_id,
           sum(payment_value) AS paid_total,
           sum(payment_value) FILTER (WHERE payment_type = 'voucher') AS voucher_amt
    FROM order_payments
    GROUP BY order_id
)
SELECT
    count(*)                                                   AS orders_compared,
    count(*) FILTER (WHERE abs(i.item_total - p.paid_total) < 0.01)
                                                               AS exact_match,
    count(*) FILTER (WHERE abs(i.item_total - p.paid_total) >= 0.01)
                                                               AS mismatch,
    round(sum(i.item_total), 2)                                AS total_item_amount,
    round(sum(p.paid_total), 2)                                AS total_paid_amount,
    round(sum(p.paid_total) - sum(i.item_total), 2)            AS gap
FROM items_amt i
JOIN pay_amt   p USING (order_id);

-- What does the difference look like? Inspect the 10 largest gaps — they
-- usually point straight to the cause.
WITH items_amt AS (
    SELECT order_id, sum(price + freight_value) AS item_total
    FROM order_items GROUP BY order_id
),
pay_amt AS (
    SELECT order_id,
           sum(payment_value) AS paid_total,
           count(*)           AS n_payments,
           string_agg(DISTINCT payment_type, ',' ORDER BY payment_type) AS types
    FROM order_payments GROUP BY order_id
)
SELECT
    order_id,
    i.item_total,
    p.paid_total,
    round(p.paid_total - i.item_total, 2) AS diff,
    p.n_payments,
    p.types
FROM items_amt i
JOIN pay_amt   p USING (order_id)
WHERE abs(i.item_total - p.paid_total) >= 0.01
ORDER BY abs(i.item_total - p.paid_total) DESC
LIMIT 10;


-- =====================================================================
-- 📝 Conclusions (fill in before interviews)
-- =====================================================================
-- Finding 1: __________________________________
--   Impact:  ______________________________
--   Handling:__________________________
--
-- Finding 2: __________________________________
--   Impact:  ______________________________
--   Handling:__________________________
--
-- Finding 3: __________________________________
--   Impact:  ______________________________
--   Handling:__________________________
-- =====================================================================

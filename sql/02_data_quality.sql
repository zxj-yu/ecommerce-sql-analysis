-- =====================================================================
-- 02_data_quality.sql — 数据质量校验
-- =====================================================================
-- 为什么这是第一个分析文件，而不是最后一个？
--
-- 因为「先算数、再发现数据有问题」是分析师最常见的返工来源。
-- 面试时说「我先花了半天摸清数据的坑」，比说「我做了个漂亮的图」
-- 更能体现职业习惯。
--
-- 本文件回答四个问题：
--   Q1 粒度对不对（有没有我以为唯一但其实不唯一的键）
--   Q2 关联完不完整（有没有孤儿记录）
--   Q3 时间逻辑对不对（有没有"签收早于下单"这种不可能事件）
--   Q4 金额对不对（明细金额和支付金额能不能对上）
-- =====================================================================

SET search_path TO raw, public;


-- ---------------------------------------------------------------------
-- Q1. 粒度校验：哪些键其实不唯一？
-- ---------------------------------------------------------------------
-- 手法：对每个候选键做 count(*) vs count(distinct key) 的对比。
-- 如果不等，说明你以为的粒度是错的 —— 用它 join 会造成行数膨胀。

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
         THEN '唯一 — 可安全用作 join key'
         ELSE '不唯一 — 直接 join 会膨胀，必须先聚合或加限定条件'
    END AS verdict
FROM grain_checks
ORDER BY dup_rows DESC;

-- 预期发现：
--   customer_unique_id 的 distinct 数 < 行数 → 有回头客（这是好事，
--       但也说明：算「用户数」时用 customer_id 会高估）
--   review_id 不唯一 → 同一条评价关联了多个订单
--   geolocation zip 前缀严重不唯一 → 千万别直接 join


-- ---------------------------------------------------------------------
-- Q1b. customer_id 陷阱的量化
-- ---------------------------------------------------------------------
-- 这是整个数据集最值钱的一个发现，一定要写进 README。

SELECT
    count(*)                                              AS customer_id_count,
    count(DISTINCT customer_unique_id)                    AS real_person_count,
    round(100.0 * (count(*) - count(DISTINCT customer_unique_id))
          / count(*), 2)                                  AS inflation_pct
FROM customers;

-- 解读：如果你用 customer_id 当用户数，会高估 inflation_pct 个百分点。
-- 更严重的是：用 customer_id 做留存分析，复购率会恒等于 0，
-- 因为每个人下第二单时拿到的是一个全新的 ID。
-- 这个 bug 不会报错，只会安静地给你一个错误结论。


-- ---------------------------------------------------------------------
-- Q2. 关联完整性：孤儿记录
-- ---------------------------------------------------------------------
-- 用 NOT EXISTS 而不是 NOT IN：
-- NOT IN 遇到子查询里有 NULL 时会返回空集，是经典静默 bug。

SELECT '订单无对应客户'      AS issue, count(*) AS n
FROM orders o
WHERE NOT EXISTS (SELECT 1 FROM customers c WHERE c.customer_id = o.customer_id)

UNION ALL
SELECT '订单无商品明细', count(*)
FROM orders o
WHERE NOT EXISTS (SELECT 1 FROM order_items i WHERE i.order_id = o.order_id)

UNION ALL
SELECT '订单无支付记录', count(*)
FROM orders o
WHERE NOT EXISTS (SELECT 1 FROM order_payments p WHERE p.order_id = o.order_id)

UNION ALL
SELECT '商品品类无翻译', count(*)
FROM products p
WHERE p.product_category_name IS NOT NULL
  AND NOT EXISTS (
      SELECT 1 FROM product_category_translation t
      WHERE t.product_category_name = p.product_category_name
  );

-- 关键判断：「订单无商品明细」的那些订单，状态是什么？
-- 如果全是 canceled/unavailable，那是合理的业务现象，不是数据问题。
-- 分不清这两者，是初级和资深的差别。

SELECT
    o.order_status,
    count(*) AS orders_without_items
FROM orders o
WHERE NOT EXISTS (SELECT 1 FROM order_items i WHERE i.order_id = o.order_id)
GROUP BY o.order_status
ORDER BY orders_without_items DESC;


-- ---------------------------------------------------------------------
-- Q3. 时间逻辑校验
-- ---------------------------------------------------------------------
-- 业务上，时间戳必须满足：下单 ≤ 支付 ≤ 发货 ≤ 签收
-- 任何违反都是数据问题（或系统时钟问题），会直接污染时长类指标。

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

-- 各时间戳的缺失率 —— 缺失模式本身是业务信号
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

-- 注意看 status='delivered' 那一行的 pct_null_delivered。
-- 如果它不是 0，说明「状态字段」和「时间戳」互相矛盾 ——
-- 那你在漏斗分析里到底信哪个？这个取舍必须在 README 里说明。


-- ---------------------------------------------------------------------
-- Q4. 金额一致性：明细 vs 支付
-- ---------------------------------------------------------------------
-- 两个来源算出来的订单金额应该相等。不等的部分，是优惠券。
-- 注意这里必须先各自聚合到订单粒度再 join，
-- 否则 order_items（多行）× order_payments（多行）会笛卡尔膨胀。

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

-- 差额的分布长什么样？看看差额最大的 10 单，通常能定位到具体原因。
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
-- 📝 结论写在这里（面试前务必填完）
-- =====================================================================
-- 发现 1：__________________________________
--   影响：______________________________
--   我的处理：__________________________
--
-- 发现 2：__________________________________
--   影响：______________________________
--   我的处理：__________________________
--
-- 发现 3：__________________________________
--   影响：______________________________
--   我的处理：__________________________
-- =====================================================================

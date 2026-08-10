-- =====================================================================
-- 07_query_optimization.sql — 查询优化：三个真实案例
-- =====================================================================
-- 使用方法：每个案例都有【慢版本】和【快版本】。
-- 依次执行 EXPLAIN (ANALYZE, BUFFERS)，把两次的输出截图存进 docs/。
--
-- ⚠️ 做实验前必须先跑：
--     ANALYZE;
--   统计信息过期的话，优化器还在用错误的行数估计做决策，
--   你观察到的一切执行计划差异都可能是假的。
--
-- ⚠️ 每次测量前清一下缓存影响，或者连续跑 3 次取稳定值。
--   第一次跑是冷缓存，第二次是热缓存，差 10 倍很正常，
--   拿冷热对比去说"我优化了 10 倍"会被面试官当场戳穿。
-- =====================================================================

SET search_path TO raw, public;
\timing on


-- ═════════════════════════════════════════════════════════════════════
-- 案例 1：相关子查询 → 窗口函数
-- ═════════════════════════════════════════════════════════════════════
-- 业务问题：找出每个品类里客单价最高的 3 个卖家。
--
-- 【慢版本】用相关子查询做排名。
-- 问题：外层每一行都要触发一次内层查询（N+1 模式），
--       复杂度 O(n²)。数据量翻倍，耗时翻四倍。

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
    -- 🐌 对每一行都重新扫一遍同品类的所有卖家
    SELECT count(*)
    FROM seller_cat s2
    WHERE s2.category  = s.category
      AND s2.avg_price > s.avg_price
) < 3
ORDER BY s.category, s.avg_price DESC;


-- 【快版本】用窗口函数，一次扫描完成排名。
-- 复杂度 O(n log n)（排序主导），且只扫一遍基表。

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
        -- ⚡ 一次 window 计算搞定所有分组的排名
        row_number() OVER (PARTITION BY category ORDER BY avg_price DESC) AS rn
    FROM seller_cat
)
SELECT category, seller_id, avg_price
FROM ranked
WHERE rn <= 3
ORDER BY category, avg_price DESC;

-- 📌 讲这个案例时要说清楚的因果链：
-- "执行计划里，慢版本出现了 SubPlan 节点，loops 数等于外层行数 ——
--   这就是 N+1 的直接证据。窗口函数版本变成了单次 WindowAgg，
--   loops=1。执行时间从 X ms 降到 Y ms。
--   关键不是'窗口函数更快'，而是'消除了每行触发的重复扫描'。"


-- ═════════════════════════════════════════════════════════════════════
-- 案例 2：函数包裹列 → 索引失效
-- ═════════════════════════════════════════════════════════════════════
-- 业务问题：统计 2018 年 3 月的订单数。
--
-- 【慢版本】在索引列上套函数。
-- 索引存的是 order_purchase_timestamp 的值，不是 to_char(...) 的值，
-- 所以 B-tree 无法用于定位 —— 只能全表扫描。

EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*)
FROM orders
WHERE to_char(order_purchase_timestamp, 'YYYY-MM') = '2018-03';   -- 🐌 索引失效

-- 同样的问题，另一种常见写法
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*)
FROM orders
WHERE date_trunc('month', order_purchase_timestamp) = '2018-03-01';  -- 🐌


-- 【快版本】改写成范围条件（sargable），让索引能用上。
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*)
FROM orders
WHERE order_purchase_timestamp >= '2018-03-01'
  AND order_purchase_timestamp <  '2018-04-01';                   -- ⚡ Index Scan

-- 注意边界写法：用 >= 和 < 而不是 BETWEEN。
-- BETWEEN '2018-03-01' AND '2018-03-31' 会漏掉 3 月 31 日当天
-- 00:00:00 之后的所有订单 —— 这是个静默的数据丢失 bug，
-- 一个月少算一天，年化下来能差 3%。

-- 【方案三】如果业务上确实必须按 date_trunc 查，
-- 可以建表达式索引。但要权衡：多一个索引 = 多一份写入成本和存储。
-- CREATE INDEX idx_orders_month
--     ON orders (date_trunc('month', order_purchase_timestamp));


-- ═════════════════════════════════════════════════════════════════════
-- 案例 3：join 后过滤 → 过滤后 join（谓词下推）
-- ═════════════════════════════════════════════════════════════════════
-- 业务问题：2018 年 Q1、已签收订单的品类 GMV。
--
-- 【慢版本】先把所有表 join 起来，再过滤。
-- 中间结果集有 11 万行，join 完再扔掉 90%，白做了大量工作。
-- （现代优化器有时能自动下推，有时不能 —— 尤其是遇到 OUTER JOIN、
--   或过滤条件涉及多表时。不要指望它总能救你。）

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


-- 【快版本】先在 CTE 里把订单集缩小，再 join 明细。
-- 另外：customers 表在这个查询里根本没被用到（既不在 SELECT 也不在 WHERE），
-- 它是历史遗留的多余 join —— 这类"僵尸 join"在真实代码库里极其常见。

EXPLAIN (ANALYZE, BUFFERS)
WITH target_orders AS MATERIALIZED (
    -- MATERIALIZED 强制先算出这个小结果集，
    -- 防止优化器把 CTE 内联回去、退化成慢版本的形态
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

-- 📌 这个案例的讲法：
-- "我先看 EXPLAIN 里各节点的 actual rows。慢版本在 Hash Join 之后
--   还有 11 万行，过滤之后只剩 1 万行 —— 说明 90% 的 join 工作是浪费的。
--   把过滤下推到 join 之前，中间结果集缩小一个数量级。
--   另外我删掉了一个完全没用到的 customers join，
--   这种冗余 join 在长期迭代的报表 SQL 里非常常见。"


-- ═════════════════════════════════════════════════════════════════════
-- 附：优化实验的记录模板
-- ═════════════════════════════════════════════════════════════════════
-- 只报"从 X 秒到 Y 秒"是不够的，面试官会追问"为什么"。
-- 每个案例按这个结构记录，你就能扛住追问：
--
--   1. 现象     ：哪个查询慢，慢到什么程度
--   2. 证据     ：EXPLAIN 里的哪个节点是瓶颈（看 actual time 和 rows）
--   3. 归因     ：为什么会这样（N+1 / 索引失效 / 中间集过大 / 估算偏差）
--   4. 方案     ：怎么改，以及为什么这么改能解决第 3 点
--   5. 结果     ：前后耗时、扫描块数（BUFFERS）的对比
--   6. 代价     ：这个优化牺牲了什么（可读性？写入性能？存储？）
--
-- 第 6 点最加分。没有代价的优化很少见，能说出代价说明你真的在权衡，
-- 而不是背了几条"SQL 优化 20 条军规"。
--
-- ---------------------------------------------------------------------
-- 有用的诊断查询
-- ---------------------------------------------------------------------

-- 看优化器的行数估计准不准（估计和实际差 10 倍以上，说明统计信息有问题）
-- 在 EXPLAIN ANALYZE 输出里对比 rows=... 和 actual rows=...

-- 看索引有没有被真正用上
SELECT
    schemaname,
    relname       AS table_name,
    indexrelname  AS index_name,
    idx_scan      AS times_used,
    pg_size_pretty(pg_relation_size(indexrelid)) AS index_size,
    CASE WHEN idx_scan = 0
         THEN '⚠️ 从未被使用 — 考虑删除'
         ELSE '' END AS note
FROM pg_stat_user_indexes
WHERE schemaname = 'raw'
ORDER BY idx_scan ASC, pg_relation_size(indexrelid) DESC;

-- 看表和索引的空间占用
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
-- 📝 结论写在这里
-- =====================================================================
-- 案例 1（相关子查询→窗口函数）：___ ms → ___ ms，提升 ___ 倍
--   瓶颈节点：___________  归因：___________
--
-- 案例 2（索引失效）：___ ms → ___ ms
--   计划变化：Seq Scan → ___________
--   扫描块数：___ → ___
--
-- 案例 3（谓词下推）：___ ms → ___ ms
--   中间结果集：___ 行 → ___ 行
--
-- 我删除的无用索引：___________，理由：___________
-- =====================================================================

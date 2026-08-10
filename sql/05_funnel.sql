-- =====================================================================
-- 05_funnel.sql — 订单履约漏斗（带时间窗约束）
-- =====================================================================
-- 漏斗：下单 → 支付通过 → 交付物流 → 客户签收
--
-- 面试常问："漏斗不就是几个 count 吗，有什么难的？"
-- 难点在这三个地方：
--
--   难点 1：状态字段和时间戳互相矛盾时，信哪个？
--   难点 2：还在途中的订单，不是流失。怎么区分"未完成"和"已失败"？
--   难点 3：漏斗要不要加时间窗？（"7 天内签收"vs"最终签收"是两个指标）
--
-- 会做"无条件漏斗"的人很多，会主动处理右删失（right censoring）的人很少。
-- =====================================================================

SET search_path TO raw, public;


-- ---------------------------------------------------------------------
-- 难点 1 的实证：状态 vs 时间戳的矛盾
-- ---------------------------------------------------------------------
-- 先量化矛盾有多严重，再决定信哪个。不量化就选，是拍脑袋。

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
        THEN '⚠️ 状态说已送达，但没有签收时间'
        WHEN order_status <> 'delivered'
         AND count(*) FILTER (WHERE order_delivered_customer_date IS NOT NULL) > 0
        THEN '⚠️ 状态说未送达，但有签收时间'
        ELSE 'OK'
    END AS conflict
FROM orders
GROUP BY order_status
ORDER BY n DESC;

-- 我的决策：**以时间戳为准**。
-- 理由：状态字段是可被人工修改的运营态字段，时间戳是系统事件的产物。
-- 但这个决策要写进 README，因为换个人可能会做相反的选择，
-- 两份报告的"签收率"就会对不上 —— 这正是口径文档存在的意义。


-- ---------------------------------------------------------------------
-- 漏斗主体：无时间窗版本（"最终转化"）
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
    -- 剔除数据集头尾不完整的月份，避免尾部订单被误判为"未完成"
    WHERE order_purchase_timestamp >= '2017-01-01'
      AND order_purchase_timestamp <  '2018-08-01'
),
flags AS (
    SELECT
        *,
        -- 每一步都要求前一步已完成（时间戳单调），
        -- 否则会出现"没支付却已签收"这种漏斗逻辑漏洞
        (t_approved  IS NOT NULL AND t_approved  >= t_purchase) AS did_approve,
        (t_carrier   IS NOT NULL AND t_carrier   >= t_purchase) AS did_ship,
        (t_delivered IS NOT NULL AND t_delivered >= t_purchase) AS did_deliver
    FROM base
),
funnel AS (
    SELECT 1 AS step_no, '① 下单'     AS step, count(*) AS users FROM flags
    UNION ALL
    SELECT 2, '② 支付通过', count(*) FROM flags WHERE did_approve
    UNION ALL
    SELECT 3, '③ 交付物流', count(*) FROM flags WHERE did_approve AND did_ship
    UNION ALL
    SELECT 4, '④ 客户签收', count(*) FROM flags WHERE did_approve AND did_ship AND did_deliver
)
SELECT
    step,
    users,
    -- 相对上一步的转化率
    round(100.0 * users / NULLIF(lag(users) OVER (ORDER BY step_no), 0), 2)
        AS step_conv_pct,
    -- 相对首步的整体转化率
    round(100.0 * users / first_value(users) OVER (ORDER BY step_no), 2)
        AS overall_conv_pct,
    -- 本步流失人数
    lag(users) OVER (ORDER BY step_no) - users AS dropped
FROM funnel
ORDER BY step_no;


-- ---------------------------------------------------------------------
-- ⭐ 难点 3：带时间窗的漏斗
-- ---------------------------------------------------------------------
-- "最终签收率 96%" 和 "15 天内签收率 62%" 是完全不同的业务故事。
-- 前者说明履约最终能完成，后者说明用户体验很差。
-- 只报前者，等于掩盖问题。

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
    w.window_days AS "时间窗(天)",
    count(*)      AS "订单数",
    round(100.0 * count(*) FILTER (
        WHERE b.t_approved IS NOT NULL
          AND b.t_approved <= b.t_purchase + (w.window_days || ' day')::interval
    ) / count(*), 2) AS "支付通过率%",
    round(100.0 * count(*) FILTER (
        WHERE b.t_carrier IS NOT NULL
          AND b.t_carrier <= b.t_purchase + (w.window_days || ' day')::interval
    ) / count(*), 2) AS "发货率%",
    round(100.0 * count(*) FILTER (
        WHERE b.t_delivered IS NOT NULL
          AND b.t_delivered <= b.t_purchase + (w.window_days || ' day')::interval
    ) / count(*), 2) AS "签收率%"
FROM base b
CROSS JOIN windows w
GROUP BY w.window_days
ORDER BY w.window_days;

-- 👉 这张表放进 README，配一句话：
--    "最终签收率 X%，但 7 天内签收率只有 Y% —— 履约最终能完成，
--      但用户平均要等 Z 天。这是一个体验问题，不是履约能力问题。"


-- ---------------------------------------------------------------------
-- 各环节耗时分布
-- ---------------------------------------------------------------------
-- 只看均值会被极端值带偏，必须看分位数。
-- p50 讲典型体验，p95 讲最差体验 —— 后者才是投诉的来源。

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
      -- 剔除时间戳倒挂的脏数据（02 里已量化过）
      AND order_approved_at            >= order_purchase_timestamp
      AND order_delivered_carrier_date >= order_approved_at
      AND order_delivered_customer_date>= order_delivered_carrier_date
)
SELECT
    '支付耗时(小时)' AS stage,
    round(percentile_cont(0.50) WITHIN GROUP (ORDER BY h_to_approve)::numeric, 2) AS p50,
    round(percentile_cont(0.90) WITHIN GROUP (ORDER BY h_to_approve)::numeric, 2) AS p90,
    round(percentile_cont(0.95) WITHIN GROUP (ORDER BY h_to_approve)::numeric, 2) AS p95,
    round(avg(h_to_approve)::numeric, 2)                                          AS mean
FROM durations
UNION ALL
SELECT '备货发货(天)',
    round(percentile_cont(0.50) WITHIN GROUP (ORDER BY d_to_ship)::numeric, 2),
    round(percentile_cont(0.90) WITHIN GROUP (ORDER BY d_to_ship)::numeric, 2),
    round(percentile_cont(0.95) WITHIN GROUP (ORDER BY d_to_ship)::numeric, 2),
    round(avg(d_to_ship)::numeric, 2)
FROM durations
UNION ALL
SELECT '物流在途(天)',
    round(percentile_cont(0.50) WITHIN GROUP (ORDER BY d_in_transit)::numeric, 2),
    round(percentile_cont(0.90) WITHIN GROUP (ORDER BY d_in_transit)::numeric, 2),
    round(percentile_cont(0.95) WITHIN GROUP (ORDER BY d_in_transit)::numeric, 2),
    round(avg(d_in_transit)::numeric, 2)
FROM durations
UNION ALL
SELECT '端到端(天)',
    round(percentile_cont(0.50) WITHIN GROUP (ORDER BY d_total)::numeric, 2),
    round(percentile_cont(0.90) WITHIN GROUP (ORDER BY d_total)::numeric, 2),
    round(percentile_cont(0.95) WITHIN GROUP (ORDER BY d_total)::numeric, 2),
    round(avg(d_total)::numeric, 2)
FROM durations
UNION ALL
SELECT '相对承诺(天,负=提前)',
    round(percentile_cont(0.50) WITHIN GROUP (ORDER BY d_vs_promise)::numeric, 2),
    round(percentile_cont(0.90) WITHIN GROUP (ORDER BY d_vs_promise)::numeric, 2),
    round(percentile_cont(0.95) WITHIN GROUP (ORDER BY d_vs_promise)::numeric, 2),
    round(avg(d_vs_promise)::numeric, 2)
FROM durations;

-- 看"相对承诺"那一行：p50 如果是很大的负数，说明平台的承诺时间刻意留了
-- 很大缓冲。这是个有意思的运营发现 —— 保守承诺能提升准时率指标，
-- 但也可能因为"显示要等 30 天"而在下单环节就流失了用户。


-- ---------------------------------------------------------------------
-- 履约延迟 → 差评：漏斗和满意度的关联
-- ---------------------------------------------------------------------
-- 这一步把"运营指标"和"用户体验"连起来，是分析师价值的体现。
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
    -- ⚠️ order_reviews 一个订单可能多条评价，先去重到订单粒度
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
        WHEN days_late <= -10 THEN 'a. 提前10天以上'
        WHEN days_late <   0  THEN 'b. 提前送达'
        WHEN days_late =   0  THEN 'c. 准时'
        WHEN days_late <=  3  THEN 'd. 延迟1-3天'
        WHEN days_late <=  7  THEN 'e. 延迟4-7天'
        ELSE                       'f. 延迟7天以上'
    END                                        AS delivery_bucket,
    count(*)                                   AS orders,
    round(avg(review_score)::numeric, 3)       AS avg_score,
    round(100.0 * count(*) FILTER (WHERE review_score <= 2) / count(*), 2)
                                               AS bad_review_pct
FROM joined
GROUP BY 1
ORDER BY 1;

-- 预期能看到非常陡峭的下降：一旦延迟，差评率会几倍增长。
-- 这就是一条能直接给业务的结论：
-- "把延迟率降低 1pp，预计能减少 N 条差评。"


-- =====================================================================
-- 📝 结论写在这里
-- =====================================================================
-- 1. 最终签收率 ____%，但 7 天内签收率仅 ____%
-- 2. 最大流失环节是：__________，流失 ____ 单
-- 3. 端到端时长 p50 = ___ 天，p95 = ___ 天
-- 4. 延迟 7 天以上的订单，差评率是准时订单的 ___ 倍
-- 5. 关键取舍：状态字段与时间戳矛盾时我选择信 ______，理由 ______
-- 6. 局限性：
--    - 无浏览/加购数据，无法做"访问→下单"的前半段漏斗
--    - 剔除了 2018-08 之后的订单以避免右删失，会略微低估近期表现
-- =====================================================================

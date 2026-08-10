-- =====================================================================
-- 03_gmv_definitions.sql — 指标口径：一个 "GMV" 的四种算法
-- =====================================================================
-- ⭐ 这是整个项目最该重点讲的一节。
--
-- 场景：老板问「上个月 GMV 多少？」
-- 如果你直接 sum 一下报个数，你就是个取数工具人。
-- 资深分析师会先反问三个问题：
--
--   1. 取消的订单算不算？
--   2. 运费算不算？
--   3. 用户用优惠券抵掉的部分算不算？
--
-- 这三个问题的答案组合起来，能让同一个"GMV"差出 10%+。
-- 更糟的是：如果财务用口径 A、运营用口径 B、老板看的报表用口径 C，
-- 三个人开会时会吵一小时，还以为是对方算错了。
--
-- 本文件的做法：不选一个"正确答案"，而是把四种口径全部实现，
-- 量化差异，并说明每种口径服务于什么决策。
-- =====================================================================

SET search_path TO raw, public;


-- ---------------------------------------------------------------------
-- 口径定义
-- ---------------------------------------------------------------------
--
-- | 口径 | 中文名     | 含取消单 | 含运费 | 扣优惠券 | 服务于             |
-- |------|-----------|---------|-------|---------|-------------------|
-- | A    | 总成交额   | ✅      | ✅    | ❌      | 平台规模对外宣传      |
-- | B    | 有效成交额 | ❌      | ✅    | ❌      | 运营考核（默认口径）   |
-- | C    | 商品成交额 | ❌      | ❌    | ❌      | 品类/选品分析        |
-- | D    | 实收金额   | ❌      | ✅    | ✅      | 财务对账、现金流      |
--
-- 关键认知：**没有哪个是"对"的**。选哪个取决于这个数字要拿去做什么决策。
-- 面试时被问"你觉得哪个对"，正确答案是反问"这个数字用来干什么"。


-- ---------------------------------------------------------------------
-- 指标层：一次算出所有口径
-- ---------------------------------------------------------------------
-- 工程上的关键点：把口径写成一个可复用的视图，而不是散落在各个查询里。
-- 这样口径变更时只改一处，所有下游报表自动一致。
-- 这就是 dbt / 指标平台在解决的问题，用纯 SQL 也能表达出这个思想。

CREATE OR REPLACE VIEW v_order_gmv AS
WITH item_agg AS (
    -- 先聚合到订单粒度，避免后面与支付表 join 时膨胀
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

    -- 是否为"有效订单"：口径 B/C/D 都要排除这两种状态
    (o.order_status NOT IN ('canceled', 'unavailable'))   AS is_valid_order,

    COALESCE(i.goods_amount,   0) AS goods_amount,
    COALESCE(i.freight_amount, 0) AS freight_amount,
    COALESCE(p.paid_amount,    0) AS paid_amount,
    COALESCE(p.voucher_amount, 0) AS voucher_amount,
    COALESCE(i.item_count,     0) AS item_count,

    -- ---- 四种 GMV 口径 ----
    -- 口径 A：总成交额（含取消、含运费）
    COALESCE(i.goods_amount, 0) + COALESCE(i.freight_amount, 0)
        AS gmv_a_gross,

    -- 口径 B：有效成交额（排除取消、含运费）
    CASE WHEN o.order_status NOT IN ('canceled', 'unavailable')
         THEN COALESCE(i.goods_amount, 0) + COALESCE(i.freight_amount, 0)
         ELSE 0 END
        AS gmv_b_valid,

    -- 口径 C：商品成交额（排除取消、不含运费）
    CASE WHEN o.order_status NOT IN ('canceled', 'unavailable')
         THEN COALESCE(i.goods_amount, 0)
         ELSE 0 END
        AS gmv_c_goods,

    -- 口径 D：实收金额（排除取消、扣除优惠券）
    CASE WHEN o.order_status NOT IN ('canceled', 'unavailable')
         THEN COALESCE(p.paid_amount, 0) - COALESCE(p.voucher_amount, 0)
         ELSE 0 END
        AS gmv_d_cash

FROM orders o
LEFT JOIN item_agg i ON i.order_id = o.order_id
LEFT JOIN pay_agg  p ON p.order_id = o.order_id;

-- 为什么用 LEFT JOIN 而不是 INNER JOIN？
-- 因为取消的订单可能没有明细/支付记录。用 INNER JOIN 会把它们悄悄丢掉，
-- 那样口径 A（本应含取消单）就名不副实了。
-- 这种"join 类型选择改变了指标定义"的情况，非常值得在面试里讲。


-- ---------------------------------------------------------------------
-- 分析 1：四种口径的总量差异
-- ---------------------------------------------------------------------
SELECT
    round(sum(gmv_a_gross), 2)  AS "A_总成交额",
    round(sum(gmv_b_valid), 2)  AS "B_有效成交额",
    round(sum(gmv_c_goods), 2)  AS "C_商品成交额",
    round(sum(gmv_d_cash),  2)  AS "D_实收金额",

    -- 以 B 为基准的相对偏差
    round(100.0 * (sum(gmv_a_gross) - sum(gmv_b_valid)) / sum(gmv_b_valid), 2)
        AS "A_vs_B_pct",
    round(100.0 * (sum(gmv_c_goods) - sum(gmv_b_valid)) / sum(gmv_b_valid), 2)
        AS "C_vs_B_pct",
    round(100.0 * (sum(gmv_d_cash)  - sum(gmv_b_valid)) / sum(gmv_b_valid), 2)
        AS "D_vs_B_pct"
FROM v_order_gmv;

-- 👉 把这个结果截图放进 README。
--    "同一个 GMV，四种合理口径，差异达 X%" —— 这句话本身就是一个卖点。


-- ---------------------------------------------------------------------
-- 分析 2：差异的来源拆解
-- ---------------------------------------------------------------------
-- 光说"差了 X%"不够，要能说清这 X% 是由什么构成的。
SELECT
    '取消/不可用订单金额' AS component,
    round(sum(gmv_a_gross) FILTER (WHERE NOT is_valid_order), 2) AS amount,
    count(*) FILTER (WHERE NOT is_valid_order)                   AS order_cnt
FROM v_order_gmv

UNION ALL
SELECT '运费总额（有效单）',
       round(sum(freight_amount) FILTER (WHERE is_valid_order), 2),
       count(*) FILTER (WHERE is_valid_order AND freight_amount > 0)
FROM v_order_gmv

UNION ALL
SELECT '优惠券抵扣（有效单）',
       round(sum(voucher_amount) FILTER (WHERE is_valid_order), 2),
       count(*) FILTER (WHERE is_valid_order AND voucher_amount > 0)
FROM v_order_gmv;


-- ---------------------------------------------------------------------
-- 分析 3：口径差异会不会影响趋势判断？
-- ---------------------------------------------------------------------
-- ⭐ 这是最狠的一问。
-- 如果四种口径只是整体差个固定比例，那选哪个其实无所谓。
-- 但如果它们的**月度增长率**不同，那口径选择就会直接改变业务结论 ——
-- 比如"这个月增长了还是下滑了"。

WITH monthly AS (
    SELECT
        order_month,
        sum(gmv_a_gross) AS a,
        sum(gmv_b_valid) AS b,
        sum(gmv_c_goods) AS c,
        sum(gmv_d_cash)  AS d
    FROM v_order_gmv
    -- 数据集头尾月份不完整，会造成假的暴涨暴跌，必须剔除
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
    -- 最大口径分歧：同一个月，不同口径算出的增长率能差多少个百分点
    round(greatest(mom_a, mom_b, mom_c, mom_d)
        - least(mom_a, mom_b, mom_c, mom_d), 2) AS max_divergence_pp,
    -- 🚨 危险信号：有的口径说涨、有的说跌
    CASE WHEN greatest(mom_a, mom_b, mom_c, mom_d) > 0
          AND least(mom_a, mom_b, mom_c, mom_d) < 0
         THEN '⚠️ 口径分歧导致结论反向'
         ELSE '' END AS flag
FROM growth
WHERE mom_a IS NOT NULL
ORDER BY order_month;

-- 如果最后一列出现了 ⚠️，恭喜你，你拿到了一个非常有说服力的面试素材：
-- 「某月，用口径 A 算是增长的，用口径 D 算是下滑的。
--   所以我们团队必须先统一口径再讨论，否则会议就是在吵定义。」


-- ---------------------------------------------------------------------
-- 分析 4：口径对品类排名的影响
-- ---------------------------------------------------------------------
-- 含运费 vs 不含运费，会改变品类排名吗？
-- 会的 —— 重货低价品类（如家具）的运费占比高，含运费时排名会被抬高。
-- 如果选品决策基于错误口径，就会高估这类品类的价值。

WITH cat_gmv AS (
    SELECT
        COALESCE(t.product_category_name_english, p.product_category_name, '(未知)')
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
    freight_pct        AS "运费占比%",
    rank_goods_only    AS "口径C排名",
    rank_with_freight  AS "口径B排名",
    rank_goods_only - rank_with_freight AS rank_shift
FROM ranked
WHERE rank_goods_only <= 20 OR rank_with_freight <= 20
ORDER BY abs(rank_goods_only - rank_with_freight) DESC, with_freight DESC;

-- rank_shift 不为 0 的品类，就是"口径选择会改变选品决策"的实证。


-- =====================================================================
-- 📝 结论写在这里
-- =====================================================================
-- 1. 四种口径的总量差异：____%
-- 2. 差异主要来自：__________________
-- 3. 是否出现过"口径分歧导致结论反向"的月份？哪个月？______
-- 4. 我推荐团队默认使用口径 ___，理由：__________________
-- 5. 局限性：本文没有处理退款（数据集不含退款表），
--    真实业务中口径 D 还要再扣退款，差异会进一步扩大。
-- =====================================================================

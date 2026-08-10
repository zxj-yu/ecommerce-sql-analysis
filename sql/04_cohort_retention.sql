-- =====================================================================
-- 04_cohort_retention.sql — Cohort 留存分析
-- =====================================================================
-- 本文件的三个技术难点（都是面试常考点）：
--
--   难点 1：用错用户 ID → 留存率恒等于 0，且不报错
--   难点 2：没有活动的月份会从结果里消失 → 矩阵有洞，图画出来是断的
--   难点 3：cohort 的观察期长度不同 → 直接横向比较是错的
--
-- 前两个坑，90% 的人第一次写都会踩。
-- 第三个坑，能主动提出来的人非常少 —— 这是拉开差距的地方。
-- =====================================================================

SET search_path TO raw, public;


-- ---------------------------------------------------------------------
-- ⚠️ 难点 1 演示：用错 ID 的后果
-- ---------------------------------------------------------------------
-- 先跑这个，亲眼看看错误版本长什么样。这个对比放进 README 很有说服力。

-- 错误版本：用 customer_id（订单级 ID）
SELECT
    '❌ 用 customer_id' AS version,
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

-- 正确版本：用 customer_unique_id（人级 ID）
SELECT
    '✅ 用 customer_unique_id',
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

-- 错误版本的复购率会是 0.00%，因为每个 customer_id 只对应一单。
-- 这个 bug 不抛异常、不报警、SQL 语法完全正确 ——
-- 它只是安静地告诉你"我们平台没有回头客"，然后你就把这个结论汇报上去了。


-- ---------------------------------------------------------------------
-- 基础层：用户级订单事实表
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
-- 口径声明：这里排除了取消单，与 03 的口径 B 保持一致。
-- 口径必须跨文件一致，否则两份报告的用户数对不上，你会被问到哑口无言。


-- ---------------------------------------------------------------------
-- Cohort 主查询（含难点 2、3 的处理）
-- ---------------------------------------------------------------------
WITH first_purchase AS (
    -- 每个用户的首购月 = 他的 cohort
    SELECT
        user_id,
        min(order_month) AS cohort_month
    FROM v_user_orders
    GROUP BY user_id
),
activity AS (
    -- 用户在每个 cohort 期的活跃情况
    SELECT DISTINCT
        f.cohort_month,
        u.user_id,
        -- 月份差：用 age + extract 而不是简单相减，避免跨年出错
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
-- ⭐ 难点 2 + 难点 3 的解法：造 (cohort × period) 网格，但**每个 cohort
--    只生成到它自己的观察上限**，然后 LEFT JOIN 真实数据。
--
--    这一步同时解决了两个问题：
--      - 中间没有活动的期数 → 格子存在，值为 0（真实的"这期没人回来"）
--      - 还没到时间的期数   → 格子根本不生成（而不是伪造一个 0）
--
--    很多人的写法是先生成一个统一的 0..N 网格再判断，
--    那样必须额外维护一个 is_observed 标记，容易漏判。
--    把上限做进 generate_series，未观察的格子从源头就不存在，更不容易错。
data_bounds AS (
    -- 观察截止点。注意用 max(order_month) 而不是 now()：
    -- 数据集是历史快照，用当前时间会凭空多出一大片空白期。
    SELECT max(order_month) AS max_month
    FROM v_user_orders
),
grid AS (
    SELECT
        cs.cohort_month,
        p.period_number,
        cs.n_users AS cohort_users,
        -- 该 cohort 总共能被观察到的期数（用于下游判断样本是否够）
        (extract(YEAR  FROM age(b.max_month, cs.cohort_month)) * 12
       + extract(MONTH FROM age(b.max_month, cs.cohort_month)))::int
            AS max_observable_period
    FROM cohort_size cs
    CROSS JOIN data_bounds b
    CROSS JOIN LATERAL (
        SELECT generate_series(
            0,
            -- ⭐ 上限按 cohort 各自计算：2018-07 的 cohort 只到 M1，
            --    不会凭空出现 M2..M6 这些"假的 0 留存"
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

-- 校验这个网格是不是真的补全了：如果下面两个数相等，说明没有缺口。
--   期望格子数 = Σ (每个 cohort 的 max_observable_period + 1)
-- 把这个校验查询也放进 README，能体现"我不只是写了，我还验证了"。


-- ---------------------------------------------------------------------
-- 透视成矩阵形式（方便直接截图/贴进 README）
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
        -- 该 cohort 最多能观察到第几期
        (extract(YEAR  FROM age(b.max_month, cs.cohort_month)) * 12
       + extract(MONTH FROM age(b.max_month, cs.cohort_month)))::int AS max_p
    FROM cohort_size cs CROSS JOIN bounds b
)
SELECT
    to_char(s.cohort_month, 'YYYY-MM') AS cohort,
    s.n                                AS "用户数",
    s.max_p                            AS "可观察期数",
    -- ⭐ 关键：期数 > max_p 的格子返回 NULL，而不是 0
    -- 0 会被图表画成"留存归零"，形成一条假的断崖曲线；NULL 会被跳过。
    -- 这个细节区分了"会写 SQL"和"知道下游图表会怎么解读我的输出"。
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
HAVING s.n >= 50   -- 样本太小的 cohort 留存率噪声极大，不展示
ORDER BY s.cohort_month;

-- ⚠️ 矩阵右下角会是一片 NULL —— 那是正确的，不是漏算。
--    最近的 cohort 还没活到 M6，所以 M6 无值。
--    如果你的矩阵右下角是一片 0，那就是错的，且没人会提醒你。


-- ---------------------------------------------------------------------
-- 补充：RFM 分群
-- ---------------------------------------------------------------------
-- 留存讲的是"还在不在"，RFM 讲的是"值多少钱"。两个一起看才完整。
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
        -- R 越小越好，所以倒序打分
        ntile(5) OVER (ORDER BY recency_days DESC) AS r_score,
        -- F 绝大多数用户 = 1，ntile 会切得很难看，
        -- 所以这里改用业务阈值而非等分位数。这个取舍值得在面试里讲。
        CASE WHEN frequency >= 4 THEN 5
             WHEN frequency  = 3 THEN 4
             WHEN frequency  = 2 THEN 3
             ELSE 1 END                            AS f_score,
        ntile(5) OVER (ORDER BY monetary)          AS m_score
    FROM rfm_base
)
SELECT
    CASE
        WHEN r_score >= 4 AND f_score >= 3 THEN '重要价值客户'
        WHEN r_score >= 4 AND f_score <  3 THEN '新客/潜力客户'
        WHEN r_score <  3 AND f_score >= 3 THEN '重要挽留客户'
        WHEN r_score <  3 AND m_score >= 4 THEN '高价值流失客户'
        ELSE '一般客户'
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

-- 看 user_pct 和 value_pct 的对比 —— 如果 10% 的用户贡献了 40% 的价值，
-- 那就是一个可以直接给运营的行动建议。


-- =====================================================================
-- 📝 结论写在这里
-- =====================================================================
-- 1. 整体复购率：____%（用 customer_unique_id 口径）
-- 2. 次月留存（M1）中位数：____%
-- 3. 留存最好/最差的 cohort 分别是：______ / ______，
--    我的假设是：__________________
-- 4. RFM 显示 ___% 的用户贡献了 ___% 的 GMV
-- 5. 局限性：
--    - 数据集时间跨度仅约 2 年，长期留存无法验证
--    - 最近 N 个 cohort 未观察满，M4+ 数据不可用于横向比较
--    - 无法区分"流失"和"低频自然购买"（家具类目本就低频）
-- =====================================================================

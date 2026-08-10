-- =====================================================================
-- 06_ab_test.sql — A/B 实验分析全流程（纯 SQL）
-- =====================================================================
-- ⭐ 这一节最能让面试官记住你。
--
-- 原因：绝大多数候选人说"我会做 A/B 测试"，指的是"我会算两组的均值然后比大小"。
-- 而真正做过实验的人知道，出结论之前必须先过三道关：
--
--   关卡 1  SRM 检验（Sample Ratio Mismatch）
--           分流比例对不对？不对就说明实验系统有 bug，
--           后面所有指标都不可信 —— 直接停止分析，去修管道。
--           **这一步 90% 的候选人不知道要做。**
--
--   关卡 2  分析单元 = 随机化单元
--           按用户随机化，就必须按用户聚合后再比较。
--           直接按订单比较，会因为重度用户贡献多行而低估方差，
--           制造出虚假的显著性。
--
--   关卡 3  统计显著性 + 实际显著性
--           p < 0.05 只说明"差异不是噪声"，不说明"值得上线"。
--           必须同时报置信区间和效应量。
--
-- 数据集本身没有实验，所以我们自己构造。构造方式本身也是个考点，见下。
-- =====================================================================

SET search_path TO raw, public;


-- ---------------------------------------------------------------------
-- 实验设计
-- ---------------------------------------------------------------------
-- 用 md5 哈希做确定性分流：同一个用户永远进同一组，且无需存储分组表。
-- 这是工业界标准做法（分流要幂等、无状态、可复现）。
--
-- 加 salt('exp_2018_freight') 的目的：换实验时换 salt，
-- 避免同一批用户在多个实验里总是落在同一侧，造成实验间相互污染。

CREATE OR REPLACE VIEW v_experiment_assignment AS
SELECT
    c.customer_unique_id AS user_id,
    -- 取 md5 前 2 位十六进制 → 0..255 的桶
    CASE WHEN ('x' || substr(md5(c.customer_unique_id || 'exp_2018_freight'), 1, 2))
              ::bit(8)::int < 128
         THEN 'control' ELSE 'treatment'
    END AS variant
FROM (SELECT DISTINCT customer_unique_id FROM customers) c;


-- ---------------------------------------------------------------------
-- 🚩 关卡 1：SRM 检验（卡方检验）
-- ---------------------------------------------------------------------
-- 原假设 H0：实际分流比例 = 设计比例 (50/50)
-- 卡方统计量 = Σ (观测 - 期望)² / 期望，自由度 df = 1
-- 临界值：α=0.05 → 3.841；α=0.001 → 10.828
--
-- 实验界的共识：SRM 检验用 α=0.001 而不是 0.05。
-- 因为 SRM 一旦出现通常是严重的系统 bug，宁可漏报也不要频繁误报。

WITH counts AS (
    SELECT
        count(*) FILTER (WHERE variant = 'control')   AS n_control,
        count(*) FILTER (WHERE variant = 'treatment') AS n_treatment,
        count(*)                                      AS n_total
    FROM v_experiment_assignment
),
srm AS (
    SELECT
        n_control, n_treatment, n_total,
        n_total * 0.5 AS expected_each,
        (  power(n_control   - n_total * 0.5, 2) / (n_total * 0.5)
         + power(n_treatment - n_total * 0.5, 2) / (n_total * 0.5)
        ) AS chi_square
    FROM counts
)
SELECT
    n_control,
    n_treatment,
    round(100.0 * n_control / n_total, 3) AS control_pct,
    round(expected_each, 1)               AS expected_each,
    round(chi_square, 4)                  AS chi_square,
    CASE WHEN chi_square > 10.828
         THEN '🚨 SRM 检测到分流失衡（p<0.001）— 停止分析，先修实验管道'
         WHEN chi_square > 3.841
         THEN '⚠️ 轻微失衡（p<0.05）— 建议排查，但通常可继续'
         ELSE '✅ 分流均衡，可以继续分析'
    END AS verdict
FROM srm;

-- 面试话术：
-- "我做 A/B 分析的第一步永远是 SRM 检验。因为如果分流本身就是坏的，
--   后面算得再精确也是在给错误数据做精确计算。我见过的实验事故里，
--   最常见的不是统计方法错，而是分流管道悄悄丢了一部分流量。"


-- ---------------------------------------------------------------------
-- 🚩 关卡 2：分析单元对齐 —— 用户级聚合
-- ---------------------------------------------------------------------
-- 随机化单元是用户，所以分析单元也必须是用户。
-- 下面同时算三个指标，覆盖三种常见指标类型：
--   - 二元指标：是否复购（比例）
--   - 连续指标：用户总 GMV（均值）
--   - 计数指标：订单数

CREATE OR REPLACE VIEW v_experiment_user_metrics AS
WITH user_agg AS (
    SELECT
        u.user_id,
        count(DISTINCT u.order_id)          AS n_orders,
        COALESCE(sum(g.gmv_b_valid), 0)     AS total_gmv
    FROM v_user_orders u
    JOIN v_order_gmv  g ON g.order_id = u.order_id
    GROUP BY u.user_id
)
SELECT
    a.user_id,
    e.variant,
    a.n_orders,
    a.total_gmv,
    (a.n_orders > 1)::int AS is_repeat_buyer   -- 二元指标
FROM user_agg a
JOIN v_experiment_assignment e ON e.user_id = a.user_id;


-- ---------------------------------------------------------------------
-- 指标 1：连续指标（用户总 GMV）— Welch's t 检验
-- ---------------------------------------------------------------------
-- 用 Welch 而非 Student：不假设两组方差相等。
-- 实验中处理组常常同时改变均值和方差，Welch 更稳健。
-- 样本量大（n>1000），t 分布 ≈ 正态，用 z 临界值 1.96 是可接受的近似。

WITH stats AS (
    SELECT
        variant,
        count(*)                            AS n,
        avg(total_gmv)                      AS mean_val,
        var_samp(total_gmv)                 AS var_val
    FROM v_experiment_user_metrics
    GROUP BY variant
),
pivoted AS (
    SELECT
        max(n)        FILTER (WHERE variant = 'control')   AS n_c,
        max(mean_val) FILTER (WHERE variant = 'control')   AS mean_c,
        max(var_val)  FILTER (WHERE variant = 'control')   AS var_c,
        max(n)        FILTER (WHERE variant = 'treatment') AS n_t,
        max(mean_val) FILTER (WHERE variant = 'treatment') AS mean_t,
        max(var_val)  FILTER (WHERE variant = 'treatment') AS var_t
    FROM stats
),
test AS (
    SELECT
        *,
        mean_t - mean_c                            AS diff,
        sqrt(var_c / n_c + var_t / n_t)            AS se
    FROM pivoted
)
SELECT
    '用户总GMV'                        AS metric,
    n_c, round(mean_c::numeric, 2)     AS mean_control,
    n_t, round(mean_t::numeric, 2)     AS mean_treatment,
    round(diff::numeric, 2)            AS abs_diff,
    round((100.0 * diff / mean_c)::numeric, 3)          AS lift_pct,
    round(se::numeric, 4)              AS std_error,
    round((diff / NULLIF(se, 0))::numeric, 4)           AS z_stat,
    -- 95% 置信区间
    round((diff - 1.96 * se)::numeric, 2)               AS ci_lower,
    round((diff + 1.96 * se)::numeric, 2)               AS ci_upper,
    CASE WHEN abs(diff / NULLIF(se, 0)) > 1.96
         THEN '显著 (p<0.05)' ELSE '不显著' END          AS significance
FROM test;


-- ---------------------------------------------------------------------
-- 指标 2：二元指标（复购率）— 两比例 z 检验
-- ---------------------------------------------------------------------
WITH stats AS (
    SELECT
        variant,
        count(*)              AS n,
        sum(is_repeat_buyer)  AS successes
    FROM v_experiment_user_metrics
    GROUP BY variant
),
pivoted AS (
    SELECT
        max(n)         FILTER (WHERE variant='control')   AS n_c,
        max(successes) FILTER (WHERE variant='control')   AS s_c,
        max(n)         FILTER (WHERE variant='treatment') AS n_t,
        max(successes) FILTER (WHERE variant='treatment') AS s_t
    FROM stats
),
test AS (
    SELECT
        n_c, s_c, n_t, s_t,
        s_c::numeric / n_c                        AS p_c,
        s_t::numeric / n_t                        AS p_t,
        (s_c + s_t)::numeric / (n_c + n_t)        AS p_pool
    FROM pivoted
)
SELECT
    '复购率'                                          AS metric,
    n_c, round(100 * p_c, 4)                          AS rate_control_pct,
    n_t, round(100 * p_t, 4)                          AS rate_treatment_pct,
    round(100 * (p_t - p_c), 4)                       AS abs_diff_pp,
    round(100 * (p_t - p_c) / NULLIF(p_c, 0), 3)      AS relative_lift_pct,
    round(
        (p_t - p_c) / NULLIF(sqrt(p_pool * (1 - p_pool) * (1.0/n_c + 1.0/n_t)), 0)
    , 4)                                              AS z_stat,
    CASE WHEN abs((p_t - p_c) / NULLIF(sqrt(p_pool*(1-p_pool)*(1.0/n_c+1.0/n_t)), 0)) > 1.96
         THEN '显著 (p<0.05)' ELSE '不显著' END        AS significance
FROM test;


-- ---------------------------------------------------------------------
-- ⭐ 关键洞察：这是一个 A/A 测试
-- ---------------------------------------------------------------------
-- 我们的分组是纯随机哈希，和任何真实处理无关。
-- 所以**理论上两组应该没有显著差异**。
--
-- 这不是项目的缺陷，这是最有价值的部分：
--
--   A/A 测试是验证实验平台正确性的标准手段。
--   如果一个 A/A 测试报出了显著差异，那说明你的分析管道有 bug，
--   而不是说明"随机分组也能有效果"。
--
-- 下面跑 20 次不同 salt 的 A/A，看假阳性率是不是接近 5%。
-- 如果显著跑偏（比如 30% 的实验都显著），说明方法有问题。
-- 这个检验叫「A/A 校准」，做过的人极少。

WITH salts AS (
    SELECT generate_series(1, 20) AS salt_id
),
assignments AS (
    SELECT
        s.salt_id,
        u.user_id,
        u.total_gmv,
        CASE WHEN ('x' || substr(md5(u.user_id || 'aa_' || s.salt_id), 1, 2))
                  ::bit(8)::int < 128
             THEN 'control' ELSE 'treatment' END AS variant
    FROM v_experiment_user_metrics u
    CROSS JOIN salts s
),
per_salt AS (
    SELECT
        salt_id,
        count(*)     FILTER (WHERE variant='control')   AS n_c,
        avg(total_gmv) FILTER (WHERE variant='control') AS m_c,
        var_samp(total_gmv) FILTER (WHERE variant='control') AS v_c,
        count(*)     FILTER (WHERE variant='treatment') AS n_t,
        avg(total_gmv) FILTER (WHERE variant='treatment') AS m_t,
        var_samp(total_gmv) FILTER (WHERE variant='treatment') AS v_t
    FROM assignments
    GROUP BY salt_id
),
zs AS (
    SELECT
        salt_id,
        (m_t - m_c) / NULLIF(sqrt(v_c/n_c + v_t/n_t), 0) AS z
    FROM per_salt
)
SELECT
    count(*)                                      AS n_aa_tests,
    count(*) FILTER (WHERE abs(z) > 1.96)         AS false_positives,
    round(100.0 * count(*) FILTER (WHERE abs(z) > 1.96) / count(*), 1)
                                                  AS false_positive_rate_pct,
    round(avg(abs(z))::numeric, 4)                AS mean_abs_z,
    CASE WHEN count(*) FILTER (WHERE abs(z) > 1.96) <= 3
         THEN '✅ 假阳性率接近理论值 5%，分析管道校准正常'
         ELSE '🚨 假阳性率偏高，检查分流哈希或方差计算'
    END                                           AS verdict
FROM zs;

-- 注：20 次实验样本很小，观察到 0-3 次假阳性都在合理范围内
-- （二项分布 B(20, 0.05) 的 95% 区间约为 0~3）。
-- 主动说明"我知道 20 次不足以精确估计 5%"，比装作很确定更能加分。


-- ---------------------------------------------------------------------
-- 加分项：最小可检测效应（MDE）与样本量
-- ---------------------------------------------------------------------
-- 业务方问的真正问题往往不是"显著吗"，而是
-- "如果真有 2% 的提升，我现在的流量能检测出来吗？"
-- 答不上来这个问题，实验就会变成"跑了两周，结论是不显著，然后呢？"

WITH s AS (
    SELECT
        count(*)                        AS n_total,
        avg(total_gmv)                  AS mean_gmv,
        stddev_samp(total_gmv)          AS sd_gmv
    FROM v_experiment_user_metrics
)
SELECT
    n_total,
    round(mean_gmv::numeric, 2)  AS baseline_mean,
    round(sd_gmv::numeric, 2)    AS baseline_sd,
    round((sd_gmv / mean_gmv)::numeric, 3) AS coef_variation,
    -- MDE = (z_{α/2} + z_β) * sqrt(2σ²/n_per_group)
    --     = 2.8 * σ * sqrt(2 / (n/2))     [α=0.05 双侧, power=80%]
    round((2.8 * sd_gmv * sqrt(2.0 / (n_total / 2.0)))::numeric, 2)
        AS mde_absolute,
    round((100 * 2.8 * sd_gmv * sqrt(2.0 / (n_total / 2.0)) / mean_gmv)::numeric, 2)
        AS mde_relative_pct,
    -- 反过来：想检测 2% 的提升，每组需要多少样本？
    ceil(2.0 * power(2.8 * sd_gmv / (0.02 * mean_gmv), 2))
        AS n_needed_per_group_for_2pct
FROM s;

-- 面试话术：
-- "这个数据集里 GMV 的变异系数很高（重尾分布），所以在现有样本量下
--   MDE 大约是 X%。也就是说，小于 X% 的真实提升我们根本检测不到。
--   实践中我会建议对 GMV 做 winsorize 或改用 log 变换来降低方差，
--   或者换用方差更小的代理指标。"


-- =====================================================================
-- 📝 结论写在这里
-- =====================================================================
-- 1. SRM 检验：chi² = ____，结论 ______
-- 2. A/A 校准：20 次实验中 ___ 次假阳性（理论期望 1 次）
-- 3. 当前样本量下，GMV 指标的 MDE ≈ ____%
-- 4. 我的方法论说明：
--    - 为什么按用户而非按订单聚合：____________
--    - 为什么 SRM 用 α=0.001：____________
-- 5. 局限性：
--    - 本数据集无真实实验，分组为哈希构造，因此这是 A/A 而非 A/B
--    - 正态近似在重尾 GMV 分布上不完美，严谨做法应用 bootstrap
--    - 未做多重比较校正（同时看 3 个指标时应考虑 Bonferroni 或 FDR）
-- =====================================================================

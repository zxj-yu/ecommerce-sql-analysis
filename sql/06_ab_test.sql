-- =====================================================================
-- 06_ab_test.sql — end-to-end A/B experiment analysis (pure SQL)
-- =====================================================================
-- ⭐ The section most likely to make an interviewer remember you.
--
-- Why: most candidates who say "I can do A/B testing" mean "I can compute
-- two group means and compare them." Anyone who has actually run experiments
-- knows three gates must be passed before drawing a conclusion:
--
--   Gate 1  SRM (Sample Ratio Mismatch) check.
--           Is the split ratio right? If not, the experiment system has a
--           bug and everything downstream is untrustworthy — stop and go
--           fix the pipeline. **90% of candidates don't know to do this.**
--
--   Gate 2  unit of analysis = unit of randomization.
--           Randomize by user → compare by user. Comparing by order
--           understates variance (heavy users contribute many rows) and
--           manufactures false significance.
--
--   Gate 3  statistical significance + practical significance.
--           p<0.05 only means "the difference isn't noise," not "worth
--           shipping." Report the confidence interval and effect size too.
--
-- The dataset has no experiment, so we construct one. The construction
-- method is itself a talking point — see below.
-- =====================================================================

SET search_path TO raw, public;


-- ---------------------------------------------------------------------
-- Experiment design
-- ---------------------------------------------------------------------
-- Deterministic assignment via md5 hash: the same user always lands in the
-- same group, with no assignment table to store. This is the industry
-- standard (assignment must be idempotent, stateless, reproducible).
--
-- The salt ('exp_2018_freight') exists so that changing the salt re-randomizes:
-- it stops the same users always landing on the same side across experiments,
-- which would cause cross-experiment contamination.

CREATE OR REPLACE VIEW v_experiment_assignment AS
SELECT
    c.customer_unique_id AS user_id,
    -- take the first 2 hex chars of md5 → a bucket in 0..255
    CASE WHEN ('x' || substr(md5(c.customer_unique_id || 'exp_2018_freight'), 1, 2))
              ::bit(8)::int < 128
         THEN 'control' ELSE 'treatment'
    END AS variant
FROM (SELECT DISTINCT customer_unique_id FROM customers) c;


-- ---------------------------------------------------------------------
-- 🚩 Gate 1: SRM check (chi-square test)
-- ---------------------------------------------------------------------
-- H0: actual split ratio = designed ratio (50/50)
-- chi-square = Σ (observed - expected)² / expected, df = 1
-- critical values: α=0.05 → 3.841; α=0.001 → 10.828
--
-- Industry consensus: use α=0.001 for SRM, not 0.05. An SRM is usually a
-- serious system bug, so prefer missing it over frequent false alarms.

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
         THEN 'SRM detected (p<0.001) — stop analysis, fix the pipeline first'
         WHEN chi_square > 3.841
         THEN 'mild imbalance (p<0.05) — investigate, usually can continue'
         ELSE 'balanced, safe to continue'
    END AS verdict
FROM srm;

-- Interview line:
-- "My first step in any A/B analysis is the SRM check. If the split itself
--  is broken, no amount of precision downstream helps — it's precise
--  computation on wrong data. In the incidents I've seen, the most common
--  cause wasn't a wrong statistical method but a split pipeline quietly
--  dropping some traffic."


-- ---------------------------------------------------------------------
-- 🚩 Gate 2: align the unit of analysis — user-level aggregation
-- ---------------------------------------------------------------------
-- The unit of randomization is the user, so the unit of analysis must be
-- the user. Below computes three metrics at once, covering three common types:
--   - binary: whether they repeat-purchase (proportion)
--   - continuous: total user GMV (mean)
--   - count: number of orders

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
    (a.n_orders > 1)::int AS is_repeat_buyer   -- binary metric
FROM user_agg a
JOIN v_experiment_assignment e ON e.user_id = a.user_id;


-- ---------------------------------------------------------------------
-- Metric 1: continuous (total user GMV) — Welch's t-test
-- ---------------------------------------------------------------------
-- Welch, not Student: don't assume equal variances. Treatment often changes
-- both mean and variance, so Welch is more robust. Large samples (n>1000),
-- so t ≈ normal and using the z critical value 1.96 is an acceptable approximation.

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
    'total user GMV'                   AS metric,
    n_c, round(mean_c::numeric, 2)     AS mean_control,
    n_t, round(mean_t::numeric, 2)     AS mean_treatment,
    round(diff::numeric, 2)            AS abs_diff,
    round((100.0 * diff / mean_c)::numeric, 3)          AS lift_pct,
    round(se::numeric, 4)              AS std_error,
    round((diff / NULLIF(se, 0))::numeric, 4)           AS z_stat,
    -- 95% confidence interval
    round((diff - 1.96 * se)::numeric, 2)               AS ci_lower,
    round((diff + 1.96 * se)::numeric, 2)               AS ci_upper,
    CASE WHEN abs(diff / NULLIF(se, 0)) > 1.96
         THEN 'significant (p<0.05)' ELSE 'not significant' END AS significance
FROM test;


-- ---------------------------------------------------------------------
-- Metric 2: binary (repeat rate) — two-proportion z-test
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
    'repeat rate'                                     AS metric,
    n_c, round(100 * p_c, 4)                          AS rate_control_pct,
    n_t, round(100 * p_t, 4)                          AS rate_treatment_pct,
    round(100 * (p_t - p_c), 4)                       AS abs_diff_pp,
    round(100 * (p_t - p_c) / NULLIF(p_c, 0), 3)      AS relative_lift_pct,
    round(
        (p_t - p_c) / NULLIF(sqrt(p_pool * (1 - p_pool) * (1.0/n_c + 1.0/n_t)), 0)
    , 4)                                              AS z_stat,
    CASE WHEN abs((p_t - p_c) / NULLIF(sqrt(p_pool*(1-p_pool)*(1.0/n_c+1.0/n_t)), 0)) > 1.96
         THEN 'significant (p<0.05)' ELSE 'not significant' END AS significance
FROM test;


-- ---------------------------------------------------------------------
-- ⭐ Key insight: this is an A/A test
-- ---------------------------------------------------------------------
-- Our grouping is a pure random hash, unrelated to any real treatment.
-- So **the two groups should show no significant difference**.
--
-- This isn't a flaw in the project — it's the most valuable part:
--
--   An A/A test is the standard way to validate an experiment platform's
--   correctness. If an A/A test reports a significant difference, your
--   analysis pipeline has a bug — it does NOT mean "random grouping had an effect."
--
-- Below runs 20 A/A tests with different salts to see whether the
-- false-positive rate is close to 5%. If it's badly off (e.g. 30% of
-- experiments significant), the method has a problem. This check is called
-- "A/A calibration" and very few people do it.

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
         THEN 'false-positive rate near the theoretical 5%, pipeline calibrated'
         ELSE 'false-positive rate high — check the split hash or variance computation'
    END                                           AS verdict
FROM zs;

-- Note: 20 experiments is a small sample; observing 0-3 false positives is
-- within the reasonable range (the 95% interval of Binomial(20, 0.05) is
-- ~0–3). Saying proactively "I know 20 runs isn't enough to estimate 5%
-- precisely" scores better than pretending to be certain.


-- ---------------------------------------------------------------------
-- Bonus: minimum detectable effect (MDE) and sample size
-- ---------------------------------------------------------------------
-- The real question a stakeholder asks is often not "is it significant" but
-- "if there really were a 2% lift, could my current traffic detect it?"
-- Not being able to answer that turns the experiment into "we ran it two
-- weeks, the result is not significant, now what?"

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
    --     = 2.8 * σ * sqrt(2 / (n/2))     [α=0.05 two-sided, power=80%]
    round((2.8 * sd_gmv * sqrt(2.0 / (n_total / 2.0)))::numeric, 2)
        AS mde_absolute,
    round((100 * 2.8 * sd_gmv * sqrt(2.0 / (n_total / 2.0)) / mean_gmv)::numeric, 2)
        AS mde_relative_pct,
    -- Inverted: to detect a 2% lift, how many per group are needed?
    ceil(2.0 * power(2.8 * sd_gmv / (0.02 * mean_gmv), 2))
        AS n_needed_per_group_for_2pct
FROM s;

-- Interview line:
-- "GMV in this dataset has a high coefficient of variation (heavy-tailed),
--  so at the current sample size the MDE is about X%. That is, any true lift
--  smaller than X% simply can't be detected. In practice I'd recommend
--  winsorizing or a log transform to reduce variance, or switching to a
--  lower-variance proxy metric."


-- =====================================================================
-- 📝 Conclusions
-- =====================================================================
-- 1. SRM check: chi² = ____, verdict ______
-- 2. A/A calibration: ___ false positives out of 20 (expected ~1)
-- 3. At the current sample size, MDE for the GMV metric ≈ ____%
-- 4. Methodology notes:
--    - why aggregate by user not by order: ____________
--    - why SRM uses α=0.001: ____________
-- 5. Limitations:
--    - no real experiment in this dataset; grouping is hash-constructed, so this is A/A not A/B
--    - normal approximation is imperfect on heavy-tailed GMV; a rigorous approach uses bootstrap
--    - no multiple-comparison correction (looking at 3 metrics at once, consider Bonferroni or FDR)
-- =====================================================================

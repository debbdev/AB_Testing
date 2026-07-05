-- =============================================================================
-- significance_test.sql
-- orbit A/B Test — Two-Proportion Z-Test, computed manually in SQL
--
-- Why write out the arithmetic instead of just eyeballing the two rates:
-- a 4.88% vs 6.20% conversion rate LOOKS like a real lift, but with only a
-- few thousand users per variant, random noise alone can produce gaps that
-- size. The z-test converts "the gap looks big" into "here's how many
-- standard errors big it is," which is the only way to say whether we'd
-- expect to see this gap again if we reran the experiment.
--
-- What this file does NOT do: compute the final p-value. BigQuery has no
-- built-in normal CDF / inverse-normal function in standard SQL, so the
-- last step (z-score -> p-value) is handed off to Python
-- (notebooks/stats_validation.ipynb, using scipy.stats.norm.cdf). Everything
-- up to and including the z-score and the confidence interval on the
-- difference is fully visible here — that's deliberately the point where
-- "trust the library" is unavoidable, not the whole test.
--
-- Replace `project.dataset.ecommerce_events` with your actual table path.
-- =============================================================================

WITH deduped_events AS (
  SELECT
    user_id, session_id, event_name, experiment_variant,
    MIN(event_timestamp) AS event_timestamp
  FROM `project.dataset.ecommerce_events`
  GROUP BY user_id, session_id, event_name, experiment_variant
),

-- One row per user: did they ever purchase, and which variant were they in.
-- We use MAX(...) as a boolean-OR here (event_name = 'purchase' produces
-- 1/0 per row, MAX collapses duplicate session rows for the same user down
-- to "purchased at least once") rather than COUNT, because a user with two
-- purchase event rows (e.g. a genuine repeat purchase, or an undeduplicated
-- edge case) should only count once in a conversion-rate denominator/numerator.
user_outcomes AS (
  SELECT
    user_id,
    experiment_variant,
    MAX(CASE WHEN event_name = 'purchase' THEN 1 ELSE 0 END) AS purchased
  FROM deduped_events
  GROUP BY user_id, experiment_variant
),

-- Collapse to the four numbers every two-proportion test starts from:
-- n1, x1 (control: total users, purchasers) and n2, x2 (treatment).
variant_summary AS (
  SELECT
    experiment_variant,
    COUNT(*) AS n,
    SUM(purchased) AS x
  FROM user_outcomes
  GROUP BY experiment_variant
),

test_inputs AS (
  SELECT
    (SELECT n FROM variant_summary WHERE experiment_variant = 'control')   AS n_control,
    (SELECT x FROM variant_summary WHERE experiment_variant = 'control')   AS x_control,
    (SELECT n FROM variant_summary WHERE experiment_variant = 'treatment') AS n_treatment,
    (SELECT x FROM variant_summary WHERE experiment_variant = 'treatment') AS x_treatment
)

-- =============================================================================
-- FINAL QUERY: the test, step by step, one column per intermediate value
-- =============================================================================
SELECT
  n_control,
  x_control,
  n_treatment,
  x_treatment,

  -- Observed conversion rate per group.
  ROUND(SAFE_DIVIDE(x_control, n_control), 4)     AS p_control,
  ROUND(SAFE_DIVIDE(x_treatment, n_treatment), 4) AS p_treatment,

  -- Absolute lift: simple difference in rates.
  ROUND(SAFE_DIVIDE(x_treatment, n_treatment) - SAFE_DIVIDE(x_control, n_control), 4) AS absolute_lift,

  -- Relative lift: absolute lift as a % of the control baseline. This is
  -- usually the number stakeholders actually want ("checkout redesign
  -- improved purchase conversion by X%"), while absolute lift is what the
  -- statistics are testing.
  ROUND(
    SAFE_DIVIDE(
      SAFE_DIVIDE(x_treatment, n_treatment) - SAFE_DIVIDE(x_control, n_control),
      SAFE_DIVIDE(x_control, n_control)
    ) * 100,
    2
  ) AS relative_lift_pct,

  -- Pooled proportion: under the NULL HYPOTHESIS (H0: p_control = p_treatment,
  -- i.e. the redesign did nothing), the best estimate of the single "true"
  -- conversion rate is the two groups combined. This pooled estimate is what
  -- the z-test's standard error uses — using each group's own rate instead
  -- would be circular (we'd be using the very difference we're testing for
  -- to compute the yardstick that measures it).
  ROUND(SAFE_DIVIDE(x_control + x_treatment, n_control + n_treatment), 4) AS pooled_p,

  -- Standard error of the difference, UNDER H0 (pooled). This is the
  -- denominator of the z-statistic.
  ROUND(
    SQRT(
      SAFE_DIVIDE(x_control + x_treatment, n_control + n_treatment) *
      (1 - SAFE_DIVIDE(x_control + x_treatment, n_control + n_treatment)) *
      (SAFE_DIVIDE(1, n_control) + SAFE_DIVIDE(1, n_treatment))
    ),
    5
  ) AS standard_error_pooled,

  -- The z-statistic itself: (observed difference) / (standard error under H0).
  -- A |z| of ~1.96 corresponds to the classic p<0.05 two-tailed threshold —
  -- that's not a coincidence, it's the point where the normal distribution's
  -- tail area equals 2.5% on each side. Hand this z-score to
  -- scipy.stats.norm.sf(abs(z)) * 2 in the notebook to get the exact p-value.
  ROUND(
    SAFE_DIVIDE(
      SAFE_DIVIDE(x_treatment, n_treatment) - SAFE_DIVIDE(x_control, n_control),
      SQRT(
        SAFE_DIVIDE(x_control + x_treatment, n_control + n_treatment) *
        (1 - SAFE_DIVIDE(x_control + x_treatment, n_control + n_treatment)) *
        (SAFE_DIVIDE(1, n_control) + SAFE_DIVIDE(1, n_treatment))
      )
    ),
    4
  ) AS z_score,

  -- 95% confidence interval on the ABSOLUTE lift. Note this uses the
  -- UNPOOLED standard error (each group's own variance), not the pooled one
  -- above — pooling is only valid under H0 for the test statistic itself;
  -- once we're estimating the true size of the difference (not just testing
  -- whether it's zero), each group's own observed variance is the correct
  -- input. This is a common point of confusion worth flagging explicitly.
  ROUND(
    (SAFE_DIVIDE(x_treatment, n_treatment) - SAFE_DIVIDE(x_control, n_control)) - 1.96 * SQRT(
      SAFE_DIVIDE(x_control, n_control) * (1 - SAFE_DIVIDE(x_control, n_control)) / n_control +
      SAFE_DIVIDE(x_treatment, n_treatment) * (1 - SAFE_DIVIDE(x_treatment, n_treatment)) / n_treatment
    ),
    4
  ) AS ci_95_lower,
  ROUND(
    (SAFE_DIVIDE(x_treatment, n_treatment) - SAFE_DIVIDE(x_control, n_control)) + 1.96 * SQRT(
      SAFE_DIVIDE(x_control, n_control) * (1 - SAFE_DIVIDE(x_control, n_control)) / n_control +
      SAFE_DIVIDE(x_treatment, n_treatment) * (1 - SAFE_DIVIDE(x_treatment, n_treatment)) / n_treatment
    ),
    4
  ) AS ci_95_upper

FROM test_inputs;


-- =============================================================================
-- BONUS QUERY: Sample Ratio Mismatch (SRM) check
-- Before trusting ANY result above, verify the randomization itself worked:
-- did users actually land in control/treatment at the intended ~50/50 split?
-- A skewed split (e.g. 48/52 on tens of thousands of users) can indicate a
-- broken randomizer or a logging bug, and should invalidate the read-out
-- even if the "result" looks significant. We express this the same way as
-- the main test — as a chi-square-style deviation — rather than just
-- eyeballing the counts.
-- =============================================================================
WITH deduped_events AS (
  SELECT user_id, experiment_variant
  FROM `project.dataset.ecommerce_events`
  GROUP BY user_id, experiment_variant
),
variant_counts AS (
  SELECT experiment_variant, COUNT(DISTINCT user_id) AS n
  FROM deduped_events
  GROUP BY experiment_variant
),
totals AS (
  SELECT SUM(n) AS total_n FROM variant_counts
)
SELECT
  v.experiment_variant,
  v.n AS observed_n,
  ROUND(t.total_n / 2.0, 1) AS expected_n_if_5050,
  -- Chi-square contribution from this cell: (observed - expected)^2 / expected.
  -- Summed across both variants and compared to the chi-square distribution
  -- with 1 degree of freedom (critical value 3.84 at p<0.05), this is the
  -- standard SRM test. A single cell's contribution already tells you
  -- directionally whether that variant is over- or under-represented.
  ROUND(POW(v.n - t.total_n / 2.0, 2) / (t.total_n / 2.0), 4) AS chi_sq_contribution
FROM variant_counts v
CROSS JOIN totals t
ORDER BY v.experiment_variant;

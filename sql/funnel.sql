-- =============================================================================
-- funnel.sql
-- orbit A/B Test — Funnel Construction (BigQuery Standard SQL)
--
-- Goal: build a per-variant funnel table showing, for each stage:
--   - how many users reached it
--   - what % of that variant's top-of-funnel users reached it
--   - the stage-to-stage conversion rate (not just top-of-funnel-to-purchase)
-- and then identify the single biggest drop-off point.
--
-- Replace `project.dataset.ecommerce_events` with your actual table path.
-- This file is self-contained (repeats the dedup/staging CTEs) so it can be
-- run standalone in the BigQuery console; in production you'd materialize
-- `events_with_stage` as a view and reference it from every query in this repo.
-- =============================================================================

WITH deduped_events AS (
  -- Why dedupe on (user_id, session_id, event_name) and NOT include
  -- event_timestamp in the key: a duplicate analytics fire (e.g. a button
  -- with two competing click listeners) produces two rows that are the same
  -- *semantic* event a few seconds apart. If we deduped on the full row we'd
  -- keep both. Grouping on the identity of the event and taking MIN(timestamp)
  -- collapses the duplicate down to "the first time this user did this thing
  -- in this session," which is the definition a funnel actually needs.
  SELECT
    user_id,
    session_id,
    event_name,
    device_type,
    traffic_source,
    experiment_variant,
    MIN(event_timestamp) AS event_timestamp
  FROM `project.dataset.ecommerce_events`
  GROUP BY user_id, session_id, event_name, device_type, traffic_source, experiment_variant
),

stage_lookup AS (
  -- Explicit ordinal ordering for the funnel. Keeping this as data (not
  -- hardcoded CASE logic scattered across queries) means every downstream
  -- query joins to the same single source of truth for stage order.
  SELECT * FROM UNNEST([
    STRUCT('page_view'         AS event_name, 1 AS stage_order),
    STRUCT('product_view'         , 2),
    STRUCT('add_to_cart'          , 3),
    STRUCT('begin_checkout'       , 4),
    STRUCT('add_payment_info'     , 5),
    STRUCT('purchase'             , 6)
  ])
),

events_with_stage AS (
  SELECT e.*, s.stage_order
  FROM deduped_events e
  JOIN stage_lookup s USING (event_name)
),

-- One row per user: the furthest stage_order they have any event for.
-- We assume funnel monotonicity: if a user has a `begin_checkout` event,
-- they logically must have added something to cart even if that specific
-- event row is missing (see data/generate_data.py's skip-step noise
-- injection, and the README's data-cleaning section for why this
-- assumption is necessary given real tracking gaps). This is what lets a
-- single MAX() capture "how far did this user get" without needing every
-- intermediate event to be present.
user_max_stage AS (
  SELECT
    user_id,
    experiment_variant,
    MAX(stage_order) AS max_stage_reached
  FROM events_with_stage
  GROUP BY user_id, experiment_variant
),

-- Cross join every user against every stage and count, per variant, how
-- many users reached AT LEAST that stage. A cross join here is intentional
-- and cheap: stage_lookup is a 6-row constant table, so this is really just
-- "evaluate 6 conditions per user," not a combinatorial blow-up.
funnel_counts AS (
  SELECT
    s.stage_order,
    s.event_name AS stage,
    u.experiment_variant,
    COUNT(DISTINCT CASE WHEN u.max_stage_reached >= s.stage_order THEN u.user_id END) AS users_reached
  FROM user_max_stage u
  CROSS JOIN stage_lookup s
  GROUP BY s.stage_order, s.event_name, u.experiment_variant
)

-- =============================================================================
-- FINAL QUERY: funnel table with % of top-of-funnel and stage-to-stage rates
-- =============================================================================
SELECT
  experiment_variant,
  stage_order,
  stage,
  users_reached,

  -- % of that variant's top-of-funnel (page_view) users who reached this stage.
  -- FIRST_VALUE(...) OVER (... ORDER BY stage_order) grabs the page_view count
  -- (stage_order = 1) and carries it down every row in the partition, so we
  -- don't need a separate self-join back to the page_view row just to get
  -- the denominator.
  ROUND(
    SAFE_DIVIDE(
      users_reached,
      FIRST_VALUE(users_reached) OVER (
        PARTITION BY experiment_variant ORDER BY stage_order
      )
    ) * 100,
    2
  ) AS pct_of_top_of_funnel,

  -- Stage-to-stage conversion: users_reached at this stage / users_reached
  -- at the PREVIOUS stage. LAG() is the natural tool here because the rows
  -- are already ordered by stage_order within each variant partition — a
  -- self-join to fetch "the previous stage's count" would require joining
  -- funnel_counts to itself on stage_order = stage_order - 1, which is more
  -- code to express the same relationship and doesn't generalize if a stage
  -- is ever skipped/renumbered.
  ROUND(
    SAFE_DIVIDE(
      users_reached,
      LAG(users_reached) OVER (
        PARTITION BY experiment_variant ORDER BY stage_order
      )
    ) * 100,
    2
  ) AS stage_to_stage_conversion_pct,

  -- The inverse: how many users (in percentage terms) were lost moving
  -- INTO this stage from the previous one. This is what the "biggest
  -- drop-off" query below sorts on.
  ROUND(
    100 - SAFE_DIVIDE(
      users_reached,
      LAG(users_reached) OVER (
        PARTITION BY experiment_variant ORDER BY stage_order
      )
    ) * 100,
    2
  ) AS stage_to_stage_dropoff_pct

FROM funnel_counts
ORDER BY experiment_variant, stage_order;


-- =============================================================================
-- BONUS QUERY: single biggest drop-off point, per variant
-- Re-runs the same funnel_counts logic (BigQuery doesn't let a later
-- statement in a script reference an earlier statement's CTEs, only tables/
-- views) and ranks stage transitions by drop-off size, keeping rank 1.
-- =============================================================================
WITH deduped_events AS (
  SELECT
    user_id, session_id, event_name, device_type, traffic_source, experiment_variant,
    MIN(event_timestamp) AS event_timestamp
  FROM `project.dataset.ecommerce_events`
  GROUP BY user_id, session_id, event_name, device_type, traffic_source, experiment_variant
),
stage_lookup AS (
  SELECT * FROM UNNEST([
    STRUCT('page_view' AS event_name, 1 AS stage_order),
    STRUCT('product_view', 2), STRUCT('add_to_cart', 3),
    STRUCT('begin_checkout', 4), STRUCT('add_payment_info', 5), STRUCT('purchase', 6)
  ])
),
events_with_stage AS (
  SELECT e.*, s.stage_order FROM deduped_events e JOIN stage_lookup s USING (event_name)
),
user_max_stage AS (
  SELECT user_id, experiment_variant, MAX(stage_order) AS max_stage_reached
  FROM events_with_stage GROUP BY user_id, experiment_variant
),
funnel_counts AS (
  SELECT
    s.stage_order, s.event_name AS stage, u.experiment_variant,
    COUNT(DISTINCT CASE WHEN u.max_stage_reached >= s.stage_order THEN u.user_id END) AS users_reached
  FROM user_max_stage u CROSS JOIN stage_lookup s
  GROUP BY s.stage_order, s.event_name, u.experiment_variant
),
transitions AS (
  SELECT
    experiment_variant,
    LAG(stage) OVER (PARTITION BY experiment_variant ORDER BY stage_order) AS from_stage,
    stage AS to_stage,
    LAG(users_reached) OVER (PARTITION BY experiment_variant ORDER BY stage_order) AS users_before,
    users_reached AS users_after,
    ROUND(
      100 - SAFE_DIVIDE(users_reached, LAG(users_reached) OVER (
        PARTITION BY experiment_variant ORDER BY stage_order
      )) * 100,
      2
    ) AS dropoff_pct
  FROM funnel_counts
)
SELECT *
FROM transitions
WHERE from_stage IS NOT NULL
-- QUALIFY lets us filter on a window function's result (rank) without an
-- extra wrapping subquery — pick the single worst transition per variant.
QUALIFY ROW_NUMBER() OVER (PARTITION BY experiment_variant ORDER BY dropoff_pct DESC) = 1
ORDER BY experiment_variant;

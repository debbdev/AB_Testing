-- =============================================================================
-- segmentation.sql
-- orbit A/B Test — Funnel Segmentation by device_type and traffic_source
--
-- Goal: find WHERE (not just whether) drop-off is worst. A flat overall
-- conversion number can hide a segment that's badly broken (e.g. mobile
-- checkout) offset by a segment that's doing fine (desktop). This file
-- reuses the same dedup + stage-order pattern as funnel.sql, then groups
-- by segment instead of (or in addition to) experiment_variant.
--
-- Replace `project.dataset.ecommerce_events` with your actual table path.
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
  SELECT e.*, s.stage_order
  FROM deduped_events e
  JOIN stage_lookup s USING (event_name)
),

-- device_type and traffic_source are assigned once per user at signup time
-- in this dataset (they don't vary event-to-event), so grouping by them
-- alongside user_id in the same aggregate is safe — it's a 1:1 attribute,
-- not a many-valued one we'd need to arbitrarily pick a value for.
user_max_stage AS (
  SELECT
    user_id,
    device_type,
    traffic_source,
    MAX(stage_order) AS max_stage_reached
  FROM events_with_stage
  GROUP BY user_id, device_type, traffic_source
)

-- =============================================================================
-- SECTION 1: Funnel by device_type
-- Same "reach at least this stage" + LAG stage-to-stage pattern as
-- funnel.sql, just partitioned by device_type instead of experiment_variant.
-- =============================================================================
, funnel_by_device AS (
  SELECT
    s.stage_order,
    s.event_name AS stage,
    u.device_type,
    COUNT(DISTINCT CASE WHEN u.max_stage_reached >= s.stage_order THEN u.user_id END) AS users_reached
  FROM user_max_stage u
  CROSS JOIN stage_lookup s
  GROUP BY s.stage_order, s.event_name, u.device_type
)
SELECT
  device_type,
  stage_order,
  stage,
  users_reached,
  ROUND(SAFE_DIVIDE(users_reached,
    FIRST_VALUE(users_reached) OVER (PARTITION BY device_type ORDER BY stage_order)) * 100, 2
  ) AS pct_of_top_of_funnel,
  ROUND(SAFE_DIVIDE(users_reached,
    LAG(users_reached) OVER (PARTITION BY device_type ORDER BY stage_order)) * 100, 2
  ) AS stage_to_stage_conversion_pct
FROM funnel_by_device
ORDER BY device_type, stage_order;


-- =============================================================================
-- SECTION 2: Funnel by traffic_source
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
  SELECT user_id, traffic_source, MAX(stage_order) AS max_stage_reached
  FROM events_with_stage GROUP BY user_id, traffic_source
),
funnel_by_source AS (
  SELECT
    s.stage_order, s.event_name AS stage, u.traffic_source,
    COUNT(DISTINCT CASE WHEN u.max_stage_reached >= s.stage_order THEN u.user_id END) AS users_reached
  FROM user_max_stage u CROSS JOIN stage_lookup s
  GROUP BY s.stage_order, s.event_name, u.traffic_source
)
SELECT
  traffic_source,
  stage_order,
  stage,
  users_reached,
  ROUND(SAFE_DIVIDE(users_reached,
    FIRST_VALUE(users_reached) OVER (PARTITION BY traffic_source ORDER BY stage_order)) * 100, 2
  ) AS pct_of_top_of_funnel,
  ROUND(SAFE_DIVIDE(users_reached,
    LAG(users_reached) OVER (PARTITION BY traffic_source ORDER BY stage_order)) * 100, 2
  ) AS stage_to_stage_conversion_pct
FROM funnel_by_source
ORDER BY traffic_source, stage_order;


-- =============================================================================
-- SECTION 3: Worst-performing device x traffic_source combination
-- Collapses each combination down to a single overall conversion number
-- (page_view -> purchase) and ranks worst-to-best. This is the query a
-- stakeholder actually asks for after seeing section 1/2 separately: "ok,
-- but which specific combination should we fix first?"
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
  SELECT user_id, device_type, traffic_source, MAX(stage_order) AS max_stage_reached
  FROM events_with_stage GROUP BY user_id, device_type, traffic_source
)
SELECT
  device_type,
  traffic_source,
  COUNT(DISTINCT user_id) AS total_users,
  COUNT(DISTINCT CASE WHEN max_stage_reached = 6 THEN user_id END) AS purchasers,
  ROUND(SAFE_DIVIDE(
    COUNT(DISTINCT CASE WHEN max_stage_reached = 6 THEN user_id END),
    COUNT(DISTINCT user_id)
  ) * 100, 2) AS overall_conversion_pct
FROM user_max_stage
GROUP BY device_type, traffic_source
-- Only rank combinations with enough volume to be meaningful; tiny cells
-- (e.g. 40 users) produce noisy conversion rates that look dramatic but
-- aren't reliable — the classic "small sample segment" trap.
HAVING COUNT(DISTINCT user_id) >= 100
ORDER BY overall_conversion_pct ASC;

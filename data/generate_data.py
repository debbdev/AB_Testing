"""
generate_data.py
----------------
Synthetic clickstream generator for the orbit A/B test.

Why simulate instead of scraping/downloading a real dataset?
Real A/B test exports are almost never public (they contain PII and
competitive conversion data), so for a teaching repo we build our own —
but we build it the way a real one would actually look: messy, with a
funnel that leaks hard at two specific points, and a treatment effect
that's real but small enough that you can't eyeball it with confidence.

Design choices (documented here so the README can reference them):

1. One row per event, not one row per user. This mirrors how event
   tables actually arrive (GA4 export, Segment, Snowplow) and forces the
   SQL layer to do the funnel reconstruction itself instead of getting it
   for free from a pre-aggregated table.

2. Users are assigned to control/treatment once, at the user level, not
   per-event. Randomizing at any other level (session, event) would be a
   textbook SRM (sample ratio mismatch) bug, and we want the dataset to
   be clean on that specific dimension so learners can verify it themselves
   in the significance_test.sql SRM check.

3. Drop-off is modeled as a chain of conditional probabilities
   (P(reach stage N+1 | reached stage N)), not independent per-stage
   probabilities. This is what actually produces a funnel shape instead
   of an arbitrary bar chart.

4. The treatment effect is only injected at the two checkout-adjacent
   transitions (add_to_cart -> begin_checkout, add_payment_info -> purchase).
   This is deliberate: the fictional "checkout redesign" should only
   plausibly move checkout behavior, not product browsing behavior. A lift
   at product_view would be a sign of a broken/leaky experiment (users
   seeing the new checkout somehow browsing differently) and we don't want
   the synthetic data to accidentally teach that pattern.

5. Segment effects (device_type, traffic_source) are layered independently
   of the experiment effect, so segmentation.sql has something real to find
   without it being entangled with the treatment/control split.

6. Noise is injected last, after the "true" funnel is generated, and mimics
   specific real failure modes: duplicate event rows (double-fired
   analytics tags), null timestamps (client clock issues), and a small
   number of "teleporting" users who skip a stage (client-side tracking
   gaps, e.g. an ad blocker eating one beacon but not the next).
"""

import numpy as np
import pandas as pd
from datetime import datetime, timedelta
import uuid

RNG_SEED = 42
rng = np.random.default_rng(RNG_SEED)

N_USERS = 9200
START_DATE = datetime(2026, 3, 2)
EXPERIMENT_DAYS = 21

FUNNEL_STAGES = [
    "page_view",
    "product_view",
    "add_to_cart",
    "begin_checkout",
    "add_payment_info",
    "purchase",
]

# Baseline (control) conditional conversion: P(reach stage i+1 | reached stage i)
# The two steepest drops are deliberately placed at add_to_cart->begin_checkout
# (classic "not ready to commit" drop) and add_payment_info->purchase
# (classic "sticker shock at payment / re-enters card details and bails" drop).
BASE_STAGE_TRANSITIONS = {
    "page_view->product_view": 0.70,
    "product_view->add_to_cart": 0.35,
    "add_to_cart->begin_checkout": 0.45,   # steep drop #1
    "begin_checkout->add_payment_info": 0.75,
    "add_payment_info->purchase": 0.65,    # steep drop #2
}

# Treatment (checkout redesign) only touches the checkout-adjacent transitions.
TREATMENT_LIFT = {
    "add_to_cart->begin_checkout": 0.05,     # +5pp absolute
    "add_payment_info->purchase": 0.03,      # +3pp absolute
}

DEVICE_TYPES = ["mobile", "desktop", "tablet"]
DEVICE_WEIGHTS = [0.58, 0.34, 0.08]
# Multiplicative modifiers applied to every conditional transition prob.
# Mobile converts worse across the board (small screens, checkout friction);
# desktop is the reference; tablet sits in between.
DEVICE_MODIFIER = {"mobile": 0.85, "desktop": 1.05, "tablet": 0.95}

TRAFFIC_SOURCES = ["organic", "paid_search", "paid_social", "email", "direct"]
TRAFFIC_WEIGHTS = [0.32, 0.24, 0.16, 0.13, 0.15]
# Email is high-intent (existing customers); paid_social is low-intent (impulse clicks).
TRAFFIC_MODIFIER = {
    "organic": 1.00,
    "paid_search": 1.00,
    "paid_social": 0.80,
    "email": 1.20,
    "direct": 1.10,
}


def assign_user_attributes(n_users):
    user_ids = [f"u_{i:06d}" for i in range(1, n_users + 1)]
    variants = rng.choice(["control", "treatment"], size=n_users, p=[0.5, 0.5])
    devices = rng.choice(DEVICE_TYPES, size=n_users, p=DEVICE_WEIGHTS)
    sources = rng.choice(TRAFFIC_SOURCES, size=n_users, p=TRAFFIC_WEIGHTS)
    signup_offsets = rng.integers(0, EXPERIMENT_DAYS, size=n_users)
    return pd.DataFrame(
        {
            "user_id": user_ids,
            "experiment_variant": variants,
            "device_type": devices,
            "traffic_source": sources,
            "day_offset": signup_offsets,
        }
    )


def transition_prob(stage_pair, variant, device, source):
    p = BASE_STAGE_TRANSITIONS[stage_pair]
    if variant == "treatment" and stage_pair in TREATMENT_LIFT:
        p += TREATMENT_LIFT[stage_pair]
    p *= DEVICE_MODIFIER[device]
    p *= TRAFFIC_MODIFIER[source]
    return float(np.clip(p, 0.01, 0.98))


def simulate_session(user_row):
    """Walk one user through the funnel, returning a list of event dicts."""
    variant = user_row.experiment_variant
    device = user_row.device_type
    source = user_row.traffic_source
    session_id = f"s_{uuid.uuid4().hex[:12]}"

    base_time = START_DATE + timedelta(days=int(user_row.day_offset))
    base_time += timedelta(
        hours=int(rng.integers(0, 24)), minutes=int(rng.integers(0, 60))
    )

    events = []
    current_time = base_time
    reached_stage_idx = 0  # page_view always happens

    events.append((user_row.user_id, session_id, current_time, "page_view", variant, device, source))

    for i in range(len(FUNNEL_STAGES) - 1):
        stage_pair = f"{FUNNEL_STAGES[i]}->{FUNNEL_STAGES[i + 1]}"
        p = transition_prob(stage_pair, variant, device, source)
        if rng.random() < p:
            # Time between funnel steps: quick early on, slower at checkout
            # (users read shipping/payment info) — this feeds realistic
            # event_timestamp spread rather than uniform gaps.
            gap_minutes = rng.exponential(scale=2.5 if i < 2 else 6.0)
            current_time = current_time + timedelta(minutes=gap_minutes)
            events.append(
                (user_row.user_id, session_id, current_time, FUNNEL_STAGES[i + 1], variant, device, source)
            )
            reached_stage_idx = i + 1
        else:
            break

    return events, reached_stage_idx


def inject_skip_step_noise(events, skip_rate=0.015):
    """A small fraction of sessions silently drop one interior event
    (simulating a tracking beacon that never fired), while the user's
    real behavior still reached later stages. This is why funnel SQL
    can't just assume monotonic stage-by-stage presence."""
    if len(events) <= 2 or rng.random() >= skip_rate:
        return events
    # never drop page_view (session anchor) or the final reached stage
    drop_idx = rng.integers(1, len(events) - 1)
    return [e for i, e in enumerate(events) if i != drop_idx]


def main():
    users = assign_user_attributes(N_USERS)

    all_events = []
    reached_stage_counts = {stage: 0 for stage in FUNNEL_STAGES}

    for row in users.itertuples(index=False):
        events, reached_idx = simulate_session(row)
        events = inject_skip_step_noise(events)
        all_events.extend(events)
        for stage in FUNNEL_STAGES[: reached_idx + 1]:
            reached_stage_counts[stage] += 1

    df = pd.DataFrame(
        all_events,
        columns=[
            "user_id",
            "session_id",
            "event_timestamp",
            "event_name",
            "experiment_variant",
            "device_type",
            "traffic_source",
        ],
    )

    # --- Noise pass 1: duplicate events -------------------------------
    # Simulates a double-fired analytics tag (extremely common in real GA4/GTM
    # setups when a page has two competing listeners on the same button).
    dup_frac = 0.02
    dup_rows = df.sample(frac=dup_frac, random_state=RNG_SEED).copy()
    dup_rows["event_timestamp"] = dup_rows["event_timestamp"] + pd.to_timedelta(
        rng.integers(1, 5, size=len(dup_rows)), unit="s"
    )
    df = pd.concat([df, dup_rows], ignore_index=True)

    # --- Noise pass 2: null/missing timestamps -------------------------
    # Simulates client-side clock/serialization failures. These rows are
    # still valid events (the user did the thing) but timestamp-dependent
    # logic (sequencing, session windows) has to handle them explicitly.
    null_ts_frac = 0.006
    null_idx = df.sample(frac=null_ts_frac, random_state=RNG_SEED + 1).index
    df.loc[null_idx, "event_timestamp"] = pd.NaT

    # --- Noise pass 3: late/out-of-order timestamps ---------------------
    # Simulates offline-mode events that sync late (mobile app reconnects).
    late_frac = 0.004
    late_idx = df.sample(frac=late_frac, random_state=RNG_SEED + 2).index
    df.loc[late_idx, "event_timestamp"] = df.loc[late_idx, "event_timestamp"] + pd.to_timedelta(
        rng.integers(2, 10, size=len(late_idx)), unit="D"
    )

    df = df.sort_values(["user_id", "event_timestamp"]).reset_index(drop=True)

    # Re-order columns to match the spec.
    df = df[
        [
            "user_id",
            "session_id",
            "event_timestamp",
            "event_name",
            "device_type",
            "traffic_source",
            "experiment_variant",
        ]
    ]

    out_path = "data/ecommerce_events.csv"
    df.to_csv(out_path, index=False)

    print(f"Wrote {len(df):,} rows to {out_path}")
    print(f"Unique users: {users.shape[0]:,}")
    print("\nTrue (pre-noise) funnel reach counts, all users:")
    for stage in FUNNEL_STAGES:
        print(f"  {stage:<20} {reached_stage_counts[stage]:>6,}")

    variant_purchases = (
        df[df.event_name == "purchase"]
        .drop_duplicates("user_id")
        .groupby("experiment_variant")
        .size()
    )
    variant_totals = users.groupby("experiment_variant").size()
    print("\nTrue purchase conversion rate by variant (sanity check):")
    for v in ["control", "treatment"]:
        n_purchase = variant_purchases.get(v, 0)
        n_total = variant_totals.get(v, 0)
        print(f"  {v:<10} {n_purchase:>5,} / {n_total:<5,} = {n_purchase / n_total:.4f}")


if __name__ == "__main__":
    main()

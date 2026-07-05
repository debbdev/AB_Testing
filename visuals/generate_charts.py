"""
generate_charts.py
-------------------
Standalone chart generator for the orbit funnel/A-B analysis. Reproduces
the same funnel-reconstruction logic as sql/funnel.sql and sql/segmentation.sql
in pandas, purely so the charts can be regenerated without a BigQuery
connection (e.g. for a portfolio README that needs static PNGs).

Run from the repo root:  python3 visuals/generate_charts.py
"""

import pandas as pd
import matplotlib.pyplot as plt
import seaborn as sns

sns.set_theme(style="whitegrid", font_scale=1.0)

FUNNEL_STAGES = [
    "page_view",
    "product_view",
    "add_to_cart",
    "begin_checkout",
    "add_payment_info",
    "purchase",
]
STAGE_ORDER = {s: i + 1 for i, s in enumerate(FUNNEL_STAGES)}


def load_and_clean(path="data/ecommerce_events.csv"):
    df = pd.read_csv(path, parse_dates=["event_timestamp"])
    # Same dedup key as the SQL: user_id + session_id + event_name, keep earliest.
    df = df.sort_values("event_timestamp").drop_duplicates(
        subset=["user_id", "session_id", "event_name"], keep="first"
    )
    df["stage_order"] = df["event_name"].map(STAGE_ORDER)
    return df


def user_max_stage(df, group_cols):
    # One row per user (+ group_cols, which must be per-user-constant attributes),
    # carrying the furthest funnel stage reached — mirrors user_max_stage in SQL.
    agg_cols = ["user_id"] + group_cols
    return df.groupby(agg_cols, as_index=False)["stage_order"].max().rename(
        columns={"stage_order": "max_stage_reached"}
    )


def funnel_counts_by(df, group_col):
    umax = user_max_stage(df, [group_col])
    rows = []
    for group_val, g in umax.groupby(group_col):
        for stage, order in STAGE_ORDER.items():
            reached = (g["max_stage_reached"] >= order).sum()
            rows.append({group_col: group_val, "stage": stage, "stage_order": order, "users_reached": reached})
    return pd.DataFrame(rows)


def chart_funnel_dropoff(df, out_path="visuals/funnel_dropoff.png"):
    counts = funnel_counts_by(df, "experiment_variant")
    pivot = counts.pivot(index="stage", columns="experiment_variant", values="users_reached")
    pivot = pivot.reindex(FUNNEL_STAGES)

    # Normalize to % of that variant's top-of-funnel so the two variants
    # (which may have slightly different total user counts) are comparable.
    pivot_pct = pivot.div(pivot.iloc[0], axis=1) * 100

    fig, ax = plt.subplots(figsize=(9, 5.5))
    x = range(len(FUNNEL_STAGES))
    width = 0.35
    ax.bar([i - width / 2 for i in x], pivot_pct["control"], width, label="Control", color="#6b7280")
    ax.bar([i + width / 2 for i in x], pivot_pct["treatment"], width, label="Treatment", color="#2563eb")

    for i, stage in enumerate(FUNNEL_STAGES):
        ax.text(i - width / 2, pivot_pct["control"].iloc[i] + 1.5, f"{pivot_pct['control'].iloc[i]:.1f}%",
                 ha="center", fontsize=8, color="#374151")
        ax.text(i + width / 2, pivot_pct["treatment"].iloc[i] + 1.5, f"{pivot_pct['treatment'].iloc[i]:.1f}%",
                 ha="center", fontsize=8, color="#1e3a8a")

    ax.set_xticks(list(x))
    ax.set_xticklabels([s.replace("_", " ").title() for s in FUNNEL_STAGES], rotation=20, ha="right")
    ax.set_ylabel("% of top-of-funnel users")
    ax.set_title("orbit Funnel Drop-off: Control vs. Treatment")
    ax.set_ylim(0, 110)
    ax.legend()
    fig.tight_layout()
    fig.savefig(out_path, dpi=150)
    plt.close(fig)
    print(f"Wrote {out_path}")


def chart_conversion_by_segment(df, out_path="visuals/conversion_by_segment.png"):
    fig, axes = plt.subplots(1, 2, figsize=(12, 5))

    for ax, col, title in zip(axes, ["device_type", "traffic_source"], ["Device Type", "Traffic Source"]):
        umax = user_max_stage(df, [col])
        summary = umax.groupby(col).agg(
            total_users=("user_id", "count"),
            purchasers=("max_stage_reached", lambda s: (s >= STAGE_ORDER["purchase"]).sum()),
        )
        summary["conversion_pct"] = summary["purchasers"] / summary["total_users"] * 100
        summary = summary.sort_values("conversion_pct", ascending=False)

        bars = ax.bar(summary.index, summary["conversion_pct"], color="#2563eb")
        for b, v in zip(bars, summary["conversion_pct"]):
            ax.text(b.get_x() + b.get_width() / 2, v + 0.1, f"{v:.2f}%", ha="center", fontsize=9)
        ax.set_title(f"Purchase Conversion by {title}")
        ax.set_ylabel("Conversion rate (%)")
        ax.tick_params(axis="x", rotation=20)

    fig.tight_layout()
    fig.savefig(out_path, dpi=150)
    plt.close(fig)
    print(f"Wrote {out_path}")


def main():
    df = load_and_clean()
    chart_funnel_dropoff(df)
    chart_conversion_by_segment(df)


if __name__ == "__main__":
    main()

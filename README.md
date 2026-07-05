# orbit: A/B Testing & Funnel Drop-off Analysis

**The business question:** Where are users dropping off in the orbit
checkout funnel, and did our checkout redesign (the "treatment" experience)
actually move the needle on purchase conversion — or does it just look like
it did?

In this project, every data-cleaning decision,
every SQL pattern, and every statistical step is explained, not just
executed. The dataset is synthetic (there's no way to publish a real
company's conversion data), but it's built to misbehave the way real
clickstream data actually does — duplicate events, missing timestamps,
users who skip logged steps — so the SQL has to earn its numbers instead of
reading them off a clean table.

---

## 1. The data

`data/generate_data.py` simulates 9,200 users moving through a six-stage
funnel:

```
page_view → product_view → add_to_cart → begin_checkout → add_payment_info → purchase
```

Users are randomized 50/50 into `control` (the existing checkout) and
`treatment` (the redesigned checkout) **at the user level, once** — not per
event or per session. Randomizing at any finer grain than the actual unit of
analysis is a common, hard-to-notice bug (a user could churn between
"versions" mid-session), so the generator deliberately avoids it, and
`sql/significance_test.sql` includes a sample-ratio-mismatch (SRM) check that
would catch this class of bug if it existed.

**Built-in realism (and its limits):**

| Design choice                                                                                                                                                              | Why                                                                                                                 | Known limitation                                                                                                                                                                                      |
| -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Conditional stage-transition probabilities (not independent per-stage rates)                                                                                               | Produces an actual funnel shape — each stage's population is the previous stage's survivors                         | Real funnels have stage-skipping paths (e.g., "buy again" shortcuts) this model doesn't capture                                                                                                       |
| Treatment only lifts the two checkout-adjacent transitions (`add_to_cart→begin_checkout`, `add_payment_info→purchase`)                                                     | A checkout redesign should plausibly change checkout behavior, not product-browsing behavior                        | Real redesigns sometimes have spillover effects (e.g., faster checkout → more repeat browsing) that this model doesn't simulate                                                                       |
| Device (`mobile`/`desktop`/`tablet`) and traffic source (`organic`/`paid_search`/`paid_social`/`email`/`direct`) modifiers, layered independently of the experiment effect | Gives `segmentation.sql` a real signal to find that isn't entangled with the treatment/control split                | Real segment effects usually interact with treatment (e.g., a redesign might help mobile more than desktop); this dataset assumes they don't, which is itself a simplifying assumption worth flagging |
| Duplicate event rows, null timestamps, late/out-of-order timestamps, and a small "skipped step" rate                                                                       | Real analytics pipelines produce exactly these failure modes (double-fired tags, client clock issues, offline sync) | The noise rates (2% duplicates, 0.6% null timestamps, 1.5% skipped steps) are guesses at plausibility, not measured from a real system                                                                |

Run it yourself:

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
python3 data/generate_data.py
```

This writes `data/ecommerce_events.csv` (~19,600 rows after noise injection,
9,200 unique users) with a fixed random seed (42) for reproducibility.

---

## 2. Data cleaning: the decisions, explained

**Deduplication — `GROUP BY user_id, session_id, event_name`, keep the
earliest timestamp.** A duplicate analytics fire (two competing click
listeners on the same button, a page reload that re-sends a beacon) produces
two rows that are the _same semantic event_ a few seconds apart. Deduping on
the full row would keep both, since the timestamps differ. Deduping on the
event's identity — user, session, and what happened — and taking `MIN(timestamp)`
collapses it correctly to "the first time this user did this in this session."

**Null timestamps — kept, not dropped.** A null `event_timestamp` still
represents a real user action (they did the thing; the client just failed to
serialize _when_). Dropping these rows would silently undercount funnel
reach. They only become a problem for time-based logic (session windowing,
sequencing by time) — which this analysis avoids relying on for the core
funnel counts, using event presence instead.

**Partial/skipped sessions — handled via a monotonicity assumption.** ~1.5%
of simulated sessions are missing an interior event (e.g., a user has
`page_view` and `begin_checkout` logged, but not `add_to_cart`, because a
tracking beacon never fired). Rather than treating this user as "didn't add
to cart," the funnel logic assumes reaching a later stage implies all
earlier stages happened — `MAX(stage_order)` per user, then "reached stage
N" = "max stage reached >= N." This is a real modeling assumption, not a
neutral default: it will overcount early-stage reach if a user genuinely
teleported into checkout via some other path (cart recovery email, saved
cart) rather than a logging gap. With real data, you'd want to validate the
skip rate against known tracking reliability metrics before trusting it.

**Late/out-of-order timestamps** — a small fraction of events (offline-mode
syncs) arrive with timestamps days after the rest of that user's session.
These are left as-is; the funnel-reach logic doesn't depend on strict time
ordering, only on which events occurred at all, so this noise doesn't
corrupt the conversion counts — but it would corrupt any time-to-convert or
session-duration analysis layered on top, which is why this project doesn't
attempt one.

---

## 3. The funnel, walked through with real numbers

Full query: [`sql/funnel.sql`](sql/funnel.sql). Logic: dedupe → map each
event to an ordinal stage (`page_view=1` … `purchase=6`) → find each user's
furthest stage via `MAX(stage_order)` → cross-join against the 6 stages and
count, per variant, how many users reached at least that stage → use
`FIRST_VALUE()` and `LAG()` window functions to get "% of top-of-funnel" and
"stage-to-stage conversion" without a self-join.

_(Why window functions over a self-join for the stage-to-stage math:
`LAG(users_reached) OVER (PARTITION BY variant ORDER BY stage_order)` reads
directly as "the previous stage's count," computed in one pass over data
already sorted for that purpose. A self-join to fetch the same value would
need `funnel_counts a JOIN funnel_counts b ON a.stage_order = b.stage_order + 1
AND a.variant = b.variant` — the same relationship, more code, and it breaks
silently if a stage number is ever skipped.)_

**Funnel reached (% of that variant's top-of-funnel users):**

| Stage            | Control | Treatment |
| ---------------- | ------- | --------- |
| page_view        | 100.0%  | 100.0%    |
| product_view     | 65.1%   | 64.3%     |
| add_to_cart      | 21.4%   | 20.6%     |
| begin_checkout   | 9.3%    | 10.9%     |
| add_payment_info | 7.0%    | 8.6%      |
| purchase         | 4.9%    | 6.2%      |

**Stage-to-stage conversion rate:**

| Transition                        | Control | Treatment |
| --------------------------------- | ------- | --------- |
| page_view → product_view          | 65.1%   | 64.3%     |
| product_view → add_to_cart        | 32.9%   | 32.1%     |
| add_to_cart → begin_checkout      | 43.5%   | 52.9%     |
| begin_checkout → add_payment_info | 75.6%   | 78.9%     |
| add_payment_info → purchase       | 69.3%   | 72.0%     |

**The single biggest drop-off point (both variants): `product_view →
add_to_cart`**, losing ~67% of users at that step — bigger than either
checkout-adjacent drop. This is worth sitting with: **the funnel's largest
leak is upstream of the thing we tested.** The treatment measurably improved
the two transitions it targeted (`add_to_cart→begin_checkout` jumped from a
56.5% drop to a 47.1% drop; `add_payment_info→purchase` improved from a
30.7% drop to a 28.0% drop) — the redesign did exactly what it was built to
do. But it left the browse-to-cart drop essentially untouched (67.1% vs.
67.9% drop, a gap well within noise). **A successful A/B test result doesn't
automatically mean you fixed the biggest problem** — it means you fixed the
problem you tested. That's a distinction worth making explicit to
stakeholders, because "the test won" and "we found our biggest leak" are
easy to conflate.

---

## 4. Segmentation: where is drop-off worst?

Full query: [`sql/segmentation.sql`](sql/segmentation.sql).

**By device type**, purchase conversion (page_view → purchase):

| Device  | Conversion |
| ------- | ---------- |
| Desktop | 9.60%      |
| Tablet  | 5.15%      |
| Mobile  | 3.15%      |

**By traffic source:**

| Source      | Conversion |
| ----------- | ---------- |
| Email       | 11.66%     |
| Direct      | 7.83%      |
| Paid search | 4.82%      |
| Organic     | 4.58%      |
| Paid social | 0.83%      |

**Worst-performing combinations** (minimum 100 users, to avoid drawing
conclusions from noisy small cells):

| Device  | Source      | Users | Conversion |
| ------- | ----------- | ----- | ---------- |
| Tablet  | Paid social | 125   | 0.00%      |
| Mobile  | Paid social | 822   | 0.36%      |
| Desktop | Paid social | 492   | 1.83%      |
| Mobile  | Organic     | 1,683 | 2.61%      |
| Mobile  | Paid search | 1,227 | 2.61%      |

...vs. the best: **Desktop + Email at 19.41%.** Paid social traffic converts
worst across every device, and mobile converts worst across every source —
those two effects stack, which is why mobile paid-social is functionally a
dead zone in this dataset. In a real analysis, this is where you'd ask
whether paid social spend is buying qualified traffic at all, independent of
anything the checkout redesign could fix.

---

## 5. The significance test — a worked stats lesson

Full SQL: [`sql/significance_test.sql`](sql/significance_test.sql). Full
Python (with an exact p-value and a library cross-check): [`notebooks/stats_validation.ipynb`](notebooks/stats_validation.ipynb).

**Null hypothesis (H0):** the checkout redesign has no effect on purchase
conversion; `p_control = p_treatment`, and the gap we see is sampling noise.

**Alternative hypothesis (H1):** `p_treatment ≠ p_control` — two-tailed,
because we're not assuming in advance that a redesign can only help.

**Test used:** two-proportion z-test. This compares two proportions (a
purchased/didn't-purchase binomial outcome) with large sample sizes — the
right tool here, not a t-test (which compares means of continuous data with
unknown variance) or a naive "just compare the two percentages" eyeball
check. It's mathematically equivalent to a chi-square test of independence
on the 2×2 (variant × purchased) table — for this exact setup, `chi_sq = z²`.

**Why the SQL only gets you partway:** BigQuery standard SQL has no built-in
normal CDF function, so `significance_test.sql` computes everything up
through the pooled standard error and the z-score — fully explicit, no
library calls — and then hands off the very last step (z-score → exact
p-value) to `scipy.stats.norm` in the notebook. That handoff point is
deliberate: it's the one place a library is genuinely required, not a
shortcut taken out of laziness.

**Results:**

| Metric                  | Value                    |
| ----------------------- | ------------------------ |
| Control conversion      | 226 / 4,633 = **4.88%**  |
| Treatment conversion    | 283 / 4,567 = **6.20%**  |
| Absolute lift           | **+1.32 pp**             |
| Relative lift           | **+27.0%**               |
| Pooled p (under H0)     | 0.0553                   |
| z-score                 | **2.766**                |
| p-value (two-tailed)    | **0.0057**               |
| 95% CI on absolute lift | **[+0.38 pp, +2.25 pp]** |

**Verdict:** statistically significant at α=0.05 (p=0.0057 < 0.05) — we
reject H0. The confidence interval excludes zero, consistent with a real
effect. The SRM check (control: 4,633 users, treatment: 4,567 — chi-square
= 0.47, p=0.49) shows no evidence the randomization itself was broken, so
there's no obvious reason to distrust this result on data-quality grounds.

**But — power matters, and this is where it gets interesting.** A
minimum-sample-size calculation (80% power, α=0.05, targeting the effect
size we actually observed) says we needed **~4,719 users per group**. We
had **4,633 (control) and 4,567 (treatment)** — just under that line. Working
backward, the _achieved_ power at our actual sample size was **79.0%**,
just shy of the conventional 80% threshold.

This is a genuinely common real-world situation, and it's worth naming
precisely: **the test came back significant, but the experiment was
borderline-underpowered for the effect size it happened to land on.**
That's not a contradiction — significance and power are different
questions ("is this real?" vs. "how good were our odds of detecting it if
it is?") — but it means the _magnitude_ of the lift (27% relative) should be
treated with more humility than the p-value alone suggests. If the true
effect were slightly smaller, an experiment this size would have missed it
more often than not. The honest move here is to treat this as a positive
result worth acting on, while flagging that a confirmatory replication (or
simply running longer) would meaningfully tighten the confidence interval
before, say, sizing a company-wide rollout's expected revenue impact off of
it.

**What this test does _not_ prove:**

- **Causation beyond this window.** The test says the groups converted
  differently _during this experiment_, assuming randomization worked (which
  the SRM check supports). It doesn't rule out a confound that happened to
  correlate with assignment in some segment too small for the SRM check to
  catch.
- **Durability.** A new checkout can convert better in week one just because
  it's novel and users pay closer attention, not because it's actually
  better — the classic **novelty effect**. This dataset spans a flat 3-week
  window with no week-over-week decay modeled in; a real analysis should
  explicitly check whether the treatment's lift is stable or shrinking
  across the experiment's duration before trusting it as a steady-state
  number.
- **Generalization across segments.** Section 4 shows conversion varies
  enormously by device and traffic source. This test reports one pooled
  lift number; it does not claim the lift is uniform across segments, and
  small-segment effects (see the 100-user minimum-volume filter in
  `segmentation.sql`) shouldn't be trusted at the same confidence level as
  the pooled result.
- **Practical significance regardless of statistical significance.** Had the
  p-value come back at, say, 0.15, a +1.3pp absolute lift might still be
  _practically_ significant (worth shipping) if it were cheap to build and
  low-risk — statistical significance and business significance are
  related but separate judgment calls, and a real writeup should make both
  explicitly rather than treating p<0.05 as the only bar that matters.

---

## 6. What I'd do differently with real production data

- **Sequential testing / the peeking problem.** This analysis treats the
  3-week window as a single fixed-horizon test, checked once at the end.
  Real teams look at dashboards daily, and repeatedly checking a p-value
  against α=0.05 inflates the true false-positive rate far above 5% (the
  "peeking problem"). Production experiments should use a sequential
  testing correction (e.g., always-valid p-values / mSPRT, or a pre-registered
  fixed sample size with no early stopping) rather than a naive fixed-alpha
  check applied at an arbitrary glance.
- **CUPED (or a similar variance-reduction technique).** If pre-experiment
  behavioral data exists (e.g., each user's historical conversion propensity),
  CUPED can substantially shrink the confidence interval without collecting
  a single additional user, by regressing out variance explained by a
  pre-experiment covariate. Given how close this experiment sat to its power
  threshold, CUPED is exactly the kind of technique that could have turned a
  borderline-powered result into a comfortably-powered one.
- **Guardrail metrics.** This analysis optimizes for purchase conversion in
  isolation. A real checkout redesign rollout should also monitor guardrails
  it could plausibly harm even while conversion goes up — refund rate, average
  order value, page load time / Core Web Vitals, customer support ticket
  volume — since a redesign that converts more but refunds more, or converts
  more by adding urgency-driven dark patterns, isn't an unambiguous win.
- **Novelty-effect-aware duration.** Given the caveat above, a real version
  of this test should run long enough (or explicitly compare early-window
  vs. late-window lift) to distinguish "genuinely better" from "temporarily
  more interesting."
- **Per-segment power, not just pooled power.** The segmentation results
  here are descriptive only — none of the device/traffic-source cells were
  tested for treatment-effect heterogeneity (i.e., "does the redesign help
  mobile more than desktop?") because most individual segments are far too
  small to detect anything reliably at this overall sample size. A
  follow-up experiment specifically powered to detect segment-level
  treatment effects (or a longer-running test with more total users) would
  be needed before making segment-specific rollout decisions.

---

## Repo structure

```
/data
  generate_data.py        - synthetic event generator (seeded, documented assumptions)
  ecommerce_events.csv     - generated output (~19.6k rows, 9,200 users)
/sql
  funnel.sql               - funnel table, stage-to-stage rates, biggest drop-off
  segmentation.sql         - funnel by device_type, by traffic_source, worst combos
  significance_test.sql    - two-proportion z-test (manual math) + SRM check
/notebooks
  stats_validation.ipynb   - exact p-value, library cross-check, power analysis, verdict
/visuals
  generate_charts.py       - chart generator (pandas + matplotlib/seaborn)
  funnel_dropoff.png       - control vs. treatment funnel chart
  conversion_by_segment.png- conversion by device_type / traffic_source
requirements.txt
README.md
```

**To reproduce everything from scratch:**

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt

python3 data/generate_data.py                # generates data/ecommerce_events.csv
python3 visuals/generate_charts.py           # generates visuals/*.png
jupyter nbconvert --to notebook --execute --inplace notebooks/stats_validation.ipynb
```

The `.sql` files are written for BigQuery (standard SQL: `SAFE_DIVIDE`,
`QUALIFY`, `UNNEST`/`STRUCT` array literals) and expect
`ecommerce_events.csv` loaded into a table at the path referenced in each
file's `FROM` clause — swap in your own `project.dataset.table`.

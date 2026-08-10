# E-Commerce Growth Analysis: Five Business Questions and the Metric Traps Behind Them

> This project uses pure SQL to analyse ~100,000 real orders from the Brazilian e-commerce platform Olist.
>
> **Central thesis: a single "GMV" number, computed four equally-defensible ways, produces different
> month-over-month growth — and in some months one definition shows growth while another shows decline.**
> This project implements all four definitions, compares them, and documents which decision each one serves.
>
> The point isn't "I can write SQL." It's *how many judgment calls have to be made before a number even exists.*

> 📌 Note: this README focuses on **method and reasoning**. Concrete figures are intentionally left out —
> reproduce them by running the project (see *How to reproduce* below). Hard-coding results into a repo
> risks leaving behind numbers that go stale or fail to match. Every SQL file ends with a conclusions block
> to fill in once you've run it.

---

## Contents

| File | Question it answers | Technical focus |
|------|---------------------|-----------------|
| [`sql/02_data_quality.sql`](sql/02_data_quality.sql) | Can this data be trusted? | Grain checks, orphan records, `NOT EXISTS` vs `NOT IN` |
| [`sql/03_gmv_definitions.sql`](sql/03_gmv_definitions.sql) | What actually *is* GMV? | Metric-layer design, quantifying definition drift |
| [`sql/04_cohort_retention.sql`](sql/04_cohort_retention.sql) | Do customers come back? | Cohort grid completion, right-censoring, RFM |
| [`sql/05_funnel.sql`](sql/05_funnel.sql) | Where do orders stall? | Time-windowed funnel, percentiles, delivery→review attribution |
| [`sql/06_ab_test.sql`](sql/06_ab_test.sql) | Are the experiment results credible? | SRM check, A/A calibration, MDE sizing |
| [`sql/07_query_optimization.sql`](sql/07_query_optimization.sql) | Why is this query slow? | Execution-plan diagnosis, three optimization cases |

---

## 🔍 Finding 1: Use the wrong ID and repeat-purchase rate becomes 0% — silently

Olist's customer table has two IDs:

- `customer_id` — an **order-level** identifier. The same person gets a brand-new ID on every order.
- `customer_unique_id` — the actual person.

Run a retention analysis on `customer_id` and the SQL is syntactically perfect and throws no error,
but **the repeat-purchase rate is identically 0%** — because each `customer_id` maps to exactly one order,
so a "person who ordered twice" can never exist. Only `customer_unique_id` reveals real returning customers.

`02_data_quality.sql` runs both versions side by side so the wrong conclusion and the right one sit next to each other.

The dangerous part of this bug is that **it never fails**. It just quietly tells you "we have no returning
customers," and that conclusion goes straight into the weekly report.

> The habit this taught me: on any new dataset, the first thing I do is run `count(*)` vs `count(distinct key)`
> on every candidate key, establishing each table's true grain before writing any business logic.

---

## 🔍 Finding 2: Four GMV definitions, each serving a different decision

When a manager asks "what was GMV last month," three questions must be answered before reporting a number:
**Do cancelled orders count? Does shipping count? Are voucher discounts deducted?**

| Definition | Incl. cancelled | Incl. shipping | Deduct vouchers | Serves |
|------------|-----------------|----------------|-----------------|--------|
| A Gross merchandise | ✅ | ✅ | ❌ | Reporting platform scale externally |
| B Valid GMV | ❌ | ✅ | ❌ | Operations targets (default) |
| C Goods GMV | ❌ | ❌ | ❌ | Category / assortment analysis |
| D Cash collected | ❌ | ✅ | ✅ | Finance reconciliation, cash flow |

**None of them is "the right one"** — the choice depends on what decision the number feeds.
`03_gmv_definitions.sql` implements all four as a single reusable metric view (`v_order_gmv`), so a change
in definition happens in one place and every downstream query stays consistent. This is exactly the problem
dbt / metric layers solve — and it can be expressed in pure SQL.

**The real danger isn't the difference in totals — it's the difference in trend.** The file's final query
compares month-over-month growth across all four definitions and flags months where one says "up" and another
says "down." Without a shared definition, the review meeting for such a month is an argument about definitions,
not about the business.

> A concrete technical point worth explaining: this uses `LEFT JOIN`, not `INNER JOIN`, because cancelled
> orders may have no line items / payment records. `INNER JOIN` would silently drop them, and definition A
> ("includes cancelled orders") would no longer live up to its name — **the choice of join type changes the
> metric definition itself.**

---

## 🔍 Finding 3: The bottom-right of a cohort matrix should be NULL, not 0

Two traps almost everyone hits when building a retention matrix:

**Trap 1: months with no activity vanish from the results.**
`GROUP BY` only emits combinations that have data, so empty gap-months disappear and the retention curve
comes out broken. Fix: use `generate_series` to build a complete (cohort × period) grid first, then `LEFT JOIN`
the real data.

**Trap 2: periods that haven't happened yet get filled with 0.**
The July-2018 cohort simply hasn't lived to reach M6, yet many implementations hand it a `0.00`.
Downstream charts render that 0 as "retention dropped to zero," producing an entirely fictitious cliff.

This project's handling: the upper bound of `generate_series` is **computed per cohort**, so unobserved cells
are never generated in the first place; the pivot then returns an explicit `NULL`. The bottom-right of the
matrix is therefore a staircase of NULLs — which is correct, not a gap:

```
cohort    users  observable_periods   M0     M1    M2    M3    M4    M5    M6
2018-03    ...          5             100.0  ...   ...   ...   ...   ...   NULL
2018-04    ...          4             100.0  ...   ...   ...   ...  NULL   NULL
2018-06    ...          2             100.0  ...   ...  NULL  NULL  NULL   NULL
2018-07    ...          1             100.0  ...  NULL  NULL  NULL  NULL   NULL
```

> If the bottom-right of your matrix is full of 0s, it's wrong — and nobody will ever warn you.

The file also includes an RFM segmentation to answer "how much is each customer worth" — retention tells you
*whether they're still here*, RFM tells you *how much they're worth*; you need both.

---

## 🔍 Finding 4: "Final delivery rate" hides the real experience problem

Reporting only a high final delivery rate is not enough. `05_funnel.sql` computes the completion rate for
payment, shipping and delivery across a set of time windows (1/3/7/15/30/60 days), separating "fulfilment
eventually completes" from "how long the customer waits":

| Window | Payment approved | Shipped | Delivered |
|--------|------------------|---------|-----------|
| 1 day | … | … | … |
| 7 days | … | … | … |
| 15 days | … | … | … |
| 30 days | … | … | … |

(Fill in the figures after reproducing.)

The direction of the conclusion is clear: **the final delivery rate is high, but the delivery rate within a
short window is much lower** — meaning fulfilment does complete, but average wait time is long. That's an
experience problem, not a fulfilment-capacity problem, and the two have completely different fixes.

The file also **links delivery delay to review score**: bucketing by "early / on-time / 1–3 days late /
7+ days late" and seeing how the bad-review rate climbs steeply with delay. That relationship converts
directly into an action: how many bad reviews a given reduction in the delay rate would prevent.

### A trade-off that must be stated

`order_status` and the timestamps contradict each other: some orders have status `delivered` but no delivery
timestamp.

**I chose to trust the timestamp**, because status is an operational field that can be edited by hand, whereas
the timestamp is the product of a system event. Someone else might make the opposite choice, and the two
reports' "delivery rate" would no longer match — which is precisely why a metric-definition document has to exist.

---

## 🔍 Finding 5: A calibrated A/B analysis pipeline

The dataset has no experiment, so groups are constructed with an md5 hash. This makes it **essentially an
A/A test** — which is not a flaw but the most valuable part: an A/A test is the standard way to validate
that an experiment platform is correct.

`06_ab_test.sql` follows three gates strictly:

**Gate 1: SRM (Sample Ratio Mismatch) check.**
A chi-square test first confirms the split ratio isn't imbalanced. If the split itself is broken, everything
downstream is precise computation on wrong data.
(Uses α=0.001 rather than 0.05: an SRM is usually a serious system bug, so prefer missing it over frequent false alarms.)

**Gate 2: unit of analysis = unit of randomization.**
Randomize by user, so you must aggregate to the user before comparing. Comparing by order lets heavy users
contribute many rows, understating variance and manufacturing false significance.

**Gate 3: A/A calibration.**
Runs 20 A/A tests with different salts and counts false positives. The theoretical expectation is ~1
(the 95% interval of Binomial(20, 0.05) is roughly 0–3). A false-positive rate within that range → the
pipeline is correct.

**Bonus: MDE sizing.**
What a stakeholder really wants to know is usually not "is it significant" but "if there really were a 2%
lift, could my current traffic detect it." The file computes the minimum detectable effect for GMV at the
current sample size. Because GMV is heavy-tailed with a high coefficient of variation, the MDE is large —
in practice I'd recommend winsorizing or switching to a lower-variance proxy metric.

---

## ⚡ Query optimization: three cases

In `07_query_optimization.sql` each case has a **slow** and a **fast** version; running
`EXPLAIN (ANALYZE, BUFFERS)` on each shows the plan difference. The point isn't "how many times faster" —
it's **being able to explain why**:

### Case 1: correlated subquery → window function
The slow version ranks with a correlated subquery; the plan shows a `SubPlan` node with `loops` equal to the
outer row count — direct evidence of the N+1 pattern (O(n²)). Switching to
`row_number() OVER (PARTITION BY ...)` turns it into a single `WindowAgg` (`loops=1`). The key isn't "window
functions are faster" — it's that **the repeated per-row scan was eliminated.**

### Case 2: wrapping a column in a function kills the index
`WHERE to_char(ts,'YYYY-MM') = '2018-03'` triggers a full table scan, because the index stores the value of
`ts`, not of `to_char(ts)`. Rewriting it as the sargable range `ts >= '2018-03-01' AND ts < '2018-04-01'`
lets the index be used (`Seq Scan` → `Index Scan`).

> A silent bug along the way: `BETWEEN '2018-03-01' AND '2018-03-31'` misses every order after 00:00 on
> March 31. A day lost per month. So time ranges always use `>=` with `<`.

### Case 3: predicate pushdown
The slow version joins all tables first and then filters; the intermediate result after the `Hash Join` is far
larger than the final result — much of the join work is wasted. Pushing the filter before the join (shrinking
the order set first with `CTE AS MATERIALIZED`) reduces the intermediate result by an order of magnitude.
It also removes a completely unused `customers` join — the kind of "zombie join" that's very common in
long-lived reporting SQL.

> How I record an optimization: symptom → evidence (which node is the bottleneck) → root cause → fix →
> result → **cost**. The last item matters most: `MATERIALIZED` blocks the planner from inlining, which can
> be slower when the data distribution changes, so it needs periodic review. Being able to name the cost shows
> you're weighing trade-offs, not reciting "20 rules of SQL optimization."

---

## 🚀 How to reproduce

```bash
# 1. Download the data (see data/README.md)
kaggle datasets download -d olistbr/brazilian-ecommerce -p data --unzip

# 2. Start the database
docker compose up -d

# 3. Create tables + load + build indexes
docker compose exec -T db psql -U olist -d olist -f /sql/00_schema.sql
docker compose exec -T db psql -U olist -d olist -f /sql/01_load.sql

# 4. Run the analyses in order
for f in 02_data_quality 03_gmv_definitions 04_cohort_retention \
         05_funnel 06_ab_test 07_query_optimization; do
  docker compose exec -T db psql -U olist -d olist -f /sql/$f.sql
done
```

Environment: PostgreSQL 16. All SQL has been syntax- and logic-validated on a real Postgres engine
(78 statements, 0 errors).

---

## ⚠️ Limitations of this project

Stating limitations up front — because knowing the boundaries of your method matters more than showing the method.

1. **No behavioural data.** The dataset only has orders, no browsing/cart events, so the "visit → order"
   front half of the funnel isn't possible; conversion analysis only covers the fulfilment segment.
2. **No refunds table.** Definition D (cash collected) would additionally deduct refunds in a real business,
   so the actual spread would be larger than shown here.
3. **~2-year span.** Long-term retention (M12+) can't be verified; the final month is incomplete and is
   excluded in the queries.
4. **The A/B part is A/A.** Groups are hash-constructed with no real treatment effect, so it only validates
   the correctness of the analysis pipeline, not any business hypothesis.
5. **Normal approximation.** GMV is heavy-tailed; a z-test is acceptable at large sample sizes, but the
   rigorous approach would use bootstrap confidence intervals.
6. **No multiple-comparison correction.** Looking at several metrics at once, the real false-positive rate
   exceeds 5%; Bonferroni or FDR should be considered.
7. **Single-node Postgres.** At the ~100k-row scale, many distributed-system issues (data skew, shuffle cost)
   simply aren't observable here.

---

## Data source

[Brazilian E-Commerce Public Dataset by Olist](https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce) (Kaggle, CC BY-NC-SA 4.0)

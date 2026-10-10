# Five-hour and weekly allowance measurements

Research checked on October 1, 2026. These are general coding allowances, not chat message counts or billing periods. Five hours divided by seven days measures time, not task capacity.

## What the evidence establishes

| Source | Observation | Capacity inference |
| --- | --- | --- |
| [Original Codex Plus experiment, September 30](https://x.com/notjazii/status/2105368375153356991) | GPT-6.1 Sol high: five-hour usage increased from 4% to 100%; weekly usage increased from 28% to 43%. | 15 / 96 = **15.6%** of a week per full five-hour allowance in that experiment. One endpoint reached its cap, so this is approximate. |
| [Original Codex issue, September 28](https://github.com/openai/codex/issues/48986) | Plus, Sol medium: increases of 65 and 10 percentage points. | **15.4%**, subject to rounding and consistent charging of both windows. |
| [Claude credit reconstruction, January 25](https://she-llac.com/claude-limits) | Unrounded SSE values revealed session/weekly credit buckets: Pro 550,000 / 5,000,000; Max 5× 3,300,000 / 41,666,700; Max 20× 11,000,000 / 83,333,300. | Historical ratios: **11%, 7.92%, 13.2%**. These are not current entitlement constants. |
| [Original four-account Claude tracker](https://alldonesites.com/claude-usage-tracker/) and [source](https://github.com/jonathanavis96/claude-usage-tracker) | October 1 reading: Max 20× accounts report 4.96, 4.50, 7.45, and 4.41 five-hour windows per week, with different observation counts. | Inverting those measurements gives about **13.4–22.7%**. The same named plan does not establish one current ratio. |

These measurements support paired usage changes as the useful method. They do not justify a permanent universal constant. Claude promotions, account changes, model charging, and meter rounding can alter the observed relationship. The tracker’s current Pro and Max 5× comparisons are derived from historical buckets, rather than directly measured current accounts.

[Current Codex pricing](https://learn.chatgpt.com/docs/pricing#what-are-the-usage-limits-for-my-plan) says Pro plans currently have no five-hour limit. Switchboard omits a window that the provider does not return. It cannot assign that missing window a capacity ratio.

## Switchboard’s per-account measurement

Normal successful usage checks update a small calibration record in the saved account metadata. No tasks are submitted for calibration. No usage observations are uploaded.

Under consistent charging, the capacity ratio is:

**five-hour capacity / weekly capacity = change in weekly utilization / change in five-hour utilization**.

Each accepted interval needs at least ten percentage points of five-hour use and one percentage point of weekly use. Small changes accumulate instead of becoming independent samples. Display needs at least three consistent intervals, forty points of five-hour use, six points of weekly use, and endpoint rounding bounds within 20% of the estimate. The public [Codex protocol](https://github.com/openai/codex/blob/d583e73c4d1204f1e9f654ef87065e9f0dd07ac7/codex-rs/app-server-protocol/src/protocol/v2/account.rs#L696) rounds utilization to integers. Each independently anchored session therefore contributes its own rounding allowance.

Natural five-hour rollovers start a new measurement segment. They can retain consistent evidence from the same weekly window. Deltas never span a reset. A 100% reading is censored: it contributes no new measurement and hides the estimate while capped, but can preserve earlier evidence through rollover. Changed plans, weekly resets, manual-reset consumption, unexplained decreases, missing windows, inconsistent changes, and long gaps restart or clear calibration. Current reads expire after ten minutes. Evidence expires after twenty-four hours; idle refreshes do not extend its age.

A qualified bar displays **≈**. Its full length estimates the five-hour share of weekly capacity. Its remaining segment ends above the weekly remainder’s right edge. The graphic is capped by the remaining weekly allowance. Its tooltip exposes the estimate, sample count, and rounding bounds. Those bounds cover rounding only, not workload or provider changes. Before qualification, the five-hour bar assumes **≈10% of weekly capacity**, as a user-requested display default. It uses the same alignment and weekly clipping. The tooltip labels this value as assumed. It is not saved as calibration evidence or provider quota. A qualified account-specific estimate replaces it automatically. If that estimate becomes unavailable, the display returns to the assumed scale. No measured ratio is inferred from a single snapshot, a plan multiplier, or window durations.

## Multiplier identifiers

[Tibo’s September 29 announcement](https://x.com/thsottiaux/status/2104951965184925941) gives Plus 1×, Pro $100 5×, and new Pro $200 10×. Existing eligible $200 subscribers retain their previous allowance through [October 29](https://help.openai.com/en/articles/9793128-about-chatgpt-pro-tiers). Original [Pro Lite reports](https://github.com/openai/codex/issues/29243) connect `prolite` to $100 / 5×. Generic `pro` alone does not distinguish 10× from grandfathered 20×. Unknown multipliers need an explicit account setting. A multiplier is not a five-hour-to-weekly ratio.

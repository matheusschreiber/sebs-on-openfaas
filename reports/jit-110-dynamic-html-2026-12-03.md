# PyPy JIT on OpenFaaS: 110.dynamic-html (run of 2026-12-03)

## Summary

- **The JIT does make this benchmark faster once it is warm,** but the size of the gain is less certain than the plots of this run suggest. The defensible statement is "roughly 1.5–2x after a few thousand requests". The 1.87x and the break-even at request 3497 in plot 02 should not be quoted as they are.
- **The JIT-off baseline is partly broken.** 556 of its 5000 requests (11%) failed with HTTP 500, and the plots dropped them without saying so. The most likely cause is a file descriptor leak in the benchmark.
- **The baseline has two speeds.** JIT-off requests take either about 2 ms or 4–5 ms, and the mix drifts during the run. The speed-up then depends on which stretch of the baseline it is compared with: 1.5x to 2.6x.
- **The JIT costs time at the start.** The first 1000 requests take 4.61 s with the JIT and 3.75 s without. A container serving only a few hundred requests is slower with the JIT.
- **The user barely notices.** Once warm, the JIT saves about 1 ms out of an end-to-end request time of 16–18 ms.

The benchmark, the study scripts and the plots have since been fixed (see the last section), but the study has not been run again yet.

## Setup

| | |
|---|---|
| Benchmark | SeBS 110.dynamic-html, input size `test` (`random_len` = 10): renders a Jinja2 HTML template |
| Platform | faasd-ce 0.19.7 in a VirtualBox VM (4 vCPUs, 3.3 GiB), memory limit 256 MiB per function |
| Host CPU | Intel Core 5 120U: 2 fast cores (P-cores, 4 threads) and 8 slow cores (E-cores) |
| Runtime | PyPy 8.0.1 (Python 3.12.15), the same image with and without `--jit off` |
| Passes | 5000 sequential requests each, to one freshly deployed container: JIT on, JIT off, then JIT on with detailed tracing |
| Time measured | Time inside the function wrapper (`results_time`), not the client latency |

## 1. Is the speed-up real?

![Performance over time](img-jit-110-2026-12-03/01_performance_over_time.png)

![Speed-up and break-even](img-jit-110-2026-12-03/02_speedup_and_break_even.png)

**What is solid.** With the JIT, the median request time falls from 4.4 ms in the first 500 requests to 1.5–1.7 ms after request 3000. This is not caused by a few outliers: the fastest 10% of requests also go from 2.3 ms to about 1.2 ms. Without the JIT, the fastest 10% stay at 1.9–2.0 ms for the whole run.

| Requests | JIT on, median | JIT off, median |
|---|---|---|
| 0–499 | 4.43 ms | 3.12 ms |
| 1000–1499 | 2.03 ms | 2.70 ms (1000–1999) |
| 3000–3499 | 1.58 ms | 4.39 ms (3000–3999) |
| 4500–4999 | 1.69 ms | 2.54 ms (4000–4999) |

**What is misleading in plot 02.**

1. **Failed requests are hidden.** The JIT-off run has 556 failures in three blocks: requests 1873–2302, 3318–3400 and 4416–4458. The JIT-on run has one. The plots simply leave them out (see section 3).
2. **The baseline is reduced to one number.** Plot 02 divides a single JIT-off median (3.10 ms) by the JIT-on curve. But the JIT-off requests have two clusters, near 2 ms and near 4–5 ms, and their mix changes along the run. Depending on the stretch used, the speed-up changes a lot:

   | JIT-off requests used | Speed-up |
   |---|---|
   | 500–999 | 1.51x |
   | 3000–3999 | 2.64x |
   | 4000–4999 | 1.53x |
   | What plot 02 uses | 1.87x |

   Resampling the data in blocks gives a 95% range of about 1.6x to 2.1x for this single run. One possible cause of the two clusters is the host's mix of fast and slow cores, but that has not been tested.
3. **Break-even is fragile.** The bottom half of plot 02 also compares the JIT with the constant 3.10 ms. Resampling moves the break-even anywhere from about request 2700 to 4900. Comparing each JIT request with the JIT-off request of the same number gives request 1752 instead.
4. **"Warm-up over at iteration 4998" is wrong.** The rule requires a 10-request rolling median to stay within 10% of the final level until the end, which noise alone prevents. Looking at the data, the plateau starts around request 3000.

**The slowdown around request 2050.** The JIT-on run gets slower for about 500 requests. It is a real slowdown: the fastest 10% go from 1.4 ms to 2.2 ms. It coincides with a burst of new compilations. Around request 2150, PyPy also throws away 10 compiled loops and 71 bridges, and aborts 10 traces for being too long (section 4). The detailed run has a similar episode around requests 3700–4200, so the timing of this episode varies between runs. What triggers it is unknown.

**Client side.** Measured at the client, a warm request takes about 16 ms with the JIT and about 17.6 ms without. Most of a request's time is spent outside the benchmark code (gateway, HTTP, the VM's network), so the JIT's gain is small from the user's point of view.

## 2. What the JIT costs

![Compile cost](img-jit-110-2026-12-03/03_compile_cost.png)

The JIT spends 1.68 s recording traces and 0.40 s generating machine code, which is 15% of the total run time of the JIT-on pass. Most of it is spent in the first 1000 requests: there, compile time reaches 20–23% of the run time. This is why the JIT starts out slower than the interpreter alone.

## 3. Why the JIT-off requests failed

The benchmark reads its template with `open(...).read()` and never closes the file. CPython closes such a file at once (reference counting), but PyPy closes it only at the next garbage collection. Requests keep opening files until the process reaches its limit of 1024 open files, and every request then fails with HTTP 500 until a garbage collection closes them.

The evidence:
- The successful stretches between the failure blocks are exactly 1015 requests long, close to 1024 minus the files the process already has open.
- The same pattern, run with the local PyPy and a limit of 1024 files, fails after 1020 opens.
- With a limit of 256 files, the original benchmark code fails at request 252, and the fixed code completes 2500 requests.

The run did not record the error message of the failed requests, so this cause is very likely but not proven. Why the JIT-off variant is hit so much harder (556 failures against 1) is not known. One possibility is that it runs garbage collection less often, so the open files pile up for longer.

## 4. What the JIT decides (plots 04 and 05)

![JIT decisions](img-jit-110-2026-12-03/04_jit_decisions.png)

PyPy does not compile whole functions. It watches for code that runs often, records the operations executed along one path through it (a **trace**), and compiles that path into machine code. Wherever the trace assumed something ("this value is an int", "this `if` was true"), it inserts a check, called a **guard**. If a guard fails, execution leaves the compiled code.

| Label | What it means | Count (detailed run) |
|---|---|---|
| **loop** | A hot loop (about 1039 iterations) or a hot function (about 1619 calls) was traced and compiled on its own. | 81 |
| **bridge** | A guard kept failing (about 200 times), so PyPy compiled the alternative path from that guard and attached it to the existing code. | 685 |
| **entry bridge** | Tracing started in interpreted code and ran into an already compiled loop, so PyPy compiled the path leading into it. | 190 |
| **trace abort** | PyPy gave up on a recording. The work spent recording it is lost, and the code keeps running as before. | 20 |
| **trace too long** | The reason for these aborts: the trace exceeded the limit of 6000 operations. | 20 |

The thresholds in brackets are PyPy's defaults (`threshold`, `function_threshold`, `trace_eagerness`, `trace_limit`).

There are about 8 bridges for every loop, which means the code is very branchy. That fits this benchmark: every request parses and compiles the template again with Jinja2, and the parser takes many different paths. It also helps explain the long warm-up, as PyPy keeps discovering new paths for thousands of requests. In the bottom half of plot 04, a flat line means the JIT has stopped making new decisions of that kind. The bridge line is still rising at the end of the run.

### Trace aborts

![Aborts](img-jit-110-2026-12-03/05_aborts.png)

**This plot counts every abort twice.** PyPy reports each too-long trace through two hooks: `trace_abort`, which names the function where the trace **started**, and `trace_too_long`, which names the large inlined function PyPy **blames** for the length. PyPy then stops inlining the blamed function, so it gets traced on its own later. The plot adds the two together, which gives the two bars of 20 on the left (there were only 20 aborts), and a single list of function names on the right that mixes both roles.

This creates chains. Around requests 279–281 of the detailed run:

`subparse` → blames `parse_tuple` → `parse_tuple` blames `parse` → `parse_expression` → `parse_or` → `parse_and` → …

Most of the "2"s in the right panel are one function counted once as blamed and once as the start of the next trace. They are not repeated failures.

**How specific to the benchmark?**
- The function names are specific: most come from Jinja2's parser and compiler, because the template is rebuilt on every request. The `_pydatetime` ones come from date and time code, probably the benchmark's `datetime.now()`. Another benchmark would show different functions.
- The mechanism is generic: deeply nested calls that get inlined into one huge trace can hit this limit in any program.

**Does it matter?** Only a little overall: 20 aborts against 956 successful compilations. But a chain of aborts can cause visible spikes. In the JIT-on timing run, 10 chained aborts happen in requests 2170–2172, at the same time as a cluster of 27–50 ms requests in plot 01.

## What has been changed since this run

These changes are in the code, but the study has not been run again yet.

- **Benchmark:** the template file is now closed after reading (`with open(...)`), for both variants.
- **Study script:** a failed request now stops the study and shows the error message. The study does 5 JIT-on/JIT-off pairs of runs, alternating which goes first, plus one detailed run.
- **Plot 01:** also shows a rolling median of the JIT-off run, and marks failed requests in red.
- **Plot 02:** compares each JIT request with the JIT-off request of the same number, shows every run, and gives a range for the speed-up.
- **Warm-up:** uses a less noise-sensitive rule, and reports "not detected" if a run never settles.
- **Plots 04 and 05:** each abort is counted once. Plot 05 has separate panels for the reason, where the trace started, and the blamed function.

**Not done:** pinning the VM to the fast cores was tried and then removed, so the two-speed baseline will probably show up again. The repeated runs make its effect on the results visible, but they do not remove it.

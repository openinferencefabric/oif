# B-3a evidence: prefill and decode, separated

## 00: per-request TTFT of the B-1b and B-2 chat points (step 0, 2026-11-26)

`00-ttft-hist-chat.txt`: `bench/ttft_hist.py` on the existing timing runs (no new GPU time), Qwen3-0.6B, chat 512/256,
plain vLLM and Dynamo at 16, 32 and 64 users, 3 repeats each: B-2 on the RTX A6000 (`b2-time-06b`), then B-1b on the
W7900 (`b1b-time-06b`). "In waves" is the share of requests that start less than 2 ms after the previous one in a
run of at least max(4, users/4): the closed loop (a new request as soon as one ends, every answer exactly 256 tokens)
lets requests finish together and restart together.

TTFT p50 per repeat (ms) and the share of requests in waves:

| GPU | Users | vLLM p50 | vLLM in waves | Dynamo p50 | Dynamo in waves |
| --- | --- | --- | --- | --- | --- |
| A6000 | 16 | 73.1, 72.3, 71.2 | 88-90% | 38.4, 37.4, 31.0 | 82-87% |
| A6000 | 32 | 89.8, 93.1, 81.0 | 52-82% | 35.2, 36.4, 37.4 | 22-38% |
| A6000 | 64 | 65.0, 80.1, 62.7 | 5-13% | 57.5, 54.2, 53.2 | 15-27% |
| W7900 | 16 | 78.1, 79.5, 78.7 | 87-88% | 45.1, 44.8, 45.2 | 88-91% |
| W7900 | 32 | 92.9, 88.4, 96.5 | 53-60% | 57.6, 63.2, 55.1 | 61-75% |
| W7900 | 64 | 121.3, 122.7, 75.8 | 13-35% | 82.4, 72.3, 66.2 | 32-47% |

Findings:

- **At 16 users the comparison is stable.** Both stacks run in the same regime (almost every request starts in a
  wave), and the p50 moves by at most 7 ms between repeats. Dynamo's lead (A6000 about 35 ms, W7900 about 34 ms) is
  the robust number.
- **At 64 users the TTFT p50 depends on the regime a repeat falls into.** Plain vLLM on the W7900 measured 121, 123
  and 76 ms in its three repeats; the published 121 ms is their median, so "121 to 72 ms, -40%" rests on a spread of
  almost half its own value. On the A6000 the c=64 repeats are bimodal per request (bimodality 0.56-0.67) and
  mostly out of waves, which is why plain vLLM's p50 there falls below its c=32 value.
- **The report never checked TTFT for noise.** `bench/report.py` takes the run-to-run spread from output throughput
  only (0.1-0.6% at these points), so TTFT differences were labelled real against a throughput spread. The B-3a
  report gives every metric its own spread and verdict.
- **Bursts favour Dynamo's frontend.** Requests that start together reach vLLM's single API process together, and
  their first tokens queue in its output path. Real traffic is not phase-locked; B-4a (Poisson arrivals) measures
  the gap without the closed loop's bursts.
- Request counts per point are whole multiples of the user count (for example 1280 = 20 x 64 on the A6000, 1088 =
  17 x 64 on the W7900): with equal request lengths every user completes the same number of requests in the 60 s.

## 01: calibration, vllm only, 1 repeat (2026-11-26)

`oif bench --profile prefill|decode|prefill-8b|decode-8b --stacks vllm --repeats 1` on each GPU, to fix the point
durations before the full runs. Three findings changed the profiles before any result is used:

- **The prefill points measured the prefix cache.** AIPerf builds 100 prompts per point and reuses them
  (`--num-dataset-entries` defaults to 100 in 0.13.0); vLLM keeps its prefix cache on by default. Share of prompt
  tokens served from the cache (`vllm:prefix_cache_hits` / `vllm:prefix_cache_queries` over the profiling phase):

  | W7900 points | Cache hits |
  | --- | --- |
  | prefill p1k, Qwen3-0.6B, 8-64 users; Qwen3-8B, 2-8 users | 99.2% |
  | prefill p1k, 1 user (about 100 requests: the first pass) | 4.9% (8B), 83.2% (0.6B, 595 requests) |
  | prefill p4k and p8k (100 prompts no longer fit the cache) | 0-24% |
  | decode (128-token prompts) | 0-94% |

  So the 8B p1k TTFT fell from 244 ms at 1 user to 69 ms at 2 users. The B-3a profiles now turn the cache off
  (`BENCH_PREFIX_CACHE=off`), every point records `prefix_hit_pct`, and the report lists points above 1%.
- **The published chat points ran on a warm cache too.** In B-1b (W7900) and B-2 (A6000), 512/256, about 98% of the
  prompt tokens at 8 users or more came from the cache (1 user: 0%), on plain vLLM and on Dynamo's vLLM worker alike
  (worker counters before and after the B-1b trace point at 64 users: 98.5% and 98.4%). The comparison is fair, but
  the TTFT measured there holds almost no prefill: it is frontend, queue and scheduling time.
- **4096-token answers do not end inside a point.** At 25-40 ms per token they take 100-165 s; AIPerf cancels what is
  not done 60 s after the 60 s point, and every request of d4k at 0.6B and 64 users and at 8B and 8, 16 and 32 users
  was cancelled (0 records). The decode profiles now use 256, 1K and 2K answers in 120 s points.

All W7900 points that produced records had 0 errors. The A6000 started no server: the CDI spec in `/var/run/cdi`
(dated 2026-11-21, ahead of `/etc/cdi`) mounted the socket of `nvidia-persistenced`, which had not run since the GPU
came back from the VM; the container failed to start and its error went nowhere, so the server log was empty. The
owner started `nvidia-persistenced` and refreshed the spec; the bench now writes a failed container start into the
server log.

## 02: second calibration, prefix cache off (2026-11-27)

Same command as 01 with the fixed profiles, both GPUs: 96 points, 0 errors, prefix cache 0.0% on every point, every
2K-token answer ended (OSL 2005-2037 of 2048: the tokenizer round trip, not cut answers). Run time per profile at one
repeat of one stack, seconds (A6000 / W7900): prefill 2966 / 1661, decode 3022 / 2439, prefill-8b 1841 / 1615,
decode-8b 3312 / 3075; together about 5.5 h per stack and repeat on both GPUs.

- **Prefill saturates early.** Qwen3-0.6B reaches its prompt rate by 8 users at 4K and 8K prompts (W7900 about 15-18K and
  12.5K tokens/s, A6000 about 43K and 34K) and by 32 users at 1K; above that TTFT is queue: 5.3 s (p4k) and 38 s (p8k)
  at 64 users on the W7900. Qwen3-8B saturates at 2 users for 4K and 8K prompts.
- **With the cache off the first token is real prefill.** W7900 p1k at 1 user: 36 ms (0.6B), 244 ms (8B), against 22 ms
  and 69 ms (2 users) with the warm cache in 01.
- **Qwen3-8B decode: TTFT grows with the users at about one decode step per user** (W7900 d256: 53, 269, 504, 703 ms at
  1, 8, 16, 32 users for a 128-token prompt). Closed-loop waves make every user's next request arrive together; the
  trace pass (queue against prefill) shows where the time goes.

## 03: timing run, vllm against dynamo-vllm, prefix cache off, one repeat (2026-11-27)

Profiles prefill, decode, prefill-8b, decode-8b on the A6000 and the W7900: 192 points (96 pairs), 0 errors, no other
process on the GPU, cache 0.0% on every vLLM point; Dynamo's worker logged `prefix caching is disabled` in all 8 runs.
One repeat (owner decision): no run-to-run spread, so the per-request distribution (`ttft_hist.py`) stands in for it.

- **Decode is the same on both stacks.** Inter-token latency within 2.5% at every decode point (Dynamo never more than
  1% slower; W7900 8B d2k at 32 users 47.64 / 47.50 ms, A6000 0.6B d2k at 64 users 17.76 / 17.71 ms); output
  throughput within 1.2%.
- **TTFT p50 is mostly the same and its outliers go both ways.** 73 of 96 pairs within 5%; 15 differ by more than 10%,
  from -31% to +56% for Dynamo. 11 of those 15 have a two-peak per-request TTFT on at least one stack (bimodality above
  0.555), including all four where Dynamo's p50 is higher (+56%, +55%, +32%, +19%): the p50 lands on one side of the
  gap or the other. Example: A6000 0.6B d256 at 32 users, p50 26.8 / 41.5 ms (+55%), p99 70.1 / 70.1 ms.
- **TTFT p99 is where Dynamo is steadily lower.** Lower by more than 5% at 40 pairs, within 5% at 50, higher at 6. The
  saving is a median of 15 ms (2 to 111 ms); it shows where the first token is short (0.6B, 128-token prompts: -8% to
  -32%) or a queue is building (W7900 p4k at 4 users 826 to 715 ms), and vanishes where prefill is long (every 8B
  prefill pair within 1% except W7900 p1k at 8 users). Higher at: A6000 0.6B decode at 8 users at all three lengths
  (27-37 to about 42 ms each), W7900 0.6B d256 at 64 users (181 to 270 ms), A6000 8B d256 at 16 users (+18 ms), W7900
  8B p1k at 8 users (1629 to 1827 ms).
- **Where Dynamo's TTFT is lower in prefill, its ITL is higher**: A6000 p1k at 8 users TTFT p50 -29 ms, ITL 6.50 to
  8.19 ms; W7900 p1k at 4 users TTFT p50 -39 ms, ITL 6.03 to 8.69 ms. Same engine, a different arrival pattern into
  it: earlier first tokens, more prefill between later tokens (B-4a).

Consequence for the published B-1b/B-2 claim: its p50 TTFT gap was measured with about 98% of the prompt served from
the cache (01) and does not reappear as a steady p50 difference here. What holds with real prefill is a tail effect: a
p99 lower by about 15 ms where the first token is short, gone where prefill dominates. B-4a (Poisson arrivals, no
waves) checks it without closed-loop bursts; the A6000 0.6B decode at 8 users (Dynamo p99 about 42 ms at three lengths)
needs the trace pass.

## 04: B-4a, open loop with Poisson arrivals (2026-11-28)

Profile `poisson`: Qwen3-0.6B, chat 512/256, d256 128/256 and p1k 1024/16 at 4, 8 and 12 requests/s, Poisson
arrivals (AIPerf `--request-rate`, no concurrency cap), 120 s per point, prefix cache off, one repeat, vllm and
dynamo-vllm on the A6000 and the W7900: 36 points. Both stacks received the same seeded schedule (463, 953 and 1395
requests per point on both); 1 error in 33,732 requests (A6000 vllm p1k at 8/s, ServerDisconnectedError). No request
started in a wave at any point (largest group of starts less than 2 ms apart: 2); where a TTFT distribution has two
peaks, it has them on both stacks.

Dynamo minus plain vLLM, milliseconds, at 4 / 8 / 12 requests/s:

| GPU | Workload (input tokens) | TTFT p50 | TTFT p99 | ITL p50 |
| --- | --- | --- | --- | --- |
| A6000 | d256 (128) | -0.9 / -0.5 / -0.5 | -2.1 / -0.7 / +0.8 | 0.0 |
| A6000 | chat (512) | -1.6 / -1.4 / -1.3 | -2.4 / -1.3 / +0.6 | +0.02 to +0.05 |
| A6000 | p1k (1024) | -2.2 / -2.1 / -2.2 | -3.6 / -2.5 / -2.8 | +0.03 to +0.04 |
| W7900 | d256 (128) | -0.7 / -0.8 / -1.0 | -1.0 / -0.3 / -1.7 | -0.01 to +0.04 |
| W7900 | chat (512) | -1.1 / -1.3 / -1.5 | -3.3 / -3.3 / -1.2 | -0.01 to +0.05 |
| W7900 | p1k (1024) | -2.6 / -3.1 / -2.4 | -3.7 / -2.1 / -1.1 | -0.06 to +0.05 |

- **Without waves Dynamo's first token is earlier at every one of the 18 pairs, by a small and steady amount:** 0.5 to
  3.1 ms at p50 (2.7-9.1%), the same on both GPUs. The closed loop's -31% to +56% swings (03) are gone.
- **The gap grows with the prompt, not with the load or the GPU:** about 0.5-1 ms at 128 input tokens, 1.1-1.6 ms at
  512, 2.1-3.1 ms at 1024, flat across 4 to 12 requests/s. Both GPUs share one host CPU, so the saving is CPU work per
  prompt token before the engine; Dynamo's frontend preprocesses (tokenizes) the prompt in Rust, vLLM's API server in
  Python. To confirm with the trace pass (tokenize time per request against prompt length).
- **p99 follows at the same size** (lower at 16 of 18 pairs, -0.3 to -3.7 ms; +0.6 and +0.8 ms on the A6000 at
  12/s); ITL equal within 0.06 ms.

Consequence for the document: the steady, explainable difference is a TTFT saving of about 2 ms per 1K prompt tokens
in the frontend, invisible next to prefill of long prompts on a large model (03: 8B prefill within 1%). The B-1b/B-2
headline (35 ms at 16 users, -40% at 64) came from the warm cache (01) and the closed loop's waves (00, 03).

## 05: trace pass, where Dynamo's open-loop saving comes from (2026-11-29)

`oif bench --trace` with the poisson profile on both GPUs (36 points) and the decode profile on the A6000 (24
points), vllm and dynamo-vllm; 1 request error in all; `attrib.py` on each. Mean values per point.

- **The engine core takes the same time on both stacks.** Queue and prefill (`vllm:request_queue_time_seconds`,
  `vllm:request_prefill_time_seconds`) agree within 0.5 ms at 16 of the 18 open-loop pairs; Dynamo's are 0.75 and
  1.9 ms longer on the W7900 d256 at 8 and 12 requests/s. Client ITL within 0.11 ms.
- **The whole saving is outside the engine core and grows with the prompt.** Client TTFT minus (queue + prefill),
  vllm / dynamo-vllm in ms at 4 requests/s: A6000 d256 5.6 / 4.8, chat 7.0 / 5.5, p1k 6.9 / 4.7; W7900 d256 6.4 /
  5.8, chat 8.3 / 7.1, p1k 8.6 / 6.4. Differences across all rates: about 0.5 ms at 128 prompt tokens, 1.2-1.6 ms at
  512, 1.9-2.3 ms at 1024; at 12 requests/s the 128- and 512-token shapes come out even on two pairs.
- **What sits there.** vLLM 0.33.0 stamps a request's arrival when its renderer starts, before the chat template and
  tokenizing (`vllm/renderers/base.py`, `render_chat`), and runs both in its Python API server. Dynamo's frontend does
  them in Rust and passes token ids to its worker: its whole tokenize step measures 0.1-0.5 ms per request
  (`dynamo_frontend_tokenize_seconds`), flat across prompt lengths. Dynamo's worker also turns vLLM's detokenizer off
  (`detokenize=False`; the frontend detokenizes). A saving that grows by about 2 ms per 1K prompt tokens, outside an
  identical core, fits the prompt's preprocessing in vLLM's Python path; vLLM has no per-stage metric to split
  template, tokenizing and hand-off, so this is the best-supported explanation, not a measured split.
- **Correction to `attrib.py` (and B-1b's reading):** its docstring said vLLM's engine TTFT starts after the chat
  template and tokenizing. In vLLM 0.33.0 it starts before them, so for `vllm serve` they sat in "output path", not
  in "api layer". Stacks are compared on client TTFT minus core.
- **The A6000 decode point at 8 users (closed loop),** where Dynamo's TTFT p99 was about 42 ms at all three answer
  lengths: Dynamo's api layer there is 3.6-5.6 ms against vLLM's 0.7-1.4 ms at d256 and d1k (0.9 against -2.2 at
  d2k), and its core 1.4-2.0 ms longer: eight requests that restart together reach the frontend together. Not seen
  with Poisson arrivals; the 42 ms tail itself is not explained by these means.

# Little's Law analysis

Little's Law: throughput = requests in flight (L) / time per request (W).

One POST from the client instance to the server (same region, private IP) took 1.6 ms, including 0.6 ms of TCP connect. Connections are pooled and reused, so W ≈ 1.0 ms.

| Phase | L | Predicted | Measured (sync) | Measured (async) |
|---|---|---|---|---|
| Warmup | 32 | 32,000 req/s | 9,009 req/s | 6,046 req/s |
| Main | 500 | 500,000 req/s | 19,100 req/s | 20,365 req/s |

## Explaining the gap

The prediction assumes W stays at 1 ms under load. In practice, mean latency rose to about 24 ms with 500 requests in flight. Little's Law still holds with that loaded latency (500 / 0.024 ≈ 20,800 req/s), so the extra time is requests queueing for a saturated resource.

`vmstat` showed the client (t3.micro, 2 vCPUs) 85–99% busy, while the server still had 10–35% idle CPU. Raising async senders from 500 to 600 did not change throughput (20,331 vs 20,418 req/s); it only raised mean latency (22 to 27 ms). The client CPU is the bottleneck.

*The `vmstat` readings (client and server captured in separate runs) and the 500 vs 600 comparison were taken before the last client change (disabling cookies, auth caching and redirects, and sending the next async request on the I/O thread). The table shows runs after that change, one run each.*

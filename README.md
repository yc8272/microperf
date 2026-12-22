# MicroPerf: A Benchmark for Agent-Driven Microservice Performance Optimization

MicroPerf evaluates the ability of LLM-based coding agents to find and fix
performance anti-patterns injected into microservice systems. Each instance is
a self-contained, dockerized microservice application with one or more injected
anti-patterns (e.g., chatty communication, nano-service splitting, hub
topologies, shared-database serialization, cache misuse).

## Repository layout

```
repo/
  strong-base/             # the strongest original version of each system (optimization target reference)
  instances/               # 65 injected instances across 7 microservice systems (+5 unmodified originals as reference)
    hotel/                 (10 injected + 1 original,  Go + MongoDB/memcached, wrk2 mixed workload)
    media/                 ( 7 injected + 1 original,  C++ Thrift + memcached/MongoDB, wrk2 compose-review)
    martian-bank-demo/     ( 8 injected + 1 original,  Python/Node.js, locust mixed workload)
    robot-shop/            (10 injected + 1 original,  polyglot, locust browser-style load)
    pitstop/               (10 injected + 1 original,  .NET + RabbitMQ/SQL Server, custom benchmark harness)
    social/                (11 injected,               DeathStarBench social-network, mixed workload)
    spring-petclinic-micro/( 9 injected,               Java Spring Cloud + HSQLDB/MySQL, JMeter workload)

scripts/                   # per-system workload helpers
  benchmark.sh
  register_movies_for_compose.py

agents/                    # agent integration placeholders
perf_test.sh               # perf pipeline: 3 runs per target (social-network oriented)
perf_test-petclinic.sh     # perf pipeline: 10 threads x 3 runs, JMeter (spring-petclinic-micro)
test_plan.jmx              # JMeter workload plan (spring-petclinic-micro, neutralized host/port vars)
clean_instance.sh
run-benchmark.sh           # batch driver: ./run-benchmark.sh [run_name]
results/                   # perf outputs (gitignored)
```

In hotel/media/martian-bank-demo/pitstop/robot-shop, the variant without a
suffix is the unmodified original (reference only, not counted above); all
other variants carry injected anti-patterns. Code names for
spring-petclinic-micro: `c1`=chain, `c2`=chatty, `c2p`=chatty-pro, `n`=nano,
`s`=shared-persistence, `l`=long-chain (combined suffixes such as `-ns`,
`-nsc2p` stack several anti-patterns). Other systems follow their own naming
documented in their directories.

## Notes

- These systems are derived from public open-source microservice benchmarks;
  please refer to the respective upstream projects for their licenses.


## Reproducing the Harbor comparison

Use Linux x86-64, Docker with privileged containers, Docker Compose with `!reset` support, Python 3 and `lua-socket`. The original runner launches the agent in its own container, then measures the degraded, reference and submitted versions sequentially on the host. Keep this host free of concurrent benchmarks.

```bash
# Start in this fork and export ANTHROPIC_API_KEY and ANTHROPIC_BASE_URL separately.
harbor_parity/run_parity.sh --agent nop --out results/nop \
  hotel-c2 hotel-c2s hotel-n hotel-s martian-c2 martian-nh
harbor_parity/run_parity.sh --agent claude-code --agent-version 2.1.346 \
  --model deepseek-v4.1-flash --runs 3 --out results/parity \
  hotel-c2 hotel-c2s hotel-n hotel-s martian-c2 martian-nh
```

The second command runs the original side alone. For the paired schedule, use the [adapter reproduction loop](https://github.com/yc8272/adapters/blob/microperf-adapter/src/microperf/README.md#reproduction). The published comparison used fork `b668a6e` and adapter `3c7f39a` before image isolation and the tracing header correction. Each output directory contains `summary.tsv` and per-task trial directories with `score.json`, the agent log and the measurement records. Use a fresh output directory when the code changes because the runner resumes completed trials.

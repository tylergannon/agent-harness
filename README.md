# Agent Harness

Agent Harness is a planned low-resource agent harness written in Rust. Its compatibility target is the behavior of [agent-harness-go](https://github.com/tylergannon/agent-harness-go), including starting, resuming, and closing native agent sessions.

The project will use the Go implementation as its feature baseline and study [Pi](https://github.com/earendil-works/pi) and [HarnessRouter](https://github.com/HarnessRouter/harnessrouter) for improvements. Startup latency, idle memory, and per-session overhead are priorities. Implementation and performance measurements are future work.

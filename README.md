# JitBench

JitBench is a Ruby gem in development for comparing YJIT and ZJIT on live Rails traffic.

The planned workflow runs each JIT in a fresh Ruby process, separates warmup from steady-state measurements, and reports controller latency, memory use, request volume, and error rates. The report flags differences in traffic that could skew the comparison.

The first release targets CRuby 4.1 with both JITs, Rails 8.1, and Puma in single mode on Linux.

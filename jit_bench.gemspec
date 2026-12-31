Gem::Specification.new do |spec|
  spec.name = "jit_bench"
  spec.version = "0.1.0"
  spec.authors = ["denis"]
  spec.email = ["373196298+denis7c9@users.noreply.github.com"]

  spec.summary = "Compare YJIT and ZJIT on live Rails traffic with minimal overhead"
  spec.description = <<~DESC
    JitBench runs a controlled, single-instance A/B experiment comparing YJIT and ZJIT
    on real Rails traffic using fresh Ruby VMs, separates warmup from steady-state
    measurement windows, guards against traffic skew and resource regressions, and
    restores the original JIT configuration when done.
  DESC
  spec.homepage = "https://github.com/denis7c9/jit_bench"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3.0"

  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir.glob([
    "lib/**/*.rb",
    "exe/*",
    "README.md",
    "LICENSE.txt",
    "jit_bench.gemspec"
  ])
  spec.bindir = "exe"
  spec.executables = ["jit_bench"]
  spec.require_paths = ["lib"]
end

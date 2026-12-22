# constraints-bazel

You write code on a MacBook (`macos_arm64`). Your build farm runs Linux (`linux_x86_64`). Your servers run Linux ARM64 (`linux_arm64_musl`).

When one build spans three machines, naive setups break: compilers read macOS headers from your laptop, ARM64 code generators fail on x86_64 workers, and flipping `--platforms` on the CLI wipes Bazel's analysis cache.

This runnable Bazel 9 playground demonstrates the six primitives that decouple machines from build rules—**constraints**, **platforms**, **toolchains**, **`exec`/`host` decoupling**, **pinned sysroots**, and **platform transitions**—with zero external downloads.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/host-exec-target-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/host-exec-target-light.svg">
  <img alt="Bazel host, exec, and target decoupling architecture: macOS arm64 host laptop dispatches actions to a uniform Linux x86_64 RBE exec farm where cfg=exec runs codegen and cfg=target cross-compiles with a pinned musl 1.2.5 sysroot; optional specialty pools handle native tests and macOS tools; production receives the Linux arm64 musl output." src="docs/host-exec-target-light.svg" width="1060">
</picture>

## Quick start

```sh
# 1. Build macOS, Linux ARM64, and a Linux-only daemon in ONE command (0 flags)
bazel build //release:all && cat bazel-bin/release/local_multi_platform_manifest.txt

# 2. Simulate an RBE Linux x86_64 worker building Linux ARM64 from a MacBook
bazel build //app:hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
cat bazel-bin/app/hello.out

# 3. Inspect the cfg="exec" transition live
bazel cquery --transitions=full //app:hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
```

---

## 1. Constraints, platforms, and toolchains

Before Bazel can select a compiler, it needs a vocabulary for machines.

- **Constraints** ([`constraints/BUILD.bazel`](constraints/BUILD.bazel)) define axes (`constraint_setting`: `os`, `cpu`, `libc`) and values (`constraint_value`: `linux`, `arm64`, `musl_1_2`). They run no code; they let targets, platforms, and toolchains agree on what a machine is.
- **Platforms** ([`platforms/BUILD.bazel`](platforms/BUILD.bazel)) group constraint values into a named machine description. **Host**, **exec**, and **target** are not kinds of platforms—they are *roles* assigned by CLI flags (`--host_platform`, `--extra_execution_platforms`, `--platforms`). One `platform()` can play any role.
- **Toolchains** ([`toolchains/BUILD.bazel`](toolchains/BUILD.bazel)) decouple rules from compilers. A rule asks for an abstract `toolchain_type` (`//toolchains:compiler_type`). Each registered `toolchain()` declares what machine can *run* the compiler (`exec_compatible_with`) and what machine can *run its output* (`target_compatible_with`). Bazel scans `register_toolchains(...)` in order and picks the first match.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/constraints-platforms-toolchains-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/constraints-platforms-toolchains-light.svg">
  <img alt="Bazel resolution flow from constraints to platforms to toolchains: constraint settings (os, cpu, libc) group into named platforms (macos_arm64 as host, linux_x86_64 as exec, linux_arm64_musl as target); when a rule requests toolchain_type compiler_type, Bazel scans registered toolchains in order and selects the first toolchain matching both exec and target." src="docs/constraints-platforms-toolchains-light.svg" width="1060">
</picture>

---

## 2. Host, exec, and target decoupling

On a laptop, `host` and `exec` are the same machine. On RBE, your MacBook (`host`) only evaluates `BUILD` files and sends actions to a Linux x86_64 worker (`exec`) to build a Linux ARM64 binary (`target`).

When `//app:hello` runs a build-time code generator (`//tools:codegen`), that tool cannot target `linux_arm64_musl` (wrong CPU for the worker) and cannot target `macos_arm64` (wrong OS for the worker—the reason Bazel replaced legacy `cfg = "host"`). Declaring `cfg = "exec"` in [`rules/defs.bzl`](rules/defs.bzl) tells Bazel to compile `//tools:codegen` for the `exec` worker (`linux_x86_64 -> linux_x86_64`) while compiling `//app:hello` for `target` (`linux_x86_64 -> linux_arm64_musl`).

**Uniform build farms:** Cross-compilation lets one cheap pool of Linux x86_64 workers compile and link almost every target (Linux x86_64, Linux ARM64, Windows, WASM) while sharing one cache across macOS, Linux, and Windows laptops. Only actions that must *execute* target binaries (`bazel test`) or OS-locked tools (`codesign`, Xcode, GPU tests) route to smaller specialty `exec` pools via `exec_compatible_with`.

---

## 3. Pinned sysroots

Pinning `clang` does not make a build hermetic. Every compile also reads target OS headers (`stdio.h`), startup objects, and `libc`—the **sysroot**. Without a pinned sysroot, the compiler reads `/usr/include` or Xcode from the `exec` worker: macOS headers break Linux cross-compiles, Ubuntu 24.04 workers link `GLIBC_2.39` symbols missing on Ubuntu 22.04, and remote caches drift because host headers are not hashed.

A **pinned sysroot** ([`sysroots/BUILD.bazel`](sysroots/BUILD.bazel)) attaches a versioned archive (`sha256`-pinned in production) to `ToolchainInfo`, passes `--sysroot=<execpath>`, and lists all sysroot files in `ctx.actions.run(inputs = ...)`. Every worker reads identical headers and Bazel hashes them into the action digest.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/pinned-sysroot-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/pinned-sysroot-light.svg">
  <img alt="Pinned sysroot comparison: left shows unpinned build (--//sysroots:hermetic=false) leaking host /usr/include and libc causing cross-compile failure, worker ABI drift, and unhashed cache keys; right shows pinned sysroot (--//sysroots:hermetic=true) passing versioned musl_1_2 headers from ToolchainInfo as explicit Bazel action inputs." src="docs/pinned-sysroot-light.svg" width="1060">
</picture>

---

## 4. Pinning platforms in `BUILD` files

Looping `bazel build --platforms=...` on the CLI discards Bazel's analysis cache on every flag change and forces scripts to remember which platform each target requires.

**Starlark transitions** ([`rules/transitions.bzl`](rules/transitions.bzl)) set `//command_line_option:platforms` on dependency edges so multiple target platforms build in one graph, each isolated in its own `bazel-out/...-ST-<hash>/` directory:

- **1:1 pinning (`platform_pinned`):** Wraps one target with a fixed `target_platform` (the pattern behind `aspect_bazel_lib`'s `platform_transition_filegroup` and `rules_oci`'s `oci_image`). Because the transition runs before `target_compatible_with`, `//release:linux_only_daemon_arm64` builds on macOS with zero CLI flags.
- **1:N split (`multi_platform_bundle`):** Fans one dependency out to N platforms in parallel and reads all N outputs via `ctx.split_attr.dep`.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/platform-transitions-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/platform-transitions-light.svg">
  <img alt="Platform transitions in Bazel: top terminal diff compares CLI --platforms flag loop (discards analysis cache) with single-graph transitions (warm cache, 0 flags); bottom shows 1:1 platform pinning (platform_pinned) and 1:N split transition (multi_platform_bundle) producing isolated ST-hashed outputs." src="docs/platform-transitions-light.svg" width="1060">
</picture>

---

## 5. Experiments

Each built `.out` file prints the selected toolchain, `exec` platform, `target` platform, `codegen` platform, `select()` branch, and sysroot.

```sh
# Target skipping on macOS vs cross-compiling to Linux ARM64
bazel build //app:all --show_result=10
bazel build //app:all --platforms=//platforms:linux_arm64_musl --show_result=10

# Break toolchain resolution (no macos_arm64 -> linux_x86_64 compiler), then fix with RBE exec
bazel build //app:hello --platforms=//platforms:linux_x86_64 --config=debug_tc
bazel build //app:hello --platforms=//platforms:linux_x86_64 --config=rbe_sim

# Compare pinned sysroot vs unpinned host leak
bazel build //app:hello --platforms=//platforms:linux_arm64_musl --//sysroots:hermetic=false
cat bazel-bin/app/hello.out

# Single-invocation 1:N Linux x86_64 + ARM64 bundle on simulated RBE
bazel build //release:rbe_linux_multi_arch --config=rbe_sim
cat bazel-bin/release/rbe_linux_multi_arch_manifest.txt
```

---

## 6. Reference

| File | Concept | Production equivalent |
|---|---|---|
| [`MODULE.bazel`](MODULE.bazel) | `register_toolchains("//toolchains:all")` | `bazel_dep(name = "platforms")`, `toolchains_llvm`, `rules_cc` |
| [`.bazelrc`](.bazelrc) | Platform flags and named configs | `--config=rbe`, `--config=linux_arm64` |
| [`constraints/BUILD.bazel`](constraints/BUILD.bazel) | `constraint_setting`, `constraint_value` | `@platforms//os:linux`, `@platforms//cpu:arm64` |
| [`platforms/BUILD.bazel`](platforms/BUILD.bazel) | `platform()`, `exec_properties` | `@platforms//host`, RBE worker platforms |
| [`sysroots/BUILD.bazel`](sysroots/BUILD.bazel) | Pinned sysroots and `hermetic` flag | `http_archive(sha256 = "...")` OS sysroots |
| [`toolchains/BUILD.bazel`](toolchains/BUILD.bazel) | `toolchain_type`, `toolchain()` | Cross-compiler matrix |
| [`rules/defs.bzl`](rules/defs.bzl) | `ctx.toolchains`, `cfg = "exec"`, sysroot inputs | Custom rules, `cc_binary`, `proto_library` |
| [`rules/transitions.bzl`](rules/transitions.bzl) | 1:1 pinning and 1:N split transitions | `platform_transition_filegroup`, `oci_image` |
| [`release/BUILD.bazel`](release/BUILD.bazel) | Pinned targets and multi-arch bundles | Release targets, multi-arch container manifests |

| Debug task | Command |
|---|---|
| Trace toolchain matching | `bazel build //target --toolchain_resolution_debug='//toolchains:compiler_type'` |
| Inspect `exec` and platform transitions | `bazel cquery --transitions=full //target` |
| List skipped incompatible targets | `bazel build //pkg:all --show_result=20` |
| Show missing constraint on a skipped target | `bazel build //pkg:skipped_target` |

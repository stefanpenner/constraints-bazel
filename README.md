# constraints-bazel

You write code on a MacBook (`@platforms//host`). Your build farm runs Linux (`linux_x86_64`). Your servers run Linux ARM64 (`linux_arm64_musl`).

When one build spans three machines, naive setups break: compilers read macOS headers from your laptop, ARM64 code generators fail on x86_64 workers, and flipping `--platforms` on the CLI wipes Bazel's analysis cache.

This runnable **Bazel 9** playground uses canonical `@platforms`, `bazel_skylib`, `--incompatible_strict_action_env`, `--experimental_platform_in_output_dir`, `exec_groups`, and Starlark transitions to decouple machines from build rules.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/host-exec-target-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/host-exec-target-light.svg">
  <img alt="Bazel host, exec, and target decoupling architecture: macOS arm64 host laptop dispatches actions to a uniform Linux x86_64 RBE exec farm where cfg=exec runs codegen and cfg=target cross-compiles with a pinned musl 1.2.5 sysroot; optional specialty pools handle native tests and macOS tools; production receives the Linux arm64 musl output." src="docs/host-exec-target-light.svg" width="1060">
</picture>

## Quick start

```sh
# 1. Build macOS, Linux ARM64, and a Linux-only daemon in ONE command (0 flags)
bazel build //release:all && cat bazel-bin/release/local_multi_platform_manifest.txt

# 2. Compile on simulated Linux x86_64 RBE + sign on macOS exec_group in ONE build
bazel build //app:signed_hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
cat bazel-bin/app/signed_hello.signed.out

# 3. Inspect the cfg="exec" transition live
bazel cquery --transitions=full //app:hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
```

---

## 1. Constraints, platforms, and toolchains

Before Bazel can select a compiler, it needs a vocabulary for machines.

- **Constraints** ([`constraints/BUILD.bazel`](constraints/BUILD.bazel)): Canonical OS and CPU constraints come from `@platforms//os:*` and `@platforms//cpu:*`. Define custom `constraint_setting` axes only for dimensions `@platforms` does not model—here `//constraints:libc` (`os_default`, `glibc_2_35`, `musl_1_2`) with a `default_constraint_value` so `@platforms//host` resolves automatically.
- **Platforms** ([`platforms/BUILD.bazel`](platforms/BUILD.bazel)): Group constraint values into named machine descriptions. **Host**, **exec**, and **target** are not kinds of platforms—they are *roles* assigned by flags (`@platforms//host`, `--extra_execution_platforms`, `--platforms`). One `platform()` can play any role.
- **Toolchains** ([`toolchains/BUILD.bazel`](toolchains/BUILD.bazel)): A rule asks for an abstract `toolchain_type` (`//toolchains:compiler_type`). Each registered `toolchain()` declares what machine can *run* the compiler (`exec_compatible_with`) and what machine can *run its output* (`target_compatible_with`). Register toolchains **explicitly in priority order** in [`MODULE.bazel`](MODULE.bazel) (first match wins; avoid `:all`, which expands alphabetically).
- **Compound `select()` and compatibility** ([`app/BUILD.bazel`](app/BUILD.bazel)): Use `config_setting` to match constraints and flags together (`linux` + `arm64` + `-c opt`). `target_compatible_with` propagates transitively: `//app:daemon_supervisor` skips automatically on macOS because it depends on `//app:linux_only_daemon`.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/constraints-platforms-toolchains-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/constraints-platforms-toolchains-light.svg">
  <img alt="Bazel resolution flow from constraints to platforms to toolchains: canonical @platforms//os and @platforms//cpu plus custom //constraints:libc group into named platforms (@platforms//host, linux_x86_64, linux_arm64_musl); when a rule requests toolchain_type compiler_type, Bazel scans explicit register_toolchains entries in order and selects the first toolchain matching both exec and target." src="docs/constraints-platforms-toolchains-light.svg" width="1060">
</picture>

---

## 2. Host, exec, and target decoupling

On a laptop, `host` and `exec` are the same machine. On RBE, your MacBook (`@platforms//host`) evaluates `BUILD` files and dispatches actions to a Linux x86_64 worker (`exec`) to build a Linux ARM64 binary (`target`).

When `//app:hello` runs a build-time code generator (`//tools:codegen`), that tool cannot target `linux_arm64_musl` (wrong CPU for the worker) or `macos_arm64` (wrong OS for the worker). Declaring `cfg = "exec"` in [`rules/defs.bzl`](rules/defs.bzl) compiles `//tools:codegen` for the `exec` worker (`linux_x86_64 -> linux_x86_64`) while compiling `//app:hello` for `target` (`linux_x86_64 -> linux_arm64_musl`).

**Uniform build farms and specialty pools:** Cross-compilation lets one cheap pool of Linux x86_64 workers compile and link almost every target (Linux x86_64, Linux ARM64, Windows, WASM) while sharing one cache across macOS, Linux, and Windows laptops. Specialty `exec` pools handle the two actions that cannot run on x86_64 Linux:

- **Multi-exec-group rules (`exec_groups`):** `//app:signed_hello` compiles on the uniform Linux x86_64 worker, then routes only its signing action to a macOS worker via `exec_group = "signer"`.
- **Native tests (`@bazel_tools//tools/test:default_test_toolchain_type`):** Bazel 9 refuses to run a `linux_arm64_musl` test on an x86_64-only RBE pool until you supply a matching `linux_arm64_musl` execution platform (`--config=rbe_with_arm64`).

---

## 3. Pinned sysroots and action hygiene

Pinning `clang` does not make a build hermetic. Every compile also reads target OS headers (`stdio.h`), startup objects, and `libc`—the **sysroot**—and inherits shell environment variables unless stripped. Without both, macOS headers break Linux cross-compiles, Ubuntu 24.04 workers link `GLIBC_2.39` symbols missing on Ubuntu 22.04, and remote caches drift because host files and `PATH` are untracked.

In [`sysroots/BUILD.bazel`](sysroots/BUILD.bazel) and [`toolchains/defs.bzl`](toolchains/defs.bzl):
- Sysroot files travel through `ToolchainInfo` as a **`depset`** (never a flattened list) and pass into `ctx.actions.run(inputs = ...)`.
- The sysroot path comes from **`File.dirname`** on an anchor file (`SYSROOT_ROOT`), so it works identically for local packages and external Bzlmod `http_archive` repos.
- `.bazelrc` sets `--incompatible_strict_action_env` and rules set `use_default_shell_env = False` so host environment variables cannot leak into action digests.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/pinned-sysroot-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/pinned-sysroot-light.svg">
  <img alt="Pinned sysroot comparison: left shows unpinned build (--//sysroots:hermetic=false) leaking host /usr/include and libc causing cross-compile failure, worker ABI drift, and unhashed cache keys; right shows pinned sysroot (--//sysroots:hermetic=true) passing versioned musl_1_2 headers as a depset from ToolchainInfo with strict_action_env." src="docs/pinned-sysroot-light.svg" width="1060">
</picture>

---

## 4. Pinning platforms in `BUILD` files

Looping `bazel build --platforms=...` on the CLI discards Bazel's analysis cache on every flag change and forces scripts to remember which platform each target requires.

**Starlark transitions** ([`rules/transitions.bzl`](rules/transitions.bzl)) set `//command_line_option:platforms` on dependency edges so multiple target platforms build in one graph. With `--experimental_platform_in_output_dir` in [`.bazelrc`](.bazelrc), Bazel isolates each platform in its own output directory (`bazel-out/linux_arm64_musl-fastbuild/`, `bazel-out/linux_x86_64-fastbuild/`):

- **1:1 pinning (`platform_pinned`):** Wraps one target with a fixed `target_platform` (the pattern behind `aspect_bazel_lib`'s `platform_transition_filegroup` and `rules_oci`'s `oci_image`). Because the transition runs before `target_compatible_with`, `//release:linux_only_daemon_arm64` builds on macOS with zero CLI flags.
- **1:N split (`multi_platform_bundle`):** Fans one dependency out to N platforms in parallel and reads all N outputs via `ctx.split_attr.dep`.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/platform-transitions-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/platform-transitions-light.svg">
  <img alt="Platform transitions in Bazel: top terminal diff compares CLI --platforms flag loop (discards analysis cache) with single-graph transitions (warm cache, 0 flags); bottom shows 1:1 platform pinning (platform_pinned) and 1:N split transition (multi_platform_bundle) producing isolated platform-named output directories." src="docs/platform-transitions-light.svg" width="1060">
</picture>

---

## 5. Running tests across platforms

Cross-compilation separates `exec` from `target` during `bazel build`, because a compiler only writes target bytes. `bazel test` must **execute** those target bytes.

Bazel 9 enforces this through `@bazel_tools//tools/test:default_test_toolchain_type`. By default, Bazel runs each test on the first execution platform that matches **all** constraints of the target platform:

- **Uniform x86_64 pool only (`--config=rbe_sim`):** `bazel test //app:hello_test --platforms=//platforms:linux_arm64_musl` compiles the ARM64 binary on `linux_x86_64`, then fails at analysis time because no `linux_arm64_musl` execution platform can run it.
- **Two-pool execution (`--config=rbe_with_arm64`):** Adding `--extra_execution_platforms=//platforms:linux_x86_64,//platforms:linux_arm64_musl` compiles on the cheap `x86_64` pool and routes only the test action to `arm64`.
- **Automatic skipping:** Tests inherit `target_compatible_with` transitively. On macOS, `bazel test //...` runs `//app:hello_test` and skips `//app:linux_daemon_test`; targeting `linux_arm64_musl` with `--config=rbe_with_arm64` runs both.
- **Emulation fallback:** When no native target workers exist, register a custom toolchain for `@bazel_tools//tools/test:default_test_toolchain_type` (for example, wrapping `qemu-aarch64-static` via `--run_under`).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/test-routing-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/test-routing-light.svg">
  <img alt="Running cross-platform tests in Bazel 9: top terminal diff compares testing linux_arm64_musl on an x86_64-only RBE pool (blocked by default_test_toolchain_type) against adding a secondary linux_arm64_musl test pool (compile on x86_64, test on arm64); bottom flow shows test targets, two-pool execution routing, and pass or analysis-error outcomes." src="docs/test-routing-light.svg" width="1060">
</picture>

---

## 6. Experiments

Each built `.out` file prints the selected toolchain, `exec` platform, `target` platform, `codegen` platform, `select()` branch, and sysroot.

```sh
# 1. Transitive target_compatible_with skipping on macOS (skips linux_only_daemon, daemon_supervisor, linux_daemon_test)
bazel test //...

# 2. Compound config_setting (-c opt + linux + arm64)
bazel build //app:hello -c opt --platforms=//platforms:linux_arm64_musl
head -n 10 bazel-bin/app/hello.out

# 3. Bazel 9 test routing: x86_64-only RBE blocks ARM64 test; adding ARM64 pool runs both tests
bazel test //app:hello_test --config=rbe_sim --platforms=//platforms:linux_arm64_musl
bazel test //app/... --config=rbe_with_arm64 --platforms=//platforms:linux_arm64_musl

# 4. Break toolchain resolution (no macos_arm64 -> linux_x86_64 compiler), inspect explicit order trace
bazel build //app:hello --platforms=//platforms:linux_x86_64 --config=debug_tc
bazel build //app:hello --platforms=//platforms:linux_x86_64 --config=rbe_sim

# 5. Compare pinned sysroot vs unpinned host leak
bazel build //app:hello --platforms=//platforms:linux_arm64_musl --//sysroots:hermetic=false
cat bazel-bin/app/hello.out

# 6. Single-invocation 1:N Linux x86_64 + ARM64 bundle on simulated RBE
bazel build //release:rbe_linux_multi_arch --config=rbe_sim
cat bazel-bin/release/rbe_linux_multi_arch_manifest.txt
```

---

## 7. Reference

| File | Bazel 9 idiom | Production equivalent |
|---|---|---|
| [`MODULE.bazel`](MODULE.bazel) | `bazel_dep("platforms")`, `bazel_skylib`, explicit `register_toolchains(...)` | Ordered cross-toolchain registration |
| [`.bazelrc`](.bazelrc) | `--incompatible_strict_action_env`, `--experimental_platform_in_output_dir` | Team `.bazelrc` with `--config=rbe` |
| [`constraints/BUILD.bazel`](constraints/BUILD.bazel) | Custom `libc` axis with `default_constraint_value` (OS/CPU via `@platforms`) | Custom ABI / GPU / FIPS constraints |
| [`platforms/BUILD.bazel`](platforms/BUILD.bazel) | `platform()`, `exec_properties`, auto-detected `@platforms//host` | RBE container platform definitions |
| [`sysroots/BUILD.bazel`](sysroots/BUILD.bazel) | `bazel_skylib` `bool_flag`, `SYSROOT_ROOT` anchor | `http_archive(sha256 = "...")` OS sysroots |
| [`toolchains/defs.bzl`](toolchains/defs.bzl) | `ToolchainInfo` with `depset` files and `File.dirname` path | `cc_toolchain`, `rust_toolchain`, `go_toolchain` |
| [`rules/defs.bzl`](rules/defs.bzl) | `cfg = "exec"`, `exec_groups`, `use_default_shell_env = False`, `test = True` | Custom Starlark rules + multi-pool actions |
| [`rules/transitions.bzl`](rules/transitions.bzl) | 1:1 pinning and 1:N split transitions (`ctx.split_attr`) | `platform_transition_filegroup`, `oci_image` |
| [`app/BUILD.bazel`](app/BUILD.bazel) | Compound `config_setting`, transitive `target_compatible_with`, `toy_test` | Application + test targets |
| [`release/BUILD.bazel`](release/BUILD.bazel) | Pinned targets and multi-arch bundles | Multi-arch release targets and OCI manifests |

| Debug task | Command |
|---|---|
| Trace toolchain matching | `bazel build //target --toolchain_resolution_debug='//toolchains:compiler_type'` |
| Trace test execution platform matching | `bazel test //target --toolchain_resolution_debug='@bazel_tools//tools/test:default_test_toolchain_type'` |
| Inspect `exec` and platform transitions | `bazel cquery --transitions=full //target` |
| List skipped incompatible targets | `bazel build //pkg:all --show_result=20` |
| Show missing constraint on a skipped target | `bazel build //pkg:skipped_target` |

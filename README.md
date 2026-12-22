# constraints-bazel

A runnable Bazel 9 guide to cross-compilation, hermetic toolchains, and multi-platform builds.

- **One laptop, three machines:** Develop on macOS, compile on a Linux x86_64 farm, and ship to Linux ARM64.
- **Same bytes everywhere:** Pin compilers, sysroots, and action environments so laptops and CI share one cache.
- **One command, many platforms:** Pin target platforms in `BUILD` files instead of looping `--platforms` flags.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/host-exec-target-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/host-exec-target-light.svg">
  <img alt="Bazel host, exec, and target decoupling architecture: macOS arm64 host laptop dispatches actions to a uniform Linux x86_64 RBE exec farm where cfg=exec runs codegen and cfg=target cross-compiles with a pinned musl 1.2.5 sysroot; optional specialty pools handle native tests and macOS tools; production receives the Linux arm64 musl output." src="docs/host-exec-target-light.svg" width="1060">
</picture>

## Quick start

The commands below assume an Apple Silicon Mac (`macos_arm64`) running Bazel 9. On a Linux `x86_64` host, run targets that target Linux (`--platforms=//platforms:linux_arm64_musl` or `//release:rbe_linux_multi_arch`). Each built `.out` file prints the toolchain, platforms, and sysroot Bazel selected.

```sh
# Build macOS, Linux ARM64, and a Linux-only daemon in one command
bazel build //release:all && cat bazel-bin/release/local_multi_platform_manifest.txt

# Simulate a Linux x86_64 RBE worker compiling for Linux ARM64, then signing on macOS
bazel build //app:signed_hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
cat bazel-bin/app/signed_hello.signed.out
```

---

## 1. Constraints, platforms, and toolchains

Bazel separates *what a machine is* from *which compiler a rule runs*.

| Primitive | File | Job |
|---|---|---|
| **Constraints** | [`constraints/BUILD.bazel`](constraints/BUILD.bazel) | Typed axes and values. OS and CPU come from `@platforms`; custom axes cover extras like `libc`. |
| **Platforms** | [`platforms/BUILD.bazel`](platforms/BUILD.bazel) | Named sets of constraint values, such as `:linux_x86_64` or `:linux_arm64_musl`. |
| **Toolchains** | [`toolchains/BUILD.bazel`](toolchains/BUILD.bazel) | Binds a concrete compiler to an abstract `toolchain_type` with `exec` and `target` constraints. |

> [!IMPORTANT]
> **Host**, **exec**, and **target** are not kinds of platforms. They are roles assigned to platforms by flags or `MODULE.bazel` (`--host_platform`, `--extra_execution_platforms` / `register_execution_platforms`, `--platforms`), with `--host_platform` defaulting to `@platforms//host`. One `platform()` can play any role.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/constraints-platforms-toolchains-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/constraints-platforms-toolchains-light.svg">
  <img alt="Bazel resolution flow from constraints to platforms to toolchains: canonical @platforms//os and @platforms//cpu plus custom //constraints:libc group into named platforms (@platforms//host, linux_x86_64, linux_arm64_musl); for each execution platform, Bazel picks the first matching toolchain, then selects the highest-priority execution platform (linux_x86_64 over @platforms//host fallback)." src="docs/constraints-platforms-toolchains-light.svg" width="1060">
</picture>

Bazel ranks two ordered lists: **execution platforms** (`--extra_execution_platforms`, `register_execution_platforms`, `--host_platform` last) and **toolchains** (`--extra_toolchains`, explicit `register_toolchains(...)` in [`MODULE.bazel`](MODULE.bazel)). For each execution platform, Bazel picks the first matching toolchain, then selects the highest-priority execution platform that satisfies every required toolchain.

Constraints also drive conditional builds in [`app/BUILD.bazel`](app/BUILD.bazel):
- **Compound `select()`:** `config_setting` combines constraints and flags (`linux` + `arm64` + `-c opt`).
- **Transitive skipping:** `//app:daemon_supervisor` skips automatically on macOS because it depends on `//app:linux_only_daemon`.

```sh
# Trigger a toolchain miss (no macOS -> linux_x86_64 compiler) and trace the priority scan
bazel build //app:hello --platforms=//platforms:linux_x86_64 --config=debug_tc

# Match compound config_setting (-c opt + linux + arm64)
bazel build //app:hello -c opt --platforms=//platforms:linux_arm64_musl && head -n 10 bazel-bin/app/hello.out
```

---

## 2. Host, exec, and target decoupling

On a laptop, `host` and `exec` are the same machine. On Remote Build Execution (RBE), three machines participate:

| Role | Machine | What runs there |
|---|---|---|
| **Host** | MacBook (`@platforms//host`) | Bazel CLI, `BUILD`/`.bzl` evaluation, action scheduling. |
| **Exec** | Linux x86_64 worker (`--extra_execution_platforms`) | Compilers, linkers, and build-time code generators. |
| **Target** | Linux ARM64 server (`--platforms`) | The final built binary. |

### Why build-time tools use `cfg = "exec"`

`//app:hello` runs `//tools:codegen` during the build to generate `hello_banner.h`. That tool cannot target `linux_arm64_musl` or `macos_arm64`, because the `linux_x86_64` worker cannot run either binary. Setting `cfg = "exec"` in [`rules/defs.bzl`](rules/defs.bzl) compiles `//tools:codegen` for the `exec` worker while compiling `//app:hello` for `target`.

### Uniform compile farms and `exec_groups`

Cross-compilation lets one uniform Linux x86_64 worker pool compile almost every target OS and CPU while sharing a single remote cache across all laptops.

When one rule has an action that needs special hardware—such as macOS code signing or a GPU—declare an `exec_group` instead of moving the whole build off the uniform pool. In [`rules/defs.bzl`](rules/defs.bzl), `//app:signed_hello` compiles on `linux_x86_64` and routes only its signing step to macOS via `exec_group = "signer"` (compiling `//tools:signer` for macOS via `cfg = config.exec("signer")`).

```sh
# Inspect TWO exec transitions on one target: codegen -> linux_x86_64, signer -> @platforms//host (macos_arm64)
bazel cquery --transitions=full //app:signed_hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
```

---

## 3. Pinned sysroots and strict environments

Pinning a compiler binary is not enough for hermetic builds. Compilers also read target OS headers (`stdio.h`) and `libc` from disk, and unpinned `--action_env=VAR` flags can leak host shell variables into cache keys.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/pinned-sysroot-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/pinned-sysroot-light.svg">
  <img alt="Pinned sysroot comparison: left shows unpinned build (--//sysroots:hermetic=false) leaking host /usr/include and libc causing cross-compile failure, worker ABI drift, and unhashed cache keys; right shows pinned sysroot (--//sysroots:hermetic=true) passing versioned musl_1_2 headers as a depset from ToolchainInfo with an empty default action environment." src="docs/pinned-sysroot-light.svg" width="1060">
</picture>

Three details in [`sysroots/BUILD.bazel`](sysroots/BUILD.bazel) and [`toolchains/defs.bzl`](toolchains/defs.bzl) keep actions hermetic:

- **`depset` inputs:** `ToolchainInfo` passes sysroot files as a `depset` directly into `ctx.actions.run(inputs = ...)`.
- **`File.dirname` root:** The `--sysroot` directory comes from an anchor file (`SYSROOT_ROOT`), so paths stay valid across external Bzlmod archives.
- **Strict environment:** `ctx.actions.run` defaults to an empty environment (`use_default_shell_env = False`). For rules that opt into `use_default_shell_env = True`, Bazel's default `--incompatible_strict_action_env=true` supplies a static `PATH` instead of client shell variables; avoid unpinned `--action_env=VAR` flags.

```sh
# Toggle off the pinned sysroot to see host OS leakage in a Linux ARM64 build
bazel build //app:hello --platforms=//platforms:linux_arm64_musl --//sysroots:hermetic=false
cat bazel-bin/app/hello.out
```

---

## 4. Pinning platforms in `BUILD` files

Running `bazel build --platforms=A` followed by `--platforms=B` discards the analysis cache on each change and pushes platform knowledge into wrapper scripts.

Starlark transitions in [`rules/transitions.bzl`](rules/transitions.bzl) set `//command_line_option:platforms` on dependency edges instead. With `--experimental_platform_in_output_dir`, each platform writes to its own directory (`bazel-out/linux_arm64_musl-fastbuild/`, `bazel-out/linux_x86_64-fastbuild/`) inside one build graph.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/platform-transitions-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/platform-transitions-light.svg">
  <img alt="Platform transitions in Bazel: top terminal diff compares CLI --platforms flag loop (discards analysis cache) with single-graph transitions (warm cache, 0 flags); bottom shows 1:1 platform pinning (platform_pinned) and 1:N split transition (multi_platform_bundle) producing isolated platform-named output directories." src="docs/platform-transitions-light.svg" width="1060">
</picture>

| Pattern | Rule in [`release/BUILD.bazel`](release/BUILD.bazel) | Production equivalent |
|---|---|---|
| **1:1 pinning** | `platform_pinned` (`:linux_only_daemon_arm64` builds on macOS with zero flags) | `platform_transition_filegroup` (used to wrap `oci_image`) |
| **1:N split** | `multi_platform_bundle` (fans one target out via `ctx.split_attr.dep`) | Fat binaries, multi-arch OCI manifests |

```sh
# Build Linux x86_64 and Linux ARM64 in one graph on simulated RBE
bazel build //release:rbe_linux_multi_arch --config=rbe_sim
cat bazel-bin/release/rbe_linux_multi_arch_manifest.txt
```

---

## 5. Running tests across platforms

Compiling only writes target bytes. `bazel test` must execute them.

Bazel 9 enforces this on the default `"test"` exec group via `@bazel_tools//tools/test:default_test_toolchain_type` (whose built-in toolchain sets `use_target_platform_constraints = True`). Each test runs on the first execution platform that satisfies all constraints of the target platform.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/test-routing-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/test-routing-light.svg">
  <img alt="Running cross-platform tests in Bazel 9: top terminal diff compares testing linux_arm64_musl on an x86_64-only RBE pool (blocked by default_test_toolchain_type) against adding a secondary linux_arm64_musl test pool (compile on x86_64, test on arm64); bottom flow shows test targets, two-pool execution routing, and pass or test-action-blocked outcomes." src="docs/test-routing-light.svg" width="1060">
</picture>

| Execution setup | Behavior for `linux_arm64_musl` tests |
|---|---|
| **x86_64 pool only** (`--config=rbe_sim`) | Builds the ARM64 test target on `x86_64` (`bazel build` succeeds), then fails the test action during `bazel test` (`FAILED TO BUILD`). |
| **x86_64 + ARM64 pools** (`--config=rbe_with_arm64`) | Compiles on `x86_64` and routes only test execution to `arm64`. |
| **No native ARM64 workers** | Register a custom toolchain for `default_test_toolchain_type` (using `@bazel_tools//tools/test:empty_toolchain`) to allow `x86_64` exec, and pass `--run_under=//:qemu_wrapper` (built for exec by default). |

Tests also inherit `target_compatible_with` transitively: `bazel test //...` on macOS runs `//app:hello_test` and skips `//app:linux_daemon_test`.

```sh
# Blocked on x86_64-only pool, then passes once an ARM64 test pool is added
bazel test //app:hello_test --config=rbe_sim --platforms=//platforms:linux_arm64_musl
bazel test --build_tests_only //app/... --config=rbe_with_arm64 --platforms=//platforms:linux_arm64_musl
```

---

## 6. Reference

### Files

| File | Bazel 9 idiom |
|---|---|
| [`MODULE.bazel`](MODULE.bazel) | `bazel_dep("platforms")`, `bazel_skylib`, explicit ordered `register_toolchains(...)` |
| [`.bazelrc`](.bazelrc) | `--experimental_platform_in_output_dir`, RBE & debug configs |
| [`constraints/BUILD.bazel`](constraints/BUILD.bazel) | Custom `libc` axis with `default_constraint_value` (OS and CPU via `@platforms`) |
| [`platforms/BUILD.bazel`](platforms/BUILD.bazel) | `platform()`, `exec_properties`, auto-detected `@platforms//host` |
| [`sysroots/BUILD.bazel`](sysroots/BUILD.bazel) | `bazel_skylib` `bool_flag`, `SYSROOT_ROOT` anchor file |
| [`toolchains/defs.bzl`](toolchains/defs.bzl) | `ToolchainInfo` with `depset` files and `File.dirname` |
| [`rules/defs.bzl`](rules/defs.bzl) | `cfg = "exec"`, `config.exec("signer")`, `exec_groups`, `test = True` |
| [`rules/transitions.bzl`](rules/transitions.bzl) | 1:1 pinning and 1:N split transitions (`ctx.split_attr`) |
| [`app/BUILD.bazel`](app/BUILD.bazel) | Compound `config_setting`, transitive `target_compatible_with`, `toy_test` |
| [`release/BUILD.bazel`](release/BUILD.bazel) | Platform-pinned targets and multi-arch bundles |

### Debug commands

| Task | Command |
|---|---|
| Trace compiler toolchain matching | `bazel build //target --toolchain_resolution_debug='//toolchains:compiler_type'` |
| Trace test execution platform matching | `bazel test //target --toolchain_resolution_debug='@bazel_tools//tools/test:default_test_toolchain_type'` |
| Inspect `exec` and platform transitions | `bazel cquery --transitions=full //target` |
| List skipped incompatible targets | `bazel build //pkg:all --show_result=20` |
| Show missing constraint on a skipped target | `bazel build //pkg:skipped_target` |

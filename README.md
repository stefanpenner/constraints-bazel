# constraints-bazel

A runnable Bazel 9 guide to cross-compilation, hermetic toolchains, execution routing, and platform transitions.

- **Build for another platform:** Select a target with `--platforms` and let Bazel resolve a compatible compiler and sysroot.
- **Run tools where they belong:** Use `cfg = "exec"` and `exec_groups` for code generators, compilers, and signers.
- **Transition only when required:** Use Starlark platform transitions when a dependency owns an independent platform requirement.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/host-exec-target-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/host-exec-target-light.svg">
  <img alt="Bazel host, exec, and target decoupling architecture: macOS arm64 host laptop dispatches actions to a uniform Linux x86_64 RBE exec farm where cfg=exec runs codegen and cfg=target cross-compiles with a pinned musl 1.2.5 sysroot; optional specialty pools handle native tests and macOS tools; production receives the Linux arm64 musl output." src="docs/host-exec-target-light.svg" width="1060">
</picture>

> [!NOTE]
> **Local simulation:** `--config=rbe_sim` and `--config=rbe_with_arm64` register extra execution platforms locally without a remote executor. The toy compiler ([`toolchains/toy_cc.sh`](toolchains/toy_cc.sh)) emits text artifacts and POSIX shell scripts so you can inspect Bazel's platform, toolchain, and sysroot decisions without installing cross-compilers.

## Quick start

The commands below assume an Apple Silicon Mac (`macos_arm64`) running Bazel `9.4.0` (pinned in [`.bazelversion`](.bazelversion)). On a Linux `x86_64` host, run targets that target Linux (`--platforms=//platforms:linux_arm64_musl` or `//release:linux_multi_arch_bundle`).

```sh
# 1. Cross-compile an ordinary app for Linux ARM64 using --platforms + toolchains
bazel build //app:hello --platforms=//platforms:linux_arm64_musl
cat bazel-bin/app/hello.out

# 2. Simulate a Linux x86_64 compile worker + macOS signing exec_group
bazel build //app:signed_hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
cat bazel-bin/app/signed_hello.signed.out

# 3. Stage a multi-platform release bundle (1:N split transition)
bazel build //release:desktop_release_bundle
cat bazel-bin/release/desktop_release_bundle_manifest.txt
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

Bazel ranks two ordered lists: **execution platforms** (`--extra_execution_platforms`, `register_execution_platforms`, `--host_platform` last) and **toolchains** (`--extra_toolchains`, explicit `register_toolchains(...)` in [`MODULE.bazel`](MODULE.bazel)). For each execution platform, Bazel picks the first matching toolchain, then selects the highest-priority execution platform that satisfies every mandatory toolchain.

### Toolchains as dependency injection

Who supplies the compiler for [`//app:hello`](app/BUILD.bazel)? The `toy_app` rule asks for a compiler by type. During analysis, Bazel chooses a compatible implementation and gives the rule its `ToolchainInfo` provider. That's **dependency injection (DI)** at build time.

| DI concept | How this repo uses it |
|---|---|
| Interface | [`//toolchains:compiler_type`](toolchains/BUILD.bazel) identifies the kind of toolchain the rule needs. |
| Conditional binding | Each `toolchain()` pairs that type with an implementation and declares which execution and target platforms it supports. |
| Registration | [`register_toolchains(...)`](MODULE.bazel) lists the candidates in priority order. |
| Injection request | [`toy_app`](rules/defs.bzl) declares `toolchains = [TOOLCHAIN_TYPE]`. |
| Injected value | `tc = ctx.toolchains[TOOLCHAIN_TYPE]` gives the rule access to `tc.compiler`, `tc.sysroot_files`, and other fields. |

The [toolchain transition](https://bazel.build/extending/toolchains#toolchains_and_configurations) preserves the app's target configuration and pins the toolchain to the same execution platform. The [toolchain rule](toolchains/defs.bzl) chooses the configuration of each input. For a local cross-compile on Apple Silicon, that looks like this:

```text
//app:hello                                  target = Linux ARM64 musl
└── //toolchains:mac_arm64_to_linux_arm64_impl
    ├── compiler   cfg = "exec"              runs on macOS ARM64
    └── sysroot    default target config     supplies Linux ARM64 musl files
```

What happens when the same app needs two different compilers in one build? A [split transition](#transitions-as-scoped-configuration-overrides) gives Bazel two configurations in which to resolve the same request.

### Conditional builds

Constraints also drive conditional builds in [`app/BUILD.bazel`](app/BUILD.bazel):
- **Compound `select()`:** `config_setting` combines constraints and flags (`linux` + `arm64` + `-c opt`).
- **Transitive skipping:** `//app:daemon_supervisor` skips automatically in wildcard builds on macOS because it depends on `//app:linux_only_daemon`.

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

`//app:hello` runs `//tools:codegen` during the build to generate `hello_banner.h`. That tool cannot target `linux_arm64_musl` or `macos_arm64`, because the `linux_x86_64` worker cannot run either binary. Setting `cfg = "exec"` in [`rules/defs.bzl`](rules/defs.bzl) uses Bazel's built-in execution transition—no custom Starlark platform transition needed—to build `//tools:codegen` for the `exec` worker while compiling `//app:hello` for `target`.

### Uniform compile farms and `exec_groups`

Cross-compilation lets one uniform Linux x86_64 worker pool compile almost every target OS and CPU while sharing a single remote cache across compatible workers.

When one rule has an action that needs special hardware—such as macOS code signing or a GPU—declare an `exec_group` instead of moving the whole build off the uniform pool. In [`rules/defs.bzl`](rules/defs.bzl), `//app:signed_hello` compiles on `linux_x86_64` and routes only its signing step to macOS via `exec_group = "signer"`. The tool attribute uses `cfg = config.exec("signer")` so the tool's target platform matches the `"signer"` execution group (where it runs, regardless of which compiler builds it).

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

Four details in [`sysroots/BUILD.bazel`](sysroots/BUILD.bazel), [`toolchains/defs.bzl`](toolchains/defs.bzl), and [`rules/defs.bzl`](rules/defs.bzl) keep actions explicit and hermetic-ready:

- **`depset` inputs:** `ToolchainInfo` passes sysroot files as a `depset` directly into `ctx.actions.run(inputs = ...)`.
- **`File.dirname` root:** The `--sysroot` directory comes from an anchor file (`SYSROOT_ROOT`), so paths stay valid across external Bzlmod archives.
- **Explicit action toolchain:** Compiler actions set `toolchain = TOOLCHAIN_TYPE` and non-toolchain actions set `toolchain = None` for compatibility with `--incompatible_auto_exec_groups`.
- **Strict environment:** `ctx.actions.run` defaults to an empty environment (`use_default_shell_env = False`). For rules that opt into `use_default_shell_env = True`, Bazel's default `--incompatible_strict_action_env=true` supplies a static `PATH` instead of client shell variables; avoid unpinned `--action_env=VAR` flags.

```sh
# Toggle off the pinned sysroot: hello.out reports host leakage and hello_test fails
bazel build //app:hello --platforms=//platforms:linux_arm64_musl --//sysroots:hermetic=false
cat bazel-bin/app/hello.out
bazel test //app:hello_test --//sysroots:hermetic=false
```

---

## 4. When a dependency needs a different platform

### Transitions as scoped configuration overrides

If [toolchains are dependency injection](#toolchains-as-dependency-injection), **transitions change the context in which injection happens**. Think of a Bazel configuration as a set of values passed implicitly from a target to its dependencies. A `select()` reads that context. An outgoing transition derives a new context for a particular dependency, leaving the parent and its other dependencies alone.

Here's how the two rules in [`rules/transitions.bzl`](rules/transitions.bzl) compare with ordinary inheritance, in pseudocode.

```python
# Ordinary dependency — inherit the parent's configuration.
build(dep, config)

# platform_pinned — override the target platform for this dependency.
build(dep, config.with_platform(linux_arm64_musl))

# multi_platform_bundle — fork the context and build the same dependency twice.
for platform in [macos_arm64, linux_arm64_musl]:
    build(dep, config.with_platform(platform))
```

On an Apple Silicon Mac, the [`//release:desktop_release_bundle`](release/BUILD.bazel) example from the quick start gives you this graph.

```text
//release:desktop_release_bundle              caller's configuration
├── //app:hello [macos_arm64]
│   └── compiler_type → mac_arm64_to_mac_arm64_impl
└── //app:hello [linux_arm64_musl]
    └── compiler_type → mac_arm64_to_linux_arm64_impl
```

One label, two configured targets. Both copies of `//app:hello` ask for `//toolchains:compiler_type`. Bazel resolves that request independently in each branch, and the bundle collects both results through `ctx.split_attr.dep`.

### Choosing the right mechanism

Let **callers** choose what platform to build for (`--platforms`), **toolchains** choose how to build for it, and **execution configurations** (`cfg = "exec"`, `exec_groups`) choose where build tools run. Use a custom Starlark platform transition only when a dependency owns an **independent platform requirement**.

| Question | Mechanism |
|---|---|
| Which platform should an ordinary app or library target? | `--platforms` (and CI matrices for multi-OS coverage) |
| Which compiler, sysroot, or build tool should run? | Toolchains, `cfg = "exec"`, and `exec_groups` |
| Must a dependency target a fixed OS/CPU regardless of caller? | **1:1 transition** (container/appliance payload, embedded WASM/firmware) |
| Must one artifact combine binaries from several platforms? | **1:N split transition** (universal binary, `oci_image_index`, release bundle) |

> [!WARNING]
> **Tradeoffs:** Changing `--platforms` between invocations on one Bazel server invalidates the in-memory analysis cache (not the action cache or remote CAS). A transition lets multiple target configurations coexist in one graph—sharing identical `(label, config)` nodes such as exec tools—but adds analysis work and heap memory for each distinct configured dependency, and an unconditional transition takes ownership of `--platforms` for that dependency subtree.

Bazel already isolates outputs across configurations; `common --experimental_platform_in_output_dir` in [`.bazelrc`](.bazelrc) is cosmetic here so `bazel-out/` paths show platform names (e.g. `linux_arm64_musl-fastbuild`) instead of CPU+hash names.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/platform-transitions-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/platform-transitions-light.svg">
  <img alt="Ordinary --platforms builds versus Starlark platform transitions: top compares per-invocation --platforms builds for ordinary apps and CI matrices against multi-configuration graphs for cross-platform dependencies; bottom shows a 1:1 fixed-platform payload (linux_arm64_appliance_payload) and a 1:N split transition (linux_multi_arch_bundle) staging outputs per platform." src="docs/platform-transitions-light.svg" width="1060">
</picture>

External production equivalents (not dependencies of this repo):

| Pattern | Educational rule in [`rules/transitions.bzl`](rules/transitions.bzl) | Production equivalent |
|---|---|---|
| **Fixed-platform files** (1:1) | `platform_pinned` (`//release:linux_arm64_appliance_payload`) | `platform_transition_filegroup` (`bazel-lib`) |
| **Fixed-platform executable** (1:1) | — | `platform_transition_binary` (`bazel-lib`) |
| **Multi-arch bundle** (1:N) | `multi_platform_bundle` (`ctx.split_attr.dep`) | `oci_image_index` (`rules_oci`; `platforms` attr is experimental), `lipo` universal binaries |

Use `query`, `cquery`, and `aquery` to see how one unconfigured label (`//app:hello`) fans out into multiple configured targets and compile actions:

```sh
# Stage Linux x86_64 and Linux ARM64 in one graph on simulated RBE
bazel build //release:linux_multi_arch_bundle --config=rbe_sim
cat bazel-bin/release/linux_multi_arch_bundle_manifest.txt

# Compare unconfigured graph (query) vs configured targets (cquery) vs actions (aquery)
bazel query 'deps(//release:desktop_release_bundle, 2)'
bazel cquery --transitions=full 'deps(//release:desktop_release_bundle, 1)'
bazel aquery 'mnemonic("ToyCompileApp", deps(//release:desktop_release_bundle))'
```

---

## 5. Running tests across platforms

Compiling only writes target bytes. `bazel test` must execute them.

Bazel 9 enforces this on the default `"test"` exec group via `@bazel_tools//tools/test:default_test_toolchain_type` (whose built-in toolchain sets `use_target_platform_constraints = True`). Each test runs on the first execution platform that satisfies **all** constraints of the target platform—including custom axes like `//constraints:musl_1_2`.

> [!IMPORTANT]
> Wrapping a test target in a platform transition does **not** schedule the underlying test for execution. For per-platform test coverage, run `bazel test --platforms=...` per platform (e.g. in a CI matrix) with compatible test execution platforms.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/test-routing-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/test-routing-light.svg">
  <img alt="Running cross-platform tests in Bazel 9: top terminal diff compares testing linux_arm64_musl on an x86_64-only RBE pool (blocked by default_test_toolchain_type) against adding a secondary linux_arm64_musl test pool (compile on x86_64, test on arm64); bottom flow shows test targets, two-pool execution routing, and pass or test-action-blocked outcomes." src="docs/test-routing-light.svg" width="1060">
</picture>

| Execution setup | Behavior for `linux_arm64_musl` tests |
|---|---|
| **x86_64 pool only** (`--config=rbe_sim`) | `bazel build` compiles the test target on `x86_64`, but `bazel test` cannot schedule the test without a matching execution platform (`FAILED TO BUILD`). |
| **x86_64 + ARM64 pools** (`--config=rbe_with_arm64`) | Compiles on `x86_64` and routes only test execution to `arm64`. |
| **No native ARM64 workers** | Register a tightly constrained custom toolchain for `default_test_toolchain_type` (using `@bazel_tools//tools/test:empty_toolchain`) to allow `x86_64` exec for that target, and pass `--run_under=//:qemu_wrapper` (built in the test exec config by default). |

Tests also inherit `target_compatible_with` transitively: `bazel test //...` on macOS runs `//app:hello_test` and skips `//app:linux_daemon_test`. (The toy tests here are shell scripts that verify Bazel's routing semantics rather than executing native ARM64 ELF binaries.)

```sh
# Fails to schedule test on x86_64-only pool, then passes once an ARM64 test pool is added
bazel test //app:hello_test --config=rbe_sim --platforms=//platforms:linux_arm64_musl
bazel test --build_tests_only //app/... --config=rbe_with_arm64 --platforms=//platforms:linux_arm64_musl
```

---

## 6. Reference

### Files

| File | Bazel 9 idiom |
|---|---|
| [`.bazelversion`](.bazelversion) | Pinned Bazel `9.4.0` release |
| [`MODULE.bazel`](MODULE.bazel) | `bazel_dep("platforms")`, `bazel_skylib`, explicit ordered `register_toolchains(...)` |
| [`.bazelrc`](.bazelrc) | `--experimental_platform_in_output_dir`, simulated RBE & debug configs |
| [`constraints/BUILD.bazel`](constraints/BUILD.bazel) | Custom `libc` axis with `default_constraint_value` (OS and CPU via `@platforms`) |
| [`platforms/BUILD.bazel`](platforms/BUILD.bazel) | `platform()`, `exec_properties`, auto-detected `@platforms//host` |
| [`sysroots/BUILD.bazel`](sysroots/BUILD.bazel) | `bazel_skylib` `bool_flag`, `SYSROOT_ROOT` anchor file |
| [`toolchains/defs.bzl`](toolchains/defs.bzl) | `ToolchainInfo` with `depset` files and `File.dirname` |
| [`rules/defs.bzl`](rules/defs.bzl) | `cfg = "exec"`, `config.exec("signer")`, `exec_groups`, explicit `toolchain = ...`, `test = True` |
| [`rules/transitions.bzl`](rules/transitions.bzl) | Outgoing 1:1 and 1:N split transitions (`ctx.split_attr`) |
| [`app/BUILD.bazel`](app/BUILD.bazel) | Compound `config_setting`, transitive `target_compatible_with`, `toy_test` |
| [`release/BUILD.bazel`](release/BUILD.bazel) | Fixed-platform payload and multi-arch staging bundles |

### Debug commands

| Task | Command |
|---|---|
| Trace compiler toolchain matching | `bazel build //target --toolchain_resolution_debug='//toolchains:compiler_type'` |
| Trace test execution platform matching | `bazel test //target --toolchain_resolution_debug='@bazel_tools//tools/test:default_test_toolchain_type'` |
| Inspect `exec` and platform transitions | `bazel cquery --transitions=full //target` |
| Inspect concrete actions & exec platforms | `bazel aquery 'mnemonic("ToyCompileApp", deps(//target))'` |
| List skipped incompatible targets | `bazel build //pkg:all --show_result=20` |
| Show missing constraint on a skipped target | `bazel build //pkg:skipped_target` |

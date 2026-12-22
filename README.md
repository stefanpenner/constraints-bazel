# Bazel Platforms, Constraints, Toolchains, Sysroots, and Transitions

You write code on a MacBook (`macos_arm64`). Your build farm runs Linux (`linux_x86_64`). Your servers run Linux ARM64 (`linux_arm64_musl`).

When one build spans three machines, naive build setups fail. The compiler reads macOS headers from your laptop instead of Linux headers. A code generator compiled for ARM64 cannot run on an x86_64 worker. Switching `--platforms` on the command line wipes Bazel's analysis cache between runs.

This repository teaches the six Bazel mechanisms that solve this problem: **constraints**, **platforms**, **toolchains**, **`exec`/`host` decoupling**, **pinned sysroots**, and **platform transitions**. With them, macOS laptops and Linux CI produce identical binaries, share one remote cache, and build multi-platform releases in a single `bazel build` command.

Every example runs locally with Bazel 9 and requires no network downloads.

---

## 1. Constraints, Platforms, and Toolchains

Before Bazel can pick a compiler, it needs a way to describe machines.

**Constraints** (`constraints/BUILD.bazel`) are that vocabulary. A `constraint_setting` names an axis (`os`, `cpu`, `libc`). A `constraint_value` names a point on that axis (`linux`, `arm64`, `musl_1_2`). Constraints run no code. They exist so targets, platforms, and toolchains can agree on what a machine is.

**Platforms** (`platforms/BUILD.bazel`) group constraint values into a named machine description, such as `//platforms:linux_arm64_musl`.

The most common mistake in Bazel is thinking "host platform" or "target platform" is a kind of platform. It is not. A `platform()` target only describes a machine. **Host**, **exec**, and **target** are roles assigned to platforms by flags during a build:

- `--host_platform`: the machine running the `bazel` command.
- `--extra_execution_platforms`: the machine running build actions.
- `--platforms`: the machine that will run the output binary.

The same `platform()` target can play any of those three roles.

**Toolchains** (`toolchains/BUILD.bazel`) connect rules to compilers without hardcoding either side. A rule asks for an abstract job (`//toolchains:compiler_type`). Each registered `toolchain()` wrapper advertises a concrete compiler and answers two questions:

- `exec_compatible_with`: what machine can run this compiler?
- `target_compatible_with`: what machine can run the output it produces?

When an action needs `compiler_type`, Bazel scans the toolchains registered in `MODULE.bazel` in order and picks the first one that matches both `exec` and `target`.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/constraints-platforms-toolchains-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/constraints-platforms-toolchains-light.svg">
  <img alt="Bazel resolution flow from constraints to platforms to toolchains: constraint settings (os, cpu, libc) group into named platforms (macos_arm64 as host, linux_x86_64 as exec, linux_arm64_musl as target); when a rule requests toolchain_type compiler_type, Bazel checks registered toolchains in order and selects the first toolchain that matches both exec_compatible_with and target_compatible_with." src="docs/constraints-platforms-toolchains-light.svg" width="1060">
</picture>

---

## 2. Host, Exec, and Target Decoupling

On a single laptop, `host` and `exec` are the same machine. On Remote Build Execution (RBE), they are not: your MacBook (`host`) evaluates `BUILD` files and sends actions to a Linux x86_64 worker (`exec`) to produce a Linux ARM64 binary (`target`).

This split explains why `cfg = "exec"` exists.

Consider `//app:hello`. Before compiling `main.src`, it runs a code generator (`//tools:codegen`) to produce `hello_banner.h`. Which machine must `//tools:codegen` be compiled for?

- Not `target` (`linux_arm64_musl`): the Linux x86_64 worker cannot run an ARM64 binary.
- Not `host` (`macos_arm64`): the Linux x86_64 worker cannot run a macOS Mach-O binary either. (This is why Bazel replaced legacy `cfg = "host"`.)
- **`exec` (`linux_x86_64`)**: the machine that actually executes the codegen step.

In `rules/defs.bzl`, one attribute tells Bazel to do this:

```python
"codegen": attr.label(executable = True, cfg = "exec", mandatory = True)
```

During one build, Bazel resolves `compiler_type` twice: `linux_x86_64 -> linux_x86_64` to build `//tools:codegen`, and `linux_x86_64 -> linux_arm64_musl` to build `//app:hello`.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/host-exec-target-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/host-exec-target-light.svg">
  <img alt="Host, Exec, and Target decoupling in Bazel: Host (macos_arm64) runs Bazel CLI and analysis; Exec (linux_x86_64 worker) runs actions, applying cfg=exec so codegen targets linux_x86_64 while app compiles with linux_x86_64 to linux_arm64_musl; Target (linux_arm64_musl) runs the output artifact." src="docs/host-exec-target-light.svg" width="1060">
</picture>

### What this buys a build farm

Cross-compilation lets one uniform pool of Linux x86_64 workers compile and link almost every target (Linux x86_64, Linux ARM64, Windows, WASM, embedded) while sharing one cache across macOS, Linux, and Windows laptops.

Two kinds of actions still need specialized `exec` workers:

- **Native tests (`bazel test`):** A Linux x86_64 worker can compile an ARM64 binary, but cannot run it natively without emulation.
- **OS-locked tools:** macOS SDK licensing and Apple tools (`codesign`, `actool`, `xctest`), or GPU hardware tests.

In Bazel, you register the uniform Linux x86_64 pool as the default execution platform and smaller specialty pools (`linux_arm64`, `macos_arm64`, GPU) alongside it. Bazel sends compiles to the cheap uniform pool and routes only actions that require special hardware (`exec_compatible_with`) to the specialty pools.

---

## 3. Pinned Sysroots

Pinning a compiler binary (`clang`) does not make a build hermetic. Every compile also reads system headers (`stdio.h`), startup objects (`crt1.o`), and `libc` for the target OS. That directory tree is the **sysroot**.

If a toolchain omits a sysroot, the compiler quietly falls back to `/usr/include` or Xcode on the `exec` machine. Three things go wrong:

1. Cross-compiling from macOS to Linux fails because macOS headers do not match Linux syscalls or structs.
2. An Ubuntu 24.04 worker links `GLIBC_2.39` symbols that crash on Ubuntu 22.04 production servers.
3. Bazel does not hash `/usr/include` into the action digest, so two workers with different OS images write different outputs under the same remote cache key.

A **pinned sysroot** (`sysroots/BUILD.bazel`) fixes all three. You fetch a versioned sysroot archive (pinned by `sha256` in production), attach its files to `ToolchainInfo`, pass `--sysroot=<execpath>` to the compiler, and list those files in `ctx.actions.run(inputs = ...)`. The compiler sees only the pinned headers, and Bazel hashes them into the cache key automatically.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/pinned-sysroot-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/pinned-sysroot-light.svg">
  <img alt="Comparison of unpinned host builds and pinned sysroots: unpinned builds read /usr/include and host libc from the exec machine causing ABI mismatches and cache drift; pinned sysroots attach versioned headers and libraries to ToolchainInfo as explicit Bazel action inputs via --sysroot." src="docs/pinned-sysroot-light.svg" width="1060">
</picture>

---

## 4. Pinning Platforms in `BUILD` Files

Passing `--platforms=...` on the command line works for a single target, but breaks down when you ship for multiple platforms. Each time `--platforms` changes between invocations, Bazel discards its analysis cache. Worse, every engineer and CI script has to remember which flag each target needs.

**Starlark transitions** (`rules/transitions.bzl`) move platform selection into `BUILD` files by setting `//command_line_option:platforms` on a dependency edge. Bazel places each transitioned configuration in its own `bazel-out/...-ST-<hash>/` directory so multiple target platforms coexist in one build graph without colliding.

Two patterns cover almost all real-world cases:

- **1:1 pinning (`platform_pinned` in `release/BUILD.bazel`):** Wraps one target with a fixed `target_platform`. This is how `platform_transition_filegroup` (`aspect_bazel_lib`) and `oci_image` (`rules_oci`) work. Because the transition runs before `target_compatible_with`, `//release:linux_only_daemon_arm64` builds right on macOS with no CLI flags.
- **1:N split (`multi_platform_bundle` in `release/BUILD.bazel`):** Fans one dependency (`//app:hello`) out to N platforms in parallel and collects all N outputs via `ctx.split_attr.dep`.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/platform-transitions-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/platform-transitions-light.svg">
  <img alt="Starlark platform transitions in Bazel compared against CLI --platforms loops: 1:1 platform pinning (platform_pinned) sets //command_line_option:platforms per target; 1:N split transition (multi_platform_bundle) builds one dependency across multiple ST-hashed platforms in one graph." src="docs/platform-transitions-light.svg" width="1060">
</picture>

---

## 5. Run the Experiments

Run these from the repository root. Each built `.out` file prints the exact toolchain, `exec` platform, `target` platform, `codegen` platform, `select()` branch, and sysroot that Bazel chose.

**1. Watch `target_compatible_with` skip a Linux-only target on macOS, then enable it when cross-compiling:**

```sh
bazel build //app:all --show_result=10
bazel build //app:all --platforms=//platforms:linux_arm64_musl --show_result=10
cat bazel-bin/app/hello.out
```

On macOS, the first command skips `//app:linux_only_daemon`. The second builds both targets; `hello.out` uses `mac_arm64_to_linux_arm64_musl` (`musl_1_2`), while `//tools:codegen` still builds for `macos_arm64` because `cfg = "exec"` targets your laptop.

**2. Simulate an RBE Linux worker (`host != exec != target`) and inspect the `exec` transition:**

```sh
bazel build //app:hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
cat bazel-bin/app/hello.out
bazel cquery --transitions=full //app:hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
```

`--config=rbe_sim` adds `--extra_execution_platforms=//platforms:linux_x86_64`. Both `codegen` (`linux_x86_64 -> linux_x86_64`) and `hello` (`linux_x86_64 -> linux_arm64_musl`) now resolve to Linux toolchains even though `host` is still macOS. In `cquery`, look for `platforms:[//platforms:linux_arm64_musl] -> [[//platforms:linux_x86_64]]`.

*(The mock compiler `toolchains/toy_cc.sh` is POSIX `/bin/sh` so this runs locally; in real RBE, `exec_properties` routes actions to a Linux container.)*

**3. Break toolchain resolution on purpose and read the trace:**

```sh
bazel build //app:hello --platforms=//platforms:linux_x86_64 --config=debug_tc
bazel build //app:hello --platforms=//platforms:linux_x86_64 --config=rbe_sim
```

`toolchains/BUILD.bazel` intentionally omits a `macos_arm64 -> linux_x86_64` compiler. The first command fails and prints why each toolchain was rejected (`macos_arm64` exec lacks `linux, x86_64`). Adding `--config=rbe_sim` supplies a `linux_x86_64` exec platform and the build succeeds.

**4. Turn off the pinned sysroot to see host leakage:**

```sh
bazel build //app:hello --platforms=//platforms:linux_arm64_musl --//sysroots:hermetic=false
cat bazel-bin/app/hello.out
```

The Linux ARM64 artifact now leaks your local `uname -srm` instead of `sysroots/musl_1_2`.

**5. Build multiple platforms in one command with zero `--platforms` flags:**

```sh
bazel build //release:all
cat bazel-bin/release/local_multi_platform_manifest.txt
bazel cquery --transitions=full //release:local_multi_platform
```

One invocation builds `macos_arm64`, `linux_arm64_musl`, and `linux_only_daemon_arm64` together. The manifest shows the separate `bazel-out/...-ST-<hash>/` directories. To build both `linux_x86_64` and `linux_arm64_musl` in one RBE graph, run:

```sh
bazel build //release:rbe_linux_multi_arch --config=rbe_sim
cat bazel-bin/release/rbe_linux_multi_arch_manifest.txt
```

---

## 6. Files and Commands

| File | Concept | Production Equivalent |
|---|---|---|
| [`MODULE.bazel`](MODULE.bazel) | `register_toolchains("//toolchains:all")` | `bazel_dep(name = "platforms")`, `toolchains_llvm`, `rules_cc` |
| [`.bazelrc`](.bazelrc) | Platform flags and named configs | `--config=rbe`, `--config=linux_arm64` |
| [`constraints/BUILD.bazel`](constraints/BUILD.bazel) | `constraint_setting`, `constraint_value` | `@platforms//os:linux`, `@platforms//cpu:arm64` |
| [`platforms/BUILD.bazel`](platforms/BUILD.bazel) | `platform()`, `exec_properties` | `@platforms//host`, RBE worker platforms |
| [`sysroots/BUILD.bazel`](sysroots/BUILD.bazel) | Pinned sysroots and `hermetic` flag | `http_archive(sha256 = "...")` OS sysroots |
| [`toolchains/defs.bzl`](toolchains/defs.bzl) | `platform_common.ToolchainInfo` | `cc_toolchain`, `rust_toolchain`, `go_toolchain` |
| [`toolchains/BUILD.bazel`](toolchains/BUILD.bazel) | `toolchain_type`, `toolchain()` | Cross-compiler matrix |
| [`rules/defs.bzl`](rules/defs.bzl) | `ctx.toolchains`, `cfg = "exec"`, sysroot inputs | Custom rules, `cc_binary`, `proto_library` |
| [`rules/transitions.bzl`](rules/transitions.bzl) | 1:1 pinning and 1:N split transitions | `platform_transition_filegroup`, `oci_image` |
| [`tools/BUILD.bazel`](tools/BUILD.bazel) | Build-time tool (`cfg = "exec"`) | `protoc`, `flatc`, code generators |
| [`app/BUILD.bazel`](app/BUILD.bazel) | `select()`, `target_compatible_with` | Application targets |
| [`release/BUILD.bazel`](release/BUILD.bazel) | Pinned targets and multi-arch bundles | Release targets, multi-arch container manifests |

| Debugging Question | Command |
|---|---|
| Why did Bazel pick or reject a toolchain? | `bazel build //target --toolchain_resolution_debug='//toolchains:compiler_type'` |
| Which edges transitioned to `exec` or another platform? | `bazel cquery --transitions=full //target` |
| Which targets were skipped as incompatible? | `bazel build //pkg:all --show_result=20` |
| Which constraint did a skipped target miss? | `bazel build //pkg:skipped_target` |

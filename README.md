# Bazel Platforms, Constraints, Toolchains, Sysroots, and Transitions

A self-contained Bazel 9 reference and runnable playground. It requires no external downloads.

## The Problem

Builds fail in four predictable ways when teams cross-compile, adopt Remote Build Execution (RBE), or ship to multiple platforms:

- **Host OS leakage:** Compilers read `/usr/include`, `/usr/lib`, or Xcode from the build machine. A binary built on macOS or Ubuntu 24.04 fails on Ubuntu 22.04 or Linux ARM64.
- **Tool and target mismatch:** Build-time tools (code generators, `protoc`, compilers) must run on the build worker (`exec`), not on the developer laptop (`host`) or the production server (`target`).
- **Hardcoded toolchains:** Rules that point to specific compilers break when the build moves between macOS, Linux, and RBE workers.
- **Cache loss on multi-platform builds:** Running `bazel build --platforms=A` and then `bazel build --platforms=B` discards Bazel's analysis cache on each flag change.

## What This Solves

Six Bazel primitives separate machine properties from build rules so one build graph runs on any workstation or worker pool:

1. **Constraints:** Typed labels that describe machine properties (`os`, `cpu`, `libc`).
2. **Platforms:** Named sets of constraint values. CLI flags assign each platform to a role (`host`, `exec`, or `target`).
3. **Toolchains:** Compilers matched to actions by `exec_compatible_with` and `target_compatible_with`.
4. **Exec and Host Decoupling:** Separation of the machine that runs Bazel (`host`), the machine that runs actions (`exec`), and the machine that runs outputs (`target`).
5. **Pinned Sysroots:** Versioned target headers and libraries passed to the compiler as explicit action inputs.
6. **Platform Transitions:** Starlark rules that set `//command_line_option:platforms` per target so one `bazel build` command builds multiple platforms.

## Why You Care

- **Same output on every machine:** macOS laptops and Linux CI produce the same Linux ARM64 binary.
- **Reliable remote caches:** Action digests include the exact sysroot and compiler inputs.
- **No production ABI surprises:** Binaries link against a pinned `libc` version, not the CI image's OS libraries.
- **Single-command releases:** One `bazel build` produces binaries for multiple platforms without flushing the analysis cache.

---

## 1. Constraints, Platforms, and Toolchain Resolution

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/constraints-platforms-toolchains-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/constraints-platforms-toolchains-light.svg">
  <img alt="Bazel resolution flow from constraints to platforms to toolchains: constraint settings (os, cpu, libc) group into named platforms (macos_arm64 as host, linux_x86_64 as exec, linux_arm64_musl as target); when a rule requests toolchain_type compiler_type, Bazel checks registered toolchains in order and selects the first toolchain that matches both exec_compatible_with and target_compatible_with." src="docs/constraints-platforms-toolchains-light.svg" width="1060">
</picture>

### Constraints (`constraints/BUILD.bazel`)

A constraint consists of two rules:

- `constraint_setting`: A property axis, such as `//constraints:os`, `//constraints:cpu`, or `//constraints:libc`.
- `constraint_value`: One value on that axis, such as `//constraints:linux`, `//constraints:arm64`, or `//constraints:musl_1_2`.

Constraints do not run code. Bazel reads them in four places:

- `platform(constraint_values = [...])`
- `toolchain(exec_compatible_with = [...], target_compatible_with = [...])`
- `select({ "//constraints:linux": ... })`
- `target_compatible_with = ["//constraints:linux"]`

### Platforms (`platforms/BUILD.bazel`)

A `platform` target groups `constraint_value` labels. Each `constraint_setting` can appear at most once in a platform.

A platform has no fixed role. Command-line flags assign roles during a build:

| Role | Flag | Function |
|---|---|---|
| Host | `--host_platform` | Machine that runs the Bazel CLI and server. |
| Exec | `--extra_execution_platforms` | Machine that runs build actions (local or RBE). |
| Target | `--platforms` | Machine that runs the built output. |

### Toolchains (`toolchains/BUILD.bazel`, `toolchains/defs.bzl`)

Bazel separates a toolchain into three targets:

| Part | Target | Function |
|---|---|---|
| Interface | `toolchain_type(name = "compiler_type")` | Abstract contract. Rules depend only on this label (`toolchains = ["//toolchains:compiler_type"]`). |
| Implementation | `toy_compiler_toolchain` | Rule that returns `platform_common.ToolchainInfo` with the compiler binary and pinned sysroot files. |
| Registration | `toolchain(...)` | Wrapper that binds an implementation to a `toolchain_type` and declares `exec_compatible_with` and `target_compatible_with`. |

`MODULE.bazel` registers toolchains with `register_toolchains("//toolchains:all")`. When a rule requests `//toolchains:compiler_type`, Bazel checks registered toolchains in order. Bazel selects the first toolchain whose constraints match both an available `exec` platform and the active `target` platform.

---

## 2. Host, Exec, and Target Decoupling

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/host-exec-target-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/host-exec-target-light.svg">
  <img alt="Host, Exec, and Target decoupling in Bazel: Host (macos_arm64) runs Bazel CLI and analysis; Exec (linux_x86_64 worker) runs actions, applying cfg=exec so codegen targets linux_x86_64 while app compiles with linux_x86_64 to linux_arm64_musl; Target (linux_arm64_musl) runs the output artifact." src="docs/host-exec-target-light.svg" width="1060">
</picture>

In a local build, the same machine acts as both `host` and `exec` (`host == exec`). In a Remote Build Execution (RBE) build, three different machines participate:

- **Host:** Developer workstation (`macos_arm64`) runs the Bazel server and evaluates `BUILD` and `.bzl` files.
- **Exec:** Remote worker (`linux_x86_64`) runs compilers and code generators.
- **Target:** Production machine (`linux_arm64_musl`) runs the final binary.

### Build-Time Tools and `cfg = "exec"`

`//app:hello` runs a build-time tool (`//tools:codegen`) to generate `hello_banner.h` before compilation.

- `//tools:codegen` cannot target `linux_arm64_musl`, because the `linux_x86_64` worker cannot run an ARM64 binary.
- `//tools:codegen` cannot target `macos_arm64` (`host`), because the `linux_x86_64` worker cannot run a Mach-O binary. For this reason, Bazel replaced legacy `cfg = "host"` with `cfg = "exec"`.

In `rules/defs.bzl`, `toy_app` declares:

```python
"codegen": attr.label(executable = True, cfg = "exec", mandatory = True)
```

The `exec` transition sets the target platform of `//tools:codegen` to the action's `exec` platform (`linux_x86_64`). In one build:

1. Bazel compiles `//tools:codegen` with the `linux_x86_64 -> linux_x86_64` toolchain and runs it on the `exec` worker to produce `hello_banner.h`.
2. Bazel compiles `//app:hello` with the `linux_x86_64 -> linux_arm64_musl` toolchain using `main.src` and `hello_banner.h`.

---

## 3. Pinned Sysroots

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/pinned-sysroot-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/pinned-sysroot-light.svg">
  <img alt="Comparison of unpinned host builds and pinned sysroots: unpinned builds read /usr/include and host libc from the exec machine causing ABI mismatches and cache drift; pinned sysroots attach versioned headers and libraries to ToolchainInfo as explicit Bazel action inputs via --sysroot." src="docs/pinned-sysroot-light.svg" width="1060">
</picture>

A compiler binary requires the target operating system's headers and system libraries (`stdio.h`, `libc`, `crt1.o`). This directory tree is the **sysroot**.

### Unpinned Builds

Without a pinned sysroot, the compiler reads `/usr/include`, `/usr/lib`, or Xcode SDKs from the `exec` machine:

- Cross-compilation fails because `exec` headers do not match the `target` ABI.
- Different worker OS versions (for example, Ubuntu 22.04 and Ubuntu 24.04) link different `glibc` symbols.
- Bazel does not hash host system files into the action digest, which causes cache drift.

### Pinned Sysroots (`sysroots/BUILD.bazel`)

A pinned sysroot is a versioned archive (in production, an `http_archive` pinned by `sha256`) stored in `ToolchainInfo`. The compilation rule passes the sysroot path with `--sysroot=<execpath>` and adds all sysroot files to `ctx.actions.run(inputs = ...)`.

Bazel stages those exact files into every sandbox and RBE worker, and includes their hashes in the action cache key.

---

## 4. Platform Pinning and Split Transitions

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/platform-transitions-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/platform-transitions-light.svg">
  <img alt="Starlark platform transitions in Bazel compared against CLI --platforms loops: 1:1 platform pinning (platform_pinned) sets //command_line_option:platforms per target; 1:N split transition (multi_platform_bundle) builds one dependency across multiple ST-hashed platforms in one graph." src="docs/platform-transitions-light.svg" width="1060">
</picture>

Changing `--platforms` on the command line between builds discards Bazel's Skyframe analysis cache. It also forces callers to pass the correct platform flag for each target.

Starlark transitions (`rules/transitions.bzl`) set `//command_line_option:platforms` on dependency edges. Bazel places each transitioned configuration in its own `bazel-out/...-ST-<hash>/` directory so outputs do not collide in one build graph.

- **1:1 Platform Pinning (`platform_pinned`):** Sets one `target_platform` on a dependency. Production equivalents include `platform_transition_filegroup` (`aspect_bazel_lib`) and `oci_image` (`rules_oci`). Because the transition applies before compatibility checks, `//release:linux_only_daemon_arm64` builds on macOS without `--platforms`.
- **1:N Split Transition (`multi_platform_bundle`):** Returns a dictionary mapping each platform name to `{"//command_line_option:platforms": [label]}`. Bazel builds one dependency (`//app:hello`) for all listed platforms in parallel and exposes the results in `ctx.split_attr.dep`.

---

## 5. Procedures

Run each command from the repository root. Each build writes a report to `bazel-bin/.../*.out` that lists the selected toolchain, `exec` platform, `target` platform, codegen platform, `select()` branch, and sysroot.

### 1. Native Build (`host == exec == target`)

```sh
bazel build //app:all --show_result=10
cat bazel-bin/app/hello.out
```

Expected result on macOS:
- `//app:hello` selects `mac_arm64_to_mac_arm64` and `sysroots/darwin_sdk_15`.
- `//app:linux_only_daemon` reports `was skipped` because `target_compatible_with` requires `//constraints:linux`.
- Running `bazel build //app:linux_only_daemon` explicitly fails and prints the missing constraint.

### 2. Local Cross-Compilation (`host == exec != target`)

```sh
bazel build //app:all --platforms=//platforms:linux_arm64_musl --show_result=10
cat bazel-bin/app/hello.out
```

Expected result:
- Both `//app:hello` and `//app:linux_only_daemon` build.
- `//app:hello` selects `mac_arm64_to_linux_arm64_musl`, `sysroots/musl_1_2`, and `USE_EPOLL_LINUX=1`.
- `//tools:codegen` stays on `mac_arm64_to_mac_arm64` because `cfg = "exec"` targets the local `exec` machine.

### 3. Simulated RBE Decoupling (`host != exec != target`)

```sh
bazel build //app:hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
cat bazel-bin/app/hello.out
```

`--config=rbe_sim` sets `--extra_execution_platforms=//platforms:linux_x86_64` in `.bazelrc`. The mock compiler (`toolchains/toy_cc.sh`) is POSIX `/bin/sh` so the action runs locally while Bazel resolves Linux `exec` toolchains. In production RBE, `exec_properties` routes actions to a Linux container.

Expected result:
- `//tools:codegen` selects `linux_x86_64_to_linux_x86_64` (`glibc_2_35`).
- `//app:hello` selects `linux_x86_64_to_linux_arm64_musl` (`musl_1_2`).

### 4. Inspect `cfg = "exec"` with `cquery`

```sh
bazel cquery --transitions=full //app:hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
```

Expected result:
```text
  codegen#//tools:codegen#(exec + ...)
    platforms:[//platforms:linux_arm64_musl] -> [[//platforms:linux_x86_64]]
    is exec configuration:false -> [true]
```

### 5. Debug a Toolchain Resolution Failure

`toolchains/BUILD.bazel` intentionally omits a `macos_arm64 -> linux_x86_64` toolchain. Run:

```sh
bazel build //app:hello --platforms=//platforms:linux_x86_64 --config=debug_tc
```

Expected result:
- `--config=debug_tc` (`--toolchain_resolution_debug=//toolchains:compiler_type`) lists each candidate toolchain and its mismatched constraint values.
- `linux_x86_to_linux_x86_tc` matches the `target` platform but rejects the `exec` platform (`macos_arm64`).

Add `--config=rbe_sim` to supply a `linux_x86_64` `exec` platform:

```sh
bazel build //app:hello --platforms=//platforms:linux_x86_64 --config=rbe_sim
cat bazel-bin/app/hello.out
```

### 6. Compare Pinned and Unpinned Sysroots

```sh
bazel build //app:hello --platforms=//platforms:linux_arm64_musl --//sysroots:hermetic=false
cat bazel-bin/app/hello.out
```

Expected result:
- The `linux_arm64_musl` output records `UNPINNED (HOST LEAK)` with the local `uname -srm` string instead of `sysroots/musl_1_2`.

### 7. Build Multiple Platforms Without `--platforms`

```sh
bazel build //release:all
cat bazel-bin/release/local_multi_platform_manifest.txt
cat bazel-bin/release/linux_only_daemon_arm64.out
```

Expected result:
- One `bazel build` invocation builds `macos_arm64` and `linux_arm64_musl` targets without discarding the analysis cache.
- `//release:linux_only_daemon_arm64` builds on macOS with no CLI flags.
- `local_multi_platform_manifest.txt` lists the separate `bazel-out/...-ST-<hash>/` paths.

Inspect the split transition:

```sh
bazel cquery --transitions=full //release:local_multi_platform
```

### 8. Multi-Architecture Linux Bundle on Simulated RBE

```sh
bazel build //release:rbe_linux_multi_arch --config=rbe_sim
cat bazel-bin/release/rbe_linux_multi_arch_manifest.txt
```

Expected result:
- One target builds `//app:hello` for both `linux_x86_64` (`glibc_2_35`) and `linux_arm64_musl` (`musl_1_2`) in parallel.

---

## 6. Repository Map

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

---

## 7. Command Reference

| Task | Command |
|---|---|
| Trace toolchain resolution | `bazel build //target --toolchain_resolution_debug='//toolchains:compiler_type'` |
| Inspect `exec` and Starlark transitions | `bazel cquery --transitions=full //target` |
| Show skipped incompatible targets | `bazel build //pkg:all --show_result=20` |
| Show exact missing constraint | `bazel build //pkg:skipped_target` |

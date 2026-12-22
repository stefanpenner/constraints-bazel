# Bazel Core Concepts: Constraints, Platforms, Toolchains, Exec/Host Decoupling & Pinned Sysroots

A visual guide and runnable **Bazel 9** playground for the five concepts that make cross-compilation, hermetic builds, and Remote Build Execution (RBE) click.

These five ideas are actually **one connected pipeline**:

1. **Constraints** define a vocabulary of machine attributes (`os`, `cpu`, `libc`).
2. **Platforms** bundle constraints into named machines; CLI flags assign them the roles **host**, **exec**, and **target**.
3. **Toolchains** match an abstract `toolchain_type` to a concrete compiler using `exec_compatible_with` + `target_compatible_with`.
4. **Exec + Host Decoupling** separates *where Bazel runs* (**host**), *where actions run* (**exec**), and *where outputs run* (**target**)—using `cfg = "exec"` so build-time tools run on the exec worker.
5. **Pinned Sysroots** bundle versioned target OS headers and libraries directly into `ToolchainInfo` as explicit action inputs so builds never leak `/usr/include` or Xcode from the exec machine.
6. **Platform Pinning & Split Transitions** let you pin targets to specific platforms in `BUILD` files so a **single** `bazel build` builds multiple platforms in parallel with zero `--platforms` CLI flags and zero analysis-cache invalidation.

Everything in this repo is 100% self-contained (zero external downloads, pure Bazel 9 Starlark) so you can inspect every line and watch Bazel resolve platforms, transition configs, skip incompatible targets, and fail loudly when toolchains don't match.

---

## 1. Constraints → Platforms → Toolchain Resolution

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/constraints-platforms-toolchains-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/constraints-platforms-toolchains-light.svg">
  <img alt="Bazel matching engine from constraints to platforms to toolchain resolution: constraint settings (os, cpu, libc) are bundled into named platforms (macos_arm64 as host, linux_x86_64 as exec, linux_arm64_musl as target); when a rule requests toolchain_type compiler_type, Bazel scans registered toolchains top-to-bottom and selects the first toolchain matching both exec_compatible_with and target_compatible_with." src="docs/constraints-platforms-toolchains-light.svg" width="1060">
</picture>

### Constraints (`constraints/BUILD.bazel`)

A constraint has two halves:
- **`constraint_setting`** — an *axis* (dimension), e.g., `//constraints:os`, `//constraints:cpu`, `//constraints:libc`.
- **`constraint_value`** — a *point* on that axis, e.g., `//constraints:linux`, `//constraints:arm64`, `//constraints:musl_1_2`.

Constraints do not execute anything. They are typed labels consumed by:
- `platform(constraint_values = [...])`
- `toolchain(exec_compatible_with = [...], target_compatible_with = [...])`
- `select({ "//constraints:linux": ... })` for conditional attributes
- `target_compatible_with = ["//constraints:linux"]` to skip incompatible targets cleanly

### Platforms (`platforms/BUILD.bazel`)

A `platform()` is just a **named bag of `constraint_value`s** (at most one per `constraint_setting`).

> **Key insight:** A platform itself is *not* inherently a "host", "exec", or "target" platform. Those are **roles** assigned by flags:
> - `--host_platform` → where the `bazel` CLI/server runs
> - `--extra_execution_platforms` → where build actions execute (local machine or RBE worker pool)
> - `--platforms` → where the final built artifact will run

### The 3-Part Toolchain Pattern (`toolchains/BUILD.bazel` & `toolchains/defs.bzl`)

The most common source of confusion in Bazel is conflating three distinct targets:

| Piece | Target in this repo | Purpose |
|---|---|---|
| **1. Interface** | `toolchain_type(name = "compiler_type")` | Abstract contract. Rules *only* depend on this label (`toolchains = ["//toolchains:compiler_type"]`), never on a specific compiler. |
| **2. Implementation** | `toy_compiler_toolchain(name = "linux_x86_to_linux_arm64_impl")` | Concrete rule returning `platform_common.ToolchainInfo(...)` with the compiler binary, flags, and pinned sysroot files. |
| **3. Registration** | `toolchain(name = "linux_x86_to_linux_arm64_tc")` | Metadata wrapper binding `#2` to `#1` with `exec_compatible_with` ("what machine can **run** this compiler?") and `target_compatible_with` ("what machine can **run its output**?"). |

In `MODULE.bazel`, `register_toolchains("//toolchains:all")` registers all four toolchains. When an action needs `//toolchains:compiler_type`, Bazel checks each registered `toolchain()` against the available `exec` platforms and the requested `target` platform—**first match wins**.

---

## 2. Host vs. Exec vs. Target Decoupling (`cfg = "exec"`)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/host-exec-target-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/host-exec-target-light.svg">
  <img alt="Host versus Exec versus Target decoupling in Bazel: Host (macOS arm64 laptop) runs Bazel CLI and analysis; Exec (Linux x86_64 RBE worker) runs actions, applying cfg=exec transition so codegen targets linux_x86_64 while app compiles with linux_x86_64 to linux_arm64_musl cross-toolchain; Target (Linux arm64 musl server) runs the final binary." src="docs/host-exec-target-light.svg" width="1060">
</picture>

Why does Bazel distinguish **Host** from **Exec**?

- **Local build:** Your macOS laptop runs both the Bazel server (**host**) and the compiler actions (**exec**), so `Host == Exec`.
- **Remote / RBE build:** Your macOS laptop runs Bazel (**host**), a remote Linux x86_64 cluster runs compilers and tests (**exec**), and the final artifact ships to a Linux ARM64 server (**target**). All three are different: **`Host != Exec != Target`**.

### Why `cfg = "exec"` matters for build-time tools

Suppose `//app:hello` needs a code generator (`//tools:codegen`, like `protoc` or `flatc`) to run *during the build* and emit `hello_banner.h`.

- You **cannot** build `codegen` for `target` (`linux_arm64_musl`), because the Linux x86_64 RBE worker cannot execute an ARM64 binary.
- You **cannot** build `codegen` for `host` (`macos_arm64`), because the Linux x86_64 RBE worker cannot execute a macOS Mach-O binary either! (That is why Bazel deprecated legacy `cfg = "host"`.)
- Instead, `rules/defs.bzl` declares:
  ```python
  "codegen": attr.label(executable = True, cfg = "exec", mandatory = True)
  ```
  The **`exec` transition** switches `codegen`'s **target platform** to match the action's **exec platform** (`linux_x86_64`). In one single build:
  1. `//tools:codegen` resolves `linux_x86_64 → linux_x86_64` and runs on the worker to emit `hello_banner.h`.
  2. `//app:hello` resolves `linux_x86_64 → linux_arm64_musl` to compile `main.src` + `hello_banner.h` for production.

---

## 3. Pinned Sysroots (Hermetic Toolchains)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/pinned-sysroot-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/pinned-sysroot-light.svg">
  <img alt="Comparison of unpinned host-leaking builds versus pinned hermetic sysroots in Bazel toolchains: unpinned builds read /usr/include and host libc from the exec machine causing ABI mismatches and cache poisoning, whereas pinned sysroots attach versioned headers and libraries directly to ToolchainInfo as explicit Bazel action inputs via --sysroot." src="docs/pinned-sysroot-light.svg" width="1060">
</picture>

Pinning a compiler binary (`clang`) is only half of a hermetic toolchain. Every C/C++/Rust/Go-cgo compile also needs the **target OS's headers and system libraries** (`stdio.h`, `libc`, `crt1.o`, kernel headers)—collectively called the **sysroot**.

- **Without a pinned sysroot:** the compiler silently falls back to `/usr/include` or Xcode on the exec machine. Cross-compiling from macOS to Linux breaks immediately, and Ubuntu 22.04 vs. 24.04 workers silently produce incompatible `glibc` symbols under the same Bazel action digest (poisoning remote caches).
- **With a pinned sysroot (`sysroots/BUILD.bazel`):** the sysroot is a content-addressed filegroup (in production, an `http_archive` pinned by `sha256`) attached to `ToolchainInfo` and passed to the compiler via `--sysroot=<execpath>` **and** listed in `ctx.actions.run(inputs = ...)`. Bazel automatically stages the sysroot into every sandbox/RBE worker and hashes it into the action cache key.

---

## 4. Pinning Platforms in `BUILD` Files (1:1 & 1:N Transitions)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/platform-transitions-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/platform-transitions-light.svg">
  <img alt="Starlark platform transitions in Bazel comparing CLI --platforms loops that discard the analysis cache against single-build transitions: left shows 1:1 platform pinning (platform_pinned) setting //command_line_option:platforms so macOS and Linux-only targets build together with zero flags; right shows 1:N split transition (multi_platform_bundle) fanning out one //app:hello dependency into parallel ST-hashed linux_x86_64 and linux_arm64_musl outputs in one build graph." src="docs/platform-transitions-light.svg" width="1060">
</picture>

Passing `--platforms=...` on the CLI works for one-off builds, but running `bazel build --platforms=A` followed by `bazel build --platforms=B` forces Bazel to **discard Skyframe's analysis cache** on every flag flip—and forces every caller to remember which flag each target requires.

Instead, Starlark **transitions** (`rules/transitions.bzl`) rewrite `//command_line_option:platforms` on a dependency edge so multiple platforms live side-by-side in **one** build graph (each isolated in its own `bazel-out/...-ST-<hash>/` directory):

- **1:1 Platform Pinning (`platform_pinned` in `release/BUILD.bazel`):** Wraps a single target with `target_platform = "//platforms:linux_arm64_musl"`. This is the exact pattern behind `platform_transition_filegroup` in `aspect_bazel_lib` and `oci_image` in `rules_oci`. Because the transition runs *before* `target_compatible_with`, even a Linux-only target (`//release:linux_only_daemon_arm64`) builds cleanly from macOS with zero CLI flags.
- **1:N Split Transition (`multi_platform_bundle` in `release/BUILD.bazel`):** Returns a dictionary of `{platform_name: {"//command_line_option:platforms": [label]}}`, fanning out **one** `//app:hello` dependency across N platforms in parallel and reading them back via `ctx.split_attr.dep`.

---

## 5. Hands-On Labs ("Run It & Break It")

Every lab runs locally with Bazel 9 (`bazel --version`) and writes a human-readable artifact to `bazel-bin/app/hello.out` showing the exact toolchain, exec platform, target platform, `cfg = "exec"` codegen target, `select()` branch, and pinned sysroot used.

### Lab 1 — Native build (`Host == Exec == Target`)

```sh
bazel build //app:all --show_result=10
cat bazel-bin/app/hello.out
```

**Watch for:**
- `//app:hello` picks `mac_arm64_to_mac_arm64` (on macOS) or `linux_x86_64_to_linux_x86_64` (on Linux) and uses the matching pinned sysroot.
- On macOS, `//app:linux_only_daemon` prints `Target //app:linux_only_daemon was skipped` because its `target_compatible_with = ["//constraints:linux"]` is not satisfied.
- Try requesting it explicitly (`bazel build //app:linux_only_daemon`) to see Bazel explain the exact missing constraint.

### Lab 2 — Local cross-compilation (`Host == Exec != Target`)

```sh
bazel build //app:all --platforms=//platforms:linux_arm64_musl --show_result=10
cat bazel-bin/app/hello.out
```

**Watch for:**
- **Both** `//app:hello` and `//app:linux_only_daemon` now build!
- `//app:hello` uses `mac_arm64_to_linux_arm64_musl` + pinned `sysroots/musl_1_2`, and `select()` switches to `USE_EPOLL_LINUX=1`.
- Meanwhile, `//tools:codegen` (inside the Generated Header section) was **still compiled for `macos / arm64`** via `cfg = "exec"` so your Mac can run it during the build!

### Lab 3 — Full 3-way decoupling / RBE simulation (`Host != Exec != Target`)

```sh
bazel build //app:hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
cat bazel-bin/app/hello.out
```

*(Note: `--config=rbe_sim` expands to `--extra_execution_platforms=//platforms:linux_x86_64` in `.bazelrc`. Our toy compiler is portable POSIX `/bin/sh` so you can watch the full RBE toolchain selection run locally; in production RBE, `exec_properties` routes these actions to a Linux container.)*

**Watch for:**
- **Host:** `macos_arm64` (your laptop)
- **Exec:** `linux_x86_64` (simulated RBE worker)
- **Target:** `linux_arm64_musl` (production server)
- `//tools:codegen` automatically switches to **`linux_x86_64_to_linux_x86_64` (`glibc_2_35`)** while `//app:hello` switches to **`linux_x86_64_to_linux_arm64_musl` (`musl_1_2`)**!

### Lab 4 — Inspect the `cfg = "exec"` transition with `cquery`

```sh
bazel cquery --transitions=full //app:hello --config=rbe_sim --platforms=//platforms:linux_arm64_musl
```

**Watch for this exact line in the output:**
```text
  codegen#//tools:codegen#(exec + ...)
    platforms:[//platforms:linux_arm64_musl] -> [[//platforms:linux_x86_64]]
    is exec configuration:false -> [true]
```
You are literally watching Bazel flip `--platforms` from `target` (`linux_arm64_musl`) to `exec` (`linux_x86_64`) on the `codegen` edge.

### Lab 5 — Trigger a toolchain resolution failure & debug it

We intentionally omitted a `macos_arm64 → linux_x86_64` cross-toolchain in `toolchains/BUILD.bazel`. Try building for `linux_x86_64` from macOS without an RBE exec platform:

```sh
bazel build //app:hello --platforms=//platforms:linux_x86_64 --config=debug_tc
```

**Watch for:**
- `--config=debug_tc` (`--toolchain_resolution_debug=//toolchains:compiler_type`) prints every registered toolchain and the *exact* constraint values that mismatched!
- Notice `linux_x86_to_linux_x86_tc` matches the **target** platform, but rejects the **exec** platform (`macos_arm64` lacks `linux, x86_64`).
- Now add `--config=rbe_sim` and watch it immediately succeed:
  ```sh
  bazel build //app:hello --platforms=//platforms:linux_x86_64 --config=rbe_sim
  cat bazel-bin/app/hello.out
  ```

### Lab 6 — Compare pinned vs. unpinned sysroot (host leakage)

```sh
bazel build //app:hello --platforms=//platforms:linux_arm64_musl --//sysroots:hermetic=false
cat bazel-bin/app/hello.out
```

**Watch for:**
- Even though `--platforms` is `linux_arm64_musl`, the artifact now reports `UNPINNED (HOST LEAK! read from exec machine: Darwin ...)` — illustrating exactly how missing `--sysroot` inputs silently corrupt cross-compiles and remote caches.

### Lab 7 — Pin platforms in `BUILD` (multi-platform build with ZERO `--platforms` flags!)

```sh
bazel build //release:all
cat bazel-bin/release/local_multi_platform_manifest.txt
cat bazel-bin/release/linux_only_daemon_arm64.out
```

**Watch for:**
- One single `bazel build //release:all` builds **both** `macos_arm64` and `linux_arm64_musl` outputs with **zero `--platforms` flags** and **no analysis-cache discard**.
- `//release:linux_only_daemon_arm64` succeeds right on macOS because the transition pins `//platforms:linux_arm64_musl` before `target_compatible_with` runs.
- In `local_multi_platform_manifest.txt`, notice Bazel gave the transitioned Linux output its own isolated `bazel-out/...-ST-<hash>/bin/app/hello.out` directory so it never collides with the macOS output.
- Inspect the 1:N split transition live:
  ```sh
  bazel cquery --transitions=full //release:local_multi_platform
  ```

### Lab 8 — Single-invocation multi-arch Linux release on RBE (`x86_64` + `arm64`)

```sh
bazel build //release:rbe_linux_multi_arch --config=rbe_sim
cat bazel-bin/release/rbe_linux_multi_arch_manifest.txt
```

**Watch for:**
- One target fans out `//app:hello` into **two** distinct `ST-<hash>` Linux binaries (`linux_x86_64` with `glibc_2_35` and `linux_arm64_musl` with `musl_1_2`) in parallel in one build graph.

---

## 6. Repo Map & Real-World Mapping

| File | What it teaches | Real-world production equivalent |
|---|---|---|
| [`MODULE.bazel`](MODULE.bazel) | `register_toolchains("//toolchains:all")` | `bazel_dep(name = "platforms")`, `toolchains_llvm`, `rules_cc` |
| [`.bazelrc`](.bazelrc) | `--host_platform`, `--extra_execution_platforms`, `--platforms`, `--toolchain_resolution_debug` | Team `.bazelrc` with `--config=rbe`, `--config=linux_arm64` |
| [`constraints/BUILD.bazel`](constraints/BUILD.bazel) | `constraint_setting` + `constraint_value` | `@platforms//os:linux`, `@platforms//cpu:arm64`, custom libc/GPU constraints |
| [`platforms/BUILD.bazel`](platforms/BUILD.bazel) | Named `platform()` bags + `exec_properties` | `@platforms//host`, RBE container platform definitions |
| [`sysroots/BUILD.bazel`](sysroots/BUILD.bazel) | Versioned pinned sysroots + `hermetic` toggle flag | `http_archive(sha256 = "...")` Debian/musl/macOS SDK tarballs |
| [`toolchains/defs.bzl`](toolchains/defs.bzl) | Concrete rule returning `platform_common.ToolchainInfo` | `cc_toolchain` / `rust_toolchain` / `go_toolchain` |
| [`toolchains/BUILD.bazel`](toolchains/BUILD.bazel) | `toolchain_type` + `toolchain(exec_compatible_with, target_compatible_with)` | Registered cross-compiler matrix |
| [`rules/defs.bzl`](rules/defs.bzl) | `ctx.toolchains[...]`, `cfg = "exec"`, sysroot as action inputs | Custom Starlark rules, `cc_binary`, `proto_library` |
| [`rules/transitions.bzl`](rules/transitions.bzl) | 1:1 platform pinning + 1:N split transition (`ctx.split_attr`) | `platform_transition_filegroup` (`aspect_bazel_lib`), `oci_image`, fat binaries |
| [`tools/BUILD.bazel`](tools/BUILD.bazel) | Build-time tool consumed via `cfg = "exec"` | `protoc`, `flatc`, proc-macros, code generators |
| [`app/BUILD.bazel`](app/BUILD.bazel) | `select()` on constraints + `target_compatible_with` | Application binaries & OS-specific targets |
| [`release/BUILD.bazel`](release/BUILD.bazel) | Platform-pinned release targets & multi-arch bundles | Release artifacts, multi-arch OCI manifests, cross-OS shipping targets |

---

## 7. Debugging Cheat Sheet

| Question | Command |
|---|---|
| *Why did Bazel pick (or fail to find) a toolchain?* | `bazel build //target --toolchain_resolution_debug='//toolchains:compiler_type'` (or `'@bazel_tools//tools/cpp:toolchain_type'` for C++) |
| *Which targets transitioned to `exec` vs `target`?* | `bazel cquery --transitions=full //target` |
| *Which platform is a target configured for?* | `bazel cquery --output=starlark --starlark:expr='target.label' //target` or inspect `cquery --transitions=lite` |
| *Why was a target skipped?* | `bazel build //pkg:all --show_result=20` or request the target explicitly `bazel build //pkg:skipped_target` |

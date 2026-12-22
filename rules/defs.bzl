"""Idiomatic Bazel 9 rules demonstrating:
  - Abstract toolchain_type lookup
  - cfg = "exec" transition for build-time tools
  - depset sysroot inputs with use_default_shell_env = False
  - exec_groups (multiple execution platforms inside one rule)
  - test = True rule for target-level exec_compatible_with routing
"""

TOOLCHAIN_TYPE = "//toolchains:compiler_type"

def _toy_codegen_binary_impl(ctx):
    tc = ctx.toolchains[TOOLCHAIN_TYPE]
    out = ctx.actions.declare_file(ctx.label.name)

    args = ctx.actions.args()
    args.add("--mode", "codegen")
    args.add("--toolchain", tc.toolchain_name)
    args.add("--exec-desc", tc.exec_desc)
    args.add("--target-desc", tc.target_desc)
    args.add("--src", ctx.file.src)
    args.add("--out", out)

    transitive_inputs = []
    if tc.hermetic_sysroot:
        args.add("--sysroot", tc.sysroot_dir)
        transitive_inputs.append(tc.sysroot_files)
    else:
        args.add("--unpinned-host")

    ctx.actions.run(
        executable = tc.compiler,
        arguments = [args],
        inputs = depset(direct = [ctx.file.src], transitive = transitive_inputs),
        outputs = [out],
        use_default_shell_env = False,
        mnemonic = "ToyCompileCodegen",
        progress_message = "Compiling exec codegen %s with %s" % (ctx.label, tc.toolchain_name),
    )

    return [DefaultInfo(executable = out, files = depset([out]))]

toy_codegen_binary = rule(
    implementation = _toy_codegen_binary_impl,
    executable = True,
    attrs = {
        "src": attr.label(allow_single_file = True, mandatory = True),
    },
    toolchains = [TOOLCHAIN_TYPE],
)

def _compile_app_actions(ctx, out):
    tc = ctx.toolchains[TOOLCHAIN_TYPE]

    # Action 1: Run codegen on the default exec platform.
    banner = ctx.actions.declare_file(ctx.label.name + "_banner.h")
    ctx.actions.run(
        executable = ctx.executable.codegen,
        arguments = [banner.path],
        outputs = [banner],
        use_default_shell_env = False,
        mnemonic = "ToyRunCodegen",
        progress_message = "Running exec codegen for %s" % ctx.label,
    )

    # Action 2: Compile for target with explicit depset sysroot inputs.
    args = ctx.actions.args()
    args.add("--mode", "app")
    args.add("--toolchain", tc.toolchain_name)
    args.add("--exec-desc", tc.exec_desc)
    args.add("--target-desc", tc.target_desc)
    args.add("--src", ctx.file.src)
    args.add("--banner", banner)
    args.add("--define", ctx.attr.platform_define)
    args.add("--out", out)

    transitive_inputs = [dep[DefaultInfo].files for dep in ctx.attr.deps]
    if tc.hermetic_sysroot:
        args.add("--sysroot", tc.sysroot_dir)
        transitive_inputs.append(tc.sysroot_files)
    else:
        args.add("--unpinned-host")

    ctx.actions.run(
        executable = tc.compiler,
        arguments = [args],
        inputs = depset(direct = [ctx.file.src, banner], transitive = transitive_inputs),
        outputs = [out],
        use_default_shell_env = False,
        mnemonic = "ToyCompileApp",
        progress_message = "Compiling target %s with %s" % (ctx.label, tc.toolchain_name),
    )

def _toy_app_impl(ctx):
    out = ctx.actions.declare_file(ctx.label.name + ".out")
    _compile_app_actions(ctx, out)
    return [DefaultInfo(files = depset([out]))]

toy_app = rule(
    implementation = _toy_app_impl,
    attrs = {
        "src": attr.label(allow_single_file = True, mandatory = True),
        "deps": attr.label_list(),
        "platform_define": attr.string(default = "PLATFORM_GENERIC"),
        "codegen": attr.label(
            executable = True,
            cfg = "exec",
            mandatory = True,
        ),
    },
    toolchains = [TOOLCHAIN_TYPE],
)

def _toy_signed_app_impl(ctx):
    # Action 1 & 2 run in the default exec group (e.g. uniform Linux x86_64 RBE).
    unsigned = ctx.actions.declare_file(ctx.label.name + ".unsigned.out")
    _compile_app_actions(ctx, unsigned)

    # Action 3 runs in the "signer" exec_group (e.g. macOS specialty worker).
    signed = ctx.actions.declare_file(ctx.label.name + ".signed.out")
    ctx.actions.run(
        executable = ctx.executable._signer,
        arguments = [unsigned.path, signed.path],
        inputs = depset([unsigned]),
        outputs = [signed],
        exec_group = "signer",
        use_default_shell_env = False,
        mnemonic = "ToySignApp",
        progress_message = "Signing %s on macOS exec_group" % ctx.label,
    )

    return [DefaultInfo(files = depset([signed]))]

toy_signed_app = rule(
    implementation = _toy_signed_app_impl,
    attrs = {
        "src": attr.label(allow_single_file = True, mandatory = True),
        "deps": attr.label_list(),
        "platform_define": attr.string(default = "PLATFORM_GENERIC"),
        "codegen": attr.label(
            executable = True,
            cfg = "exec",
            mandatory = True,
        ),
        "_signer": attr.label(
            default = "//toolchains:signer.sh",
            executable = True,
            cfg = "exec",
            allow_single_file = True,
        ),
    },
    toolchains = [TOOLCHAIN_TYPE],
    exec_groups = {
        "signer": exec_group(
            exec_compatible_with = [
                "@platforms//os:macos",
                "@platforms//cpu:arm64",
            ],
        ),
    },
)

def _toy_test_impl(ctx):
    artifact = ctx.file.artifact
    script = ctx.actions.declare_file(ctx.label.name + ".sh")
    ctx.actions.write(
        output = script,
        is_executable = True,
        content = """#!/bin/sh
set -eu
grep -q "{expect}" "{path}"
echo "PASS: matched '{expect}' in {path}"
""".format(expect = ctx.attr.expect, path = artifact.short_path),
    )
    runfiles = ctx.runfiles(files = [artifact])
    return [DefaultInfo(executable = script, runfiles = runfiles)]

toy_test = rule(
    implementation = _toy_test_impl,
    test = True,
    attrs = {
        "artifact": attr.label(allow_single_file = True, mandatory = True),
        "expect": attr.string(mandatory = True),
    },
)

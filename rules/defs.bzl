"""Build rules using abstract toolchains, cfg = "exec", and pinned sysroots."""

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

    inputs = [ctx.file.src]
    if tc.hermetic_sysroot:
        args.add("--sysroot", tc.sysroot_dir)
        inputs.extend(tc.sysroot_files)
    else:
        args.add("--unpinned-host")

    ctx.actions.run(
        executable = tc.compiler,
        arguments = [args],
        inputs = inputs,
        outputs = [out],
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

def _toy_app_impl(ctx):
    tc = ctx.toolchains[TOOLCHAIN_TYPE]

    # Action 1: Run the codegen tool on the exec platform.
    banner = ctx.actions.declare_file(ctx.label.name + "_banner.h")
    ctx.actions.run(
        executable = ctx.executable.codegen,
        arguments = [banner.path],
        outputs = [banner],
        mnemonic = "ToyRunCodegen",
        progress_message = "Running exec codegen for %s" % ctx.label,
    )

    # Action 2: Compile for the target platform with explicit sysroot inputs.
    out = ctx.actions.declare_file(ctx.label.name + ".out")
    args = ctx.actions.args()
    args.add("--mode", "app")
    args.add("--toolchain", tc.toolchain_name)
    args.add("--exec-desc", tc.exec_desc)
    args.add("--target-desc", tc.target_desc)
    args.add("--src", ctx.file.src)
    args.add("--banner", banner)
    args.add("--define", ctx.attr.platform_define)
    args.add("--out", out)

    inputs = [ctx.file.src, banner]
    if tc.hermetic_sysroot:
        args.add("--sysroot", tc.sysroot_dir)
        inputs.extend(tc.sysroot_files)
    else:
        args.add("--unpinned-host")

    ctx.actions.run(
        executable = tc.compiler,
        arguments = [args],
        inputs = inputs,
        outputs = [out],
        mnemonic = "ToyCompileApp",
        progress_message = "Compiling target %s with %s" % (ctx.label, tc.toolchain_name),
    )

    return [DefaultInfo(files = depset([out]))]

toy_app = rule(
    implementation = _toy_app_impl,
    attrs = {
        "src": attr.label(allow_single_file = True, mandatory = True),
        "platform_define": attr.string(default = "PLATFORM_GENERIC"),
        # cfg = "exec" sets codegen's target platform to this action's exec platform.
        "codegen": attr.label(
            executable = True,
            cfg = "exec",
            mandatory = True,
        ),
    },
    toolchains = [TOOLCHAIN_TYPE],
)

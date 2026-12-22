"""Concrete toolchain implementation rule.

Remember Bazel's 3-part toolchain split:
  1. toolchain_type()        -> the abstract contract ("I need a compiler")
  2. toy_compiler_toolchain  -> THIS rule: actual binary + pinned sysroot files
  3. toolchain()             -> registration binding #2 to #1 + exec/target constraints
"""

load("//sysroots:flag.bzl", "HermeticSysrootInfo")

def _toy_compiler_toolchain_impl(ctx):
    hermetic = ctx.attr._hermetic[HermeticSysrootInfo].enabled
    return [
        platform_common.ToolchainInfo(
            toolchain_name = ctx.attr.toolchain_name,
            exec_desc = ctx.attr.exec_desc,
            target_desc = ctx.attr.target_desc,
            compiler = ctx.executable.compiler,
            sysroot_dir = ctx.attr.sysroot_dir,
            sysroot_files = ctx.files.sysroot,
            hermetic_sysroot = hermetic,
        ),
    ]

toy_compiler_toolchain = rule(
    implementation = _toy_compiler_toolchain_impl,
    attrs = {
        "toolchain_name": attr.string(mandatory = True),
        "exec_desc": attr.string(mandatory = True),
        "target_desc": attr.string(mandatory = True),
        "compiler": attr.label(
            executable = True,
            cfg = "exec",
            mandatory = True,
            allow_single_file = True,
        ),
        "sysroot_dir": attr.string(mandatory = True),
        "sysroot": attr.label(
            mandatory = True,
            allow_files = True,
        ),
        "_hermetic": attr.label(default = "//sysroots:hermetic"),
    },
)

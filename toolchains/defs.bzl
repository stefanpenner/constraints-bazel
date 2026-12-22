"""Concrete toolchain rule using bazel_skylib BuildSettingInfo, depset, and File.dirname."""

load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")

def _toy_compiler_toolchain_impl(ctx):
    hermetic = ctx.attr._hermetic[BuildSettingInfo].value
    return [
        platform_common.ToolchainInfo(
            toolchain_name = ctx.attr.toolchain_name,
            exec_desc = ctx.attr.exec_desc,
            target_desc = ctx.attr.target_desc,
            compiler = ctx.executable.compiler,
            # Derive the sysroot directory from a File object so the path works
            # identically for local packages and external Bzlmod http_archive repos.
            sysroot_dir = ctx.file.sysroot_anchor.dirname,
            # Pass sysroot files as a depset (never a flattened list) across providers.
            sysroot_files = ctx.attr.sysroot[DefaultInfo].files,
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
        "sysroot_anchor": attr.label(
            mandatory = True,
            allow_single_file = True,
        ),
        "sysroot": attr.label(
            mandatory = True,
            allow_files = True,
        ),
        "_hermetic": attr.label(default = "//sysroots:hermetic"),
    },
)

"""Starlark transitions for 1:1 platform pinning and 1:N multi-platform builds."""

def _pin_platform_impl(_settings, attr):
    return {
        "//command_line_option:platforms": [str(attr.target_platform)],
    }

_pin_platform_transition = transition(
    implementation = _pin_platform_impl,
    inputs = [],
    outputs = ["//command_line_option:platforms"],
)

def _platform_pinned_impl(ctx):
    dep = ctx.attr.dep[0]
    src_files = dep[DefaultInfo].files.to_list()
    if len(src_files) != 1:
        fail("platform_pinned expects a single output file, got %d" % len(src_files))
    src = src_files[0]

    out = ctx.actions.declare_file(ctx.label.name + ".out")
    ctx.actions.symlink(
        output = out,
        target_file = src,
        progress_message = "Linking pinned output %s -> %s" % (ctx.label, src.short_path),
    )
    return [
        DefaultInfo(
            files = depset([out]),
            runfiles = dep[DefaultInfo].default_runfiles,
        ),
    ]

platform_pinned = rule(
    implementation = _platform_pinned_impl,
    attrs = {
        "dep": attr.label(
            cfg = _pin_platform_transition,
            mandatory = True,
        ),
        "target_platform": attr.label(
            mandatory = True,
        ),
    },
)

def _split_platforms_impl(_settings, attr):
    return {
        p.name: {"//command_line_option:platforms": [str(p)]}
        for p in attr.target_platforms
    }

_split_platforms_transition = transition(
    implementation = _split_platforms_impl,
    inputs = [],
    outputs = ["//command_line_option:platforms"],
)

def _multi_platform_bundle_impl(ctx):
    lines = [
        "================================================================",
        " MULTI-PLATFORM BUNDLE: %s" % ctx.label,
        "================================================================",
        "",
    ]
    out_files = []

    for plat_name, target in sorted(ctx.split_attr.dep.items()):
        src = target[DefaultInfo].files.to_list()[0]
        linked = ctx.actions.declare_file("%s/%s.out" % (ctx.label.name, plat_name))
        ctx.actions.symlink(output = linked, target_file = src)
        out_files.append(linked)

        lines.append("  [%s]" % plat_name)
        lines.append("    bundled_path    : %s" % linked.path)
        lines.append("    platform_output : %s" % src.path)
        lines.append("")

    manifest = ctx.actions.declare_file(ctx.label.name + "_manifest.txt")
    ctx.actions.write(
        output = manifest,
        content = "\n".join(lines),
    )
    out_files.insert(0, manifest)

    return [DefaultInfo(files = depset(out_files))]

multi_platform_bundle = rule(
    implementation = _multi_platform_bundle_impl,
    attrs = {
        "dep": attr.label(
            cfg = _split_platforms_transition,
            mandatory = True,
        ),
        "target_platforms": attr.label_list(
            mandatory = True,
        ),
    },
)

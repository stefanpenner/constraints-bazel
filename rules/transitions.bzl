"""Starlark transitions for fixed-platform dependencies and multi-platform staging bundles."""

def _single_output(target, rule_name):
    files = target[DefaultInfo].files.to_list()
    if len(files) != 1:
        fail("%s expects a single output file from %s, got %d" % (rule_name, target.label, len(files)))
    return files[0]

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
    src = _single_output(dep, "platform_pinned")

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
    result = {}
    for p in attr.target_platforms:
        if p.name in result:
            fail("Duplicate platform name %r in target_platforms; platform names must be unique" % p.name)
        result[p.name] = {"//command_line_option:platforms": [str(p)]}
    return result

_split_platforms_transition = transition(
    implementation = _split_platforms_impl,
    inputs = [],
    outputs = ["//command_line_option:platforms"],
)

def _multi_platform_bundle_impl(ctx):
    lines = [
        "================================================================",
        " MULTI-PLATFORM STAGING BUNDLE: %s" % ctx.label,
        "================================================================",
        "",
    ]
    out_files = []

    for plat_name, target in sorted(ctx.split_attr.dep.items()):
        src = _single_output(target, "multi_platform_bundle")
        linked = ctx.actions.declare_file("%s/%s.out" % (ctx.label.name, plat_name))
        ctx.actions.symlink(output = linked, target_file = src)
        out_files.append(linked)

        lines.append("  [%s]" % plat_name)
        lines.append("    staged_path     : %s" % linked.path)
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
            allow_empty = False,
        ),
    },
)

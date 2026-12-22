"""Starlark transitions for pinning platforms in BUILD files (no CLI --platforms needed).

Two complementary patterns:
  1. platform_pinned (1:1 transition):
     Pins a single dependency to a specific target_platform — the exact pattern
     behind aspect_bazel_lib's `platform_transition_filegroup` and rules_oci's
     `oci_image(platform = ...)`.

  2. multi_platform_bundle (1:N split transition):
     Fans out ONE dependency across N platforms in a single `bazel build` graph,
     keeping Skyframe's analysis cache warm instead of discarding it between runs.
"""

# ---------------------------------------------------------------------------
# 1. 1:1 Platform Pinning Transition
# ---------------------------------------------------------------------------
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
    # An outgoing transition on attr.label wraps the dependency in a 1-element list.
    dep = ctx.attr.dep[0]
    src_files = dep[DefaultInfo].files.to_list()
    if len(src_files) != 1:
        fail("platform_pinned expects a single output file, got %d" % len(src_files))
    src = src_files[0]

    # Re-expose at a clean, predictable path (bazel-bin/release/<name>.out)
    # while the underlying artifact lives in its own ST-<hash> config directory.
    out = ctx.actions.declare_file(ctx.label.name + ".out")
    ctx.actions.symlink(
        output = out,
        target_file = src,
        progress_message = "Exposing pinned artifact %s -> %s" % (ctx.label, src.short_path),
    )
    return [DefaultInfo(files = depset([out]))]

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

# ---------------------------------------------------------------------------
# 2. 1:N Split Transition (Multi-Platform Bundle)
# ---------------------------------------------------------------------------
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
    # ctx.split_attr.dep maps each transition dict key (platform name) -> Target!
    lines = [
        "================================================================",
        " MULTI-PLATFORM BUNDLE: %s" % ctx.label,
        " Built in ONE `bazel build` invocation (zero --platforms flags!)",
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
        lines.append("    bundled_path     : %s" % linked.path)
        lines.append("    st_config_output : %s" % src.path)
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

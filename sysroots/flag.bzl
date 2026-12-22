"""Minimal Starlark bool flag so users can compare pinned vs unpinned sysroots."""

HermeticSysrootInfo = provider(
    doc = "Whether the toy compiler should use the toolchain's pinned sysroot.",
    fields = ["enabled"],
)

def _hermetic_flag_impl(ctx):
    return HermeticSysrootInfo(enabled = ctx.build_setting_value)

hermetic_flag = rule(
    implementation = _hermetic_flag_impl,
    build_setting = config.bool(flag = True),
)

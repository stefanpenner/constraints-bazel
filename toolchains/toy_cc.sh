#!/bin/sh
set -eu

MODE=""
TOOLCHAIN=""
EXEC_DESC=""
TARGET_DESC=""
SYSROOT=""
UNPINNED="0"
SRC=""
BANNER=""
DEFINE=""
OUT=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --mode) MODE="$2"; shift 2 ;;
    --toolchain) TOOLCHAIN="$2"; shift 2 ;;
    --exec-desc) EXEC_DESC="$2"; shift 2 ;;
    --target-desc) TARGET_DESC="$2"; shift 2 ;;
    --sysroot) SYSROOT="$2"; shift 2 ;;
    --unpinned-host) UNPINNED="1"; shift 1 ;;
    --src) SRC="$2"; shift 2 ;;
    --banner) BANNER="$2"; shift 2 ;;
    --define) DEFINE="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [ "$UNPINNED" = "1" ]; then
  HOST_UNAME="$(uname -srm)"
  SYSROOT_REPORT="UNPINNED (HOST LEAK: ${HOST_UNAME})"
  SYSROOT_ABI="LEAKED_HOST_ABI(${HOST_UNAME})"
else
  SYSROOT_ABI="$(grep '^LIBC=' "${SYSROOT}/lib/libc.manifest" | cut -d= -f2-)"
  SYSROOT_PIN="$(grep '^PIN=' "${SYSROOT}/lib/libc.manifest" | cut -d= -f2-)"
  SYSROOT_REPORT="PINNED (${SYSROOT} | ${SYSROOT_ABI} | ${SYSROOT_PIN})"
fi

if [ "$MODE" = "codegen" ]; then
  # Emit an executable build-time tool stamped with the platform it was compiled for.
  # Because rules depend on this tool with cfg="exec", its TARGET platform matches
  # the action's EXEC platform (not the app's target platform!).
  cat > "$OUT" <<EOF
#!/bin/sh
set -eu
OUT_HDR="\$1"
cat > "\$OUT_HDR" <<'HDR'
codegen_compiled_by_toolchain = ${TOOLCHAIN}
codegen_built_for_platform    = ${TARGET_DESC} (via cfg="exec" transition)
codegen_sysroot               = ${SYSROOT_REPORT}
codegen_source_template       = $(cat "$SRC")
HDR
EOF
  chmod +x "$OUT"
elif [ "$MODE" = "signer" ]; then
  # Emit an executable signing tool stamped with the platform it was compiled for.
  # Because toy_signed_app binds _signer with cfg = config.exec("signer"), Bazel
  # compiles this binary for the "signer" exec_group (macos_arm64), NOT the default
  # exec platform (linux_x86_64)!
  cat > "$OUT" <<EOF
#!/bin/sh
set -eu
IN="\$1"
OUT_SIGNED="\$2"
{
  cat "\$IN"
  echo ""
  echo "--- Specialty Exec Group: signer (cfg = config.exec(\"signer\")) ---"
  echo "  signer_compiled_by_toolchain : ${TOOLCHAIN}"
  echo "  signer_built_for_platform    : ${TARGET_DESC}"
  echo "  signature                    : codesign_sim_cksum:\$(cksum "\$IN" | awk '{print \$1}')"
} > "\$OUT_SIGNED"
EOF
  chmod +x "$OUT"
elif [ "$MODE" = "app" ]; then
  {
    echo "================================================================"
    echo " BUILT ARTIFACT: ${OUT}"
    echo "================================================================"
    echo "  toolchain_selected : ${TOOLCHAIN}"
    echo "  exec_platform      : ${EXEC_DESC}"
    echo "  target_platform    : ${TARGET_DESC}"
    echo "  sysroot            : ${SYSROOT_REPORT}"
    echo "  constraint_select  : ${DEFINE}"
    echo ""
    echo "--- Generated Header (produced by cfg=\"exec\" codegen tool) ---"
    cat "$BANNER"
    echo ""
    echo "--- Source Input (${SRC}) ---"
    cat "$SRC"
    if [ "$UNPINNED" = "0" ]; then
      echo ""
      echo "--- Pinned Sysroot Header (${SYSROOT}/include/sys_abi.h) ---"
      cat "${SYSROOT}/include/sys_abi.h"
    else
      echo ""
      echo "--- Unpinned Sysroot Warning ---"
      echo "  Compiler omitted //sysroots/* and read host OS (${SYSROOT_ABI})."
    fi
  } > "$OUT"
else
  echo "Invalid --mode: $MODE" >&2
  exit 2
fi

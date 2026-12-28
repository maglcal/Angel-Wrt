#!/bin/sh
# 探测当前 OpenWrt 设备架构，输出与胖包内目录一致的标识：
#   x86_64 | aarch64 | arm_cortex-a7_neon-vfpv4 | mipsel_24kc | mips_24kc
#   | riscv64 | loongarch64
#
# 退出码：0 成功并打印一行；1 无法识别

set -eu

normalize_arch() {
    raw=$(printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -d ' \t\r\n')
    [ -n "$raw" ] || return 1

    case "$raw" in
        x86_64|amd64|x86-64|x64)
            echo "x86_64"; return 0
            ;;
        aarch64|arm64|aarch64_*|arm64_*)
            echo "aarch64"; return 0
            ;;
        riscv64|riscv64_*|riscv)
            echo "riscv64"; return 0
            ;;
        loongarch64|loong64|loongarch64_*|loong64_*|loongarch*)
            echo "loongarch64"; return 0
            ;;
        armv7l|armv7|armhf|armv7_*|armv8l|armv8l_*|cortex-a7*|cortex-a9*|cortex-a15*)
            echo "arm_cortex-a7_neon-vfpv4"; return 0
            ;;
        armv6|armv6l|armv6_*|arm1176*)
            echo "arm_generic"; return 0
            ;;
        armv5*|arm926*|arm)
            echo "arm_generic"; return 0
            ;;
        mipsel|mipsle|mipsel_*|mipsle_*)
            echo "mipsel_24kc"; return 0
            ;;
        mips|mips_*)
            # 大端 MIPS
            echo "mips_24kc"; return 0
            ;;
    esac
    return 1
}

# 1) OpenWrt release
if [ -f /etc/openwrt_release ]; then
    # shellcheck disable=SC1091
    . /etc/openwrt_release 2>/dev/null || true
    if [ -n "${DISTRIB_ARCH:-}" ]; then
        if out=$(normalize_arch "$DISTRIB_ARCH"); then
            echo "$out"
            exit 0
        fi
    fi
fi

# 2) apk
if command -v apk >/dev/null 2>&1; then
    if apk_arch=$(apk --print-arch 2>/dev/null); then
        if out=$(normalize_arch "$apk_arch"); then
            echo "$out"
            exit 0
        fi
    fi
fi

# 3) opkg
if command -v opkg >/dev/null 2>&1; then
    # 形如: arch all 1 / arch aarch64_generic 10
    opkg_line=$(opkg print-architecture 2>/dev/null | awk '
        $1 == "arch" && $2 != "all" && $2 != "noarch" { print $2; exit }
    ' || true)
    if [ -n "${opkg_line:-}" ]; then
        if out=$(normalize_arch "$opkg_line"); then
            echo "$out"
            exit 0
        fi
    fi
fi

# 4) uname
if uname_m=$(uname -m 2>/dev/null); then
    if out=$(normalize_arch "$uname_m"); then
        echo "$out"
        exit 0
    fi
fi

echo "detect-arch: unsupported or unknown architecture" >&2
exit 1

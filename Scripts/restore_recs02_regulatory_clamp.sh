#!/bin/bash
# RE-CS-02 ath11k regulatory bandwidth clamp.
#
# The reviewed local 990 patch is only installed on the old pin 0fb9b10, which
# predates upstream's 999-ath11k-handle-country-restrictions.patch.  From
# 4b2c5b887a on, upstream carries the same clamp in that 999 patch; installing
# 990 there makes 999's ath11k_reg_update_rule hunk fail, so only verify the
# upstream clamp is present and leave the tree alone.
set -euo pipefail

if [ "${WRT_REQUIRED_DEVICE:-}" != jdcloud_re-cs-02 ]; then
    exit 0
fi

root=${GITHUB_WORKSPACE:?}/${WRT_DIR:?}
upstream="$root/package/kernel/mac80211/patches/ath11k/999-ath11k-handle-country-channel-restrictions.patch"

case "${WRT_COMMIT:-}" in
    0fb9b10cb9df51fb076470e1dd93d1c30dd89d83) ;;
    4b2c5b887a231a0ab2f3f26970343cab1b0c2c30|5670379077cfb33e56e15f68000625b8cff81773)
        if [ ! -f "$upstream" ] ||
           ! grep -Fq 'bw = min_t(u32, bw, end_freq - start_freq);' "$upstream"; then
            echo 'ERROR: RE-CS-02 expects the upstream ath11k country clamp in 999-ath11k-handle-country-restrictions.patch; review before building' >&2
            exit 1
        fi
        echo 'RE-CS-02: upstream ath11k country clamp present (999-ath11k-handle-country-restrictions.patch); local 990 clamp retired'
        exit 0
        ;;
    *) exit 0 ;;
esac

recipe="$root/package/kernel/mac80211/Makefile"
source="$(dirname "$(realpath "$0")")/patches/990-ath11k-clamp-reg-rule-bandwidth.patch"
destination="$root/package/kernel/mac80211/patches/ath11k/990-ath11k-clamp-reg-rule-bandwidth.patch"
digest=dd4ad38515ad746630d28dae3669cfef7be3ddb6dc1fd552586a0cf137d1c38a

grep -Fxq 'PKG_SOURCE_VERSION:=7.2' "$recipe" &&
grep -Fxq 'PKG_HASH:=6ec76a4cb0988b5382b2fc5053610a56ada90b8ef6a5a4f2807cd433badb9454' "$recipe" || {
    echo 'ERROR: RE-CS-02 regulatory workaround requires reviewed backports 7.2' >&2
    exit 1
}
[ "$(sha256sum "$source" | cut -d ' ' -f1)" = "$digest" ] || {
    echo 'ERROR: reviewed regulatory patch digest mismatch' >&2
    exit 1
}
if [ -e "$destination" ]; then
    [ "$(sha256sum "$destination" | cut -d ' ' -f1)" = "$digest" ] || {
        echo 'ERROR: conflicting upstream regulatory patch; review before replacement' >&2
        exit 1
    }
else
    install -m 644 "$source" "$destination"
fi
echo 'RE-CS-02: restored reviewed ath11k regulatory bandwidth clamp'

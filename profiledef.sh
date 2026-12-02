#!/usr/bin/env bash
# shellcheck disable=SC2034

iso_name="celos-server"
iso_label="CELOSSRV_$(date --date="@${SOURCE_DATE_EPOCH:-$(date +%s)}" +%Y%m)"
iso_publisher="celOS Server"
iso_application="celOS Server"
iso_version="$(date --date="@${SOURCE_DATE_EPOCH:-$(date +%s)}" +%Y.%m.%d)"
install_dir="arch"
bootmodes=('uefi.grub')
pacman_conf="pacman.conf"
airootfs_image_type="erofs"
# Keep full-file reads efficient; pack/dedupe fragments without all-fragments.
airootfs_image_tool_options=('-zzstd,level=10' -E 'fragments,dedupe,ztailpacking')
bootstrap_tarball_compression=(xz -9e)
file_permissions=(
  ["/etc/shadow"]="0:0:400"
  ["/root/.ssh"]="0:0:700"
  ["/root/.ssh/authorized_keys"]="0:0:600"
  ["/usr/bin/celos-toolkit"]="0:0:755"
  ["/usr/lib/celos-toolkit"]="0:0:755"
  ["/usr/lib/celos-toolkit/installer.sh"]="0:0:755"
  ["/usr/lib/celos-toolkit/rollback.sh"]="0:0:755"
  ["/usr/lib/celos-toolkit/snapshot-create.sh"]="0:0:755"
  ["/usr/lib/celos-toolkit/grub-snapshots.sh"]="0:0:755"
)

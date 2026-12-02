#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C
umask 0077

readonly PLAN_DIR=/run/celos-installer
readonly PLAN_FILE=${PLAN_DIR}/plan
readonly TARGET_ROOT=/mnt/celos-install
readonly MIN_DISK_BYTES=$((12 * 1024 * 1024 * 1024))
readonly LUKS_NAME=celos_cryptroot
readonly INSTALL_DIR=arch

usage() {
    cat <<'EOF'
Usage:
  celos-toolkit installer plan     Select a disk and create a read-only install plan.
  celos-toolkit installer install  Review and apply the saved plan; requires confirmation.
EOF
}

die() {
    printf 'celos-toolkit installer: %s\n' "$*" >&2
    exit 1
}

require_commands() {
    local command
    for command in \
        awk blkid blockdev btrfs chroot chmod chown cp cryptsetup find getent grep groupadd id install \
        lsblk ln mkdir mkfs.btrfs mkfs.ext4 mkfs.fat mkinitcpio mount mountpoint mktemp pacman pacman-key \
        passwd readlink rm rsync sgdisk sed sha256sum sleep ssh-keygen sshd sync systemctl \
        systemd-machine-id-setup grub-install grub-mkconfig udevadm umount useradd visudo; do
        command -v "${command}" >/dev/null 2>&1 || die "required command not found: ${command}"
    done
}

require_root_and_tty() {
    (( EUID == 0 )) || die 'run this installer as root.'
    [[ -t 0 && -t 1 ]] || die 'an interactive terminal is required.'
}

firmware_mode() {
    if [[ -d /sys/firmware/efi ]]; then
        printf 'uefi\n'
    else
        printf 'bios\n'
    fi
}

get_disk_model() {
    lsblk -dno MODEL "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

get_disk_size() {
    lsblk -dno SIZE "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

get_disk_serial() {
    lsblk -dno SERIAL "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

disk_has_mounts() {
    local mountpoint
    while IFS= read -r mountpoint; do
        [[ -z "${mountpoint//[[:space:]]/}" ]] || return 0
    done < <(lsblk -nrpo MOUNTPOINTS "$1")
    return 1
}

disk_snapshot() {
    lsblk -nrpo NAME,SIZE,TYPE,FSTYPE,LABEL,PARTUUID,MOUNTPOINTS "$1" | sha256sum | awk '{print $1}'
}

show_disk() {
    local disk=$1 model size serial
    model="$(get_disk_model "${disk}")"
    size="$(get_disk_size "${disk}")"
    serial="$(get_disk_serial "${disk}")"
    printf '\nSelected drive: %s\n' "${disk}"
    printf '  Model:  %s\n' "${model:-Unknown model}"
    printf '  Size:   %s\n' "${size:-Unknown size}"
    printf '  Serial: %s\n' "${serial:-Unavailable}"
    printf '\nExisting partitions and mountpoints:\n'
    lsblk -p -o NAME,SIZE,TYPE,FSTYPE,LABEL,PARTLABEL,MOUNTPOINTS "${disk}"
}

list_disks_and_select() {
    local -a disks=()
    local disk model size ro selected found=0 base

    while IFS= read -r disk; do
        base=${disk##*/}
        case "${base}" in
            loop*|zram*|ram*|md*|dm-*|sr*) continue ;;
        esac
        ro="$(lsblk -dnro RO "${disk}")"
        [[ "${ro}" == 0 ]] || continue
        disks+=("${disk}")
    done < <(lsblk -dnpo NAME,TYPE,RO | awk '$2 == "disk" && $3 == "0" { print $1 }')
    ((${#disks[@]} > 0)) || die 'no writable whole-disk devices were found.'

    printf 'Available writable whole disks (none is preselected):\n'
    for disk in "${disks[@]}"; do
        model="$(get_disk_model "${disk}")"
        size="$(get_disk_size "${disk}")"
        printf '  %s  |  %s  |  %s\n' "${disk}" "${model:-Unknown model}" "${size:-Unknown size}"
    done

    printf '\nEnter the exact device path to inspect (for example /dev/sda).\n'
    read -r -p 'Disk path: ' selected
    [[ -n "${selected}" ]] || die 'no disk selected.'
    for disk in "${disks[@]}"; do
        if [[ "${selected}" == "${disk}" ]]; then
            found=1
            break
        fi
    done
    (( found == 1 )) || die 'the path must exactly match one of the listed whole disks.'
    selected="$(readlink -f -- "${selected}")"
    [[ -b "${selected}" ]] || die "not a block device: ${selected}"
    [[ "$(lsblk -dnro TYPE "${selected}")" == disk ]] || die 'select a whole disk, not a partition.'
    [[ "$(lsblk -dnro RO "${selected}")" == 0 ]] || die 'the selected disk is read-only.'
    disk_has_mounts "${selected}" && die 'the selected disk has mounted or active swap partitions; refusing to use it.'
    (( $(blockdev --getsize64 "${selected}") >= MIN_DISK_BYTES )) || die 'the selected disk is smaller than the 12 GiB minimum.'
    SELECTED_DISK="${selected}"
}

locate_iso_kernel() {
    local candidate
    local arch
    arch="$(uname -m)"
    candidate="/run/archiso/bootmnt/${INSTALL_DIR}/boot/${arch}/vmlinuz-linux-lts"
    if [[ -s "${candidate}" ]]; then
        printf '%s\n' "${candidate}"
        return 0
    fi
    candidate="$(find /run/archiso/bootmnt -type f -path "*/boot/${arch}/vmlinuz-linux-lts" -print -quit 2>/dev/null || true)"
    [[ -n "${candidate}" && -s "${candidate}" ]] || return 1
    printf '%s\n' "${candidate}"
}

print_plan() {
    local disk=$1 firmware=$2 filesystem=$3 encrypted=$4
    show_disk "${disk}"
    printf '\nPlanned installation:\n'
    printf '  Firmware mode: %s\n' "${firmware^^}"
    if [[ "${firmware}" == uefi ]]; then
        printf '  GPT: 1 GiB FAT32 EFI system partition mounted at /boot; remaining space for root.\n'
    else
        printf '  GPT: 2 MiB BIOS boot partition, 1 GiB ext4 /boot, remaining space for root.\n'
    fi
    if [[ "${filesystem}" == btrfs ]]; then
        if [[ "${encrypted}" == yes ]]; then
            printf '  Root: LUKS2 encrypted Btrfs with @ and @snapshots subvolumes.\n'
        else
            printf '  Root: Btrfs with @ and @snapshots subvolumes.\n'
        fi
        printf '  Pacman upgrades create recovery snapshots with matching kernel/initramfs copies for GRUB.\n'
    elif [[ "${encrypted}" == yes ]]; then
        printf '  Root: LUKS2 encrypted ext4.\n'
    else
        printf '  Root: ext4.\n'
    fi
    if [[ "${encrypted}" == yes ]]; then
        printf '  Boot warning: you must enter the LUKS passphrase at the physical or virtual console on every boot.\n'
    fi
    printf '  All existing data and partitions on %s will be erased if this plan is applied.\n' "${disk}"
}

plan_install() {
    local disk firmware filesystem encrypted answer model size serial snapshot kernel_source temporary_plan

    list_disks_and_select
    disk="${SELECTED_DISK}"
    firmware="$(firmware_mode)"
    kernel_source="$(locate_iso_kernel)" || die 'the live ISO kernel could not be found; no disk will be changed.'

    printf '\nFirmware detected: %s\n' "${firmware^^}"
    read -r -p 'Use Btrfs root snapshots for package-update recovery? [y/N]: ' answer
    case "${answer,,}" in
        y|yes) filesystem=btrfs ;;
        ''|n|no) filesystem=ext4 ;;
        *) die 'answer yes or no.' ;;
    esac
    read -r -p 'Encrypt the root filesystem with LUKS2? [y/N]: ' answer
    case "${answer,,}" in
        y|yes) encrypted=yes ;;
        ''|n|no) encrypted=no ;;
        *) die 'answer yes or no.' ;;
    esac

    print_plan "${disk}" "${firmware}" "${filesystem}" "${encrypted}"
    model="$(get_disk_model "${disk}")"
    size="$(get_disk_size "${disk}")"
    serial="$(get_disk_serial "${disk}")"
    snapshot="$(disk_snapshot "${disk}")"

    mkdir -p -- "${PLAN_DIR}"
    chmod 0700 "${PLAN_DIR}"
    temporary_plan="$(mktemp "${PLAN_DIR}/plan.XXXXXXXX")"
    printf '%s\n' "${disk}" "${firmware}" "${filesystem}" "${encrypted}" "${model}" "${size}" "${serial}" "${snapshot}" >"${temporary_plan}"
    chmod 0600 "${temporary_plan}"
    mv -f -- "${temporary_plan}" "${PLAN_FILE}"
    printf '\nRead-only plan saved to %s. No disk contents were changed.\n' "${PLAN_FILE}"
    printf 'Review it, then run: celos-toolkit installer install\n'
    if [[ "${encrypted}" == yes ]]; then
        printf 'Remember: the encrypted system requires console passphrase entry at every boot.\n'
    fi
}

load_plan() {
    local -a fields=()
    [[ -f "${PLAN_FILE}" ]] || die 'no saved plan; run "celos-toolkit installer plan" first.'
    mapfile -t fields <"${PLAN_FILE}"
    ((${#fields[@]} == 8)) || die 'the saved plan is malformed; create a new plan.'

    PLAN_DISK=${fields[0]}
    PLAN_FIRMWARE=${fields[1]}
    PLAN_FILESYSTEM=${fields[2]}
    PLAN_ENCRYPTED=${fields[3]}
    PLAN_MODEL=${fields[4]}
    PLAN_SIZE=${fields[5]}
    PLAN_SERIAL=${fields[6]}
    PLAN_SNAPSHOT=${fields[7]}

    [[ "${PLAN_DISK}" =~ ^/dev/[A-Za-z0-9._/-]+$ ]] || die 'invalid device path in the saved plan.'
    [[ "${PLAN_FIRMWARE}" == uefi || "${PLAN_FIRMWARE}" == bios ]] || die 'invalid firmware mode in the saved plan.'
    [[ "${PLAN_FILESYSTEM}" == ext4 || "${PLAN_FILESYSTEM}" == btrfs ]] || die 'invalid root filesystem in the saved plan.'
    [[ "${PLAN_ENCRYPTED}" == yes || "${PLAN_ENCRYPTED}" == no ]] || die 'invalid encryption setting in the saved plan.'
    [[ -b "${PLAN_DISK}" ]] || die 'the planned disk is no longer present.'
    [[ "$(readlink -f -- "${PLAN_DISK}")" == "${PLAN_DISK}" ]] || die 'the planned disk path changed; create a new plan.'
    [[ "$(firmware_mode)" == "${PLAN_FIRMWARE}" ]] || die 'firmware mode changed since planning; create a new plan.'
    [[ "$(get_disk_model "${PLAN_DISK}")" == "${PLAN_MODEL}" ]] || die 'disk model changed since planning; create a new plan.'
    [[ "$(get_disk_size "${PLAN_DISK}")" == "${PLAN_SIZE}" ]] || die 'disk size changed since planning; create a new plan.'
    [[ "$(get_disk_serial "${PLAN_DISK}")" == "${PLAN_SERIAL}" ]] || die 'disk serial changed since planning; create a new plan.'
    [[ "$(disk_snapshot "${PLAN_DISK}")" == "${PLAN_SNAPSHOT}" ]] || die 'disk partitions or mountpoints changed since planning; create a new plan.'
    disk_has_mounts "${PLAN_DISK}" && die 'the planned disk has mounted or active swap partitions; refusing to use it.'
    (( $(blockdev --getsize64 "${PLAN_DISK}") >= MIN_DISK_BYTES )) || die 'the planned disk is smaller than the 12 GiB minimum.'
}

validate_hostname() {
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]
}

validate_username() {
    [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]
}

confirm_yes_no() {
    local prompt=$1 answer
    read -r -p "${prompt} [y/N]: " answer
    case "${answer,,}" in
        y|yes) return 0 ;;
        ''|n|no) return 1 ;;
        *) die 'answer yes or no.' ;;
    esac
}

partition_path() {
    local disk=$1 number=$2 base=${1##*/}
    if [[ "${base}" =~ [0-9]$ ]]; then
        printf '%sp%s\n' "${disk}" "${number}"
    else
        printf '%s%s\n' "${disk}" "${number}"
    fi
}

write_partition_table() {
    local disk=$1 firmware=$2
    if ! blockdev --rereadpt "${disk}"; then
        die "cannot safely partition ${disk}: the kernel reports that a partition or mapping is busy; no new partition table has been written. Check mounts, swap, and open LUKS/LVM/Btrfs devices, or reboot the live ISO."
    fi
    if [[ "${firmware}" == uefi ]]; then
        sgdisk --zap-all "${disk}"
        sgdisk --clear \
            --new=1:0:+1G --typecode=1:ef00 --change-name=1:CELOS-EFI \
            --new=2:0:0 --typecode=2:8300 --change-name=2:CELOS-ROOT \
            "${disk}"
    else
        sgdisk --zap-all "${disk}"
        sgdisk --clear \
            --new=1:0:+2M --typecode=1:ef02 --change-name=1:BIOS-BOOT \
            --new=2:0:+1G --typecode=2:8300 --change-name=2:CELOS-BOOT \
            --new=3:0:0 --typecode=3:8300 --change-name=3:CELOS-ROOT \
            "${disk}"
    fi
    if ! blockdev --rereadpt "${disk}"; then
        die "the new partition table was written to ${disk}, but the kernel could not reload it. Stop here; reboot the live ISO and inspect the disk before retrying."
    fi
    udevadm settle
}

wait_for_partition() {
    local partition=$1 attempt
    for ((attempt = 0; attempt < 30; attempt++)); do
        [[ -b "${partition}" ]] && return 0
        udevadm settle
        sleep 1
    done
    die "partition device did not appear: ${partition}"
}

sync_target_mounts() {
    local target=$1
    mkdir -p -- "${target}/dev" "${target}/proc" "${target}/sys" "${target}/run" "${target}/tmp" "${target}/var/tmp"
    chmod 0755 "${target}/run"
    chmod 1777 "${target}/tmp" "${target}/var/tmp"
    mount --rbind /dev "${target}/dev"
    mount --make-rslave "${target}/dev"
    mount --rbind /proc "${target}/proc"
    mount --make-rslave "${target}/proc"
    mount --rbind /sys "${target}/sys"
    mount --make-rslave "${target}/sys"
}

cleanup_mounts() {
    local mountpoint
    set +e
    for mountpoint in "${TARGET_ROOT}/sys" "${TARGET_ROOT}/proc" "${TARGET_ROOT}/dev"; do
        mountpoint -q "${mountpoint}" && umount -R "${mountpoint}"
    done
    mountpoint -q "${TARGET_ROOT}/.snapshots" && umount "${TARGET_ROOT}/.snapshots"
    mountpoint -q "${TARGET_ROOT}/boot" && umount "${TARGET_ROOT}/boot"
    mountpoint -q "${TARGET_ROOT}" && umount "${TARGET_ROOT}"
    if [[ "${LUKS_OPEN:-no}" == yes ]]; then
        cryptsetup close "${LUKS_NAME}"
        LUKS_OPEN=no
    fi
}

copy_live_root() {
    local target=$1 kernel_source=$2
    rsync --archive --acls --xattrs --hard-links --numeric-ids --one-file-system --human-readable --info=progress2 \
        --exclude='/boot/***' \
        --exclude='/dev/***' \
        --exclude='/proc/***' \
        --exclude='/sys/***' \
        --exclude='/run/***' \
        --exclude='/tmp/***' \
        --exclude='/mnt/***' \
        --exclude='/media/***' \
        --exclude='/var/log/***' \
        --exclude='/var/tmp/***' \
        --exclude='/var/cache/pacman/pkg/***' \
        --exclude='/etc/machine-id' \
        --exclude='/etc/hostname' \
        --exclude='/etc/hosts' \
        --exclude='/etc/machine-info' \
        --exclude='/etc/ssh/ssh_host_*' \
        --exclude='/root/.ssh/authorized_keys' \
        --exclude='/root/.cache/***' \
        --exclude='/var/lib/dbus/machine-id' \
        --exclude='/var/lib/systemd/random-seed' \
        --exclude='/var/lib/systemd/network/***' \
        --exclude='/var/lib/systemd/rfkill/***' \
        --exclude='/etc/mkinitcpio.conf.d/archiso.conf' \
        --exclude='/etc/systemd/resolved.conf.d/archiso.conf' \
        --exclude='/etc/systemd/system/pacman-init.service' \
        --exclude='/etc/systemd/system/multi-user.target.wants/pacman-init.service' \
        --exclude='/etc/systemd/system/etc-pacman.d-gnupg.mount' \
        --exclude='/etc/systemd/system/getty@tty1.service.d/autologin.conf' \
        --exclude='/etc/systemd/system-generators/systemd-gpt-auto-generator' \
        --exclude='/usr/local/bin/celos-install' \
        / "${target}/"
    install -D -m 0644 -- "${kernel_source}" "${target}/boot/vmlinuz-linux-lts"
}

configure_target() {
    local target=$1 disk=$2 firmware=$3 filesystem=$4 encrypted=$5 root_device=$6 root_partition=$7 boot_partition=$8
    local username=$9 hostname=${10} ssh_key=${11} root_uuid luks_uuid boot_uuid grub_cmdline
    local uid gid sudoers sshd_conf sshd_effective setting theme_source issue_banner

    root_uuid="$(blkid -s UUID -o value "${root_device}")"
    boot_uuid="$(blkid -s UUID -o value "${boot_partition}")"
    [[ -n "${root_uuid}" && -n "${boot_uuid}" ]] || die 'could not read filesystem UUIDs.'

    {
        if [[ "${filesystem}" == btrfs ]]; then
            printf 'UUID=%s / btrfs defaults,noatime 0 0\n' "${root_uuid}"
            printf 'UUID=%s /.snapshots btrfs defaults,noatime,subvol=@snapshots 0 0\n' "${root_uuid}"
        else
            printf 'UUID=%s / ext4 defaults,noatime 0 1\n' "${root_uuid}"
        fi
        if [[ "${firmware}" == uefi ]]; then
            printf 'UUID=%s /boot vfat umask=0077 0 2\n' "${boot_uuid}"
        else
            printf 'UUID=%s /boot ext4 defaults,noatime 0 2\n' "${boot_uuid}"
        fi
    } >"${target}/etc/fstab"

    theme_source=/run/archiso/bootmnt/boot/grub/themes/celos
    [[ -f "${theme_source}/theme.txt" ]] || die 'the celOS GRUB theme is missing from the live ISO.'
    (
        umask 0022
        mkdir -p -- "${target}/boot/grub/themes/celos"
        cp -R -- "${theme_source}/." "${target}/boot/grub/themes/celos/"
    )

    rm -f -- \
        "${target}/etc/mkinitcpio.conf.d/archiso.conf" \
        "${target}/etc/systemd/resolved.conf.d/archiso.conf" \
        "${target}/etc/systemd/system/pacman-init.service" \
        "${target}/etc/systemd/system/multi-user.target.wants/pacman-init.service" \
        "${target}/etc/systemd/system/etc-pacman.d-gnupg.mount" \
        "${target}/etc/systemd/system/getty@tty1.service.d/autologin.conf" \
        "${target}/etc/systemd/system-generators/systemd-gpt-auto-generator" \
        "${target}/etc/systemd/system/multi-user.target.wants/sshd.service" \
        "${target}/etc/systemd/system/multi-user.target.wants/systemd-networkd.service" \
        "${target}/etc/systemd/system/sockets.target.wants/systemd-networkd.socket" \
        "${target}/etc/systemd/system/network-online.target.wants/systemd-networkd-wait-online.service" \
        "${target}/etc/systemd/system/dbus-org.freedesktop.network1.service" \
        "${target}/etc/systemd/network/20-ethernet.network" \
        "${target}/etc/systemd/networkd.conf.d/ipv6-privacy-extensions.conf" \
        "${target}/etc/systemd/system/systemd-networkd-wait-online.service.d/wait-for-only-one-interface.conf" \
        "${target}/root/.ssh/authorized_keys" \
        "${target}/usr/local/bin/celos-install" \
        "${target}/usr/lib/celos-toolkit/installer.sh" \
        "${target}/var/lib/systemd/random-seed"
    rmdir --ignore-fail-on-non-empty \
        "${target}/etc/systemd/system/getty@tty1.service.d" \
        "${target}/etc/systemd/system-generators" \
        "${target}/etc/systemd/system/network-online.target.wants" \
        "${target}/etc/systemd/system/sockets.target.wants" \
        "${target}/etc/systemd/system/systemd-networkd-wait-online.service.d" \
        "${target}/etc/systemd/network" \
        "${target}/etc/systemd/networkd.conf.d" 2>/dev/null || true
    find "${target}/var/log" -mindepth 1 -delete 2>/dev/null || true
    find "${target}/var/tmp" -mindepth 1 -delete 2>/dev/null || true
    find "${target}/var/lib/systemd/network" -mindepth 1 -delete 2>/dev/null || true
    find "${target}/var/lib/systemd/rfkill" -mindepth 1 -delete 2>/dev/null || true

    printf '%s\n' "${hostname}" >"${target}/etc/hostname"
    IFS= read -r issue_banner </etc/issue || die 'the live build ID is missing from /etc/issue.'
    [[ "${issue_banner}" =~ ^celOS[[:space:]]Server[[:space:]][0-9]{4}d?$ ]] \
        || die 'the live /etc/issue does not contain a valid celOS build ID.'
    printf '%s\n' "${issue_banner}" >"${target}/etc/issue"
    cat >"${target}/etc/hosts" <<EOF
127.0.0.1 localhost
127.0.1.1 ${hostname}
::1 localhost ip6-localhost ip6-loopback
EOF
    cat >"${target}/etc/machine-info" <<EOF
PRETTY_HOSTNAME="${hostname}"
ICON_NAME=computer-server
CHASSIS=server
EOF

    rm -f -- "${target}/etc/machine-id" "${target}/var/lib/dbus/machine-id"
    mkdir -p -- "${target}/var/lib/dbus" "${target}/etc/pacman.d/gnupg"
    systemd-machine-id-setup --root="${target}"
    ln -s /etc/machine-id "${target}/var/lib/dbus/machine-id"
    chmod 0755 "${target}/etc/pacman.d/gnupg"

    rm -f -- "${target}"/etc/ssh/ssh_host_*
    sshd_conf="${target}/etc/ssh/sshd_config.d/00-celos-server.conf"
    cat >"${sshd_conf}" <<'EOF'
PubkeyAuthentication yes
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
PermitEmptyPasswords no
Banner /etc/issue.net
EOF

    sudoers="${target}/etc/sudoers.d/10-celos-wheel"
    mkdir -p -- "${target}/etc/sudoers.d"
    printf '%%wheel ALL=(ALL:ALL) ALL\n' >"${sudoers}"
    chmod 0440 "${sudoers}"

    luks_uuid=''
    if [[ "${encrypted}" == yes ]]; then
        luks_uuid="$(blkid -s UUID -o value "${root_partition}")"
        [[ -n "${luks_uuid}" ]] || die 'could not read the LUKS UUID.'
        mkdir -p -- "${target}/etc/mkinitcpio.conf.d"
        cat >"${target}/etc/mkinitcpio.conf.d/celos-encryption.conf" <<'EOF'
HOOKS=(base systemd autodetect microcode modconf kms keyboard sd-vconsole block sd-encrypt filesystems fsck)
EOF
        grub_cmdline="rd.luks.name=${luks_uuid}=${LUKS_NAME} root=/dev/mapper/${LUKS_NAME}"
    else
        rm -f -- "${target}/etc/mkinitcpio.conf.d/celos-encryption.conf"
        grub_cmdline=''
    fi

    if [[ "${filesystem}" == btrfs ]]; then
        mkdir -p -- "${target}/etc/mkinitcpio.conf.d" "${target}/etc/celos"
        printf 'MODULES=(btrfs)\n' >"${target}/etc/mkinitcpio.conf.d/celos-btrfs.conf"
        cat >"${target}/etc/celos/btrfs-snapshots.conf" <<EOF
CELOS_BTRFS_UUID=${root_uuid}
CELOS_BOOT_UUID=${boot_uuid}
CELOS_LUKS_UUID=${luks_uuid}
CELOS_LUKS_NAME=${LUKS_NAME}
EOF
        chmod 0644 "${target}/etc/celos/btrfs-snapshots.conf"
    else
        rm -f -- \
            "${target}/etc/mkinitcpio.conf.d/celos-btrfs.conf" \
            "${target}/etc/celos/btrfs-snapshots.conf" \
            "${target}/etc/pacman.d/hooks/70-celos-btrfs-snapshot.hook" \
            "${target}/etc/grub.d/41_celos-btrfs-snapshots" \
            "${target}/usr/local/bin/celos-snapshot-create" \
            "${target}/usr/local/bin/celos-rollback"
        rm -f -- "${target}/usr/bin/celos-toolkit"
        rm -rf -- "${target}/usr/lib/celos-toolkit"
        rmdir --ignore-fail-on-non-empty "${target}/etc/celos" 2>/dev/null || true
        rmdir --ignore-fail-on-non-empty "${target}/etc/pacman.d/hooks" 2>/dev/null || true
    fi
    [[ -f "${target}/etc/default/grub" ]] || die 'the installed GRUB defaults file is missing.'
    if grep -q '^GRUB_DISTRIBUTOR=' "${target}/etc/default/grub"; then
        sed -i 's|^GRUB_DISTRIBUTOR=.*$|GRUB_DISTRIBUTOR="celOS Server"|' "${target}/etc/default/grub"
    else
        printf 'GRUB_DISTRIBUTOR="celOS Server"\n' >>"${target}/etc/default/grub"
    fi
    if grep -q '^GRUB_CMDLINE_LINUX=' "${target}/etc/default/grub"; then
        sed -i "s|^GRUB_CMDLINE_LINUX=.*$|GRUB_CMDLINE_LINUX=\"${grub_cmdline}\"|" "${target}/etc/default/grub"
    else
        printf 'GRUB_CMDLINE_LINUX="%s"\n' "${grub_cmdline}" >>"${target}/etc/default/grub"
    fi
    if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "${target}/etc/default/grub"; then
        sed -i 's|^GRUB_CMDLINE_LINUX_DEFAULT=.*$|GRUB_CMDLINE_LINUX_DEFAULT="console=tty0 console=ttyS0,115200"|' "${target}/etc/default/grub"
    else
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="console=tty0 console=ttyS0,115200"\n' >>"${target}/etc/default/grub"
    fi
    if grep -q '^GRUB_THEME=' "${target}/etc/default/grub"; then
        sed -i 's|^GRUB_THEME=.*$|GRUB_THEME="/boot/grub/themes/celos/theme.txt"|' "${target}/etc/default/grub"
    else
        printf 'GRUB_THEME="/boot/grub/themes/celos/theme.txt"\n' >>"${target}/etc/default/grub"
    fi
    if grep -q '^GRUB_GFXMODE=' "${target}/etc/default/grub"; then
        sed -i 's|^GRUB_GFXMODE=.*$|GRUB_GFXMODE="640x480,auto"|' "${target}/etc/default/grub"
    else
        printf 'GRUB_GFXMODE="640x480,auto"\n' >>"${target}/etc/default/grub"
    fi
    if grep -q '^GRUB_TERMINAL_OUTPUT=' "${target}/etc/default/grub"; then
        sed -i 's|^GRUB_TERMINAL_OUTPUT=.*$|GRUB_TERMINAL_OUTPUT=gfxterm|' "${target}/etc/default/grub"
    else
        printf 'GRUB_TERMINAL_OUTPUT=gfxterm\n' >>"${target}/etc/default/grub"
    fi

    if ! chroot "${target}" getent group wheel >/dev/null; then
        chroot "${target}" groupadd wheel
    fi
    chroot "${target}" useradd --create-home --groups wheel --shell /usr/bin/zsh "${username}"
    chroot "${target}" passwd -l root
    chroot "${target}" passwd "${username}"

    uid="$(chroot "${target}" id -u "${username}")"
    gid="$(chroot "${target}" id -g "${username}")"
    if [[ -n "${ssh_key}" ]]; then
        install -d -m 0700 -- "${target}/home/${username}/.ssh"
        printf '%s\n' "${ssh_key}" >"${target}/home/${username}/.ssh/authorized_keys"
        chmod 0600 "${target}/home/${username}/.ssh/authorized_keys"
        chown "${uid}:${gid}" "${target}/home/${username}/.ssh" "${target}/home/${username}/.ssh/authorized_keys"
        systemctl --root="${target}" enable sshd.service
    else
        rm -f -- "${target}/etc/systemd/system/multi-user.target.wants/sshd.service"
    fi

    chroot "${target}" ssh-keygen -A
    chroot "${target}" sshd -t
    sshd_effective="$(chroot "${target}" sshd -T)"
    for setting in 'permitrootlogin no' 'pubkeyauthentication yes' 'authenticationmethods publickey' 'passwordauthentication no' 'kbdinteractiveauthentication no'; do
        grep -Fxiq "${setting}" <<<"${sshd_effective}" || die "installed SSH policy is not secure: ${setting}"
    done
    chroot "${target}" visudo -c

    # Keep cryptsetup installed because systemd depends on it even without LUKS.
    local -a remove_packages=(mkinitcpio-archiso rsync gptfdisk dosfstools)
    local -a installed_remove_packages=()
    local package
    if [[ "${filesystem}" == ext4 ]]; then
        remove_packages+=(btrfs-progs)
    fi
    for package in "${remove_packages[@]}"; do
        if chroot "${target}" pacman -Qq "${package}" >/dev/null 2>&1; then
            installed_remove_packages+=("${package}")
        fi
    done
    if ((${#installed_remove_packages[@]} > 0)); then
        chroot "${target}" pacman -R --noconfirm "${installed_remove_packages[@]}"
    fi

    chroot "${target}" pacman-key --init
    chroot "${target}" pacman-key --populate archlinux
    systemctl --root="${target}" enable NetworkManager.service systemd-resolved.service

    chroot "${target}" mkinitcpio -P
    if [[ "${firmware}" == uefi ]]; then
        chroot "${target}" grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=celos --removable --recheck
    else
        chroot "${target}" grub-install --target=i386-pc --recheck "${disk}"
    fi
    chroot "${target}" grub-mkconfig -o /boot/grub/grub.cfg
    sync
}

apply_plan() {
    local current_snapshot hostname username ssh_key='' answer confirmation kernel_source
    local firmware filesystem encrypted disk model size serial
    local root_partition boot_partition bios_partition root_device root_subvolume_id
    local target=${TARGET_ROOT}

    load_plan
    disk=${PLAN_DISK}
    firmware=${PLAN_FIRMWARE}
    filesystem=${PLAN_FILESYSTEM}
    encrypted=${PLAN_ENCRYPTED}
    model=${PLAN_MODEL}
    size=${PLAN_SIZE}
    serial=${PLAN_SERIAL}
    current_snapshot=${PLAN_SNAPSHOT}
    kernel_source="$(locate_iso_kernel)" || die 'the live ISO kernel could not be found; no disk will be changed.'
    [[ -f /usr/lib/grub/i386-pc/modinfo.sh && -f /usr/lib/grub/x86_64-efi/modinfo.sh ]] || die 'GRUB BIOS and UEFI modules are required.'
    [[ -x /usr/bin/grub-install && -x /usr/bin/grub-mkconfig ]] || die 'GRUB installation tools are missing.'

    show_disk "${disk}"
    printf '\nSaved plan: %s, %s, root filesystem: %s, LUKS2: %s\n' "${firmware^^}" "${size}" "${filesystem}" "${encrypted}"
    if [[ "${encrypted}" == yes ]]; then
        printf 'The root filesystem will be encrypted. A console passphrase is required at every boot.\n'
    fi
    read -r -p 'Installed hostname: ' hostname
    validate_hostname "${hostname}" || die 'hostname must be a simple DNS name (letters, digits, and hyphens).'
    read -r -p 'Admin username: ' username
    validate_username "${username}" || die 'username must start with a lowercase letter or underscore and contain only lowercase letters, digits, _ or -.'
    getent passwd "${username}" >/dev/null && die 'that username conflicts with a live-system account; choose another.'
    if confirm_yes_no 'Install an SSH public key for this admin user?'; then
        read -r -p 'Paste one OpenSSH public-key line: ' ssh_key
        [[ -n "${ssh_key}" ]] || die 'the public key cannot be empty.'
        printf '%s\n' "${ssh_key}" | ssh-keygen -lf /dev/stdin >/dev/null 2>&1 || die 'the supplied SSH public key is invalid.'
    fi

    print_plan "${disk}" "${firmware}" "${filesystem}" "${encrypted}"
    printf '\nAdmin user: %s\nHostname: %s\nSSH public key: %s\n' \
        "${username}" "${hostname}" "$([[ -n "${ssh_key}" ]] && printf supplied || printf none)"
    printf '\nThe disk will be erased only after you type the exact confirmation below.\n'
    read -r -p "Type exactly ERASE ${disk} to continue: " confirmation
    [[ "${confirmation}" == "ERASE ${disk}" ]] || die 'confirmation did not match; the disk was not changed.'

    current_snapshot="$(disk_snapshot "${disk}")"
    [[ "${current_snapshot}" == "${PLAN_SNAPSHOT}" ]] || die 'disk state changed after confirmation; stop and create a new plan.'
    disk_has_mounts "${disk}" && die 'the selected disk became mounted; refusing to use it.'
    [[ "$(get_disk_model "${disk}")" == "${model}" && "$(get_disk_size "${disk}")" == "${size}" && "$(get_disk_serial "${disk}")" == "${serial}" ]] || die 'disk identity changed; refusing to use it.'
    [[ ! -e "${target}" ]] || [[ -d "${target}" ]] || die "install mount path is not a directory: ${target}"
    mkdir -p -- "${target}"
    mountpoint -q "${target}" && die "install mount path is already mounted: ${target}"

    trap cleanup_mounts EXIT
    trap 'exit 130' INT TERM
    write_partition_table "${disk}" "${firmware}"

    if [[ "${firmware}" == uefi ]]; then
        boot_partition="$(partition_path "${disk}" 1)"
        root_partition="$(partition_path "${disk}" 2)"
        wait_for_partition "${boot_partition}"
        wait_for_partition "${root_partition}"
        mkfs.fat -F 32 -n CELOS_EFI "${boot_partition}"
    else
        bios_partition="$(partition_path "${disk}" 1)"
        boot_partition="$(partition_path "${disk}" 2)"
        root_partition="$(partition_path "${disk}" 3)"
        wait_for_partition "${bios_partition}"
        wait_for_partition "${boot_partition}"
        wait_for_partition "${root_partition}"
        mkfs.ext4 -F -m 1 -L CELOS_BOOT "${boot_partition}"
    fi

    root_device=${root_partition}
    if [[ "${encrypted}" == yes ]]; then
        printf '\nLUKS2 will now ask you to type and verify the boot passphrase.\n'
        cryptsetup luksFormat --type luks2 "${root_partition}"
        cryptsetup open "${root_partition}" "${LUKS_NAME}"
        LUKS_OPEN=yes
        root_device="/dev/mapper/${LUKS_NAME}"
    fi
    if [[ "${filesystem}" == btrfs ]]; then
        mkfs.btrfs -f -L CELOS_ROOT "${root_device}"
        mount -o subvolid=5 "${root_device}" "${target}"
        btrfs subvolume create "${target}/@"
        btrfs subvolume create "${target}/@snapshots"
        root_subvolume_id="$(btrfs subvolume show "${target}/@" | awk '/^[[:space:]]*Subvolume ID:/ { print $3; exit }')"
        [[ "${root_subvolume_id}" =~ ^[0-9]+$ ]] || die 'could not identify the Btrfs root subvolume.'
        btrfs subvolume set-default "${root_subvolume_id}" "${target}"
        umount "${target}"
        mount -o subvol=@ "${root_device}" "${target}"
        mkdir -p -- "${target}/.snapshots"
        mount -o subvol=@snapshots "${root_device}" "${target}/.snapshots"
    else
        mkfs.ext4 -F -m 1 -L CELOS_ROOT "${root_device}"
        mount "${root_device}" "${target}"
    fi
    mkdir -p -- "${target}/boot"
    mount "${boot_partition}" "${target}/boot"
    printf '\nCopying the live root filesystem to the selected disk...\n'
    copy_live_root "${target}" "${kernel_source}"
    sync_target_mounts "${target}"
    configure_target "${target}" "${disk}" "${firmware}" "${filesystem}" "${encrypted}" \
        "${root_device}" "${root_partition}" "${boot_partition}" "${username}" "${hostname}" "${ssh_key}"

    cleanup_mounts
    trap - EXIT INT TERM
    rm -f -- "${PLAN_FILE}"
    printf '\nInstallation completed. Remove the ISO and reboot into celOS Server.\n'
    if [[ "${encrypted}" == yes ]]; then
        printf 'At every boot, enter the LUKS2 passphrase at the console to unlock the root filesystem.\n'
    fi
}

main() {
    case "${1:-}" in
        -h|--help|help)
            usage
            return
            ;;
    esac
    require_root_and_tty
    require_commands
    case "${1:-}" in
        plan)
            (($# == 1)) || die 'plan takes no additional arguments.'
            plan_install
            ;;
        install)
            (($# == 1)) || die 'install takes no additional arguments.'
            apply_plan
            ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
}

main "$@"

#!/usr/bin/env bash
set -euo pipefail
umask 0022

usage() {
    printf 'Usage: %s [--development (default)|--dev|--release]\n' "${0##*/}"
}

if (( $# > 1 )); then
    usage >&2
    exit 2
fi
build_mode=development
case "${1:-}" in
    ''|--development|--dev) ;;
    --release) build_mode=release ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac

profile_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
output_dir="${OUT_DIR:-${profile_dir}/out}"

if (( EUID != 0 )); then
    printf 'Run this script as root (mkarchiso requires root privileges).\n' >&2
    exit 1
fi

for command in mkarchiso grub-mkrescue xorriso flock; do
    if ! command -v "${command}" >/dev/null 2>&1; then
        printf 'Required build tool not found: %s\n' "${command}" >&2
        exit 1
    fi
done

grub_bios_metadata=/usr/lib/grub/i386-pc/modinfo.sh
grub_uefi_metadata=/usr/lib/grub/x86_64-efi/modinfo.sh
for metadata_file in "${grub_bios_metadata}" "${grub_uefi_metadata}"; do
    if [[ ! -r "${metadata_file}" ]]; then
        printf 'GRUB module metadata not found: %s\n' "${metadata_file}" >&2
        exit 1
    fi
done
grub_bios_version="$(sed -n 's/^grub_version="\([^"]*\)"$/\1/p' "${grub_bios_metadata}")"
grub_uefi_version="$(sed -n 's/^grub_version="\([^"]*\)"$/\1/p' "${grub_uefi_metadata}")"
if [[ -z "${grub_bios_version}" || "${grub_bios_version}" != "${grub_uefi_version}" ]]; then
    printf 'Could not determine one matching GRUB version for BIOS and UEFI.\n' >&2
    exit 1
fi
grub_version="${grub_bios_version}"
if [[ ! "${grub_version}" =~ ^[0-9][A-Za-z0-9.+~_-]*$ ]]; then
    printf 'Unexpected GRUB version string: %s\n' "${grub_version}" >&2
    exit 1
fi

# Keep the kernel command line UUID and the final ISO timestamp in sync.
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(date +%s)}"
declare -A file_permissions=()
# shellcheck source=profiledef.sh
. "${profile_dir}/profiledef.sh"
arch="${arch:-$(uname -m)}"
iso_uuid="$(date --utc --date="@${SOURCE_DATE_EPOCH}" +%Y-%m-%d-%H-%M-%S-00)"
iso_modification_date="$(date --utc --date="@${SOURCE_DATE_EPOCH}" +%Y%m%d%H%M%S00)"
build_month="$(date --date="@${SOURCE_DATE_EPOCH}" +%y%m)"
if [[ "${build_mode}" == release ]]; then
    issue_build_id="${build_month}"
else
    issue_build_id="${build_month}d"
fi
archiso_image_name="${iso_name}-${iso_version}-${arch}.iso"
counter_file="${profile_dir}/build-number"

mkdir -p -- "${output_dir}"
output_dir="$(cd -- "${output_dir}" && pwd)"
exec 9>"${profile_dir}/.build-iso.lock"
flock -x 9

build_number=''
if [[ "${build_mode}" == release ]]; then
    image_name="${iso_name}-${build_month}.iso"
else
    if [[ ! -f "${counter_file}" ]]; then
        printf 'Development build counter is missing: %s\n' "${counter_file}" >&2
        exit 1
    fi
    read -r counter_month last_build_number < "${counter_file}" || {
        printf 'Development build counter is unreadable: %s\n' "${counter_file}" >&2
        exit 1
    }
    if [[ ! "${counter_month}" =~ ^[0-9]{4}$ || ! "${last_build_number}" =~ ^[0-9]{1,3}$ ]]; then
        printf 'Invalid development build counter in %s. Expected YYMM NNN.\n' "${counter_file}" >&2
        exit 1
    fi
    if [[ "${counter_month}" != "${build_month}" ]]; then
        last_build_number=0
    fi
    last_build_number=$((10#${last_build_number}))

    shopt -s nullglob
    for existing_path in "${output_dir}/${iso_name}-${build_month}d-"*.iso; do
        existing_name="${existing_path##*/}"
        existing_number="${existing_name#"${iso_name}-${build_month}d-"}"
        existing_number="${existing_number%.iso}"
        if [[ "${existing_number}" =~ ^[0-9]{3}$ ]]; then
            existing_number=$((10#${existing_number}))
            if (( existing_number > last_build_number )); then
                last_build_number="${existing_number}"
            fi
        fi
    done
    shopt -u nullglob

    build_number=$((last_build_number + 1))
    if (( build_number > 999 )); then
        printf 'Development build number exhausted for %s.\n' "${build_month}" >&2
        exit 1
    fi
    image_name="${iso_name}-${build_month}d-$(printf '%03d' "${build_number}").iso"
fi
image_path="${output_dir}/${image_name}"
if [[ -e "${image_path}" ]]; then
    printf 'Refusing to overwrite existing ISO: %s\n' "${image_path}" >&2
    exit 1
fi

archiso_output_dir="$(mktemp -d "${output_dir}/.archiso-output.XXXXXXXX")"
work_dir="$(mktemp -d "${TMPDIR:-${profile_dir}}/.archiso-grub.XXXXXXXX")"
profile_stage_dir="$(mktemp -d "${TMPDIR:-${profile_dir}}/.archiso-profile.XXXXXXXX")"
temporary_iso="${output_dir}/.${image_name%.iso}.grub.$$.iso"
counter_tmp=''
cleanup() {
    rm -f -- "${temporary_iso}"
    if [[ -n "${counter_tmp}" ]]; then
        rm -f -- "${counter_tmp}"
    fi
    rm -rf -- "${work_dir}" "${archiso_output_dir}" "${profile_stage_dir}"
}
trap cleanup EXIT

# Stage a profile copy so the build label can be injected without modifying
# the user's source tree or any generated output directories.
for profile_entry in "${profile_dir}"/* "${profile_dir}"/.[!.]* "${profile_dir}"/..?*; do
    [[ -e "${profile_entry}" || -L "${profile_entry}" ]] || continue
    entry_name=${profile_entry##*/}
    case "${entry_name}" in
        .git|.build-iso.lock|.archiso-*|out|out-*) continue ;;
    esac
    cp -a -- "${profile_entry}" "${profile_stage_dir}/"
done

issue_file="${profile_stage_dir}/airootfs/etc/issue"
if [[ ! -f "${issue_file}" ]] || ! grep -qF '@CELOS_BUILD_ID@' "${issue_file}"; then
    printf 'The /etc/issue build ID placeholder is missing from the profile.\n' >&2
    exit 1
fi
sed -i "s|@CELOS_BUILD_ID@|${issue_build_id}|g" "${issue_file}"
if grep -qF '@CELOS_BUILD_ID@' "${issue_file}"; then
    printf 'Could not set the /etc/issue build ID to %s.\n' "${issue_build_id}" >&2
    exit 1
fi
printf 'Using celOS build ID %s in /etc/issue.\n' "${issue_build_id}"

# This archiso release provides UEFI GRUB but no BIOS GRUB bootmode. Build
# archiso's GRUB-enabled tree first, then let grub-mkrescue add BIOS GRUB and
# regenerate the UEFI boot image without introducing Syslinux.
mkarchiso -v -w "${work_dir}" -o "${archiso_output_dir}" "${profile_stage_dir}"
archiso_image_path="${archiso_output_dir}/${archiso_image_name}"
[[ -f "${archiso_image_path}" ]] || {
    printf 'mkarchiso did not produce the expected image: %s\n' "${archiso_image_path}" >&2
    exit 1
}
[[ -f "${work_dir}/iso/boot/${iso_uuid}.uuid" ]] || {
    printf 'The archiso search marker is missing for UUID %s.\n' "${iso_uuid}" >&2
    exit 1
}
if find "${work_dir}/iso" -iname '*syslinux*' -print -quit | grep -q .; then
    printf 'Unexpected Syslinux files found in the staged ISO tree.\n' >&2
    exit 1
fi

grub_theme_path="${work_dir}/iso/boot/grub/themes/celos/theme.txt"
if [[ ! -f "${grub_theme_path}" ]] || ! grep -qF '@GRUB_VERSION@' "${grub_theme_path}"; then
    printf 'GRUB theme version placeholder is missing from the staged theme.\n' >&2
    exit 1
fi
sed -i "s|@GRUB_VERSION@|${grub_version}|g" "${grub_theme_path}"
if grep -qF '@GRUB_VERSION@' "${grub_theme_path}"; then
    printf 'GRUB theme version substitution did not complete.\n' >&2
    exit 1
fi
printf 'Using GRUB version %s in the menu theme.\n' "${grub_version}"

grub-mkrescue \
    -o "${temporary_iso}" \
    -volid "${iso_label}" \
    --product-name "${iso_application}" \
    --product-version "${iso_version}" \
    --modification-date="${iso_modification_date}" \
    --disable-shim-lock \
    "${work_dir}/iso"

boot_report="$(xorriso -indev "${temporary_iso}" -report_el_torito as_mkisofs 2>&1)"
grep -q '/boot/grub/i386-pc/eltorito.img' <<<"${boot_report}" || {
    printf 'The final ISO has no BIOS GRUB El Torito boot image.\n' >&2
    exit 1
}
grep -q '/efi.img' <<<"${boot_report}" || {
    printf 'The final ISO has no UEFI GRUB boot image.\n' >&2
    exit 1
}

mv -- "${temporary_iso}" "${image_path}"
if [[ "${build_mode}" == development ]]; then
    counter_tmp="$(mktemp "${counter_file}.XXXXXXXX")"
    printf '%s %03d\n' "${build_month}" "${build_number}" >"${counter_tmp}"
    mv -f -- "${counter_tmp}" "${counter_file}"
    counter_tmp=''
fi
printf 'Created BIOS/UEFI GRUB %s ISO: %s\n' "${build_mode}" "${image_path}"

# ISO build numbering

`build-number` stores the last completed development build as `YYMM NNN`. The build script defaults to development mode and advances this counter only after the final ISO is created. `--release` creates `celos-server-YYMM.iso` without a development suffix.

The November 2026 counter was seeded at `2611 044` after auditing the workspace and session history on 2026-11-29: 39 successful full-system `build-iso.sh` outputs (34 named `celos-server`, five earlier `archlinux-baseline`), one completed standalone ArchISO image, and four completed full-system GRUB remasters. Failed or incomplete attempts and GRUB-only diagnostic fixture ISOs are excluded. `celos-server-2611d-045.iso` was the 45th completed full-system ISO artifact; the current `celos-server-2611d-046.iso` is the 46th.

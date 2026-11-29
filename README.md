# celOS Server

Archiso profile and supporting assets for building the celOS Server live ISO.

## Build

On Arch Linux, run the build as root:

```sh
./build-iso.sh
```

Development builds are written to `out/` and use the `celos-server-YYMMd-NNN.iso` naming scheme. For a monthly release build, run `./build-iso.sh --release`. See [BUILD-NUMBERING.md](BUILD-NUMBERING.md) for details. Generated ISO images and build staging are intentionally excluded from version control.

## Installer status

The clone-style installer at `airootfs/usr/local/bin/celos-install` is experimental and has not completed end-to-end VM installation and first-boot validation. It erases the explicitly selected disk only after a separate plan and exact confirmation. Test only with disposable storage until installation testing is complete.

# Outfit font source

The variable TrueType font and OFL license were obtained from Google's official Fonts repository:

- https://github.com/google/fonts/tree/main/ofl/outfit
- `Outfit[wght].ttf` SHA-256: `fc7287273e66929776e2ba54f144fe699080bec29f61bf649d70d871468aeade`

The graphical GRUB theme uses a static regular (weight 400) instance converted to PF2 at 12px and 16px. The source TTF remains here for reproducibility; the corresponding OFL license is also bundled beside the PF2 files at `grub/themes/celos/LICENSE-Outfit-OFL.txt`.

Recreate the static instance and PF2 files with FontTools and GRUB:

```sh
fonttools varLib.instancer 'Outfit[wght].ttf' wght=400 --static --update-name-table --no-recalc-timestamp -o /tmp/Outfit-Regular.ttf
grub-mkfont --size=16 --name=Outfit --output=grub/themes/celos/outfit-regular-16.pf2 /tmp/Outfit-Regular.ttf
grub-mkfont --size=12 --name=Outfit --output=grub/themes/celos/outfit-regular-12.pf2 /tmp/Outfit-Regular.ttf
```

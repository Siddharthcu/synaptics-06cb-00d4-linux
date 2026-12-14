# synaptics-06cb-00d4-linux
Toshiba Dynabook X40J-la test panna Linux-kaana Synaptics 06cb:00d4 fingerprint reader.

# இந்த ஸ்கிரிப்ட் என்ன செய்கிறது?
Idhu sensor, build tools matrum dependencies-ah check pannum. Apparam libfprint fork-ah clone panni, synatlsmoc driver-la `00d4` ID-ah add pannum. Adhukapparam [vojtapl/libfprint](https://github.com/vojtapl/libfprint/blob/2f8b3e781b53793d11ed53d3054977271ed6689e/libfprint/drivers/synatlsmoc/synatlsmoc.c) use panni libfprint (`synatlsmoc` driver)-ah compile pannum.

Indha script neraiya distros-la run aagum, aana idhuvaraikkum naan openSUSE Tumbleweed, Debian 13 (Stable) matrum Arch Linux-la dhaan try panni paathen. Idhu ellame GDM-la dhaan run aagudhu, naan SDDM illa LightDM-la innum test pannala—adhai neenga check pannikonga.

# இந்த ஸ்கிரிப்டை எவ்வாறு பயன்படுத்துவது?
```bash
# Checks distro and sensors and stuffs
./install.sh --check
# print needed dependencies
./install.sh --print-deps
# installs dependencies
./install.sh --install-deps
# Uninstall
./install.sh --uninstall
```

# நன்றிகள்
[vojtapl](https://github.com/vojtapl)-க்கு நன்றி
> இந்த ஸ்கிரிப்ட் opencode மூலம் உருவாக்கப்பட்டது.

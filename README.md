# synaptics-06cb-00d4-linux
Synaptics 06cb:00d4 Fingerprint reader for linux tested on Toshiba Dynabook X40J

# What this script does
It Checks that the sensor, build tools and dependencies, Clones the libfprint fork and adds the `00d4` ID to the `synatlsmoc` driver, Compiles libfprint ( the `synatlsmoc` driver) by using [vojtapl/libfprint](https://github.com/vojtapl/libfprint/blob/2f8b3e781b53793d11ed53d3054977271ed6689e/libfprint/drivers/synatlsmoc/synatlsmoc.c)

This script runs on many distro but so far i tried on openSUSE and Archlinux both on gdm and i didnt tested sddm or lightdm you shud check that.

# Credits
thankyou for [vojtapl](https://github.com/vojtapl)
> This script was made by opencode

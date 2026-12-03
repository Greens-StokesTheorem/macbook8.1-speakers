#!/bin/bash

while [ $# -gt 0 ]
do
    case $1 in
    -i|--install) dkms_action='install';;
    -k|--kernel) dkms_kernel=$2; [[ -z $dkms_kernel ]] && echo '-k|--kernel must be followed by a kernel version' && exit 1;;
    -r|--remove) dkms_action='remove';;
    -u|--uninstall) dkms_action='remove';;
    (-*) echo "$0: error - unrecognized option $1" 1>&2; exit 1;;
    (*) break;;
    esac
    shift
done

if [[ $dkms_action == 'install' ]]; then
    bash dkms.sh
    exit
elif [[ $dkms_action == 'remove' ]]; then
    bash dkms.sh -r
    exit
fi

[[ -n $dkms_kernel ]] && uname_r=$dkms_kernel || uname_r=$(uname -r)
kernel_version=$(echo $uname_r | cut -d '-' -f1 | cut -d '_' -f1) #ie 6.4.15

major_version=$(echo $kernel_version | cut -d '.' -f1)
minor_version=$(echo $kernel_version | cut -d '.' -f2)
major_minor=${major_version}${minor_version}
kernel_short_version="$major_version.$minor_version" #ie 5.2
# Debian kernels carry a "+deb13" style suffix on kernel_version (e.g. the
# uname 7.2.6+deb13-amd64 maps to kernel_version "7.2.6+deb13"). Strip it to get
# the plain upstream point release, whose tarball kernel.org does publish.
kernel_patch_version="$(echo "$kernel_version" | cut -d '+' -f1)"

build_dir="build"
patch_dir='patch_cirrus'
hda_dir="$build_dir/hda"

[[ -d $hda_dir ]] && rm -rf $hda_dir
[[ ! -d $build_dir ]] && mkdir $build_dir

# The build needs the kernel's hda source tree to compile the patched codecs
# against. Normally that comes from the matching mainline tarball on kernel.org.
# Ubuntu-versioned kernels (e.g. 26.04's "7.0.0") have NO mainline release there,
# so fall back to the Ubuntu linux-source-<ver> package, which ships the exact
# ABI-matched tree as /usr/src/linux-source-<ver>.tar.bz2.
kernel_src_archive=''
kernel_src_topdir=''

# Attempt to fetch linux-x.x.x.tar.xz, then the linux-x.x.tar.xz mainline
# tarball, from kernel.org. Tarballs are kept in a persistent cache OUTSIDE
# build/: DKMS's CLEAN ("rm -rf build") wipes that tree around every build, so
# caching there re-downloads ~160 MB on every retry and every kernel upgrade
# (AUTOINSTALL=yes), and an offline rebuild would then fail outright.
kernel_cache="${MB81_SRC_CACHE:-/var/cache/mb81-kernel-src}"
mkdir -p "$kernel_cache" 2>/dev/null || kernel_cache="$build_dir"

fetch_kernel_src() {
    local ver="$1"
    local tarball="$kernel_cache/linux-$ver.tar.xz"
    # Only trust a cached copy that is still a valid, complete archive.
    if [[ -s $tarball ]] && tar -tJf "$tarball" > /dev/null 2>&1; then
        kernel_src_archive="$tarball"
        kernel_src_topdir="linux-$ver"
        return 0
    fi
    rm -f "$tarball"
    wget -c "https://cdn.kernel.org/pub/linux/kernel/v$major_version.x/linux-$ver.tar.xz" -O "$tarball" || return 1
    kernel_src_archive="$tarball"
    kernel_src_topdir="linux-$ver"
}

# Prefer a source tarball already installed locally: it is the exact
# distro-patched HDA source for this kernel, matches the ABI, and avoids a
# ~160 MB download. kernel.org below remains the fallback.
for cand in \
    "/usr/src/linux-source-$kernel_version.tar.xz" \
    "/usr/src/linux-source-$kernel_patch_version.tar.xz" \
    "/usr/src/linux-source-$kernel_version.tar.bz2" \
    "/usr/src/linux-source-$kernel_patch_version.tar.bz2" \
    "/usr/src/linux-source-$kernel_short_version.tar.xz" \
    "/usr/src/linux-source-$kernel_short_version.tar.bz2"; do
    [[ -f $cand ]] || continue
    if tar -tf "$cand" > /dev/null 2>&1; then
        kernel_src_archive="$cand"
        kernel_src_topdir="$(tar -tf "$cand" 2>/dev/null | head -1 | cut -d/ -f1)"
        echo "=== using local kernel source: $cand ==="
        break
    fi
done

# Try the distro-tagged name, then the plain upstream point release (exact
# match — best), then the major.minor mainline tarball.
tried_versions=""
for ver in "$kernel_version" "$kernel_patch_version" "$kernel_short_version"; do
    [[ -n $kernel_src_archive ]] && break
    case " $tried_versions " in *" $ver "*) continue;; esac
    tried_versions="$tried_versions $ver"
    fetch_kernel_src "$ver" || true
done

# Expose the tarball under build/ too: install.azx.driver.sh looks for
# build/linux-*.tar.xz when it has to extract the tree itself. Skip when the
# cache already IS build/ (ln would otherwise be pointed at its own source).
if [[ -n $kernel_src_archive ]]; then
    _src_link="$build_dir/$(basename "$kernel_src_archive")"
    if [[ "$kernel_src_archive" != "$_src_link" ]]; then
        ln -sf "$kernel_src_archive" "$_src_link"
    fi
fi

# No mainline tarball (Ubuntu-versioned kernel): use the Ubuntu linux-source pkg.
if [[ -z $kernel_src_archive ]]; then
    src_pkg="linux-source-$kernel_version"
    pkg_tarball="/usr/src/$src_pkg.tar.bz2"
    echo "=== kernel.org has no linux-$kernel_version; falling back to Ubuntu $src_pkg ==="
    # Reuse an already-installed tarball if present; only touch apt when missing.
    # (An apt-triggered DKMS rebuild already holds the dpkg lock, so pre-installing
    # linux-source-$ver yourself avoids a self-deadlock in that path.)
    if [[ ! -f $pkg_tarball ]]; then
        apt-get install -y "$src_pkg" || { echo "could not install $src_pkg...exiting"; exit 1; }
    fi
    [[ -f $pkg_tarball ]] || { echo "$pkg_tarball missing after install...exiting"; exit 1; }
    kernel_src_archive="$pkg_tarball"
    # Detect the archive's top-level dir rather than assuming its name.
    kernel_src_topdir="$(tar -tf "$kernel_src_archive" 2>/dev/null | head -1 | cut -d/ -f1)"
    [[ -n $kernel_src_topdir ]] || { echo "could not read $kernel_src_archive...exiting"; exit 1; }
fi

# remove stale kernel tar.xz archives from the build dir (keep the current one)
find build/ -type f | grep -E 'linux.*\.tar\.xz' | grep -v "$(basename "$kernel_src_archive")" | xargs -r rm -f

if (( major_version > 6 || (major_version == 6 && minor_version >= 17) )); then
    makefile_name="Makefile_cs420x"
    tar --strip-components=2 -xvf "$kernel_src_archive" --directory=build/ "$kernel_src_topdir/sound/hda"
    mv $hda_dir/codecs/cirrus/Makefile $hda_dir/codecs/cirrus/Makefile.orig
    mv $hda_dir/codecs/cirrus/cs420x.c $hda_dir/codecs/cirrus/cs420x.c.orig
    cp $patch_dir/cs420x.c $patch_dir/patch_cirrus_macbook81_setup.h $patch_dir/patch_cirrus_a1534_setup.h $patch_dir/patch_cirrus_a1534_pcm.h $hda_dir/codecs/cirrus
    cp $patch_dir/$makefile_name $hda_dir/codecs/cirrus/Makefile
else
    makefile_name="Makefile_cirrus"
    tar --strip-components=3 -xvf "$kernel_src_archive" --directory=build/ "$kernel_src_topdir/sound/pci/hda"
    mv $hda_dir/Makefile $hda_dir/Makefile.orig
    mv $hda_dir/patch_cirrus.c $hda_dir/patch_cirrus.c.orig
    cp $patch_dir/patch_cirrus.c $patch_dir/patch_cirrus_macbook81_setup.h $patch_dir/patch_cirrus_a1534_setup.h $patch_dir/patch_cirrus_a1534_pcm.h $hda_dir/
    cp $patch_dir/$makefile_name $hda_dir/Makefile
fi

# if kernel version is 6.17 and beyond, replace the .free callback with .remove
if (( major_version > 6 || (major_version == 6 && minor_version >= 17) )); then
   sed -i 's/\.free/.remove/' $hda_dir/codecs/cirrus/patch_cirrus_a1534_pcm.h
fi

# The macro rename the original tree assumed (SND_PCI_QUIRK -> HDA_CODEC_QUIRK)
# never actually landed upstream: from 6.12 all the way through 7.2 the *macro*
# is still SND_PCI_QUIRK. Only the *struct type* was renamed
# (snd_pci_quirk -> hda_quirk), and the shipped new-layout cs420x.c already uses
# struct hda_quirk. So the only thing to fix here is the macro: map the patch's
# HDA_CODEC_QUIRK back to whatever the extracted kernel really defines. Detect
# it from the pristine upstream file so this stays correct on later kernels.
if [[ -f $hda_dir/codecs/cirrus/cs420x.c.orig ]] &&
   grep -q 'SND_PCI_QUIRK' $hda_dir/codecs/cirrus/cs420x.c.orig &&
   ! grep -q 'HDA_CODEC_QUIRK' $hda_dir/codecs/cirrus/cs420x.c.orig; then
   sed -i 's/HDA_CODEC_QUIRK/SND_PCI_QUIRK/g' $hda_dir/codecs/cirrus/cs420x.c
fi

# if kernel version is between 6.12 and 6.16 then change
# snd_pci_quirk to hda_quirk
# SND_PCI_QUIRK to HDA_CODEC_QUIRK
# but leave alone SND_PCI_QUIRK_VENDOR

if (( major_version == 6 && minor_version >= 12 && minor_version < 17 )); then
   sed -i 's/snd_pci_quirk/hda_quirk/' $hda_dir/patch_cirrus.c
   sed -i 's/SND_PCI_QUIRK\b/HDA_CODEC_QUIRK/' $hda_dir/patch_cirrus.c
fi

if (( major_version == 6 && minor_version <= 11 )); then
   sed -i 's/hda_quirk/snd_pci_quirk/' $hda_dir/patch_cirrus.c
fi

# if kernel version is < 5.6 then change
# timespec64 to timespec
# ktime_get_real_ts64 to getnstimeofday

if [ $major_minor -lt 56 ]; then
   sed -i 's/timespec64/timespec/' $hda_dir/patch_cirrus.c
   sed -i 's/timespec64/timespec/' $hda_dir/patch_cirrus_a1534_pcm.h
   sed -i 's/ktime_get_real_ts64/getnstimeofday/' $hda_dir/patch_cirrus_a1534_pcm.h
fi

update_dir="/lib/modules/$uname_r/updates"
[[ ! -d $update_dir ]] && mkdir $update_dir
if ((${#dkms_kernel[@]})); then
    cp $makefile_name Makefile
fi
# Build against the TARGET kernel ($uname_r), not necessarily the running one —
# KERNELRELEASE selects KERNELDIR in Makefile_cs420x/Makefile_cirrus. This makes
# DKMS builds for a freshly-installed kernel correct even before reboot.
make -f $makefile_name KERNELRELEASE=$uname_r
# BUILD_ONLY=1 (set by dkms_build.sh) leaves installation to DKMS so the module
# lands once under updates/dkms instead of being double-copied into updates/.
if [[ -z "${BUILD_ONLY:-}" ]]; then
    make -f $makefile_name install
    echo -e "\ncontents of $update_dir"
    ls -lA $update_dir
else
    # BUILD_ONLY (DKMS): DKMS installs the .ko itself. Return success so the
    # PRE_BUILD chain (dkms_build.sh, set -e) continues to generic + azx.
    echo "=== built (BUILD_ONLY): build/hda/codecs/cirrus/snd-hda-codec-cs420x.ko ==="
fi

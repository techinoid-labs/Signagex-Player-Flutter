#!/bin/bash
#
# Builds a .deb from an already-built Linux release bundle.
#
#   make_deb.sh <version> <output .deb> [package name suffix]
#
# e.g.  make_deb.sh v137 dist/signagex-player_v137_amd64.deb
#       make_deb.sh v137 dist/signagex-player-staging_v137_amd64.deb staging
#
# Layout, which is the conventional one for a self-contained app that ships
# its own runtime libraries:
#
#   /opt/signagex-player/            the Flutter bundle, verbatim
#   /usr/bin/signagex-player         symlink to the binary above
#   /usr/share/applications/...      the launcher entry
#   /usr/share/icons/hicolor/...     the icon, at every size the themes use
#
# The symlink is safe: the Flutter runner locates its lib/ and data/ through
# /proc/self/exe, which resolves the symlink to the real path in /opt, so the
# bundle is found either way.

set -euo pipefail

VERSION="${1:?usage: make_deb.sh <version> <output .deb> [suffix]}"
OUTPUT="${2:?usage: make_deb.sh <version> <output .deb> [suffix]}"
SUFFIX="${3:-}"

# Target architecture. Defaults to the build host (dpkg's name: amd64/arm64),
# overridable with DEB_ARCH. Flutter writes the bundle under a matching
# directory -- x64 for amd64, arm64 for arm64 -- so the two must stay in step.
DEB_ARCH="${DEB_ARCH:-$(dpkg --print-architecture)}"
case "$DEB_ARCH" in
  amd64) FLUTTER_ARCH=x64 ;;
  arm64) FLUTTER_ARCH=arm64 ;;
  *) echo "error: unsupported architecture '$DEB_ARCH' (expected amd64 or arm64)" >&2; exit 1 ;;
esac

BUNDLE="build/linux/$FLUTTER_ARCH/release/bundle"
BIN="signagex-player"
PKG="signagex-player${SUFFIX:+-$SUFFIX}"
INSTALL_DIR="/opt/$PKG"

if [ ! -x "$BUNDLE/$BIN" ]; then
  echo "error: $BUNDLE/$BIN not found -- run 'flutter build linux --release' first." >&2
  exit 1
fi

# Debian versions must start with a digit, and the build id is "v137".
DEB_VERSION="${VERSION#v}"
case "$DEB_VERSION" in
  [0-9]*) ;;
  *) DEB_VERSION="0.$DEB_VERSION" ;;
esac

ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT

mkdir -p "$ROOT$INSTALL_DIR" "$ROOT/usr/bin" "$ROOT/usr/share/applications" "$ROOT/DEBIAN"
cp -R "$BUNDLE/." "$ROOT$INSTALL_DIR/"
# Work on the package copy, never the original CI bundle.
python3 linux/packaging/trim_browser.py "$ROOT$INSTALL_DIR"

# --- bundled library search paths ------------------------------------------
# Bundled libraries find each other through their own RUNPATH ($ORIGIN = lib/),
# not the player's: RUNPATH is not inherited. The mdk video SDK fetched at build
# time once shipped "$:$/lib:..." with ORIGIN stripped, so libmdk could not find
# lib/libc++.so.1 and the player exited 127 on a clean system (build v51).
# Any RUNPATH entry using "$" without ORIGIN is unusable; point it at lib/.
for library in "$ROOT$INSTALL_DIR"/lib/*.so*; do
  [ -f "$library" ] && [ ! -L "$library" ] || continue
  runpath="$(readelf -d "$library" 2>/dev/null | sed -n 's/.*(\(RUN\)\{0,1\}PATH).*\[\(.*\)\]$/\2/p' | head -n 1)"
  case "$runpath" in
    *'$'*) ;;
    *) continue ;;
  esac
  if printf '%s' "$runpath" | tr ':' '\n' | grep '\$' | grep -qvE '^(\$ORIGIN|\$\{ORIGIN\})(/|$)'; then
    command -v patchelf >/dev/null || { echo "patchelf is required to repair the RUNPATH of $(basename "$library") ($runpath)" >&2; exit 1; }
    patchelf --set-rpath '$ORIGIN' "$library"
    echo "Repaired RUNPATH of $(basename "$library"): $runpath -> \$ORIGIN"
  fi
done
ln -s "$INSTALL_DIR/$BIN" "$ROOT/usr/bin/$PKG"

# --- launcher entry ------------------------------------------------------
desktop="$ROOT/usr/share/applications/ai.signagex.player${SUFFIX:+.$SUFFIX}.desktop"
sed -e "s|^Exec=signagex-player$|Exec=$PKG|" \
    linux/packaging/ai.signagex.player.desktop > "$desktop"
if [ -n "$SUFFIX" ]; then
  # A staging build must be distinguishable in the launcher, or someone will
  # test the wrong one and report against the wrong build.
  #
  # Icon= has to follow the package name too: the icon files are installed
  # per package, so leaving this pointing at the production name gives the
  # staging entry no icon at all unless the production package also happens
  # to be installed.
  #
  # StartupWMClass is deliberately NOT rewritten. It has to match the
  # window's actual class, which comes from APPLICATION_ID compiled into the
  # binary and is the same in both flavours; changing it here would only
  # stop the shell matching the window to this entry.
  sed -i \
    -e "s|^Name=SignageX Player$|Name=SignageX Player (Staging)|" \
    -e "s|^Icon=signagex-player$|Icon=$PKG|" \
    "$desktop"
fi

# Optional kiosk provisioning; activation requires an explicit administrator action.
mkdir -p "$ROOT$INSTALL_DIR/kiosk" "$ROOT/usr/share/polkit-1/rules.d"
find linux/packaging/kiosk -maxdepth 1 -type f -exec cp {} "$ROOT$INSTALL_DIR/kiosk/" \;
cp linux/packaging/49-signagex-reboot.rules "$ROOT/usr/share/polkit-1/rules.d/49-$PKG-reboot.rules"
# Optional Wayland (cage) kiosk; also administrator opt-in (wayland-kiosk/install.sh).
cp -R linux/packaging/wayland-kiosk "$ROOT$INSTALL_DIR/wayland-kiosk"

# Managed Linux configuration helpers. Update permission remains administrator opt-in.
mkdir -p "$ROOT/usr/lib/signagex-player" "$ROOT/usr/bin"
install -m 755 linux/packaging/update-player "$ROOT/usr/lib/signagex-player/update-player"
mkdir -p "$ROOT/usr/lib/systemd/system"
install -m 644 linux/packaging/signagex-update-recover.service "$ROOT/usr/lib/systemd/system/signagex-update-recover.service"
install -m 644 linux/packaging/50-signagex-update.rules "$ROOT/usr/share/polkit-1/rules.d/50-signagex-update.rules"
# CMS Wi-Fi management (linux_network_v1); also administrator opt-in (signagex-network group).
install -m 755 linux/packaging/network-helper "$ROOT/usr/lib/signagex-player/network-helper"
install -m 644 linux/packaging/51-signagex-network.rules "$ROOT/usr/share/polkit-1/rules.d/51-signagex-network.rules"
install -m 755 linux/packaging/maintenance-helper "$ROOT/usr/lib/signagex-player/maintenance-helper"
install -m 755 linux/packaging/maintenance-console "$ROOT/usr/bin/signagex-maintenance"
install -m 755 linux/packaging/cursor-manager "$ROOT/usr/lib/signagex-player/cursor-manager"
install -m 755 linux/packaging/retire-capmetro-lumapps "$ROOT/usr/lib/signagex-player/retire-capmetro-lumapps"
mkdir -p "$ROOT/usr/lib/systemd/user/signagex-player.service.d"
install -m 644 linux/packaging/signagex-cursor.service "$ROOT/usr/lib/systemd/user/signagex-cursor.service"
printf '[Unit]\nWants=signagex-cursor.service\n' > "$ROOT/usr/lib/systemd/user/signagex-player.service.d/cursor.conf"
install -m 644 linux/packaging/52-signagex-maintenance.rules "$ROOT/usr/share/polkit-1/rules.d/52-signagex-maintenance.rules"
install -m 755 linux/packaging/kiosk/start-supervised.sh "$ROOT/usr/bin/signagex-player-start-supervised"
channel_api=https://api.signagex.ai
if [ "$SUFFIX" = staging ]; then channel_api=https://stage.signagexai.com; fi
release_platform=linux
if [ "$DEB_ARCH" = arm64 ]; then release_platform=linux-arm64; fi
printf '{"manifest":"%s/v1/player-releases/latest?platform=%s","package":"%s","architecture":"%s","platform":"%s"}\n' "$channel_api" "$release_platform" "$PKG" "$DEB_ARCH" "$release_platform" > "$ROOT/usr/lib/signagex-player/update-channel.json"
sed -i "s|^ExecStart=/usr/bin/signagex-player$|ExecStart=/usr/bin/$PKG|" "$ROOT$INSTALL_DIR/kiosk/signagex-player.service"


# --- icons ---------------------------------------------------------------
for png in linux/packaging/icons/signagex-player-*.png; do
  size="${png##*-}"; size="${size%.png}"
  dir="$ROOT/usr/share/icons/hicolor/${size}x${size}/apps"
  mkdir -p "$dir"
  cp "$png" "$dir/$PKG.png"
done

# --- control -------------------------------------------------------------
# Dependencies are the ones the embedded browser (webview_cef ships Chromium)
# needs beyond a bare desktop install. Alternatives are spelled out for both
# sides of Ubuntu's 64-bit time_t transition, so the same .deb installs on
# 22.04 and 24.04 rather than failing dependency resolution on one of them.
CONFLICTING_PACKAGE=signagex-player-staging
if [ -n "$SUFFIX" ]; then CONFLICTING_PACKAGE=signagex-player; fi
INSTALLED_KB="$(du -sk "$ROOT$INSTALL_DIR" | cut -f1)"
cat > "$ROOT/DEBIAN/control" <<CONTROL
Package: $PKG
Version: $DEB_VERSION
Section: video
Priority: optional
Architecture: $DEB_ARCH
Maintainer: SignageX <support@signagex.ai>
Installed-Size: $INSTALLED_KB
Conflicts: $CONFLICTING_PACKAGE
Depends: xdotool, unclutter | unclutter-xfixes, scrot, polkitd | policykit-1, pkexec, wireplumber, x11-xserver-utils, python3, python3-gi, gir1.2-gtk-3.0, xterm, python3-cryptography, python3-pil, curl, libva2, libva-drm2, libva-x11-2, libvdpau1,
 libgtk-3-0, libglib2.0-0, libstdc++6, libnss3, libnspr4,
 libxkbcommon0, libgbm1, libdrm2, libxcomposite1, libxdamage1, libxrandr2,
 libatk1.0-0, libatk-bridge2.0-0, libpango-1.0-0, libcairo2,
 libasound2t64 | libasound2, libcups2t64 | libcups2
Description: SignageX digital signage player
 Plays the campaigns and playlists scheduled for this screen in the SignageX
 CMS, and reports the screen's status back to it.
 .
 Diagnostics are written to
 ~/.local/share/signagex-player/signagex_debug.log, which records pairing,
 restriction decisions, campaign rotation and connection retries.
CONTROL

cat > "$ROOT/DEBIAN/postinst" <<'POSTINST'
#!/bin/sh
set -e
getent group signagex-updates >/dev/null || groupadd --system signagex-updates
getent group signagex-network >/dev/null || groupadd --system signagex-network
getent group signagex-maintenance >/dev/null || groupadd --system signagex-maintenance
if command -v systemctl >/dev/null; then
  systemctl daemon-reload 2>/dev/null || true
  systemctl enable signagex-update-recover.service 2>/dev/null || true
fi
# The hand-installed CapMetro LumApps helper is replaced by the server-side
# lumapps plugin: remove it and its credentials. Never fails the install.
/usr/lib/signagex-player/retire-capmetro-lumapps || true
# Refresh the caches the shell reads, so the icon and launcher entry appear
# without a logout.
if [ -x "$(command -v gtk-update-icon-cache)" ]; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor 2>/dev/null || true
fi
if [ -x "$(command -v update-desktop-database)" ]; then
  update-desktop-database -q /usr/share/applications 2>/dev/null || true
fi
POSTINST
chmod 755 "$ROOT/DEBIAN/postinst"

cat > "$ROOT/DEBIAN/postrm" <<'POSTRM'
#!/bin/sh
set -e
if [ -x "$(command -v gtk-update-icon-cache)" ]; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor 2>/dev/null || true
fi
POSTRM
chmod 755 "$ROOT/DEBIAN/postrm"

mkdir -p "$(dirname "$OUTPUT")"
# xz rather than the default: the bundle carries a full Chromium, and the
# difference is worth having on a package that gets downloaded per screen.
dpkg-deb --build -Zxz --root-owner-group "$ROOT" "$OUTPUT"

echo "Built $OUTPUT ($(du -h "$OUTPUT" | cut -f1))"

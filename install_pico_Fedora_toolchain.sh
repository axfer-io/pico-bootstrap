#!/usr/bin/env bash
set -euo pipefail

# Fedora Pico/RP2350 bare-metal bootstrap
# - Pico SDK 2.2.0
# - picotool v2.2.0-a4 compatible patch for Fedora 44/GCC 16
# - Raspberry Pi OpenOCD fork
# - udev rules for Debug Probe / PicoProbe / CMSIS-DAP
# - axfer pico-tools repo + Fedora doctor.sh patch

# ---- Config ----
PICO_DIR="${HOME}/pico"
TOOLS_DIR="${PICO_DIR}/tools"
PICO_TOOLS_REPO="https://github.com/axfer-io/pico-tools.git"
PICO_SDK_VERSION="2.2.0"

OPENOCD_CFG_OPTS="--enable-internal-jimtcl --enable-picoprobe --enable-ftdi --enable-stlink --enable-sysfsgpio --enable-bcm2835gpio --disable-werror"

# ---- Helpers ----
ok()   { printf "✅ %s\n" "$1"; }
warn() { printf "⚠️  %s\n" "$1"; }
info() { printf "==> %s\n" "$1"; }

append_if_missing() {
  local line="$1"
  local file="$2"
  touch "$file"
  grep -qxF "$line" "$file" 2>/dev/null || echo "$line" >> "$file"
}

ensure_dir() { mkdir -p "$1"; }

install_optional_pkg() {
  local pkg="$1"
  if sudo dnf install -y "$pkg"; then
    ok "Installed $pkg"
  else
    warn "Package not available or failed: $pkg"
    return 1
  fi
}

# ---- Packages ----
info "Installing Fedora packages..."

sudo dnf update -y

sudo dnf install -y \
  git cmake ninja-build make \
  automake autoconf libtool texinfo \
  gcc gcc-c++ \
  arm-none-eabi-gcc-cs arm-none-eabi-newlib \
  gdb \
  libusb1-devel \
  libftdi-devel \
  ncurses-devel \
  pkgconf-pkg-config \
  usbutils \
  wget curl tar unzip \
  python3 \
  systemd-udev

# Fedora does not provide Ubuntu's gdb-multiarch. Prefer ARM GDB if available.
install_optional_pkg arm-none-eabi-gdb || true

# ---- Workspace ----
info "Creating workspace..."
ensure_dir "$PICO_DIR"
cd "$PICO_DIR"

# ---- Pico repos ----
info "Cloning/updating Raspberry Pi Pico repos..."

clone_or_update() {
  local url="$1"
  local dir="$2"
  local recurse="${3:-false}"

  if [[ -d "$dir/.git" ]]; then
    git -C "$dir" pull --ff-only || true
    if [[ "$recurse" == "true" ]]; then
      git -C "$dir" submodule update --init --recursive
    fi
  else
    if [[ "$recurse" == "true" ]]; then
      git clone "$url" "$dir" --recurse-submodules
    else
      git clone "$url" "$dir"
    fi
  fi
}

clone_or_update https://github.com/raspberrypi/pico-sdk pico-sdk true
clone_or_update https://github.com/raspberrypi/pico-extras pico-extras true
clone_or_update https://github.com/raspberrypi/pico-playground pico-playground true
clone_or_update https://github.com/raspberrypi/pico-examples.git pico-examples false
clone_or_update https://github.com/raspberrypi/picotool picotool true

# ---- Pico SDK version ----
info "Switching pico-sdk to ${PICO_SDK_VERSION}..."
cd "$PICO_DIR/pico-sdk"
git fetch --tags
git checkout "$PICO_SDK_VERSION"
git submodule update --init --recursive

# ---- Environment variables ----
info "Setting environment variables in ~/.bashrc..."
BASHRC="${HOME}/.bashrc"
append_if_missing 'export PICO_SDK_PATH="$HOME/pico/pico-sdk"' "$BASHRC"
append_if_missing 'export PICO_EXAMPLES_PATH="$HOME/pico/pico-examples"' "$BASHRC"
append_if_missing 'export PICO_EXTRAS_PATH="$HOME/pico/pico-extras"' "$BASHRC"
append_if_missing 'export PICO_PLAYGROUND_PATH="$HOME/pico/pico-playground"' "$BASHRC"
append_if_missing 'export PATH="$HOME/pico/tools:$PATH"' "$BASHRC"
export PICO_SDK_PATH="$PICO_DIR/pico-sdk"

# ---- Build picotool ----
info "Patching and building picotool for Fedora/GCC 16..."
cd "$PICO_DIR/picotool"
git pull --ff-only 2>/dev/null || true
git submodule update --init --recursive

# Backup once, then patch model.h so C++ std headers load before Pico platform macros,
# but without breaking C files that include model.h.
if [[ -f model/model.h && ! -f model/model.h.bootstrap.bak ]]; then
  cp model/model.h model/model.h.bootstrap.bak
fi
python3 - <<'PY'
from pathlib import Path
p = Path("model/model.h")
s = p.read_text()
# Remove previous accidental raw <memory> insertions.
s = s.replace('#include <memory>\n', '')
needle = '#include "boot/picoboot.h"'
patch = '#ifdef __cplusplus\n#include <memory>\n#endif\n\n#include "boot/picoboot.h"'
if needle in s and patch not in s:
    s = s.replace(needle, patch, 1)
p.write_text(s)
PY

# GCC 16 + Fedora headers conflict with picotool's __unused usage here.
if [[ -f main.cpp && ! -f main.cpp.bootstrap.bak ]]; then
  cp main.cpp main.cpp.bootstrap.bak
fi
python3 - <<'PY'
from pathlib import Path
p = Path("main.cpp")
s = p.read_text()
s = s.replace("__unused bool zero_fill", "bool zero_fill")
p.write_text(s)
PY

rm -rf build
mkdir -p build
cd build
cmake .. -G Ninja \
  -DPICO_SDK_PATH="$PICO_SDK_PATH" \
  -DCMAKE_BUILD_TYPE=Release
cmake --build . -j"$(nproc)"
sudo cmake --install .

# ---- OpenOCD Raspberry Pi fork ----
info "Cloning/updating and building Raspberry Pi OpenOCD..."
cd "$PICO_DIR"
if [[ -d openocd/.git ]]; then
  cd openocd
  git pull --ff-only 2>/dev/null || true
  git submodule update --init --recursive
else
  git clone https://github.com/raspberrypi/openocd.git --recurse-submodules
  cd openocd
fi

./bootstrap
./configure $OPENOCD_CFG_OPTS
make -j"$(nproc)"
sudo make install

# ---- udev rules ----
info "Installing udev rules for Debug Probe / PicoProbe / CMSIS-DAP..."

if ! getent group plugdev >/dev/null; then
  sudo groupadd plugdev
fi

sudo tee /etc/udev/rules.d/99-pico-debug.rules > /dev/null <<'RULES'
# Raspberry Pi Pico / RP2040 / RP2350 devices
SUBSYSTEM=="usb", ATTR{idVendor}=="2e8a", MODE="0666", GROUP="plugdev", TAG+="uaccess"

# Raspberry Pi Debug Probe / PicoProbe / CMSIS-DAP
SUBSYSTEM=="usb", ATTRS{product}=="CMSIS-DAP*", MODE="0666", GROUP="plugdev", TAG+="uaccess"

# HID access for CMSIS-DAP v2
KERNEL=="hidraw*", ATTRS{product}=="CMSIS-DAP*", MODE="0666", GROUP="plugdev", TAG+="uaccess"
RULES

sudo usermod -aG plugdev "$USER"
sudo udevadm control --reload-rules
sudo udevadm trigger

# ---- pico-tools ----
info "Installing pico-tools..."

if [[ -d "$TOOLS_DIR" && ! -d "$TOOLS_DIR/.git" ]]; then
  warn "$TOOLS_DIR exists but is not a git repo. Backing up..."
  mv "$TOOLS_DIR" "${TOOLS_DIR}.bak.$(date +%Y%m%d_%H%M%S)"
fi

if [[ -d "$TOOLS_DIR/.git" ]]; then
  git -C "$TOOLS_DIR" pull --ff-only || true
else
  rm -rf "$TOOLS_DIR"
  git clone "$PICO_TOOLS_REPO" "$TOOLS_DIR"
fi

chmod +x "$TOOLS_DIR"/*.sh 2>/dev/null || true

# Patch doctor.sh for Fedora: gdb-multiarch is Ubuntu/Debian naming.
if [[ -f "$TOOLS_DIR/doctor.sh" ]]; then
  python3 - <<PY
from pathlib import Path
p = Path("$TOOLS_DIR/doctor.sh")
s = p.read_text()
s = s.replace(
    "check_cmd gdb-multiarch",
    """if command -v arm-none-eabi-gdb >/dev/null 2>&1; then
  ok \"arm-none-eabi-gdb found: \\$(command -v arm-none-eabi-gdb)\"
elif command -v gdb >/dev/null 2>&1; then
  ok \"gdb found: \\$(command -v gdb)\"
else
  fail \"arm-none-eabi-gdb or gdb not found\"
fi"""
)
p.write_text(s)
PY
  chmod +x "$TOOLS_DIR/doctor.sh"
fi

# ---- Done ----
echo ""
echo "========================================"
echo "Pico toolchain installation complete!"
echo "========================================"
echo ""
echo "Run now:"
echo "    source ~/.bashrc"
echo ""
echo "Then unplug/replug your Raspberry Pi Debug Probe."
echo "You may need to log out and log back in for plugdev group permissions."
echo ""
echo "Verify:"
echo "    cmake --version"
echo "    ninja --version"
echo "    arm-none-eabi-gcc --version"
echo "    arm-none-eabi-gdb --version || gdb --version"
echo "    openocd --version"
echo "    picotool version"
echo "    ~/pico/tools/doctor.sh"
echo "    lsusb"
echo ""

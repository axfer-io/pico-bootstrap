#!/usr/bin/env bash
set -Eeuo pipefail
trap 'echo "Installation failed at line $LINENO" >&2' ERR
[[ $EUID != 0 ]] || { echo 'Run as your normal user, not root.'; exit 1; }
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 26.04 ]] || { echo 'This installer targets Ubuntu 26.04.'; exit 1; }
PICO_DIR="$HOME/pico"
SDK_VERSION=2.3.1
PICOTOOL_VERSION=2.3.1
OPENOCD_REF=sdk-2.3.0
PICO_TOOLS_REPO=https://github.com/axfer-io/pico-tools.git

# Preserve existing repositories. Never reset, pull or switch them silently.
ensure_repo() {
  local name=$1 url=$2 ref=${3:-} dir="$PICO_DIR/$1"
  if [[ -e $dir ]]; then
    git -C "$dir" rev-parse --is-inside-work-tree >/dev/null
    if [[ -n $ref ]]; then
      local expected actual
      expected=$(git -C "$dir" rev-parse --verify "$ref^{commit}" 2>/dev/null || git -C "$dir" rev-parse --verify "origin/$ref^{commit}" 2>/dev/null) || { echo "Cannot verify $name ref $ref; inspect manually." >&2; return 1; }
      actual=$(git -C "$dir" rev-parse HEAD)
      [[ $expected == "$actual" ]] || { echo "$name is not at $ref; inspect manually." >&2; return 1; }
    fi
    echo "Keeping existing $dir (including local changes)."
  else
    local args=(--recurse-submodules)
    [[ -z $ref ]] || args+=(--branch "$ref")
    git clone "${args[@]}" "$url" "$dir"
  fi
}
append_once() { touch "$HOME/.bashrc"; grep -qxF "$1" "$HOME/.bashrc" || printf '\n%s\n' "$1" >> "$HOME/.bashrc"; }

sudo apt-get update
sudo apt-get install -y build-essential git cmake ninja-build \
  gcc-arm-none-eabi binutils-arm-none-eabi libnewlib-arm-none-eabi \
  libstdc++-arm-none-eabi-newlib gdb-multiarch clangd \
  autoconf automake libtool libusb-1.0-0-dev libhidapi-dev \
  libftdi1-dev libcapstone-dev libjim-dev texinfo pkg-config \
  libudev-dev libncurses-dev usbutils picocom util-linux-extra
mkdir -p "$PICO_DIR"
ensure_repo pico-sdk https://github.com/raspberrypi/pico-sdk.git "$SDK_VERSION"
ensure_repo pico-examples https://github.com/raspberrypi/pico-examples.git
ensure_repo pico-extras https://github.com/raspberrypi/pico-extras.git
ensure_repo pico-playground https://github.com/raspberrypi/pico-playground.git
ensure_repo picotool https://github.com/raspberrypi/picotool.git "$PICOTOOL_VERSION"
ensure_repo openocd https://github.com/raspberrypi/openocd.git "$OPENOCD_REF"
ensure_repo tools "$PICO_TOOLS_REPO"
export PICO_SDK_PATH="$PICO_DIR/pico-sdk"
export PICO_TOOLCHAIN_PATH=/usr
export PICO_EXAMPLES_PATH="$PICO_DIR/pico-examples"
export PICO_EXTRAS_PATH="$PICO_DIR/pico-extras"
export PICO_PLAYGROUND_PATH="$PICO_DIR/pico-playground"
export PATH="/usr/local/bin:$PICO_DIR/tools:$PATH"

cmake -S "$PICO_DIR/picotool" -B "$PICO_DIR/picotool/build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DPICO_SDK_PATH="$PICO_SDK_PATH"
cmake --build "$PICO_DIR/picotool/build" --parallel
sudo cmake --install "$PICO_DIR/picotool/build"
(
  cd "$PICO_DIR/openocd"
  ./bootstrap
  ./configure --enable-cmsis-dap --disable-werror --prefix=/usr/local
  make -j"$(nproc)"
  sudo make install
)
# Use upstream OpenOCD rules if no rule with the same name exists.
rule=/etc/udev/rules.d/60-openocd.rules
if [[ ! -e $rule ]]; then
  sudo install -m 0644 "$PICO_DIR/openocd/contrib/60-openocd.rules" "$rule"
fi
getent group plugdev >/dev/null || sudo groupadd plugdev
sudo usermod -aG dialout,plugdev "$(id -un)"
sudo udevadm control --reload-rules
# Replug USB devices after install to apply rules.
append_once 'export PICO_SDK_PATH="$HOME/pico/pico-sdk"'
append_once 'export PICO_TOOLCHAIN_PATH="/usr"'
append_once 'export PICO_EXAMPLES_PATH="$HOME/pico/pico-examples"'
append_once 'export PICO_EXTRAS_PATH="$HOME/pico/pico-extras"'
append_once 'export PICO_PLAYGROUND_PATH="$HOME/pico/pico-playground"'
append_once 'export PATH="$HOME/pico/tools:$PATH"'
chmod +x "$PICO_DIR/tools/"*.sh

test -f /usr/local/share/openocd/scripts/target/rp2350.cfg
test -f /usr/local/share/openocd/scripts/interface/cmsis-dap.cfg
arm-none-eabi-gcc --version | sed -n '1p'
gdb-multiarch --version | sed -n '1p'
/usr/local/bin/openocd --version
/usr/local/bin/picotool version
if ! "$PICO_DIR/tools/doctor.sh"; then
  echo 'Doctor reported a problem; inspect output and reconnect the probe.' >&2
  exit 1
fi
echo 'Done. Log out and back in for group permissions, and reconnect the Debug Probe.'

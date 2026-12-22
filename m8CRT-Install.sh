#!/bin/bash
# m8CRT install wizard
#
# Sets up a Raspberry Pi as a display and audio/MIDI router for a Dirtywave M8.
# Everything it installs (scripts, services, settings) is contained in this file.
# Run it again at any time to change your answers.
#
#   bash m8CRT-Install.sh

LIB=/usr/local/lib/m8crt            # installed scripts
CONF=/etc/m8crt                     # your answers
UNITS=/etc/systemd/system
UDEV_RULE=/etc/udev/rules.d/89-m8crt.rules
OS_RELEASE=/etc/os-release

if [[ $EUID -ne 0 ]]; then
    if [[ ! -f $0 ]]; then
        echo "Download this script first, then run: bash m8CRT-Install.sh" >&2
        exit 1
    fi
    exec sudo bash "$0" "$@"
fi

TARGET_USER=${SUDO_USER:-$(id -nu 1000 2>/dev/null)}
TAB=$'\t'

# ------------------------------------------------------------------- prompts

die()  { printf '\nError: %s\n' "$*" >&2; exit 1; }
warn() { printf 'Warning: %s\n' "$*"; }

# Read one line into REPLY. Quits if input ends, so no prompt can loop forever.
ask() {
    printf '%s ' "$1"
    read -r REPLY || die "no more input; stopping."
}

ask_yn() {
    while true; do
        ask "$1 [y/n]"
        case ${REPLY,,} in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
        esac
        echo "Please answer y or n."
    done
}

confirm_understood() {
    until ask_yn "Do you understand and want to continue?"; do
        ask_yn "Quit the installer?" && exit 0
    done
}

# choose "question" "option 1" "option 2" ...   -> CHOICE (1-based)
choose() {
    local question=$1 i
    shift
    echo
    echo "$question"
    for ((i = 1; i <= $#; i++)); do
        printf '  %d. %s\n' "$i" "${!i}"
    done
    while true; do
        ask "Choose 1-$#:"
        if [[ $REPLY =~ ^[0-9]{1,3}$ ]] && ((10#$REPLY >= 1 && 10#$REPLY <= $#)); then
            CHOICE=$((10#$REPLY))
            return
        fi
        echo "Please enter a number from 1 to $#."
    done
}

# ask_pin "question"   -> PIN (BCM number)
ask_pin() {
    while true; do
        ask "$1 (BCM number, 2-27):"
        if [[ ! $REPLY =~ ^[0-9]{1,2}$ ]] || ((10#$REPLY < 2 || 10#$REPLY > 27)); then
            echo "Please enter a BCM GPIO number from 2 to 27 (not the physical pin number)."
        elif [[ -n $REBOOT_PIN && $((10#$REPLY)) == "$REBOOT_PIN" ]]; then
            echo "GPIO$REBOOT_PIN is already used by the reboot switch."
        else
            PIN=$((10#$REPLY))
            return
        fi
    done
}

# ------------------------------------------------------------------- devices

# list_audio aplay|arecord   -> lines of "ALSA device<TAB>label"
list_audio() {
    LC_ALL=C "$1" -l 2>/dev/null |
        sed -nE 's/^card [0-9]+: ([^ ]+) \[(.*)\], device ([0-9]+): .*$/\1\t\3\t\2/p' |
        while IFS=$TAB read -r id dev name; do
            [[ $id =~ ^(M8(_[0-9]+)?|UAC2Gadget)$ ]] && continue
            # HDMI audio needs ALSA's own wrapper to accept ordinary samples.
            if [[ $id == vc4hdmi* ]]; then
                printf 'sysdefault:CARD=%s\t%s (%s)\n' "$id" "$name" "$id"
            else
                printf 'plughw:CARD=%s,DEV=%s\t%s (%s, device %s)\n' \
                    "$id" "$dev" "$name" "$id" "$dev"
            fi
        done
}

# list_midi -i|-o   -> lines of "client name<TAB>port<TAB>label"
# aconnect -i lists ports that send MIDI; -o lists ports that receive it.
list_midi() {
    LC_ALL=C aconnect "$1" 2>/dev/null | awk '
        /^client [0-9]+: / {
            ok = /type=kernel/
            name = $0
            sub(/^client [0-9]+: \047/, "", name)
            sub(/\047 \[type=.*$/, "", name)
            if (name ~ /^(System|Midi Through|f_midi)$/ || name ~ /^M8( |$)/) ok = 0
            next
        }
        ok && /^ +[0-9]+ / {
            port = $1
            label = $0
            sub(/^ +[0-9]+ \047/, "", label)
            sub(/ *\047 *$/, "", label)
            print name "\t" port "\t" name " (port " port ": " label ")"
        }'
}

# Shown next to "Host computer" until something has already required the gadget.
host_label() {
    if ((NEED_GADGET)); then
        echo "Host computer"
    else
        echo "Host computer (will establish USB Gadget service)"
    fi
}

# pick_audio "question" aplay|arecord [host]   -> PICKED ("" = none)
pick_audio() {
    local question=$1 tool=$2 host=${3:-} devs labels dev label
    while true; do
        devs=() labels=()
        if [[ -n $host ]]; then
            devs+=(host) labels+=("$(host_label)")
        fi
        while IFS=$TAB read -r dev label; do
            devs+=("$dev") labels+=("$label")
        done < <(list_audio "$tool")
        devs+=(rescan "")
        labels+=("Rescan (after plugging something in)" "None of these")
        choose "$question" "${labels[@]}"
        PICKED=${devs[CHOICE - 1]}
        [[ $PICKED == rescan ]] || return
    done
}

# pick_midi "question" -i|-o   -> PICKS (array of "client name<TAB>port")
pick_midi() {
    local question=$1 dir=$2 items labels name port label i n bad
    while true; do
        items=("f_midi${TAB}0") labels=("$(host_label)")
        while IFS=$TAB read -r name port label; do
            items+=("$name$TAB$port") labels+=("$label")
        done < <(list_midi "$dir")

        echo
        echo "$question"
        for i in "${!labels[@]}"; do
            printf '  %d. %s\n' $((i + 1)) "${labels[i]}"
        done
        ask "Numbers separated by spaces (Enter = none, r = rescan):"
        [[ ${REPLY,,} == r ]] && continue

        PICKS=() bad=0
        for n in ${REPLY//[^0-9a-zA-Z]/ }; do
            if [[ $n =~ ^[0-9]{1,3}$ ]] && ((10#$n >= 1 && 10#$n <= ${#items[@]})); then
                PICKS+=("${items[10#$n - 1]}")
            else
                bad=1
            fi
        done
        ((bad)) || return
        echo "Please use only the numbers listed."
    done
}

# --------------------------------------------------------------- installation

# Remove a service left by an earlier run whose answer has now changed.
remove_service() {
    local unit="${1:?}.service"
    if [[ -f $UNITS/$unit ]]; then
        systemctl disable "$unit" >/dev/null 2>&1
        rm -f "/etc/systemd/system/${unit:?}"
    fi
}

enable_service() {
    systemctl daemon-reload
    systemctl enable "$1.service" >/dev/null 2>&1 || die "could not enable $1.service"
}

install_m8c() {
    if command -v m8c >/dev/null; then
        echo "m8c was already installed: $(command -v m8c)"
        return 0
    fi
    echo "m8c is not installed; building it now. This can take a few minutes."

    # m8c 2.x needs SDL3, which Raspberry Pi OS only packages from Trixie on.
    # 1.7.10 is the last release that uses SDL2.
    local version sdl dir
    if [[ -n $(apt-cache madison libsdl3-dev 2>/dev/null) ]]; then
        version=v2.2.3 sdl=libsdl3-dev
    else
        version=v1.7.10 sdl=libsdl2-dev
    fi
    # The build folder is under /tmp, which the next reboot clears.
    apt-get install -y git gcc make pkg-config libserialport-dev "$sdl" &&
        dir=$(mktemp -d) &&
        git clone --depth 1 --branch "$version" https://github.com/laamaa/m8c.git "$dir" &&
        make -C "$dir" && make -C "$dir" install || return 1
    echo "m8c was not installed before; $version is now installed."
}

# The GPIO library's package differs: Pi 5 and newer images use rpi-lgpio.
gpio_package() {
    if dpkg -s python3-rpi-lgpio >/dev/null 2>&1 || [[ $MODEL == *"Pi 5"* ]]; then
        echo python3-rpi-lgpio
    else
        echo python3-rpi.gpio
    fi
}

# --- boot settings (config.txt and cmdline.txt)

# boot_file config.txt|cmdline.txt   -> full path (it moved in Bookworm)
boot_file() {
    if [[ -f /boot/firmware/$1 ]]; then echo "/boot/firmware/$1"; else echo "/boot/$1"; fi
}

# Keep a copy of the file as it was before this installer first changed it.
backup_boot_file() {
    [[ -f $1 ]] || die "$1 not found"
    [[ -f $1.m8crt-backup ]] && return
    cp "$1" "$1.m8crt-backup" || die "could not back up $1"
    echo "Saved the original $1 as $1.m8crt-backup"
}

# set_boot_option "line" "comment"
# Adds a line to config.txt unless it is already active for every Pi model.
set_boot_option() {
    local line=$1 key=${1%%=*} cfg
    cfg=$(boot_file config.txt)
    if WANTED=$line awk '
            { sub(/[ \t\r]+$/, "") }
            /^\[/ { section = $0 }
            $0 == ENVIRON["WANTED"] && (section == "" || section == "[all]") { found = 1 }
            END { exit !found }' "$cfg"; then
        return
    fi
    backup_boot_file "$cfg"
    # Overlays add up; for anything else, switch off a conflicting old value.
    if [[ $key != dtoverlay ]]; then
        sed -i "s/^$key=/#&/" "$cfg" || die "could not write $cfg"
    fi
    printf '\n# m8CRT: %s\n[all]\n%s\n' "$2" "$line" >>"$cfg" || die "could not write $cfg"
}

enable_peripheral_mode() {
    set_boot_option "dtoverlay=dwc2,dr_mode=peripheral" "USB-C port acts as a device for the host computer"
}

# These have no composite output at all.
has_composite() {
    [[ ! $MODEL =~ (Pi\ 400|Pi\ 500|Compute\ Module\ 5) ]]
}

install_composite() {
    local cfg cmdline args major minor
    cfg=$(boot_file config.txt)
    cmdline=$(boot_file cmdline.txt)
    backup_boot_file "$cfg"

    # Pi 4 keeps composite off unless told otherwise, and 4K rules it out.
    set_boot_option "enable_tvout=1" "composite video output"
    sed -i 's/^hdmi_enable_4kp60=/#&/' "$cfg"

    if grep -qE '^dtoverlay=vc4-kms-v3d(-pi[45])?(,|[[:space:]]*$)' "$cfg"; then
        # Standard (KMS) video driver: the kernel controls composite.
        sed -i -E '/^dtoverlay=vc4-kms-v3d(-pi[45])?(,|[[:space:]]*$)/ {
            /,composite(,|=|[[:space:]]*$)/! s/[[:space:]]*$/,composite/
        }' "$cfg" || die "could not write $cfg"

        # The "e" forces the output on. Composite can't tell if a TV is
        # connected, and m8c and the desktop skip screens that aren't.
        IFS=.- read -r major minor _ < <(uname -r)
        if ((major > 6 || (major == 6 && minor >= 3))); then
            case $TV_STANDARD in
                PAL) args="video=Composite-1:720x576@50ie,tv_mode=PAL" ;;
                *)   args="video=Composite-1:720x480@60ie,tv_mode=$TV_STANDARD" ;;
            esac
        else
            args="video=Composite-1:e vc4.tv_norm=$TV_STANDARD"
        fi
        # cmdline.txt must stay a single line.
        backup_boot_file "$cmdline"
        sed -i -E '1 {
            s/(^|[[:space:]]+)(video=Composite-|vc4\.tv_norm=)[^[:space:]]*//g
            s/[[:space:]]*$//
            s/$/ '"$args"'/
        }' "$cmdline" || die "could not write $cmdline"
    else
        # Older firmware-controlled video (Buster, or KMS turned off).
        case $TV_STANDARD in
            NTSC)   args=0 ;;
            NTSC-J) args=1 ;;
            PAL)    args=2 ;;
            PAL-M)  args=3 ;;
        esac
        set_boot_option "sdtv_mode=$args" "TV standard: $TV_STANDARD"
        sed -i 's/^hdmi_force_hotplug=/#&/' "$cfg"
        set_boot_option "hdmi_ignore_hotplug=1" "use composite even if HDMI is connected"
    fi
}

write_config() {
    mkdir -p "$CONF" "$LIB" || die "could not create $CONF and $LIB"
    cat >"$CONF/config" <<EOF || die "could not write $CONF/config"
# Written by the m8CRT installer. Run it again to change these.

# USB gadget: channels sent to the host, channels received from it, MIDI on/off
HOST_OUT_CHANNELS=$HOST_OUT_CHANNELS
HOST_IN_CHANNELS=$HOST_IN_CHANNELS
HOST_MIDI=$HOST_MIDI

# Audio: interface the M8 plays to, and source played into the M8 (empty = off)
LOCAL_OUT_DEVICE=$LOCAL_OUT_DEVICE
M8_IN_DEVICE=$M8_IN_DEVICE

# BCM pins that short to ground (empty = not used)
MUTE_PIN=$MUTE_PIN
REBOOT_PIN=$REBOOT_PIN
EOF
    : >"$CONF/midi-from"
    : >"$CONF/midi-to"
    if ((${#MIDI_FROM[@]})); then printf '%s\n' "${MIDI_FROM[@]}" >"$CONF/midi-from"; fi
    if ((${#MIDI_TO[@]})); then printf '%s\n' "${MIDI_TO[@]}" >"$CONF/midi-to"; fi
}

install_gadget() {
    cat >"$LIB/usb-gadget.sh" <<'EOF' || die "could not write the gadget script"
#!/bin/bash
# Makes the Pi appear to a host computer as a USB audio and/or MIDI device.
set -e
. /etc/m8crt/config

G=/sys/kernel/config/usb_gadget/m8crt

modprobe libcomposite
if ! mountpoint -q /sys/kernel/config; then
    mount -t configfs none /sys/kernel/config
fi

# If already set up, leave the working gadget alone.
if [ -d "$G" ]; then
    if [ -n "$(cat "$G/UDC")" ]; then
        echo "Gadget already running; leaving it unchanged."
        exit 0
    fi
    echo "An earlier attempt left $G half finished. Reboot to clear it."
    exit 1
fi

# Wait for the USB device controller (fe980000.usb on a Pi 4).
for _ in $(seq 1 20); do
    UDC=$(ls /sys/class/udc | head -n 1)
    [ -n "$UDC" ] && break
    sleep 1
done
if [ -z "$UDC" ]; then
    echo "No USB device controller. Is dtoverlay=dwc2,dr_mode=peripheral in config.txt?"
    exit 1
fi

mkdir "$G"
cd "$G"

echo 0x1d6b > idVendor
echo 0x0104 > idProduct
echo 0x0100 > bcdUSB

# A different revision per layout stops hosts reusing a cached old layout.
rev=$((0x0100 + HOST_MIDI * 4))
if [ "$HOST_OUT_CHANNELS" -gt 2 ]; then rev=$((rev + 1)); fi
if [ "$HOST_IN_CHANNELS" -gt 0 ]; then rev=$((rev + 2)); fi
printf '0x%04x\n' "$rev" > bcdDevice

mkdir -p strings/0x409
echo "0001" > strings/0x409/serialnumber
echo "Dirtywave" > strings/0x409/manufacturer
echo "M8 USB Router" > strings/0x409/product

mkdir -p configs/c.1/strings/0x409
echo "M8 Router" > configs/c.1/strings/0x409/configuration
echo 250 > configs/c.1/MaxPower

have_audio=0
if [ $((HOST_OUT_CHANNELS + HOST_IN_CHANNELS)) -gt 0 ]; then
    have_audio=1
    F=functions/uac2.usb0
    mkdir "$F"
    # c_ = host to Pi, p_ = Pi to host. Masks have one bit per channel.
    echo $(((1 << HOST_IN_CHANNELS) - 1)) > "$F/c_chmask"
    echo 44100 > "$F/c_srate"
    echo 3 > "$F/c_ssize"
    echo $(((1 << HOST_OUT_CHANNELS) - 1)) > "$F/p_chmask"
    echo 44100 > "$F/p_srate"
    echo 3 > "$F/p_ssize"
    ln -s "$F" configs/c.1/uac2.usb0
fi

if [ "$HOST_MIDI" = 1 ]; then
    mkdir functions/midi.usb0
    ln -s functions/midi.usb0 configs/c.1/midi.usb0
    if [ "$have_audio" = 1 ]; then
        # Marks a multi-function device, which Windows needs to split them.
        echo 0xEF > bDeviceClass
        echo 0x02 > bDeviceSubClass
        echo 0x01 > bDeviceProtocol
    fi
fi

echo "$UDC" > UDC
echo "USB gadget configured on $UDC."
EOF

    cat >"$UNITS/m8crt-usb-gadget.service" <<EOF || die "could not write the gadget service"
[Unit]
Description=m8CRT USB gadget (audio/MIDI to host computer)
After=systemd-modules-load.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash $LIB/usb-gadget.sh

[Install]
WantedBy=multi-user.target
EOF
    enable_peripheral_mode
    enable_service m8crt-usb-gadget
}

install_audio() {
    cat >"$LIB/audio-router.py" <<'EOF' || die "could not write the audio router"
#!/usr/bin/env python3
"""
M8 audio router. Settings come from /etc/m8crt/config.

Possible routes, all independent of each other:
  M8 -> host computer (USB gadget, stereo or 24 channels)
  M8 channels 1-2 -> local interface (muted while MUTE_PIN is grounded)
  host computer or local interface -> M8

Producers never block: a slow or stalled output drops its own oldest chunk, so
it can't disturb the others. Every input and output restarts on its own, so
devices can be unplugged and reconnected.
"""
import fcntl
import logging
import os
import queue
import subprocess
import sys
import threading
import time

import numpy as np

HOST_OUT_CHANNELS = int(os.environ.get("HOST_OUT_CHANNELS") or 0)
LOCAL_OUT_DEVICE = os.environ.get("LOCAL_OUT_DEVICE", "")
M8_IN_DEVICE = os.environ.get("M8_IN_DEVICE", "")
MUTE_PIN = os.environ.get("MUTE_PIN", "")

M8 = "plughw:CARD=M8,DEV=0"
GADGET = "hw:CARD=UAC2Gadget,DEV=0"

RATE = 44100
FORMAT = "S24_3LE"            # packed 24-bit; ALSA converts for other hardware
SAMPLE = 3                    # bytes per sample
PERIOD = 256                  # frames per ALSA period
BUFFER = 512                  # frames per ALSA buffer (11.6 ms)
QUEUE_DEPTH = 2               # chunks per output queue (2 x 5.8 ms)

# Linux pipes hold 64 KB by default, which is up to ~250 ms of stereo audio.
PIPE_BYTES = 4096
F_SETPIPE_SZ = 1031

# Real-time scheduling so small buffers don't underrun under load.
ALSA_RT_PRIORITY = 70
ROUTER_RT_PRIORITY = 60

STATS_EVERY = 60.0            # seconds between drop summaries
HEALTHY_AFTER = 30.0          # seconds of running that clear the failure count

logging.basicConfig(stream=sys.stdout, level=logging.INFO,
                    format="%(levelname)s %(message)s")

SILENCE = bytes(PERIOD * 2 * SAMPLE)


# ---------------------------------------------------------------- processes

def alsa_cmd(tool, device, channels):
    return [
        "chrt", "-f", str(ALSA_RT_PRIORITY),
        tool, "-D", device,
        "-t", "raw", "-f", FORMAT,
        "-r", str(RATE), "-c", str(channels),
        f"--period-size={PERIOD}", f"--buffer-size={BUFFER}",
    ]


def start(cmd, name, quiet):
    is_play = "aplay" in cmd
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE if is_play else subprocess.DEVNULL,
        stdout=subprocess.DEVNULL if is_play else subprocess.PIPE,
        stderr=subprocess.PIPE,
        bufsize=0,
    )
    pipe = proc.stdin if is_play else proc.stdout
    try:
        fcntl.fcntl(pipe.fileno(), F_SETPIPE_SZ, PIPE_BYTES)
    except OSError as exc:
        logging.warning("%s: could not shrink pipe buffer: %s", name, exc)
    threading.Thread(target=drain_stderr, args=(name, proc, quiet),
                     daemon=True).start()
    if not quiet:
        logging.info("%s started: %s", name, " ".join(cmd))
    return proc


def drain_stderr(name, proc, quiet):
    """Keep stderr empty and log ALSA messages such as underrun/overrun."""
    n = 0
    for raw in iter(proc.stderr.readline, b""):
        line = raw.decode(errors="replace").strip()
        if not line or line.startswith(("Playing raw", "Recording raw")):
            continue
        n += 1
        if not quiet and (n <= 10 or n % 200 == 0):
            logging.warning("%s ALSA: %s (#%d)", name, line, n)


def stop_proc(proc):
    if proc is None:
        return
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
    for pipe in (proc.stdin, proc.stdout):
        if pipe:
            pipe.close()


def read_exact(stream, size):
    data = bytearray()
    while len(data) < size:
        part = stream.read(size - len(data))
        if not part:
            return None
        data.extend(part)
    return bytes(data)


def write_all(stream, data):
    view = memoryview(data)
    while view:
        written = stream.write(view)
        if not written:
            raise BrokenPipeError("output closed")
        view = view[written:]


# ------------------------------------------------------------------- routes

class Route:
    """One ALSA process with its own thread, restarted whenever it stops."""

    def __init__(self, name, cmd):
        self.name = name
        self.cmd = cmd

    def start(self):
        threading.Thread(target=self._run, name=self.name, daemon=True).start()

    def _run(self):
        failures = 0
        while True:
            proc = None
            began = time.monotonic()
            try:
                proc = start(self.cmd, self.name, quiet=failures > 2)
                self.pump(proc)
            except Exception as exc:
                if time.monotonic() - began > HEALTHY_AFTER:
                    failures = 0
                failures += 1
                if failures <= 3 or failures % 300 == 0:
                    logging.warning("%s stopped (%s); retrying (failure #%d)",
                                    self.name, exc, failures)
            finally:
                stop_proc(proc)
            time.sleep(1)


class Sink(Route):
    """A playback route with its own queue."""

    def __init__(self, name, cmd, transform=None):
        super().__init__(name, cmd)
        self.transform = transform
        self.queue = queue.Queue(maxsize=QUEUE_DEPTH)
        self.drops = 0

    def offer(self, data):
        """Queue a chunk without ever blocking. If full, drop the oldest."""
        try:
            self.queue.put_nowait(data)
            return
        except queue.Full:
            pass
        try:
            self.queue.get_nowait()
        except queue.Empty:
            pass
        self.drops += 1
        try:
            self.queue.put_nowait(data)
        except queue.Full:
            pass

    def pump(self, proc):
        # Discard anything that piled up while the output was down.
        while True:
            try:
                self.queue.get_nowait()
            except queue.Empty:
                break
        while True:
            try:
                data = self.queue.get(timeout=0.2)
            except queue.Empty:
                if proc.poll() is not None:
                    raise RuntimeError("aplay exited")
                continue
            if self.transform:
                data = self.transform(data)
            write_all(proc.stdin, data)


class Source(Route):
    """A capture route that hands each chunk to a function."""

    def __init__(self, name, cmd, channels, deliver):
        super().__init__(name, cmd)
        self.size = PERIOD * channels * SAMPLE
        self.deliver = deliver

    def pump(self, proc):
        while True:
            data = read_exact(proc.stdout, self.size)
            if data is None:
                raise RuntimeError("arecord exited")
            self.deliver(data)


def first_two_channels(data, channels):
    if channels == 2:
        return data
    frames = np.frombuffer(data, dtype=np.uint8).reshape(-1, channels * SAMPLE)
    return frames[:, :2 * SAMPLE].tobytes()


def make_mute_switch(pin):
    """Returns a transform that silences audio while the pin is grounded."""
    import RPi.GPIO as GPIO
    GPIO.setwarnings(False)
    GPIO.setmode(GPIO.BCM)
    GPIO.setup(pin, GPIO.IN, pull_up_down=GPIO.PUD_UP)
    last = None

    def transform(data):
        nonlocal last
        on = GPIO.input(pin) == GPIO.HIGH
        if on != last:
            last = on
            logging.info("Switch GPIO%d %s: local output %s", pin,
                         "open" if on else "grounded", "ON" if on else "MUTED")
        return data if on else SILENCE

    return transform


def main():
    try:
        # Threads started afterwards inherit this policy.
        os.sched_setscheduler(0, os.SCHED_FIFO,
                              os.sched_param(ROUTER_RT_PRIORITY))
    except OSError as exc:
        logging.warning("Real-time scheduling unavailable: %s", exc)

    routes = []
    host = local = m8_play = None

    if HOST_OUT_CHANNELS:
        host = Sink("M8 to host",
                    alsa_cmd("aplay", GADGET, HOST_OUT_CHANNELS))
        routes.append(host)
    if LOCAL_OUT_DEVICE:
        local = Sink("M8 to local interface",
                     alsa_cmd("aplay", LOCAL_OUT_DEVICE, 2),
                     make_mute_switch(int(MUTE_PIN)) if MUTE_PIN else None)
        routes.append(local)

    if host or local:
        channels = max(HOST_OUT_CHANNELS, 2)

        def from_m8(data):
            if host:
                host.offer(data)
            if local:
                local.offer(first_two_channels(data, channels))

        routes.append(Source("M8 capture", alsa_cmd("arecord", M8, channels),
                             channels, from_m8))

    if M8_IN_DEVICE:
        device = GADGET if M8_IN_DEVICE == "host" else M8_IN_DEVICE
        m8_play = Sink("Input to M8", alsa_cmd("aplay", M8, 2))
        routes.append(m8_play)
        routes.append(Source("Input capture", alsa_cmd("arecord", device, 2),
                             2, m8_play.offer))

    if not routes:
        logging.error("No audio routes configured")
        return
    for route in routes:
        route.start()

    # The host output is left out: it always drops while nothing is recording.
    while True:
        time.sleep(STATS_EVERY)
        for sink in (local, m8_play):
            if sink and sink.drops:
                logging.warning("%s dropped %d chunks in the last %.0f s",
                                sink.name, sink.drops, STATS_EVERY)
                sink.drops = 0


if __name__ == "__main__":
    main()
EOF

    cat >"$UNITS/m8crt-audio-router.service" <<EOF || die "could not write the audio service"
[Unit]
Description=m8CRT audio router
After=sound.target m8crt-usb-gadget.service

[Service]
EnvironmentFile=$CONF/config
ExecStart=/usr/bin/python3 $LIB/audio-router.py
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

    # The router opens these cards directly, so stop the desktop's sound server
    # (PulseAudio or PipeWire) from claiming them first.
    local dev id
    for dev in CARD=M8 CARD=UAC2Gadget "$LOCAL_OUT_DEVICE" "$M8_IN_DEVICE"; do
        [[ $dev == *CARD=* ]] || continue
        id=${dev#*CARD=}
        id=${id%%,*}
        printf 'SUBSYSTEM=="sound", KERNEL=="card*", ATTR{id}=="%s", ENV{PULSE_IGNORE}="1", ENV{ACP_IGNORE}="1"\n' "$id"
    done | sort -u >"$UDEV_RULE"
    enable_service m8crt-audio-router
}

install_midi() {
    cat >"$LIB/midi-router.sh" <<'EOF' || die "could not write the MIDI router"
#!/bin/bash
# Keeps MIDI devices connected to and from the M8, including after replugging.
# Devices are listed in /etc/m8crt/midi-from and midi-to as "name<TAB>port".
set -u

mapfile -t FROM < /etc/m8crt/midi-from
mapfile -t TO < /etc/m8crt/midi-to
declare -A LAST

# find_port -i|-o "client name" [port]   -> client:port
# -i searches ports that send MIDI, -o ports that receive it.
# The M8 also matches longer names that start with "M8 ".
find_port() {
    aconnect "$1" 2>/dev/null | WANTED="$2" PORT="${3:-}" awk '
        BEGIN { wanted = ENVIRON["WANTED"]; port = ENVIRON["PORT"] }
        /^client [0-9]+: / {
            client = $2
            sub(/:$/, "", client)
            name = $0
            sub(/^client [0-9]+: \047/, "", name)
            sub(/\047 \[type=.*$/, "", name)
            matched = (name == wanted || (wanted == "M8" && index(name, "M8 ") == 1))
            next
        }
        matched && !found && /^ +[0-9]+ / && (port == "" || $1 == port) {
            print client ":" $1
            found = 1
        }'
}

# Log a route's state only when it changes.
note() {
    if [[ ${LAST[$1]:-} != "$2" ]]; then
        LAST[$1]=$2
        echo "$1: $2"
    fi
}

link() {
    local label=$1 src=$2 dst=$3 err
    if [[ -z $src || -z $dst ]]; then
        note "$label" "waiting for device"
    elif err=$(LC_ALL=C aconnect "$src" "$dst" 2>&1) || [[ $err == *"already subscribed"* ]]; then
        note "$label" "connected ($src -> $dst)"
    else
        note "$label" "failed: $err"
    fi
}

while true; do
    m8_out=$(find_port -i M8)
    m8_in=$(find_port -o M8)
    for entry in "${FROM[@]}"; do
        IFS=$'\t' read -r name port <<< "$entry"
        link "$name to M8" "$(find_port -i "$name" "$port")" "$m8_in"
    done
    for entry in "${TO[@]}"; do
        IFS=$'\t' read -r name port <<< "$entry"
        link "M8 to $name" "$m8_out" "$(find_port -o "$name" "$port")"
    done
    sleep 2
done
EOF

    cat >"$UNITS/m8crt-midi-router.service" <<EOF || die "could not write the MIDI service"
[Unit]
Description=m8CRT MIDI router
After=sound.target m8crt-usb-gadget.service

[Service]
ExecStartPre=-/sbin/modprobe snd-seq
ExecStart=/bin/bash $LIB/midi-router.sh
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
    enable_service m8crt-midi-router
}

install_reboot() {
    cat >"$LIB/reboot-button.sh" <<'EOF' || die "could not write the reboot script"
#!/bin/bash
# Reboot the Pi when the button between REBOOT_PIN and GND is held for 3 s.
#
# - Uses the Pi's internal pull-up: released = HIGH, pressed = LOW.
# - The button must be seen released once after startup before it can trigger,
#   so a stuck or held button can't cause a reboot loop.
. /etc/m8crt/config

PIN=$REBOOT_PIN
HOLD_SECONDS=3
POLL=0.1

# Pick whichever GPIO tool this Raspberry Pi OS has.
if command -v raspi-gpio >/dev/null 2>&1; then
    GPIO_TOOL=raspi-gpio
elif command -v pinctrl >/dev/null 2>&1; then
    GPIO_TOOL=pinctrl
else
    echo "Neither raspi-gpio nor pinctrl found; install raspi-gpio"
    exit 1
fi

# Configure the pin as an input with pull-up (same syntax for both tools).
"$GPIO_TOOL" set "$PIN" ip pu

pressed() {
    local out
    out=$("$GPIO_TOOL" get "$PIN")
    case "$GPIO_TOOL" in
        raspi-gpio) [[ $out == *"level=0"* ]] ;;
        pinctrl)    [[ $out == *"| lo"* ]] ;;
    esac
}

echo "Watching GPIO$PIN ($GPIO_TOOL); hold ${HOLD_SECONDS}s to reboot"

needed=$(awk "BEGIN { printf \"%d\", $HOLD_SECONDS / $POLL }")
armed=0
held=0

while true; do
    if pressed; then
        if ((armed)); then
            held=$((held + 1))
            if ((held >= needed)); then
                echo "Held ${HOLD_SECONDS}s: rebooting"
                sync
                systemctl reboot
                exit 0
            fi
        fi
    else
        held=0
        armed=1
    fi
    sleep "$POLL"
done
EOF

    cat >"$UNITS/m8crt-reboot-button.service" <<EOF || die "could not write the reboot service"
[Unit]
Description=m8CRT reboot button

[Service]
ExecStart=/bin/bash $LIB/reboot-button.sh
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    enable_service m8crt-reboot-button
}

# Which display m8c will use at boot. Two programs can't both own the screen,
# so m8c opens inside the desktop if there is one, or takes over the console.
boots_to_desktop() {
    [[ $(systemctl get-default 2>/dev/null) == graphical.target ]] &&
        systemctl cat display-manager.service >/dev/null 2>&1
}

install_m8c_service() {
    local user=${TARGET_USER:-root} m8c groups="" g
    m8c=$(command -v m8c)
    # USB serial, screen, keyboard and gamepad access, where the group exists.
    for g in dialout video render input tty; do
        if getent group "$g" >/dev/null; then groups+="$g "; fi
    done
    remove_service m8crt-m8c        # clears links if the display type changed

    if boots_to_desktop; then
        cat >"$LIB/m8c-desktop.sh" <<'EOF' || die "could not write the m8c script"
#!/bin/bash
# Waits for the logged-in desktop, then opens m8c in it.
M8C=$1
export XDG_RUNTIME_DIR=/run/user/$(id -u)

for _ in $(seq 1 120); do
    for socket in "$XDG_RUNTIME_DIR"/wayland-*; do
        if [ -S "$socket" ]; then
            export WAYLAND_DISPLAY=${socket##*/}
            # SDL2 and SDL3 use different names for this setting.
            export SDL_VIDEODRIVER=wayland SDL_VIDEO_DRIVER=wayland
            exec "$M8C"
        fi
    done
    if [ -S /tmp/.X11-unix/X0 ] && [ -f "$HOME/.Xauthority" ]; then
        export DISPLAY=:0 XAUTHORITY="$HOME/.Xauthority"
        exec "$M8C"
    fi
    sleep 1
done
echo "No desktop session found. Is desktop auto-login turned on?"
exit 1
EOF
        cat >"$UNITS/m8crt-m8c.service" <<EOF || die "could not write the m8c service"
[Unit]
Description=m8CRT display (m8c, in the desktop)
After=display-manager.service
StartLimitIntervalSec=0

[Service]
User=$user
Group=audio
SupplementaryGroups=$groups
ExecStart=/bin/bash $LIB/m8c-desktop.sh $m8c
Restart=on-failure
RestartSec=3

[Install]
WantedBy=graphical.target
EOF
    else
        cat >"$UNITS/m8crt-m8c.service" <<EOF || die "could not write the m8c service"
[Unit]
Description=m8CRT display (m8c, full screen on the console)
After=systemd-user-sessions.service getty@tty1.service
Conflicts=getty@tty1.service
StartLimitIntervalSec=0

[Service]
User=$user
Group=audio
SupplementaryGroups=$groups
# Own the first console, so key presses don't also reach a login prompt.
PAMName=login
TTYPath=/dev/tty1
TTYReset=yes
TTYVHangup=yes
StandardInput=tty
StandardOutput=journal
ExecStart=$m8c
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    fi
    enable_service m8crt-m8c
}

# ------------------------------------------------------------- OS and packages

echo "=== m8CRT setup ==="
echo

printf '\033[1;91m'          # bold bright red
cat <<'EOF'

######################################################################

 #   #   ###   ####   #   #  #####  #   #   ####  #
 #   #  #   #  #   #  ##  #    #    ##  #  #      #
 # # #  #####  ####   # # #    #    # # #  #  ##  #
 ## ##  #   #  #  #   #  ##    #    #  ##  #   #
 #   #  #   #  #   #  #   #  #####  #   #   ####  #

   ENABLE SSH BEFORE YOU CONTINUE!

   HDMI WILL BE DISABLED when composite video is turned on.
   If the CRT shows no picture, SSH is the only way back in.

   To enable SSH, stop here and run:

       sudo raspi-config nonint do_ssh 0

   Then check that you can log in from another computer.

######################################################################

EOF
printf '\033[0m'
ask "Press Enter once SSH is working, or Ctrl+C to stop."
echo

MODEL=$(tr -d '\0' 2>/dev/null </proc/device-tree/model)
[[ $MODEL == *"Raspberry Pi"* ]] || die "this doesn't look like a Raspberry Pi."

OS_NUMBER=$(. "$OS_RELEASE" && echo "${VERSION_ID:-}")
OS_CODENAME=$(. "$OS_RELEASE" && echo "${VERSION_CODENAME:-unknown}")
OS_NAME=${OS_CODENAME^}

case $OS_CODENAME in
    bookworm|trixie)
        echo "You're running $OS_NAME, which means native analog output is disabled. This means the onboard 3.5mm TRRS jack likely won't work for direct analog display output to a CRT. This installer will offer to turn it on, but that is less tested than on Bullseye."
        confirm_understood
        ;;
    bullseye)
        echo "You're running Bullseye, the recommended version for this project."
        ;;
    *)
        if [[ $OS_NUMBER =~ ^[0-9]+$ ]] && ((OS_NUMBER < 11)); then
            echo "You're running $OS_NAME, which is older than Bullseye and not tested with this project."
        else
            echo "You're running $OS_NAME, which this installer doesn't recognise and is not tested with this project."
        fi
        confirm_understood
        ;;
esac

echo
echo "Installing and updating packages..."
apt-get update || die "apt could not update its package lists. Check the network connection."
apt-get install -y alsa-utils python3-numpy "$(gpio_package)" || die "package installation failed."

echo
if ! install_m8c; then
    warn "m8c could not be installed (see the messages above)."
    ask_yn "Continue setting up routing without it?" || exit 1
fi
if [[ -n $TARGET_USER ]]; then
    usermod -aG dialout "$TARGET_USER" && echo "$TARGET_USER can now access the M8 over USB (dialout group)."
fi

# ------------------------------------------------------------------ questions

NEED_GADGET=0
HOST_OUT_CHANNELS=0
HOST_IN_CHANNELS=0
HOST_MIDI=0
LOCAL_OUT_DEVICE=
M8_IN_DEVICE=
MUTE_PIN=
REBOOT_PIN=
TV_STANDARD=
START_M8C=0
MIDI_FROM=()
MIDI_TO=()

modprobe snd-seq 2>/dev/null
echo
echo "Connect the audio and MIDI devices you want to use before answering."

choose "Do you want the Pi to route audio *FROM* the M8 to a host computer, local interface, both, or neither?" \
    "Host computer (will establish USB Gadget service)" \
    "Local interface" \
    "Both (will establish USB Gadget service)" \
    "Don't route audio from M8"
out=$CHOICE

if ((out == 1 || out == 3)); then
    NEED_GADGET=1
    choose "Should the gadget operate as a multichannel or stereo interface?" \
        "Multichannel (24 channels; the M8's USB audio must be set to multichannel)" \
        "Stereo (main mix only)"
    if ((CHOICE == 1)); then HOST_OUT_CHANNELS=24; else HOST_OUT_CHANNELS=2; fi
fi
if ((out == 2 || out == 3)); then
    pick_audio "Which interface should play the M8's audio?" aplay
    LOCAL_OUT_DEVICE=$PICKED
fi

echo
if ask_yn "Do you want to route audio *INTO* the M8?"; then
    pick_audio "Where does the audio come from?" arecord host
    M8_IN_DEVICE=$PICKED
    if [[ $M8_IN_DEVICE == host ]]; then
        HOST_IN_CHANNELS=2
        NEED_GADGET=1
    fi
fi

echo
if ask_yn "Do you want to route MIDI to/from the M8?"; then
    pick_midi "Where do you want to route MIDI *from*, into the M8? (choose all that apply)" -i
    MIDI_FROM=("${PICKS[@]}")
    if [[ " ${MIDI_FROM[*]}" == *" f_midi$TAB"* ]]; then HOST_MIDI=1 NEED_GADGET=1; fi

    pick_midi "Where do you want to route MIDI *to*, out of the M8? (choose all that apply)" -o
    MIDI_TO=("${PICKS[@]}")
    if [[ " ${MIDI_TO[*]}" == *" f_midi$TAB"* ]]; then HOST_MIDI=1 NEED_GADGET=1; fi
fi

echo
if ask_yn "Do you want to set up a physical reboot switch? (hold for 3 seconds to reboot)"; then
    ask_pin "What GPIO pin does the reboot switch short to ground?"
    REBOOT_PIN=$PIN
fi

# The switch mutes the local interface, so it only makes sense with one.
if [[ -n $LOCAL_OUT_DEVICE ]]; then
    echo
    echo "A switch can turn the M8 master track on your local interface on or off."
    echo "This allows you to hear the M8 when not connected to a host computer."
    echo "Switch open = on; switch shorted to ground = muted."
    if ask_yn "Would you like to set up this switch?"; then
        ask_pin "What GPIO pin does the routing switch short to ground?"
        MUTE_PIN=$PIN
    fi
fi

if has_composite; then
    echo
    echo "Composite video sends the picture to a CRT television."
    [[ $MODEL == *"Pi 5"* ]] || echo "It turns HDMI off, so make sure you can reach this Pi over SSH in case the picture doesn't appear."
    if ask_yn "Do you want to set up composite video output? (n = leave video settings as they are)"; then
        choose "Which TV standard does your television use?" \
            "NTSC (North America, most of Latin America, South Korea, Taiwan)" \
            "NTSC-J (Japan)" \
            "PAL (Europe, Australia, most of Asia and Africa)" \
            "PAL-M (Brazil)"
        standards=(NTSC NTSC-J PAL PAL-M)
        TV_STANDARD=${standards[CHOICE - 1]}
    fi
else
    echo
    echo "$MODEL has no composite output, so composite video can't be set up."
fi

if command -v m8c >/dev/null; then
    echo
    if ask_yn "Do you want m8c to start on boot?"; then
        START_M8C=1
        if boots_to_desktop; then
            echo "This Pi starts to the desktop, so m8c will open there. Desktop auto-login must be on."
        else
            echo "m8c will take over the main screen in place of the login prompt. You can still log in over SSH or with Ctrl+Alt+F2."
        fi
    fi
fi

# -------------------------------------------------------------------- install

echo
write_config

if ((NEED_GADGET)); then
    case $MODEL in
        *"Pi 4"*|*"Pi 5"*|*Zero*|*"3 Model A"*|*Compute*) ;;
        *) warn "$MODEL may not support USB gadget mode, which the host computer routes need." ;;
    esac
    for g in /sys/kernel/config/usb_gadget/*/; do
        [[ -d $g && $g != */m8crt/ ]] &&
            warn "another USB gadget ($(basename "$g")) is set up on this Pi. Disable the service that creates it, or this one can't start."
    done
    install_gadget
    echo "USB Gadget service established"
else
    remove_service m8crt-usb-gadget
fi

if ((HOST_OUT_CHANNELS)) || [[ -n $LOCAL_OUT_DEVICE || -n $M8_IN_DEVICE ]]; then
    install_audio
    echo "Audio routing service established"
else
    remove_service m8crt-audio-router
    rm -f /etc/udev/rules.d/89-m8crt.rules
fi

if ((${#MIDI_FROM[@]} + ${#MIDI_TO[@]})); then
    install_midi
    echo "MIDI routing established"
else
    remove_service m8crt-midi-router
fi

if [[ -n $REBOOT_PIN ]]; then
    install_reboot
    echo "Reboot service established"
else
    remove_service m8crt-reboot-button
fi

if [[ -n $TV_STANDARD ]]; then
    install_composite
    echo "Composite video output established ($TV_STANDARD)"
fi

if ((START_M8C)); then
    install_m8c_service
    echo "m8c startup service established"
else
    remove_service m8crt-m8c
fi
systemctl daemon-reload

echo
if ask_yn "Reboot is required to ensure the tools work. Reboot now?"; then
    systemctl reboot
else
    echo "Reboot later with: sudo reboot"
fi

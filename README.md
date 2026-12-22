# m8CRT

Turn a Raspberry Pi into a CRT display and audio/MIDI router for the [Dirtywave m8](https://dirtywave.com/).

![M8 song view on a Sony CRT, next to a computer running a DAW](img/preview.png)

The Pi connects to the M8 over USB and can:

- show the m8's screen on a CRT television over composite video, using [m8c](https://github.com/laamaa/m8c)
- send the m8's audio to a computer (stereo or 24-channel multitrack), a local audio interface, or both
- send audio from a computer or audio interface into the m8
- route MIDI between the m8, a computer and other USB MIDI devices
- use physical switches to reboot the Pi or mute the local audio output

One script, `m8CRT-Install.sh`, asks what you want and sets it up.

> **Status:** the installer has only been tested against simulated devices so far, not on a real Pi. Use a spare SD card or back yours up first.

## What you need

- **Raspberry Pi 4** (recommended). See [other models](#other-pi-models).
- **Raspberry Pi OS Bullseye** (recommended). Bookworm and Trixie will work, but analog video output is deprecated.
- **Dirtywave M8**, connected to one of the Pi's USB-A ports.
- **CRT television** with a composite input.
- **3.5mm TRRS to RCA cable** wired for the Raspberry Pi (see below).
- **SSH access to the Pi.** Turning on composite video turns off HDMI on a Pi 4.
- Optional: a USB audio interface, USB MIDI devices, and switches for the GPIO pins if you want reboot or routing switch functionality.

### Video cable

These cables look alike but aren't all wired the same. The Pi needs this layout:

| Plug contact | Signal |
|---|---|
| Tip | Left audio |
| Ring 1 | Right audio |
| Ring 2 | Ground |
| Sleeve | Composite video |

Many camcorder cables swap ground and video, which gives no picture or a buzzing one.

### Connecting to a computer

Computer audio and MIDI use the Pi 4's **USB-C port**, which is also its power input. Connected this way, the computer powers the Pi and everything plugged into it, so use a port that can supply enough current. It is recommended to hardwire power to the Pi through GPIO so it's not lost upon disconnecting the host computer.

## Install

Plug in the M8 and any audio or MIDI devices you want to use, then run this on the Pi:

```bash
curl -fLO https://raw.githubusercontent.com/gluonced/m8CRT/main/m8CRT-Install.sh
bash m8CRT-Install.sh
```

The installer asks about each feature, then offers to reboot. If m8c isn't installed, it builds it, which can take a few minutes.

To change your answers later, run it again. Services you no longer want are removed.

For multitrack audio, set the M8's USB audio to multichannel in its own settings.

## Switches (OPTIONAL)

Wire each switch between a GPIO pin and a ground pin. The installer asks for **BCM GPIO numbers**, not physical pin positions.

| Switch | Type | What it does |
|---|---|---|
| Reboot | Momentary button | Hold for 3 seconds to reboot the Pi |
| Local audio | On/off switch | Open: M8 plays through the local interface. Closed: muted |

## What gets installed

| Service | Purpose |
|---|---|
| `m8crt-usb-gadget` | Makes the Pi appear to a computer as a USB audio/MIDI device |
| `m8crt-audio-router` | Routes audio |
| `m8crt-midi-router` | Connects MIDI devices, and reconnects them after unplugging |
| `m8crt-reboot-button` | Watches the reboot button |
| `m8crt-m8c` | Starts m8c on boot |

Only the services you ask for are created. Their scripts are in `/usr/local/lib/m8crt` and your answers are in `/etc/m8crt`.

While audio routing is installed, other desktop apps on the Pi can't use the M8 or the audio interfaces you chose, because the router needs them to itself.

## Troubleshooting

See which services are running:

```bash
systemctl list-units --all 'm8crt-*'
```

Read a service's log, for example the audio router's:

```bash
journalctl -u m8crt-audio-router -b
```

**No picture on the CRT.** Check that you're running Bullseye versus Trixie or Bookworm OS. Also check the 3.5mm adapter/cable wiring and CRT input. Rerun the installer to check the TV standard (NTSC or PAL).

**HDMI stopped working.** This is expected with composite video on. To undo it, connect over SSH and restore the original boot files. On Bookworm and Trixie, use `/boot/firmware/` instead of `/boot/`:

```bash
sudo cp /boot/config.txt.m8crt-backup /boot/config.txt
sudo cp /boot/cmdline.txt.m8crt-backup /boot/cmdline.txt
sudo reboot
```

This also undoes the USB-C setting for computer audio and MIDI. Rerun the installer if you need it.

**The computer doesn't see the Pi.** Use the Pi's USB-C port and a cable that carries data, not just power. Then check the `m8crt-usb-gadget` log.

**No audio.** Another program or service may be using the same device. This shows what has each one open:

```bash
sudo fuser -v /dev/snd/*
```

**m8c doesn't open on the desktop.** Turn on desktop auto-login in `sudo raspi-config`.

## Other Pi models

- **Pi 5 and Zero models:** composite video is only on solder pads or an unpopulated header.
- **Pi 400, Pi 500 and Compute Module 5:** no composite video.
- **Pi 3B and 3B+:** composite video works, but they can't act as a USB device, so host computer audio and MIDI aren't available.

## Credits

- [m8c](https://github.com/laamaa/m8c) by laamaa, which displays the m8's screen
- The [m8](https://dirtywave.com/) is made by Dirtywave. This project isn't affiliated with them.

## License

Copyright (c) 2026 gluonced. All rights reserved. See [LICENSE](LICENSE).

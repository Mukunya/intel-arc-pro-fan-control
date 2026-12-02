# Overclocking the Arc Pro B60/B70 on Linux

The stock `xe` driver exposes power (`power1_cap`) and frequency (`freq0/max_freq`)
controls, but **not** the GPU's voltage-frequency (VF) curve — so undervolting /
overvolting was impossible on Linux even though the hardware supports it exactly as
it does on Windows. This repo adds the missing piece: an `xe_gt_oc` patch that
exposes the VF curve, plus the `xe-gpu-oc` CLI on top of it.

## What it does

The GPU holds an **86-point voltage-frequency curve** — each point is a frequency
step whose value is the voltage (mV). Lowering the curve undervolts (cooler / more
efficient, or higher sustained clocks under a power cap); raising it gives headroom
for higher clocks.

The `xe_gt_oc` patch adds a sysfs attribute:

```
/sys/bus/pci/devices/<bdf>/tile0/gt0/oc/vf_curve      # read/write
```

- **read**: one `<index> <voltage_mV>` line per point
- **write**: one or more `<index> <voltage_mV>` lines; unlisted points keep their
  value; voltage is clamped to a safe 400–1200 mV window
- runs under a runtime-PM reference, so it works even while the GPU is autosuspended

### Why the stock driver lacks it

Writing the curve is a PCODE *transaction* — a `begin` command, 86 point writes, an
`end` — and stock `xe` never issues the `begin`, so PCODE rejects the point writes
outright. The vendor driver does issue it; this patch replicates that exact
sequence (see the patch commit message and `docs/EVIDENCE.md` for how it was
derived and verified). The LATE_BINDING capability and per-point reads are byte-for-byte
identical between Linux and Windows — the transaction was the only gap.

## Install

The VF-curve control needs the small `xe_gt_oc` kernel patch:

```bash
sudo bash scripts/apply_xeoc.sh      # builds + installs the OC-enabled xe.ko
sudo reboot                          # xe is in use; reboot to load it
```

This only *adds* one source file plus two one-line wires, so it composes cleanly
with the fan-control build (`apply_xefan.sh`) — run both for fan + OC.

## Use

```bash
sudo xe-gpu oc read              # dump the curve (index -> voltage mV) + memory speed
sudo xe-gpu oc offset -25        # undervolt every point by 25 mV
sudo xe-gpu oc offset 30         # overvolt (headroom for higher clocks)
sudo xe-gpu oc set 60 980        # set one point (index 60) to 980 mV
sudo xe-gpu oc mem 20000         # set VRAM (GDDR6) memory speed to 20 Gbps (Mbps)
sudo xe-gpu oc temp 95           # set the GPU temperature (throttle) limit to 95 °C
sudo xe-gpu oc reset             # restore the stock curve + memory speed + temp limit
```

The **temperature limit** (`.../gt0/oc/temp_limit`, °C, clamped 60–100) is the GPU's
thermal-throttle target — raise it to let the card run hotter before throttling (more
sustained clock under load), or lower it to keep it cooler/quieter. Same PCODE
mechanism as memory speed (LATE_BINDING domain `0x49`). Persisted + re-applied at boot.

### VRAM memory speed

The GDDR6 memory data rate is a separate knob (`.../gt0/oc/mem_speed`, in Mbps —
`19000` = 19 Gbps stock). It uses PCODE LATE_BINDING domain `0x17` (write
`0x5e/6/0x17` + commit `0x5e/8/0x17`), captured from the vendor driver the same way
as the VF curve. Raise it for more VRAM bandwidth:

```bash
sudo xe-gpu oc mem 20000         # 20 Gbps  (clamped 14000..24000 Mbps)
```

Memory OC can cause artifacts/instability if pushed too far — increase in small
steps and test. It persists and re-applies at boot like the voltage curve. (Note:
`xe` exposes no VRAM-clock telemetry, so verify a real gain with a memory-bandwidth
benchmark.)

The first change saves the stock curve to `/var/lib/xe-gpu-oc/stock-curve`, so
`reset` always brings you back. `offset` is **absolute from stock** (not cumulative),
so `offset -25` always means "stock minus 25 mV" no matter what's currently applied.

## Persistence across reboots

The GPU **forgets** the curve on every cold boot — the firmware re-provisions stock.
So your choice is saved to `/etc/xe-gpu-oc.conf` (`VOLTAGE_OFFSET=…`) and re-applied at
boot by a systemd unit:

```bash
sudo cp systemd/xe-gpu-oc.service /etc/systemd/system/
sudo cp systemd/etc/xe-gpu-oc.conf /etc/            # template (managed for you)
sudo systemctl daemon-reload
sudo systemctl enable --now xe-gpu-oc.service       # re-applies VOLTAGE_OFFSET at boot
```

Every `xe-gpu-oc offset` / `reset` (and the GUI's Apply/Reset) rewrites the config, so
whatever you last chose comes back automatically after a reboot. The GUI's Overclock tab
also reads the saved offset on launch, so it opens showing your current setting rather
than resetting to zero. `xe-gpu-oc status` prints the persisted value.

### A complete overclock

Combine the VF curve with the existing power/clock knobs (`xe-gpu-tune`):

```bash
sudo xe-gpu tune --power 120     # raise the power limit (headroom to boost)
sudo xe-gpu tune --max 2600      # raise the max frequency
sudo xe-gpu oc offset 25         # give the curve a little more voltage for stability
```

Then stress-test and watch temps/clocks:

```bash
sudo xe-gpu watch                # live dashboard
```

## Captured B580 PCODE limits (experimental)

The patched driver exposes read/write files below
`/sys/bus/pci/devices/<BDF>/tile0/gt0/oc/`. They call xe's PCODE helpers, commit each write,
and verify it with a mailbox readback. The GUI has matching controls. These settings are
**not** saved for boot and are separate from xe's normal hwmon `power1_cap` and frequency
controls.

| Attribute | Units / mapping | Driver input range |
|---|---|---:|
| `freq_offset` | signed MHz; PCODE setting `0x03` | −300 to +300 |
| `voltage_limit` | Intel-tool units; raw setting `0x0b` = round(value × 1.8) | 0–100 |
| `mem_speed` | Mbps; setting `0x17` | 14000–24000 |
| `power_limit` | percent; raw setting `0x30` = round(1680 × percent / 100) | 0–150 |
| `power_param_38` | raw DATA0 for setting `0x38` | 0–10000 |
| `power_param_78` | raw DATA0 for setting `0x78` | 0–10000 |
| `power_param_80` | raw DATA0 for setting `0x80` | 0–10000 |

For example:

```bash
OC=/sys/bus/pci/devices/<BDF>/tile0/gt0/oc
echo 120 | sudo tee "$OC/freq_offset"
echo 20 | sudo tee "$OC/voltage_limit"  # raw DATA0 36
echo 19010 | sudo tee "$OC/mem_speed"
echo 3536 | sudo tee "$OC/power_param_38"
echo 800 | sudo tee "$OC/power_param_78"
echo 4000 | sudo tee "$OC/power_param_80"
echo 108 | sudo tee "$OC/power_limit"  # raw DATA0 1814
```

The GUI's power-percent control writes all three currently displayed power parameters first,
then writes the percentage limit. It selects the captured `0x38` value for exactly 104% and 108%
when that field is still at zero or one of the captured values. Their values are otherwise
independent: captures provide `(104%, 3494)` and `(108%, 3536)` for parameter `0x38`, but do not
establish a general scaling rule. The other captured parameters are `0x78=800` and `0x80=4000`.

These are exploratory software bounds, not verified firmware-safe limits; firmware may reject,
clamp, or accept a value without changing real behavior. A successful readback confirms only
the setting value. In particular, on the user's B580 the `0x0b` write to 18 (then revert to 0)
coincided with `power1_cap` and its interval reading as zero. The cause is unknown; do not
interpret it as proof of a power-cap bypass. Zero for `power_limit` may disable the override.
Do not run voltage tests under load, and inspect both sysfs readbacks and kernel logs after each
change. A failed operation may have applied earlier stages; these controls are not persistent.
The GUI's Reset button does not alter these experimental PCODE attributes.

## Safety

- Voltage is clamped to **400–1200 mV**. Start small; undervolts of −20…−40 mV are
  usually safe and beneficial. Overvolting raises heat and power draw.
- An unstable curve can hang the GPU; `reset` (or a reboot — settings are not
  persistent across boot unless you re-apply them) restores stock.
- These are **your** hardware and warranty. Overclocking is at your own risk.

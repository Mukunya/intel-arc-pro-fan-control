# PCODE mailbox replay (manual testing only)

The patched `xe` module exposes a root-only write endpoint named
`pcode_replay` in the Battlemage GT debugfs directory. It calls
`xe_pcode_read()` and
`xe_pcode_write64_timeout()`; it does not map BAR0 or provide arbitrary MMIO.

The PCODE definitions in `xe_pcode_api.h`/`xe_pcode.h` confirm the command
layout: `PCODE_MBOX(opcode, step, setting)` packs opcode in bits 7:0, step in
15:8, and setting in 23:16. `xe_pcode.c` writes DATA0/DATA1 before the command,
sets `PCODE_READY`, polls for completion, checks mailbox status, and serializes
transactions with the tile's PCODE mutex. The replay file also holds the
driver's runtime-PM reference for each request.

## Before use

Shut down the Windows VM and confirm the GPU is bound to the host `xe` driver,
not `vfio-pci`:

```sh
lspci -nn -s 0000:0d:00.0
lspci -k -s 0000:0d:00.0
readlink -f /sys/bus/pci/devices/0000:0d:00.0/driver
```

Do not run the reset/table-upload path, write setting `0x49`, or use this
interface unattended. Begin with the read-only commands and stop if the
86-entry table does not match the capture. The driver logs each command,
DATA0/DATA1, return code, and available reply data to the kernel log.

Find the per-GT endpoint and watch its log in a second terminal:

```sh
DBG=$(sudo find /sys/kernel/debug/dri -name pcode_replay -print -quit)
sudo dmesg --follow | grep --line-buffered pcode_replay
```

Each invocation accepts one request:

```sh
printf '%s\n' 'rp0' | sudo tee "$DBG" >/dev/null
printf '%s\n' 'read 0x8000045f 1' | sudo tee "$DBG" >/dev/null
printf '%s\n' 'read 0x8000035f 0' | sudo tee "$DBG" >/dev/null
printf '%s\n' 'read 0x8013085d 0' | sudo tee "$DBG" >/dev/null
```

The `rp0` diagnostic is read-only. It logs the raw `MTL_RP_STATE_CAP` value,
the decoded live RP0 MHz, and the cached RP0 MHz xe uses for its frequency
sysfs ceiling. It uses xe's forcewake and MMIO accessors; it does not access
BAR0 from userspace.

Read table indices `0` through `85` one at a time. The table replies should
follow the captured `0x24200 + index` style. Then read current values:

```text
read 0x8003055e 0
read 0x800b055e 0
read 0x8030055e 0
read 0x8017055e 0
read 0x8049055e 0
```

Use the corresponding command through `tee` for each read. These are the only
raw reads accepted, plus the 86 indexed table reads and step-5 reads for
`0x38`, `0x78`, and `0x80` used to verify power parameters.

## Controlled writes

The `set` form takes a setting and value. It performs the step-6 write,
step-8 commit, then step-5 readback, logging each transaction. Voltage is
preceded by the captured `0x5f/2` operation. Power values `1747` and `1814`
also stage and commit their required `0x38`, `0x78`, and `0x80` parameters,
reading each back before setting `0x30`.

Accepted writes are intentionally limited to:

| Setting | Accepted values |
|---|---|
| `0x03` frequency | `0x3c` (60), `0x78` (120), `0xffffffc4` (-60), `0` |
| `0x30` power | `0x6d3` (1747, 104%), `0x716` (1814, 108%), `0` |
| `0x17` memory | `0x4a42` (19010), `0` |
| `0x0b` voltage | `0x12` (18), `0` |
| `0x38`, `0x78`, `0x80` power parameters | `0` only, to test clearing each staged parameter |

The setting and value fields are parsed as hexadecimal, whether or not they
have a `0x` prefix.

For example, one request at a time:

```sh
printf '%s\n' 'set 0x03 0x3c' | sudo tee "$DBG" >/dev/null
```

After a frequency-offset set/commit/readback succeeds, the driver rereads live
Battlemage RP0 and refreshes the cached bound used by `max_freq`. It logs the
live and cached values. It does not raise the current maximum request
automatically; read the updated RP0 and explicitly set `max_freq` to that value:

```sh
GT=$(find /sys/class/drm/card*/device/tile0/gt0/freq0 -type d -print -quit)
cat "$GT/rp0_freq"
cat "$GT/max_freq"
cat "$GT/rp0_freq" | sudo tee "$GT/max_freq"
```

When the frequency offset is set to zero, the driver refreshes RP0 again. If
the ceiling has fallen, it lowers active min/max requests above the new bound
before updating the cached value. If refresh fails, the PCODE transaction may
already have applied; check the logged live and cached RP0 rather than assuming
the setting was rolled back.

Follow the controlled test order from the hardware test plan: frequency under
steady load, then power under the same conditions, memory while idle, and
voltage last and never under load. Log observed GT frequency and hwmon power
alongside the kernel mailbox log. Readbacks report what PCODE accepted; they do
not prove that GPU behavior changed. The `0` values are exposed only to test
the proposed revert behavior; revert immediately after each test and verify
the readback. After testing power, clear setting `0x30` and then clear each
staged parameter (`0x38`, `0x78`, and `0x80`) individually. A failed
multi-command power request can leave earlier parameters applied; it does not
attempt an unverified rollback. Stop on any error and inspect the logged
transactions before continuing.

The endpoint does not expose table uploads, arbitrary command/data pairs,
setting `0x49` writes, the optional 102% power experiment, or voltage `36`.

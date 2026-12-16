# Arc B580 mailbox captures (frequency offset & VF curve)

This capture was supplied by a user and labelled as: open the Intel tool, start
capture, set frequency offset to **+60 MHz**, stop capture. The trace itself has
no per-action markers or baseline/reset run. The later-supplied `lspci` output
identifies the card as Battlemage G21 Arc B580, `8086:e20b`, ASRock subsystem
`1849:6020`, at BDF `0000:0d:00.0`. Windows driver and Linux kernel versions
were not included.

The decoder reads the command fields as opcode=`cmd[7:0]`, p1=`cmd[15:8]`,
p2=`cmd[23:16]`; DATA0/DATA1 are the values last written before the command.
“Status” below is the final raw read of `0x138124` associated with a transaction.
The trace's polling reads are not repeated in this summary.

## Run: Intel tool frequency offset +60 MHz

| Sequence(s) | Op | p1 | p2 | DATA0 | DATA1 | Reply data | Status |
|---|---:|---:|---:|---|---:|---|---:|
| 1 | `0x5f` | `0x04` | `0x00` | `1` | `0` | DATA0 `0` | `0` |
| 2 | `0x5f` | `0x03` | `0x00` | `0` | `0` | DATA0 `0x00100021` | `0` |
| 3–88 | `0x5d` | `0x08` | `0x13` | index `0x00–0x55` | `0` | See VF readbacks below | `0` |
| 89 | `0x5e` | `0x05` | `0x03` | `0` | `0` | DATA0 `0` | `0x8` |
| **90** | **`0x5e`** | **`0x06`** | **`0x03`** | **`0x3c` (60)** | **`0`** | **DATA0 `1`** | **`0`** |
| **91** | **`0x5e`** | **`0x08`** | **`0x03`** | **`0`** | **`0`** | **DATA0 `1`** | **`0`** |
| 92–94 | `0x5e` | `0x05` | `0x03` | `0` | `0` | DATA0 `60` each | `0` |
| 95 | `0x5e` | `0x05` | `0x0b` | `0` | `0` | DATA0 `0` | `0x8` |
| 96 | `0x5e` | `0x05` | `0x30` | `0` | `0` | DATA0 `0` | `0x8` |
| 97 | `0x5e` | `0x05` | `0x17` | `0` | `0` | DATA0 `0` | `0x8` |
| 98 | `0x5e` | `0x05` | `0x49` | `0` | `0` | DATA0 `0` | `0x8` |
| 99, 105–108 | `0x6e` | `0x02` | `0x01` | `0` | `0` | DATA0 `0x35438` | `0` |
| 100 | `0x70` | `0x01` | `0x00` | `0` | `0` | DATA0 `0x4a38` | `0` |
| 101, 109–148 | `0x6f` | `0x01` | `0x00` | `0` | `0` | DATA0 `0x4a38` (`19000`) | `0` |
| 102 | `0x6f` | `0x00` | `0x00` | `0` | `0` | DATA0 `0x6f540` | `0` |
| 103 | `0x7c` | `0x08` | `0x00` | `0` | `0` | DATA0 `0` | `0` |
| 104 | `0x7c` | `0x08` | `0x01` | `0` | `0` | DATA0 `0xdc04d8`, DATA1 `0x204d8` | `0` |

The 86 `0x5d/0x08/0x13` read replies (DATA0), indexed from `0x00` to `0x55`,
are:

```text
24200 24201 24202 24203 24204 24205 24206 24207 24208
24509 2480a 24b0b 24f0c 2530d 2560e 25a0f 25d10 26011
26412 26713 26b14 26e15 27116 27517 27818 27c19 27f1a
2831b 2861c 2891d 28d1e 2901f 29420 29921 29d22 2a223
2a724 2ac25 2b126 2b627 2bb28 2c329 2ca2a 2d22b 2da2c
2e22d 2ea2e 2f12f 2f930 30431 30e32 31833 32334 32d35
33836 34237 34d38 35739 3673a 3783b 3883c 3983d 3a93e
3b93f 3c940 3da41 3ea42 3fa43 40b44 40b45 40b46 40b47
40b48 40b49 40b4a 40b4b 40b4c 40b4d 40b4e 40b4f 40b50
40b51 40b52 40b53 40b54 40b55
```

## Evidence and interpretation

- **EVIDENCE:** Sequence 90 writes DATA0 `60` to `0x5e/6/p2=0x03`; sequence 91 commits with
  `0x5e/8/p2=0x03`; sequences 92–94 read DATA0 `60` from `0x5e/5/p2=0x03`.
- **EVIDENCE:** Per the owner's run label, this is the Intel tool's +60 MHz frequency-offset
  action. The trace alone does not label the command's semantic meaning or units.
- **INFERENCE:** Taken together, the run label, write value, commit, and matching readback support
  interpreting this as a frequency-offset setting in MHz. Only `+60` is directly observed.
- **EVIDENCE:** B580 VF reads use p2 `0x13`, unlike the earlier B60 `p2=0x03` assumption.
- **EVIDENCE:** In the `+60 MHz` capture alone, no VF-write transaction appears.
- **EVIDENCE:** The read of domain `0x03` before the write ends with raw status `0x8`; reads after
  the write/commit return `60`. No default value or reset transaction is captured.
- **EVIDENCE:** The trace also reads domains `0x0b`, `0x30`, `0x17`, and `0x49`, each ending
  with raw status `0x8`. No writes to those domains are present.
- **INFERENCE:** The `0x6f/1/0` reply `0x4a38` equals decimal `19000`, but this capture does not
  establish the command's meaning.

## Run 2: Cold start, Advanced UI & VF-curve write

Four follow-up BAR0 captures established the cold-boot stock curve and the VF-curve write path:

1. **`adv_cold_start` (cold boot → open Intel tool in Basic mode, no clicks):**
   - Reads the 86-point VF curve via `0x5d/0x08/p2=0x13` (`DATA0 = 0x00..0x55`): starts at
     `0x24200` (`578 mV`, index `0`) and plateaus at `0x40b44..0x40b55` (`1035 mV`, indices
     `68..85`).
   - Queries `0x5e/0x05` for domains `0x03`, `0x0b`, `0x30`, `0x49`, and `0x17`; all return `0`
     with status `0x8`.
2. **`adv_open` (switch to Advanced mode, no Apply) & `adv_apply_nochange` (Apply on default):**
   - Zero PCODE mailbox transactions (`0x138124` untouched); the tool builds the Advanced view from
     the startup `0x5d/0x08/0x13` read and skips writes when nothing is modified.
3. **`adv_reset_clean` (Reset/Defaults from an unmodified curve):**
   - Issues `0x5f/0x04/0x00` (`DATA0=1`), `0x5f/0x03/0x00` (`DATA0=0` → `0x100021`), and 86×
     `0x5d/0x08/p2=0x13` reads matching `adv_cold_start` identically (0 diffs across indices
     `0..85`).
4. **`adv_vf_write` (modify VF curve in Advanced mode → Apply):**
   - `[0]` Begin: `0x5f/0x02/0x00` (`DATA0=0`) → `status=0`
   - `[1..86]` Write 86 points: `0x5d/0x0a/p2=0x03` (`DATA0 = (mV << 8) | idx`, `0x00..0x55`) → `status=0`
   - `[87]` End / finalize: `0x5d/0x0b/p2=0x03` (`DATA0=0`) → `DATA0=1, status=0`
   - `[88]` Apply / commit: `0x5e/0x08/p2=0x73` (`DATA0=0`) → `DATA0=1, status=0`
   - `[89..174]` Verify readback: 86× `0x5d/0x08/p2=0x13` (`DATA0 = 0x00..0x55`), matching all 86
     written values with 0 mismatches. No `0x5e/*/0x0b` or `0x30`/`0x38`/`0x78`/`0x80` writes occur.

## Implemented behavior and limits

The patched driver exposes `vf_curve` (reading via `0x5d/0x08/0x13` with `p2=0x03` fallback,
writing via `0x5f/0x02` → `0x5d/0x0a/0x03` → `0x5d/0x0b/0x03` → `0x5e/0x08/0x73`), plus
mailbox-backed `freq_offset`, `power_limit`, `power_param_38`, `power_param_78`, `power_param_80`,
`mem_speed`, and `temp_limit` files in `.../gt0/oc/`. Writes to the domain-0x5e controls use xe's
PCODE helpers, commit the setting, and verify it by reading it back. Frequency writes refresh xe's
cached RP0 so the regular `max_freq` control can follow a changed hardware limit. The GUI exposes
these experimental PCODE limits separately from hwmon power cap and VF-curve voltage controls. They
are not persisted across boot.

The driver accepts frequency offsets 0..1500 MHz, power 0..108% (raw DATA0 is
round(1680 × percent / 100)), and raw power parameters 0..10000. The user reports that PCODE returns
a protocol error for power values above 108%. Memory speed remains bounded to 14000..24000 Mbps.
These bounds are not a guarantee of firmware acceptance or safe operation; the captures directly
establish only the example values listed above.

The earlier `voltage_limit` (`0x0b`) percentage control was removed: during testing on the user's
B580 (writing UI value 10 / raw 18, then reverting to 0), `power1_cap` and its interval later read
as zero (cause unknown). Real voltage tuning on B580 uses `oc/vf_curve` instead.

## Hardware test plan

1. Read-only: confirm `lspci -nn` reports `8086:e20b`; inspect `rp0_freq`, `max_freq`,
   `cur_freq`, `act_freq`, hwmon limits, and throttle-reason files.
2. Read each PCODE sysfs attribute and check `dmesg` after every write. A successful readback
   verifies only the stored value, not a change in GPU behavior.
3. Change one setting at a time; keep voltage tests idle-only. Compare card/package energy
   counter deltas under identical workloads for power experiments.
4. The ranges are driver input bounds, not captured validity limits. Do not treat them as safe
   maxima or enable unattended boot persistence before reset and cold-boot behavior are tested.

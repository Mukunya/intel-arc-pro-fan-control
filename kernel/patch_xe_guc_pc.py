#!/usr/bin/env python3
"""Patch xe's cached Battlemage RP0 after a PCODE frequency-offset update."""

import pathlib
import sys


xe_dir = pathlib.Path(sys.argv[1])
header = xe_dir / "xe_guc_pc.h"
source = xe_dir / "xe_guc_pc.c"

prototype = "int xe_guc_pc_refresh_rp0_freq(struct xe_guc_pc *pc);"
header_anchor = "u32 xe_guc_pc_get_rp0_freq(struct xe_guc_pc *pc);\n"
header_text = header.read_text()
if prototype not in header_text:
    if header_anchor not in header_text:
        raise SystemExit("xe_guc_pc.h has no RP0 getter declaration anchor")
    header_text = header_text.replace(
        header_anchor, header_anchor + prototype + "\n", 1
    )
    header.write_text(header_text)

implementation = """\
static int xe_guc_pc_get_min_freq_locked(struct xe_guc_pc *pc, u32 *freq);
static int xe_guc_pc_get_max_freq_locked(struct xe_guc_pc *pc, u32 *freq);

int xe_guc_pc_refresh_rp0_freq(struct xe_guc_pc *pc)
{
\tstruct xe_gt *gt = pc_to_gt(pc);
\tstruct xe_device *xe = pc_to_xe(pc);
\tu32 reg, rp0_freq, min_freq, max_freq;
\tint ret;

\tif (xe->info.platform != XE_BATTLEMAGE)
\t\treturn -EOPNOTSUPP;

\t{
\t\tCLASS(xe_force_wake, fw_ref)(gt_to_fw(gt), XE_FW_GT);

\t\tif (!xe_force_wake_ref_has_domain(fw_ref.domains, XE_FW_GT))
\t\t\treturn -ETIMEDOUT;

\t\treg = xe_mmio_read32(&gt->mmio, MTL_RP_STATE_CAP);
\t}

\trp0_freq = decode_freq(REG_FIELD_GET(MTL_RP0_CAP_MASK, reg));
\tif (!rp0_freq || rp0_freq < pc->rpn_freq)
\t\treturn -ERANGE;

\tguard(mutex)(&pc->freq_lock);
\tif (!pc->freq_ready)
\t\treturn -EAGAIN;

\tif (rp0_freq < pc->rp0_freq) {
\t\tret = xe_guc_pc_get_min_freq_locked(pc, &min_freq);
\t\tif (ret)
\t\t\treturn ret;

\t\tret = xe_guc_pc_get_max_freq_locked(pc, &max_freq);
\t\tif (ret)
\t\t\treturn ret;

\t\tif (min_freq > rp0_freq) {
\t\t\tret = pc_set_min_freq(pc, rp0_freq);
\t\t\tif (ret)
\t\t\t\treturn ret;
\t\t}

\t\tif (max_freq > rp0_freq) {
\t\t\tret = pc_set_max_freq(pc, rp0_freq);
\t\t\tif (ret)
\t\t\t\treturn ret;
\t\t}

\t\tif (pc->user_requested_min > rp0_freq)
\t\t\tpc->user_requested_min = rp0_freq;
\t\tif (pc->user_requested_max > rp0_freq)
\t\t\tpc->user_requested_max = rp0_freq;
\t}

\tpc->rp0_freq = rp0_freq;

\treturn 0;
}

"""
source_text = source.read_text()
if "int xe_guc_pc_refresh_rp0_freq(" not in source_text:
    source_anchor = """\
u32 xe_guc_pc_get_rp0_freq(struct xe_guc_pc *pc)
{
\treturn pc->rp0_freq;
}
"""
    if source_anchor not in source_text:
        raise SystemExit("xe_guc_pc.c has no RP0 getter implementation anchor")
    source_text = source_text.replace(
        source_anchor, source_anchor + "\n" + implementation, 1
    )
    source.write_text(source_text)

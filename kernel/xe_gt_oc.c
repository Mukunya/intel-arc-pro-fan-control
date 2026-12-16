// SPDX-License-Identifier: MIT
/*
 * Copyright © 2026 Intel Corporation
 *
 * Intel Arc Pro (Battlemage) voltage-frequency curve overclocking.
 *
 * The GPU exposes an 86-point voltage-frequency (VF) curve through the PCODE
 * "late-binding" interface. Writing the curve is a bracketed transaction:
 *
 *   PCODE_MBOX(0x5f, 2, 0)            begin write session
 *   PCODE_MBOX(0x5d, 0xa, 3) d0=P     write point P = (mV << 8 | index), x86
 *   PCODE_MBOX(0x5d, 0xb, 3)          end / finalize
 *   PCODE_MBOX(0x5e, 8, 0x73)         apply / commit
 *
 * Reading a point: PCODE_MBOX(0x5d, 8, 0x13) (with legacy p2=3 fallback) with
 * DATA0 = index -> DATA0 = point.
 *
 * Without the begin command the point write is rejected by PCODE; that begin is
 * what the vendor driver issues and the stock driver omits, which is why
 * VF-curve tuning (overclock / undervolt) was unavailable on Linux.
 *
 * sysfs: <device>/tile#/gt#/oc/vf_curve  (read/write)
 *   read  -> one "<index> <voltage_mV>" line per point
 *   write -> one or more "<index> <voltage_mV>" lines; unlisted points keep
 *            their current value. Voltage is clamped to [OC_VMIN_MV, OC_VMAX_MV].
 *
 * sysfs: <device>/tile#/gt#/oc/mem_speed  (read/write)
 *   GDDR6 memory data rate in Mbps (e.g. 19000 = 19 Gbps). Set via PCODE
 *   LATE_BINDING domain 0x17: write (0x5e,6,0x17) d0=Mbps then commit
 *   (0x5e,8,0x17); read (0x5e,5,0x17). Clamped to [OC_MEM_MIN_MBPS,
 *   OC_MEM_MAX_MBPS]. Reads report the stock speed until a value is staged.
 *
 * sysfs: <device>/tile#/gt#/oc/temp_limit  (read/write)
 *   GPU thermal-throttle target in degrees C. Same LATE_BINDING mechanism,
 *   domain 0x49. Clamped to [OC_TEMP_MIN_C, OC_TEMP_MAX_C].
 */

#include <linux/cleanup.h>
#include <linux/bitops.h>
#include <linux/delay.h>
#include <linux/debugfs.h>
#include <linux/fs.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/kobject.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/sysfs.h>
#include <linux/uaccess.h>

#include <drm/drm_managed.h>
#include <drm/drm_print.h>

#include "regs/xe_regs.h"
#include "xe_gt_oc.h"
#include "xe_gt.h"
#include "xe_gt_sysfs.h"
#include "xe_gt_types.h"
#include "xe_device.h"
#include "xe_force_wake.h"
#include "xe_guc_pc.h"
#include "xe_mmio.h"
#include "xe_pm.h"
#include "xe_tile.h"
#include "xe_pcode.h"
#include "xe_pcode_api.h"

#define OC_VF_NPTS		86	/* idx 0x00..0x55; confirmed by B60/B580 captures */
#define OC_VF_TABLE		3
#define OC_VF_READ_TABLE	0x13
#define OC_VMIN_MV		400
#define OC_VMAX_MV		1200

#define OC_MBOX_READ		PCODE_MBOX(0x5d, 0x8, OC_VF_READ_TABLE)
#define OC_MBOX_READ_LEGACY	PCODE_MBOX(0x5d, 0x8, OC_VF_TABLE)
#define OC_MBOX_WRITE		PCODE_MBOX(0x5d, 0xa, OC_VF_TABLE)
#define OC_MBOX_END		PCODE_MBOX(0x5d, 0xb, OC_VF_TABLE)
#define OC_MBOX_BEGIN		PCODE_MBOX(0x5f, 0x2, 0x0)
#define OC_MBOX_VF_APPLY	PCODE_MBOX(0x5e, 0x8, 0x73)

/* VRAM (GDDR6) memory speed, in Mbps, via LATE_BINDING domain 0x17:
 * read = (0x5e, 5, 0x17), set = (0x5e, 6, 0x17) d0=Mbps, commit = (0x5e, 8, 0x17). */
#define OC_MEM_DOMAIN		0x17
#define OC_MEM_MIN_MBPS		14000
#define OC_MEM_MAX_MBPS		24000

/* GPU temperature limit (thermal throttle target), in degrees C, via
 * LATE_BINDING domain 0x49: read (0x5e,5,0x49), set (0x5e,6,0x49) d0=degC,
 * commit (0x5e,8,0x49). */
#define OC_TEMP_DOMAIN		0x49
#define OC_MBOX_TEMP_READ	PCODE_MBOX(0x5e, 0x5, OC_TEMP_DOMAIN)
#define OC_MBOX_TEMP_SET	PCODE_MBOX(0x5e, 0x6, OC_TEMP_DOMAIN)
#define OC_MBOX_TEMP_COMMIT	PCODE_MBOX(0x5e, 0x8, OC_TEMP_DOMAIN)
#define OC_TEMP_MIN_C		60
#define OC_TEMP_MAX_C		100
#define OC_TEMP_STOCK_C		100	/* default throttle target */

/* Battlemage late-binding settings exposed by the B580 captures. */
#define OC_FREQ_OFFSET_MIN_MHZ	0
#define OC_FREQ_OFFSET_MAX_MHZ	1500
#define OC_VOLTAGE_LIMIT_MIN	0
#define OC_VOLTAGE_LIMIT_MAX	100
#define OC_POWER_LIMIT_MIN_PCT	0
#define OC_POWER_LIMIT_MAX_PCT	108
#define OC_POWER_PARAM_MAX	10000

#define OC_REPLAY_READY		((u32)BIT(31))
#define OC_REPLAY_WORD(op, step, setting) \
	(OC_REPLAY_READY | PCODE_MBOX(op, step, setting))

static struct xe_device *oc_kobj_to_xe(struct kobject *kobj)
{
	return gt_to_xe(kobj_to_gt(kobj->parent));
}

static int oc_read_point(struct xe_tile *tile, u8 idx, u32 *packed)
{
	u32 val = idx, val1 = 0;
	int ret;

	ret = xe_pcode_read(tile, OC_MBOX_READ, &val, &val1);
	if (ret) {
		val = idx;
		val1 = 0;
		ret = xe_pcode_read(tile, OC_MBOX_READ_LEGACY, &val, &val1);
		if (ret)
			return ret;
	}

	*packed = val;
	return 0;
}

static int oc_pcode_setting_read(struct xe_gt *gt, u8 setting, u32 *value)
{
	struct xe_device *xe = gt_to_xe(gt);
	struct xe_tile *tile = xe_device_get_root_tile(xe);
	u32 val0 = 0, val1 = 0;
	int ret;

	ret = xe_pcode_read(tile, PCODE_MBOX(0x5e, 0x5, setting), &val0, &val1);
	drm_info(&xe->drm,
		 "oc_pcode cmd=0x%08x d0in=0x00000000 ret=%d d0out=0x%08x d1out=0x%08x\n",
		 OC_REPLAY_WORD(0x5e, 0x5, setting), ret, val0, val1);
	*value = val0;
	return ret;
}

static int oc_pcode_setting_write_once(struct xe_gt *gt, u8 setting, u32 value)
{
	struct xe_device *xe = gt_to_xe(gt);
	struct xe_tile *tile = xe_device_get_root_tile(xe);
	u32 reply = 0, val1 = 0;
	int ret;

	ret = xe_pcode_write64_timeout(tile, PCODE_MBOX(0x5e, 0x6, setting),
				       value, 0, 1);
	drm_info(&xe->drm,
		 "oc_pcode cmd=0x%08x d0=0x%08x d1=0x00000000 ret=%d reply=not-returned\n",
		 OC_REPLAY_WORD(0x5e, 0x6, setting), value, ret);
	if (ret)
		return ret;

	reply = 0;
	val1 = 0;
	ret = xe_pcode_read(tile, PCODE_MBOX(0x5e, 0x8, setting), &reply, &val1);
	drm_info(&xe->drm,
		 "oc_pcode cmd=0x%08x d0in=0x00000000 ret=%d d0out=0x%08x d1out=0x%08x\n",
		 OC_REPLAY_WORD(0x5e, 0x8, setting), ret, reply, val1);
	if (ret)
		return ret;

	reply = 0;
	val1 = 0;
	ret = oc_pcode_setting_read(gt, setting, &reply);
	if (ret)
		return ret;
	if (reply != value) {
		drm_err(&xe->drm,
			"OC PCODE setting 0x%02x readback 0x%08x != requested 0x%08x\n",
			setting, reply, value);
		return -EREMOTEIO;
	}

	return 0;
}

/* Cold-boot PCODE initialization can reject an early write or delay readback. */
static int oc_pcode_setting_write(struct xe_gt *gt, u8 setting, u32 value)
{
	u32 readback;
	int attempt, ret;

	for (attempt = 0; attempt < 3; attempt++) {
		ret = oc_pcode_setting_write_once(gt, setting, value);
		if (!ret)
			return 0;

		if (!oc_pcode_setting_read(gt, setting, &readback) &&
		    readback == value)
			return 0;

		if (attempt < 2)
			usleep_range(1000, 2000);
	}

	return ret;
}

static ssize_t vf_curve_show(struct kobject *kobj, struct kobj_attribute *attr,
			     char *buf)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_tile *tile = xe_device_get_root_tile(xe);
	ssize_t len = 0;
	u32 packed;
	int i, ret;

	guard(xe_pm_runtime)(xe);

	for (i = 0; i < OC_VF_NPTS; i++) {
		ret = oc_read_point(tile, i, &packed);
		if (ret) {
			if (i == 0)		/* nothing readable: surface the error */
				return ret;
			break;			/* report the points the firmware exposes */
		}
		len += sysfs_emit_at(buf, len, "%d %u\n", i, packed >> 8);
	}

	return len;
}

static int oc_vf_curve_write_once(struct xe_tile *tile, const u32 *mv, int npts)
{
	u32 end0 = 0, end1 = 0, apply0 = 0, apply1 = 0;
	int i, ret;

	/* transaction: begin -> write every point -> finalize -> apply */
	ret = xe_pcode_write64_timeout(tile, OC_MBOX_BEGIN, 0, 0, 1);
	if (ret)
		return ret;

	for (i = 0; i < npts; i++) {
		ret = xe_pcode_write64_timeout(tile, OC_MBOX_WRITE,
					       (mv[i] << 8) | i, 0, 1);
		if (ret)
			return ret;
	}

	ret = xe_pcode_read(tile, OC_MBOX_END, &end0, &end1);
	if (ret)
		return ret;

	return xe_pcode_read(tile, OC_MBOX_VF_APPLY, &apply0, &apply1);
}

static ssize_t vf_curve_store(struct kobject *kobj, struct kobj_attribute *attr,
			      const char *buf, size_t count)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_tile *tile = xe_device_get_root_tile(xe);
	u32 mv[OC_VF_NPTS];
	u32 packed;
	const char *p = buf;
	int ret, npts;

	guard(xe_pm_runtime)(xe);

	/* seed with the current curve so a partial write keeps unlisted points;
	 * stop at the last point the firmware actually exposes */
	for (npts = 0; npts < OC_VF_NPTS; npts++) {
		ret = oc_read_point(tile, npts, &packed);
		if (ret)
			break;
		mv[npts] = packed >> 8;
	}
	if (!npts)
		return ret;

	while (p && *p) {
		unsigned int idx, volt;

		if (sscanf(p, "%u %u", &idx, &volt) == 2 && idx < npts)
			mv[idx] = clamp_t(unsigned int, volt,
					  OC_VMIN_MV, OC_VMAX_MV);
		p = strchr(p, '\n');
		if (p)
			p++;
	}

	(void)oc_vf_curve_write_once(tile, mv, npts);
	ret = oc_vf_curve_write_once(tile, mv, npts);
	if (ret)
		return ret;

	return count;
}

static ssize_t mem_speed_show(struct kobject *kobj, struct kobj_attribute *attr,
			      char *buf)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_gt *gt = kobj_to_gt(kobj->parent);
	u32 mbps = 0;
	int ret;

	guard(xe_pm_runtime)(xe);

	ret = oc_pcode_setting_read(gt, OC_MEM_DOMAIN, &mbps);
	if (ret)
		return ret;

	return sysfs_emit(buf, "%u\n", mbps);
}

static ssize_t mem_speed_store(struct kobject *kobj, struct kobj_attribute *attr,
			       const char *buf, size_t count)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_gt *gt = kobj_to_gt(kobj->parent);
	u32 mbps;
	int ret;

	ret = kstrtou32(buf, 0, &mbps);
	if (ret)
		return ret;
	if (mbps < OC_MEM_MIN_MBPS || mbps > OC_MEM_MAX_MBPS)
		return -EINVAL;

	guard(xe_pm_runtime)(xe);

	ret = oc_pcode_setting_write(gt, OC_MEM_DOMAIN, mbps);
	if (ret)
		return ret;

	return count;
}

static ssize_t freq_offset_show(struct kobject *kobj, struct kobj_attribute *attr,
				char *buf)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_gt *gt = kobj_to_gt(kobj->parent);
	u32 value;
	int ret;

	guard(xe_pm_runtime)(xe);
	ret = oc_pcode_setting_read(gt, 0x03, &value);
	if (ret)
		return ret;

	return sysfs_emit(buf, "%d\n", (s32)value);
}

static ssize_t freq_offset_store(struct kobject *kobj, struct kobj_attribute *attr,
				 const char *buf, size_t count)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_gt *gt = kobj_to_gt(kobj->parent);
	int mhz, ret;

	ret = kstrtoint(buf, 0, &mhz);
	if (ret)
		return ret;
	if (mhz < OC_FREQ_OFFSET_MIN_MHZ || mhz > OC_FREQ_OFFSET_MAX_MHZ)
		return -EINVAL;

	guard(xe_pm_runtime)(xe);
	ret = oc_pcode_setting_write(gt, 0x03, (u32)(s32)mhz);
	if (ret)
		return ret;

	ret = xe_guc_pc_refresh_rp0_freq(&gt->uc.guc.pc);
	if (ret) {
		drm_err(&xe->drm,
			"frequency offset applied but RP0 refresh failed: %d\n", ret);
		return ret;
	}

	return count;
}

static ssize_t voltage_limit_show(struct kobject *kobj, struct kobj_attribute *attr,
				  char *buf)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_gt *gt = kobj_to_gt(kobj->parent);
	u32 value;
	int ret;

	guard(xe_pm_runtime)(xe);
	ret = oc_pcode_setting_read(gt, 0x0b, &value);
	if (ret)
		return ret;

	return sysfs_emit(buf, "%u\n",
			  DIV_ROUND_CLOSEST_ULL((u64)value * 10, 18));
}

static ssize_t voltage_limit_store(struct kobject *kobj, struct kobj_attribute *attr,
				   const char *buf, size_t count)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_gt *gt = kobj_to_gt(kobj->parent);
	struct xe_tile *tile = xe_device_get_root_tile(xe);
	u32 value, reply = 0, val1 = 0;
	int ui, ret;

	ret = kstrtoint(buf, 0, &ui);
	if (ret)
		return ret;
	if (ui < OC_VOLTAGE_LIMIT_MIN || ui > OC_VOLTAGE_LIMIT_MAX)
		return -EINVAL;
	value = DIV_ROUND_CLOSEST(ui * 18, 10);

	guard(xe_pm_runtime)(xe);
	ret = xe_pcode_read(tile, OC_MBOX_BEGIN, &reply, &val1);
	if (ret)
		return ret;

	ret = oc_pcode_setting_write(gt, 0x0b, value);
	if (ret)
		return ret;

	ret = xe_guc_pc_refresh_rp0_freq(&gt->uc.guc.pc);
	if (ret) {
		drm_err(&xe->drm,
			"voltage limit applied but RP0 refresh failed: %d\n", ret);
		return ret;
	}

	return count;
}

static ssize_t power_limit_show(struct kobject *kobj, struct kobj_attribute *attr,
				char *buf)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_gt *gt = kobj_to_gt(kobj->parent);
	u32 value;
	int ret;

	guard(xe_pm_runtime)(xe);
	ret = oc_pcode_setting_read(gt, 0x30, &value);
	if (ret)
		return ret;

	return sysfs_emit(buf, "%u\n",
			  value ? DIV_ROUND_CLOSEST_ULL((u64)value * 100, 1680) : 0);
}

static ssize_t power_limit_store(struct kobject *kobj, struct kobj_attribute *attr,
				 const char *buf, size_t count)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_gt *gt = kobj_to_gt(kobj->parent);
	u32 raw;
	int percent, ret;

	ret = kstrtoint(buf, 0, &percent);
	if (ret)
		return ret;
	if (percent < OC_POWER_LIMIT_MIN_PCT || percent > OC_POWER_LIMIT_MAX_PCT)
		return -EINVAL;
	raw = DIV_ROUND_CLOSEST(1680 * percent, 100);

	guard(xe_pm_runtime)(xe);
	ret = oc_pcode_setting_write(gt, 0x30, raw);
	return ret ? ret : count;
}

static u8 oc_power_param_setting(const struct kobj_attribute *attr)
{
	if (!strcmp(attr->attr.name, "power_param_38"))
		return 0x38;
	if (!strcmp(attr->attr.name, "power_param_78"))
		return 0x78;
	return 0x80;
}

static ssize_t power_param_show(struct kobject *kobj, struct kobj_attribute *attr,
				char *buf)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_gt *gt = kobj_to_gt(kobj->parent);
	u32 value;
	int ret;

	guard(xe_pm_runtime)(xe);
	ret = oc_pcode_setting_read(gt, oc_power_param_setting(attr), &value);
	if (ret)
		return ret;

	return sysfs_emit(buf, "%u\n", value);
}

static ssize_t power_param_store(struct kobject *kobj, struct kobj_attribute *attr,
				 const char *buf, size_t count)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_gt *gt = kobj_to_gt(kobj->parent);
	u32 value;
	int ret;

	ret = kstrtou32(buf, 0, &value);
	if (ret)
		return ret;
	if (value > OC_POWER_PARAM_MAX)
		return -EINVAL;

	guard(xe_pm_runtime)(xe);
	ret = oc_pcode_setting_write(gt, oc_power_param_setting(attr), value);
	return ret ? ret : count;
}

static ssize_t temp_limit_show(struct kobject *kobj, struct kobj_attribute *attr,
			       char *buf)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_tile *tile = xe_device_get_root_tile(xe);
	u32 degc = 0, hi = 0;
	int ret;

	guard(xe_pm_runtime)(xe);

	ret = xe_pcode_read(tile, OC_MBOX_TEMP_READ, &degc, &hi);
	if (ret)
		degc = OC_TEMP_STOCK_C;

	return sysfs_emit(buf, "%u\n", degc);
}

static int oc_temp_limit_write_once(struct xe_tile *tile, u32 degc)
{
	u32 c0 = 0, c1 = 0;
	int ret;

	ret = xe_pcode_write64_timeout(tile, OC_MBOX_TEMP_SET, degc, 0, 1);
	if (ret)
		return ret;
	return xe_pcode_read(tile, OC_MBOX_TEMP_COMMIT, &c0, &c1);
}

static ssize_t temp_limit_store(struct kobject *kobj, struct kobj_attribute *attr,
				const char *buf, size_t count)
{
	struct xe_device *xe = oc_kobj_to_xe(kobj);
	struct xe_tile *tile = xe_device_get_root_tile(xe);
	u32 degc;
	int ret;

	ret = kstrtou32(buf, 0, &degc);
	if (ret)
		return ret;
	if (degc < OC_TEMP_MIN_C || degc > OC_TEMP_MAX_C)
		return -EINVAL;

	guard(xe_pm_runtime)(xe);

	(void)oc_temp_limit_write_once(tile, degc);
	ret = oc_temp_limit_write_once(tile, degc);
	if (ret)
		return ret;

	return count;
}

static int oc_pcode_replay_read(struct xe_gt *gt, u32 command, u32 data0)
{
	struct xe_device *xe = gt_to_xe(gt);
	struct xe_tile *tile = xe_device_get_root_tile(xe);
	u32 val0 = data0, val1 = 0;
	int ret;

	ret = xe_pcode_read(tile, command & ~OC_REPLAY_READY, &val0, &val1);
	drm_info(&xe->drm,
		 "pcode_replay cmd=0x%08x d0in=0x%08x ret=%d d0out=0x%08x d1out=0x%08x\n",
		 command, data0, ret, val0, val1);

	return ret;
}

static int oc_pcode_replay_rp0(struct xe_gt *gt)
{
	struct xe_device *xe = gt_to_xe(gt);
	u32 reg, ratio;

	CLASS(xe_force_wake, fw_ref)(gt_to_fw(gt), XE_FW_GT);
	if (!xe_force_wake_ref_has_domain(fw_ref.domains, XE_FW_GT))
		return -ETIMEDOUT;

	reg = xe_mmio_read32(&gt->mmio, MTL_RP_STATE_CAP);
	ratio = FIELD_GET(MTL_RP0_CAP_MASK, reg);
	drm_info(&xe->drm,
		 "pcode_replay rp0 reg=0x%08x ratio=%u live_mhz=%u cached_mhz=%u\n",
		 reg, ratio, DIV_ROUND_CLOSEST(ratio * 50, 3),
		 xe_guc_pc_get_rp0_freq(&gt->uc.guc.pc));

	return 0;
}

static bool oc_pcode_replay_read_allowed(u32 command, u32 data0)
{
	if (command == OC_REPLAY_WORD(0x5f, 0x4, 0x0))
		return data0 == 1;
	if (command == OC_REPLAY_WORD(0x5f, 0x3, 0x0))
		return data0 == 0;
	if (command == OC_REPLAY_WORD(0x5d, 0x8, 0x13))
		return data0 < OC_VF_NPTS;
	if (command == OC_REPLAY_WORD(0x5e, 0x5, 0x03) ||
	    command == OC_REPLAY_WORD(0x5e, 0x5, 0x0b) ||
	    command == OC_REPLAY_WORD(0x5e, 0x5, 0x17) ||
	    command == OC_REPLAY_WORD(0x5e, 0x5, 0x30) ||
	    command == OC_REPLAY_WORD(0x5e, 0x5, 0x49) ||
	    command == OC_REPLAY_WORD(0x5e, 0x5, 0x38) ||
	    command == OC_REPLAY_WORD(0x5e, 0x5, 0x78) ||
	    command == OC_REPLAY_WORD(0x5e, 0x5, 0x80))
		return data0 == 0;

	return false;
}

static int oc_pcode_replay_stage(struct xe_gt *gt, u8 setting, u32 value)
{
	struct xe_device *xe = gt_to_xe(gt);
	struct xe_tile *tile = xe_device_get_root_tile(xe);
	u32 command = PCODE_MBOX(0x5e, 0x6, setting);
	u32 commit = PCODE_MBOX(0x5e, 0x8, setting);
	u32 readback = PCODE_MBOX(0x5e, 0x5, setting);
	u32 val0 = 0, val1 = 0;
	int ret;

	ret = xe_pcode_write64_timeout(tile, command, value, 0, 1);
	drm_info(&xe->drm,
		 "pcode_replay cmd=0x%08x d0=0x%08x d1=0x00000000 ret=%d reply=not-returned\n",
		 command | OC_REPLAY_READY, value, ret);
	if (ret)
		return ret;

	ret = xe_pcode_read(tile, commit, &val0, &val1);
	drm_info(&xe->drm,
		 "pcode_replay cmd=0x%08x d0=0x00000000 ret=%d d0out=0x%08x d1out=0x%08x\n",
		 commit | OC_REPLAY_READY, ret, val0, val1);
	if (ret)
		return ret;

	val0 = 0;
	val1 = 0;
	ret = xe_pcode_read(tile, readback, &val0, &val1);
	drm_info(&xe->drm,
		 "pcode_replay cmd=0x%08x d0=0x00000000 ret=%d d0out=0x%08x d1out=0x%08x\n",
		 readback | OC_REPLAY_READY, ret, val0, val1);

	return ret;
}

static int oc_pcode_replay_set(struct xe_gt *gt, u32 setting, u32 value)
{
	struct xe_device *xe = gt_to_xe(gt);
	int ret;

	switch (setting) {
	case 0x03:
		if (value != 0 && value != 60 && value != 120 &&
		    value != (u32)-60)
			return -EINVAL;
		break;
	case 0x17:
		if (value != 0 && value != 19010)
			return -EINVAL;
		break;
	case 0x38:
	case 0x78:
	case 0x80:
		if (value)
			return -EINVAL;
		break;
	case 0x30:
		if (value == 1747 || value == 1814) {
			u32 power_params[] = {
				value == 1747 ? 3494 : 3536,
				800,
				4000,
			};
			u8 settings[] = { 0x38, 0x78, 0x80 };
			unsigned int i;

			for (i = 0; i < ARRAY_SIZE(settings); i++) {
				ret = oc_pcode_replay_stage(gt, settings[i],
							    power_params[i]);
				if (ret)
					return ret;
			}
		} else if (value) {
			return -EINVAL;
		}
		break;
	default:
		return -EINVAL;
	}

	ret = oc_pcode_replay_stage(gt, setting, value);
	if (ret)
		drm_err(&xe->drm, "pcode_replay setting 0x%x failed: %d\n",
			setting, ret);
	else if (setting == 0x03) {
		ret = xe_guc_pc_refresh_rp0_freq(&gt->uc.guc.pc);
		if (ret) {
			drm_err(&xe->drm,
				"pcode_replay frequency offset applied but RP0 refresh failed: %d\n",
				ret);
			return ret;
		}

		ret = oc_pcode_replay_rp0(gt);
		if (ret) {
			drm_err(&xe->drm, "pcode_replay RP0 diagnostic failed: %d\n",
				ret);
			return ret;
		}
	}

	return ret;
}

static ssize_t oc_pcode_replay_write(struct file *file,
				     const char __user *user_buf, size_t count,
				     loff_t *ppos)
{
	struct xe_gt *gt = file->private_data;
	struct xe_device *xe = gt_to_xe(gt);
	char input[64], operation[8] = {}, extra;
	u32 command, value;
	int fields, ret;

	if (*ppos || !count || count >= sizeof(input))
		return -EINVAL;
	if (copy_from_user(input, user_buf, count))
		return -EFAULT;
	input[count] = '\0';

	fields = sscanf(input, "%7s %x %x %c", operation, &command, &value,
			&extra);
	if (!strcmp(operation, "rp0") && fields == 1) {
		guard(xe_pm_runtime)(xe);
		ret = oc_pcode_replay_rp0(gt);
	} else if (!strcmp(operation, "read") && fields == 3) {
		if (!oc_pcode_replay_read_allowed(command, value))
			return -EINVAL;
		guard(xe_pm_runtime)(xe);
		ret = oc_pcode_replay_read(gt, command, value);
	} else if (!strcmp(operation, "set") && fields == 3) {
		guard(xe_pm_runtime)(xe);
		ret = oc_pcode_replay_set(gt, command, value);
	} else {
		return -EINVAL;
	}

	if (ret)
		return ret;

	*ppos = count;
	return count;
}

static const struct file_operations oc_pcode_replay_fops = {
	.owner = THIS_MODULE,
	.open = simple_open,
	.write = oc_pcode_replay_write,
	.llseek = noop_llseek,
};

void xe_gt_oc_debugfs_register(struct xe_gt *gt, struct dentry *root)
{
	struct xe_device *xe = gt_to_xe(gt);
	struct dentry *entry;

	if (xe->info.skip_pcode || xe->info.platform != XE_BATTLEMAGE ||
	    gt != xe_device_get_root_tile(xe)->primary_gt)
		return;

	entry = debugfs_create_file("pcode_replay", 0200, root, gt,
				    &oc_pcode_replay_fops);
	if (IS_ERR(entry))
		drm_warn(&xe->drm, "Failed to create PCODE replay debugfs file\n");
}

static struct kobj_attribute attr_vf_curve = __ATTR_RW(vf_curve);
static struct kobj_attribute attr_mem_speed = __ATTR_RW(mem_speed);
static struct kobj_attribute attr_temp_limit = __ATTR_RW(temp_limit);
static struct kobj_attribute attr_freq_offset = __ATTR_RW(freq_offset);
static struct kobj_attribute attr_voltage_limit = __ATTR_RW(voltage_limit);
static struct kobj_attribute attr_power_limit = __ATTR_RW(power_limit);
static struct kobj_attribute attr_power_param_38 =
	__ATTR(power_param_38, 0644, power_param_show, power_param_store);
static struct kobj_attribute attr_power_param_78 =
	__ATTR(power_param_78, 0644, power_param_show, power_param_store);
static struct kobj_attribute attr_power_param_80 =
	__ATTR(power_param_80, 0644, power_param_show, power_param_store);

static const struct attribute *oc_attrs[] = {
	&attr_vf_curve.attr,
	&attr_mem_speed.attr,
	&attr_temp_limit.attr,
	NULL,
};

static const struct attribute *oc_bmg_attrs[] = {
	&attr_freq_offset.attr,
	&attr_voltage_limit.attr,
	&attr_power_limit.attr,
	&attr_power_param_38.attr,
	&attr_power_param_78.attr,
	&attr_power_param_80.attr,
	NULL,
};

static void oc_fini(void *arg)
{
	struct kobject *oc = arg;

	sysfs_remove_files(oc, oc_bmg_attrs);
	sysfs_remove_files(oc, oc_attrs);
	kobject_put(oc);
}

/**
 * xe_gt_oc_init - expose the overclocking sysfs interface for a GT
 * @gt: the GT
 *
 * Only the root tile's primary GT drives PCODE, so the "oc" directory is
 * created a single time, under that GT.
 */
int xe_gt_oc_init(struct xe_gt *gt)
{
	struct xe_device *xe = gt_to_xe(gt);
	struct kobject *oc;
	int err;

	if (xe->info.skip_pcode)
		return 0;

	if (gt != xe_device_get_root_tile(xe)->primary_gt)
		return 0;

	oc = kobject_create_and_add("oc", gt->sysfs);
	if (!oc)
		return -ENOMEM;

	err = sysfs_create_files(oc, oc_attrs);
	if (err) {
		kobject_put(oc);
		return err;
	}

	if (xe->info.platform == XE_BATTLEMAGE) {
		err = sysfs_create_files(oc, oc_bmg_attrs);
		if (err) {
			sysfs_remove_files(oc, oc_attrs);
			kobject_put(oc);
			return err;
		}
	}

	return devm_add_action_or_reset(xe->drm.dev, oc_fini, oc);
}

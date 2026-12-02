/* SPDX-License-Identifier: MIT */
/*
 * Copyright © 2026 Intel Corporation
 */

#ifndef _XE_GT_OC_H_
#define _XE_GT_OC_H_

struct xe_gt;
struct dentry;

int xe_gt_oc_init(struct xe_gt *gt);
void xe_gt_oc_debugfs_register(struct xe_gt *gt, struct dentry *root);

#endif /* _XE_GT_OC_H_ */

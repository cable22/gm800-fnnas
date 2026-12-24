/* SPDX-License-Identifier: GPL-2.0 */
/*
 * GM800 6.18 简化版 tp_suspend.h（替代 6.12 BSP 原版）
 *
 * 6.12 原版在 drivers/input/touchscreen/tp_suspend.h，依赖
 *   <linux/ebc.h>（6.18 已删）、fb/ebc notifier、early_suspend。
 * 6.18 主线已改用标准 dev_pm_ops，这些全没了。
 *
 * 本项目 gslx6801.c 只用到：
 *   struct tp_device（含 tp_suspend/tp_resume 回调 + mutex + status）
 *   tp_register_fb() / tp_unregister_fb()
 * 且 CONFIG_HAS_EARLYSUSPEND 在 6.18 config 里未定义 ⇒ early_suspend 分支不编译。
 *
 * 所以这里保留 ABI 形状，把「注册 fb notifier」换成空操作（触摸的休眠/唤醒
 * 由 I2C 驱动的标准 PM 回调负责，不依赖 fb blank 通知）。
 * ⚠ 不提供 ebc_notifier_callback / fb_notifier_callback —— 6.18 无 ebc.h。
 */
#ifndef _RK_TP_SUSPEND_H
#define _RK_TP_SUSPEND_H

#include <linux/device.h>
#include <linux/mutex.h>
#include <linux/err.h>
#include <linux/init.h>
#include <linux/module.h>

struct tp_device {
	int (*tp_suspend)(struct tp_device *);
	int (*tp_resume)(struct tp_device *);
	struct mutex ops_lock;
	int status;
};

static inline int tp_register_fb(struct tp_device *tp)
{
	mutex_init(&tp->ops_lock);
	tp->status = 0;
	return 0;
}

static inline void tp_unregister_fb(struct tp_device *tp)
{
}

#endif /* _RK_TP_SUSPEND_H */

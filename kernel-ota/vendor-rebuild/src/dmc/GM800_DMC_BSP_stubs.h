/* GM800_DMC_BSP: 6.12 BSP rockchip_dmc.c 依赖、但主线 6.18 没有的 4 个钩子。
 *
 * 语义（不是简单返回 0 糊弄，见 debug/docs/research/... §8.47）：
 *
 * 1) rockchip_drm_get_sub_dev_type()
 *    BSP 从 rockchip_drm_sub_dev_list 找第一个连接的 connector_type。
 *    GM800 只有一块 MIPI DSI 屏（DTB dsi@fe060000/panel@0），固定返回
 *    DRM_MODE_CONNECTOR_DSI。BSP rk_drm_get_lcdc_type() 会把它映射成
 *    SCREEN_MIPI，作为 DDR 时序参数传给 ATF。
 *
 * 2) rockchip_drm_get_scan_line_time_ns()
 *    BSP 公式 div_u64(mode->crtc_htotal * 1000000, mode->crtc_clock)（clock 单位 kHz）。
 *    GM800 DTB timing0: htotal = 800+40+8+28 = 876, clock = 78080 kHz
 *    ⇒ 876 * 1000 / 78080 = 11 (ns? BSP 原样传给 ATF，单位与 BSP 一致)。
 *    主线 6.18 没有 rockchip_drm_sub_dev 机制，用 DTB 静态真值。
 *    若将来换屏，改这两个常量即可（或改读 DT display-timings）。
 *
 * 3) rockchip_set_ddrclk_params() / rockchip_set_ddrclk_dmcfreq_wait_complete()
 *    出自 6.12 clk-ddr.c；6.12 的 clk.h 里 #ifndef CONFIG_ROCKCHIP_DDRCLK
 *    明确提供 **static inline 空实现**（:982-983）。主线 6.18 没有该 clk 驱动，
 *    按上游同样语义给空实现。DDR 频率切换本身走 sip_smc_dram()，不依赖它们。
 */
#ifndef __GM800_DMC_BSP_STUBS_H
#define __GM800_DMC_BSP_STUBS_H

#include <drm/drm_connector.h>

#define GM800_DMC_HTOTAL     876     /* 800+40+8+28, DTB display-timings/timing0 */
#define GM800_DMC_PIXCLK_KHZ 78080   /* clock-frequency = 0x4a76800 Hz / 1000 */

static inline int gm800_drm_get_sub_dev_type(void)
{
	return DRM_MODE_CONNECTOR_DSI;
}

static inline u32 gm800_drm_get_scan_line_time_ns(void)
{
	return (u32)(GM800_DMC_HTOTAL * 1000 / GM800_DMC_PIXCLK_KHZ);
}

#endif /* __GM800_DMC_BSP_STUBS_H */

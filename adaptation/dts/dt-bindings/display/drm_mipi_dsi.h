/* SPDX-License-Identifier: GPL-2.0 */
/* DTS-safe DSI constants for the GM800 6.18 compatibility layer. */
#ifndef _DRM_MIPI_DSI_H__
#define _DRM_MIPI_DSI_H__

#define MIPI_DSI_MODE_VIDEO		(1 << 0)
#define MIPI_DSI_MODE_VIDEO_BURST	(1 << 1)
#define MIPI_DSI_MODE_VIDEO_SYNC_PULSE	(1 << 2)
#define MIPI_DSI_MODE_VIDEO_AUTO_VERT	(1 << 3)
#define MIPI_DSI_MODE_VIDEO_HSE		(1 << 4)
#define MIPI_DSI_MODE_VIDEO_NO_HFP	(1 << 5)
#define MIPI_DSI_MODE_VIDEO_NO_HBP	(1 << 6)
#define MIPI_DSI_MODE_VIDEO_NO_HSA	(1 << 7)
#define MIPI_DSI_MODE_VSYNC_FLUSH	(1 << 8)
#define MIPI_DSI_MODE_NO_EOT_PACKET	(1 << 9)
#define MIPI_DSI_CLOCK_NON_CONTINUOUS	(1 << 10)
#define MIPI_DSI_MODE_LPM		(1 << 11)

#define MIPI_DSI_FMT_RGB888		0
#define MIPI_DSI_FMT_RGB666		1
#define MIPI_DSI_FMT_RGB666_PACKED	2
#define MIPI_DSI_FMT_RGB565		3

#endif

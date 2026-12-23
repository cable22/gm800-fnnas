// SPDX-License-Identifier: GPL-2.0
//
// dummy_codec.c  --  dummy audio codec for rockchip
//
// Copyright (C) 2018 Fuzhou Rockchip Electronics Co., Ltd

#include <linux/clk.h>
#include <linux/module.h>
#include <linux/moduleparam.h>
#include <linux/slab.h>
#include <linux/of.h>
#include <linux/of_gpio.h>
#include <linux/gpio/consumer.h>
#include <sound/soc.h>
#include <sound/pcm.h>
#include <sound/initval.h>

/*
 * spk-ctl：喇叭功放使能脚（GM800 = GPIO1_A6 / gpio38）。
 *
 * 2026-11-06 取证（对照 Android 4.19 原厂行为，不是推断）：
 *   Android dmesg: `rockchip_dummy_codec_probe : spk-ctl-gpio 38`
 *   Android 实测 /sys/kernel/debug/gpio：
 *       不播放   gpio-38 (spk-ctl) out lo
 *       播放中   gpio-38 (spk-ctl) out hi
 *       播完     gpio-38 (spk-ctl) out lo
 *   ⇒ 原厂是在 startup/shutdown 里开关功放，只对 playback 生效。
 *
 * 为什么必须这样：功放常开而 I2S TX 时钟停着时，DAC 输入悬空，
 * 功放放大底噪 —— Linux 侧实测就是那个「滋滋响」。
 */
struct dummy_codec_priv {
	struct snd_soc_component *component;
	struct clk *mclk;
	struct gpio_desc *spk_ctl;
};

static int dummy_codec_startup(struct snd_pcm_substream *substream,
			       struct snd_soc_dai *dai)
{
	struct dummy_codec_priv *dcp = snd_soc_component_get_drvdata(dai->component);

	if (!IS_ERR(dcp->mclk))
		clk_prepare_enable(dcp->mclk);

	/* 功放只在播放时上电，录音不开（照 Android 行为） */
	if (substream->stream == SNDRV_PCM_STREAM_PLAYBACK && dcp->spk_ctl)
		gpiod_set_value_cansleep(dcp->spk_ctl, 1);

	return 0;
}

static void dummy_codec_shutdown(struct snd_pcm_substream *substream,
				 struct snd_soc_dai *dai)
{
	struct dummy_codec_priv *dcp = snd_soc_component_get_drvdata(dai->component);

	if (substream->stream == SNDRV_PCM_STREAM_PLAYBACK && dcp->spk_ctl)
		gpiod_set_value_cansleep(dcp->spk_ctl, 0);

	if (!IS_ERR(dcp->mclk))
		clk_disable_unprepare(dcp->mclk);
}

static struct snd_soc_dai_ops dummy_codec_dai_ops = {
	.startup	= dummy_codec_startup,
	.shutdown	= dummy_codec_shutdown,
};

struct snd_soc_dai_driver dummy_dai = {
	.name = "dummy_codec",
	.playback = {
		.stream_name = "Dummy Playback",
		.channels_min = 1,
		.channels_max = 384,
		.rates = SNDRV_PCM_RATE_CONTINUOUS,
		.formats = (SNDRV_PCM_FMTBIT_S8 |
			    SNDRV_PCM_FMTBIT_S16_LE |
			    SNDRV_PCM_FMTBIT_S20_3LE |
			    SNDRV_PCM_FMTBIT_S24_LE |
			    SNDRV_PCM_FMTBIT_S32_LE),
	},
	.capture = {
		.stream_name = "Dummy Capture",
		.channels_min = 1,
		.channels_max = 384,
		.rates = SNDRV_PCM_RATE_CONTINUOUS,
		.formats = (SNDRV_PCM_FMTBIT_S8 |
			    SNDRV_PCM_FMTBIT_S16_LE |
			    SNDRV_PCM_FMTBIT_S20_3LE |
			    SNDRV_PCM_FMTBIT_S24_LE |
			    SNDRV_PCM_FMTBIT_S32_LE),
	},
	.ops = &dummy_codec_dai_ops,
};

static const struct snd_soc_component_driver soc_dummy_codec;

static int rockchip_dummy_codec_probe(struct platform_device *pdev)
{
	struct dummy_codec_priv *dcp;

	dcp = devm_kzalloc(&pdev->dev, sizeof(*dcp), GFP_KERNEL);
	if (!dcp)
		return -ENOMEM;

	platform_set_drvdata(pdev, dcp);

	/* optional mclk, if needs, assign mclk in dts node */
	dcp->mclk = devm_clk_get(&pdev->dev, "mclk");
	if (IS_ERR(dcp->mclk)) {
		if (PTR_ERR(dcp->mclk) == -EPROBE_DEFER)
			return -EPROBE_DEFER;
		else if (PTR_ERR(dcp->mclk) != -ENOENT)
			return -EINVAL;
	}

	/*
	 * optional speaker amplifier enable, active high.
	 * GPIOD_OUT_LOW 保证 probe 完就是关的 —— 开机不播放时功放不上电，
	 * 从而没有静态嘶声。
	 */
	dcp->spk_ctl = devm_gpiod_get_optional(&pdev->dev, "spk-ctl",
					       GPIOD_OUT_LOW);
	if (IS_ERR(dcp->spk_ctl))
		return dev_err_probe(&pdev->dev, PTR_ERR(dcp->spk_ctl),
				     "failed to get spk-ctl gpio\n");
	if (dcp->spk_ctl)
		dev_info(&pdev->dev, "spk-ctl-gpio %d (playback-gated)\n",
			 desc_to_gpio(dcp->spk_ctl));

	return devm_snd_soc_register_component(&pdev->dev, &soc_dummy_codec,
					       &dummy_dai, 1);
}

static const struct of_device_id rockchip_dummy_codec_of_match[] = {
	{ .compatible = "rockchip,dummy-codec", },
	{},
};
MODULE_DEVICE_TABLE(of, rockchip_dummy_codec_of_match);

static struct platform_driver rockchip_dummy_codec_driver = {
	.driver = {
		.name = "dummy_codec",
		.of_match_table = of_match_ptr(rockchip_dummy_codec_of_match),
	},
	.probe = rockchip_dummy_codec_probe,
};

module_platform_driver(rockchip_dummy_codec_driver);

MODULE_AUTHOR("Sugar <sugar.zhang@rock-chips.com>");
MODULE_DESCRIPTION("Rockchip Dummy Codec Driver");
MODULE_LICENSE("GPL v2");

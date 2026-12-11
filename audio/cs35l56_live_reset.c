// SPDX-License-Identifier: GPL-2.0
/*
 * Transient helper module to restore CS35L56 Rev B0 FIRMWARE_MISSING state
 * across the four SoundWire Link 0 amplifiers (sdw:0:0:01fa:3556:01:0..3)
 * when DSP firmware is installed after cold boot (where an earlier unpatched
 * wm_adsp boot zeroed CS35L56_PROTECTION_STATUS in Halo YMEM).
 *
 * Returns -EAGAIN after updating all amplifiers so no module remains loaded.
 */

#include <linux/device.h>
#include <linux/errno.h>
#include <linux/init.h>
#include <linux/module.h>
#include <linux/pm_runtime.h>
#include <linux/regmap.h>
#include <linux/soundwire/sdw.h>
#include <linux/soundwire/sdw_type.h>

#define CS35L56_B0_PROTECTION_STATUS	0x034000d8
#define CS35L56_FIRMWARE_MISSING	0x00000001

static const struct reg_sequence cs35l56_b0_fw_missing_seq[] = {
	{ CS35L56_B0_PROTECTION_STATUS, CS35L56_FIRMWARE_MISSING },
};

static const char * const hp_8e6a_amps[] = {
	"sdw:0:0:01fa:3556:01:0",
	"sdw:0:0:01fa:3556:01:1",
	"sdw:0:0:01fa:3556:01:2",
	"sdw:0:0:01fa:3556:01:3",
};

static int __init cs35l56_live_reset_init(void)
{
	int i, ret;

	for (i = 0; i < ARRAY_SIZE(hp_8e6a_amps); i++) {
		struct device *dev;
		struct regmap *regmap;
		unsigned int prot_sts = 0;

		dev = bus_find_device_by_name(&sdw_bus_type, NULL, hp_8e6a_amps[i]);
		if (!dev)
			continue;

		ret = pm_runtime_get_sync(dev);
		if (ret >= 0) {
			regmap = dev_get_regmap(dev, NULL);
			if (regmap) {
				ret = regmap_multi_reg_write_bypassed(
					regmap, cs35l56_b0_fw_missing_seq,
					ARRAY_SIZE(cs35l56_b0_fw_missing_seq));
				regmap_read_bypassed(
					regmap, CS35L56_B0_PROTECTION_STATUS,
					&prot_sts);
				pr_info("cs35l56_live_reset: %s armed fw_missing (ret=%d, prot_sts=0x%x)\n",
					hp_8e6a_amps[i], ret, prot_sts);
			}
		}
		pm_runtime_put_sync(dev);
		put_device(dev);
	}

	return -EAGAIN;
}

static void __exit cs35l56_live_reset_exit(void)
{
}

module_init(cs35l56_live_reset_init);
module_exit(cs35l56_live_reset_exit);

MODULE_DESCRIPTION("Transient CS35L56 Rev B0 SoundWire FIRMWARE_MISSING helper");
MODULE_LICENSE("GPL");

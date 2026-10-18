// SPDX-License-Identifier: GPL-2.0
/*
 * gemini_simplefb - expose the MediaTek LK framebuffer of the
 * Planet Computers Gemini PDA as a simple-framebuffer device.
 *
 * The Gemini bootloader (a heavily modified LK) initialises the display
 * and passes the framebuffer geometry to the kernel through properties in
 * /chosen (atag,videolfb-*).  Mainline does not parse these ATAG-style
 * properties, so this module reads them and registers a regular
 * "simple-framebuffer" platform device, which lets fbcon and fbdev
 * userspace use the already-initialised scanout buffer.
 *
 * The module refuses to register the framebuffer if it overlaps System
 * RAM (that would mean the kernel may hand out those pages to someone
 * else).  Use force=1 to override after making sure the region is safe,
 * e.g. by adding a reserved-memory node.
 */

#include <linux/ioport.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_data/simplefb.h>
#include <linux/platform_device.h>
#include <linux/string.h>

#define DRV_NAME "gemini_simplefb"

static unsigned int width = 1080;
module_param(width, uint, 0444);
MODULE_PARM_DESC(width, "Framebuffer width in pixels (default: 1080)");

static unsigned int height = 2160;
module_param(height, uint, 0444);
MODULE_PARM_DESC(height, "Framebuffer height in pixels (default: 2160)");

static unsigned int stride;
module_param(stride, uint, 0444);
MODULE_PARM_DESC(stride, "Framebuffer stride in bytes (default: width * 4)");

static char *format = "a8r8g8b8";
module_param(format, charp, 0444);
MODULE_PARM_DESC(format, "simplefb pixel format (default: a8r8g8b8)");

static bool force;
module_param(force, bool, 0644);
MODULE_PARM_DESC(force, "Register even if the buffer overlaps System RAM");

static struct platform_device *gemini_fb_pdev;

static int __init gemini_simplefb_init(void)
{
	struct simplefb_platform_data pdata = { };
	struct device_node *chosen;
	struct resource res = { };
	u32 base_hi = 0, base_lo = 0, size = 0;
	u64 base;

	chosen = of_find_node_by_path("/chosen");
	if (!chosen) {
		pr_err(DRV_NAME ": no /chosen node, cannot find LK framebuffer\n");
		return -ENODEV;
	}

	of_property_read_u32(chosen, "atag,videolfb-fb_base_h", &base_hi);
	of_property_read_u32(chosen, "atag,videolfb-fb_base_l", &base_lo);
	of_property_read_u32(chosen, "atag,videolfb-vramSize", &size);
	of_node_put(chosen);

	base = ((u64)base_hi << 32) | base_lo;

	if (!base_lo || !size) {
		pr_err(DRV_NAME ": LK did not provide a framebuffer "
		       "(base=%#llx size=%#x)\n", (unsigned long long)base, size);
		return -ENODEV;
	}

	if (!stride)
		stride = width * 4;

	if (base + size > 0x100000000ULL && base_hi == 0) {
		pr_err(DRV_NAME ": framebuffer base/size overflow\n");
		return -EINVAL;
	}

	/*
	 * If the framebuffer lives inside System RAM, the page allocator
	 * may already own those pages.  Refuse unless the user insists.
	 */
	if (region_intersects(base, size, IORESOURCE_SYSTEM_RAM,
			      IORES_DESC_NONE) != REGION_DISJOINT) {
		pr_warn(DRV_NAME ": framebuffer %#llx-%#llx overlaps System RAM\n",
			(unsigned long long)base,
			(unsigned long long)(base + size - 1));
		if (!force) {
			pr_warn(DRV_NAME ": refusing to register (use force=1 "
				"only if you reserved this memory)\n");
			return -EBUSY;
		}
	}

	pdata.width = width;
	pdata.height = height;
	pdata.stride = stride;
	pdata.format = format;

	res.start = base;
	res.end = base + size - 1;
	res.flags = IORESOURCE_MEM;

	gemini_fb_pdev = platform_device_register_resndata(NULL,
			"simple-framebuffer", PLATFORM_DEVID_NONE,
			&res, 1, &pdata, sizeof(pdata));
	if (IS_ERR(gemini_fb_pdev)) {
		pr_err(DRV_NAME ": failed to register framebuffer: %ld\n",
		       PTR_ERR(gemini_fb_pdev));
		return PTR_ERR(gemini_fb_pdev);
	}

	pr_info(DRV_NAME ": LK framebuffer %#llx-%#llx, %ux%u, stride %u\n",
		(unsigned long long)base, (unsigned long long)(base + size - 1),
		width, height, stride);

	return 0;
}

static void __exit gemini_simplefb_exit(void)
{
	if (!IS_ERR_OR_NULL(gemini_fb_pdev))
		platform_device_unregister(gemini_fb_pdev);
}

module_init(gemini_simplefb_init);
module_exit(gemini_simplefb_exit);

MODULE_AUTHOR("plant-gemini-pda-linux project");
MODULE_DESCRIPTION("Planet Gemini PDA LK framebuffer glue");
MODULE_LICENSE("GPL");
MODULE_SOFTDEP("pre: simplefb");

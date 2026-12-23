// SPDX-License-Identifier: GPL-2.0-only
#include <linux/atomic.h>
#include <linux/ctype.h>
#include <linux/err.h>
#include <linux/fs.h>
#include <linux/gpio.h>
#include <linux/gpio/consumer.h>
#include <linux/interrupt.h>
#include <linux/jiffies.h>
#include <linux/kref.h>
#include <linux/miscdevice.h>
#include <linux/module.h>
#include <linux/of_gpio.h>
#include <linux/platform_device.h>
#include <linux/poll.h>
#include <linux/proc_fs.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/timer.h>
#include <linux/uaccess.h>
#include <linux/wait.h>

#define WIEGAND_MAX_BITS		34
#define WIEGAND_READ_SIZE		10
#define WIEGAND_FRAME_TIMEOUT_MS	250

struct zed_wiegand {
	struct miscdevice miscdev;
	struct proc_dir_entry *proc;
	struct timer_list timer;
	wait_queue_head_t read_wait;
	spinlock_t lock;
	struct kref kref;
	atomic_t opened;
	u8 bits[WIEGAND_MAX_BITS];
	unsigned int bit_count;
	unsigned int users;
	unsigned long generation;
	u32 value;
	int d0_irq;
	int d1_irq;
	bool overflow;
	bool ready;
	bool removing;
};

static void zed_wiegand_free(struct kref *kref)
{
	kfree(container_of(kref, struct zed_wiegand, kref));
}

static int zed_wiegand_acquire(struct zed_wiegand *wg)
{
	unsigned long flags;
	int ret = 0;

	spin_lock_irqsave(&wg->lock, flags);
	if (wg->removing) {
		ret = -ENODEV;
	} else {
		if (!wg->users) {
			wg->generation++;
			wg->bit_count = 0;
			wg->overflow = false;
			wg->ready = false;
		}
		wg->users++;
		kref_get(&wg->kref);
	}
	spin_unlock_irqrestore(&wg->lock, flags);

	return ret;
}

static void zed_wiegand_put(struct zed_wiegand *wg)
{
	unsigned long flags;
	bool last;

	spin_lock_irqsave(&wg->lock, flags);
	if (WARN_ON(!wg->users)) {
		spin_unlock_irqrestore(&wg->lock, flags);
		return;
	}
	wg->users--;
	last = !wg->users;
	if (last) {
		wg->generation++;
		wg->bit_count = 0;
		wg->overflow = false;
		wg->ready = false;
		wg->value = 0;
	}
	spin_unlock_irqrestore(&wg->lock, flags);

	if (last)
		timer_delete_sync(&wg->timer);
	kref_put(&wg->kref, zed_wiegand_free);
}

static int zed_wiegand_open(struct inode *inode, struct file *file)
{
	struct miscdevice *misc = file->private_data;
	struct zed_wiegand *wg = container_of(misc, struct zed_wiegand, miscdev);
	int ret;

	if (atomic_cmpxchg(&wg->opened, 0, 1))
		return -EBUSY;

	ret = zed_wiegand_acquire(wg);
	if (ret) {
		atomic_set(&wg->opened, 0);
		return ret;
	}
	file->private_data = wg;

	return nonseekable_open(inode, file);
}

static int zed_wiegand_proc_open(struct inode *inode, struct file *file)
{
	struct zed_wiegand *wg = pde_data(inode);
	int ret;

	if (!try_module_get(THIS_MODULE))
		return -ENODEV;
	ret = zed_wiegand_acquire(wg);
	if (ret) {
		module_put(THIS_MODULE);
		return ret;
	}
	file->private_data = wg;

	return nonseekable_open(inode, file);
}

static int zed_wiegand_do_release(struct zed_wiegand *wg)
{
	zed_wiegand_put(wg);

	return 0;
}

static int zed_wiegand_release(struct inode *inode, struct file *file)
{
	struct zed_wiegand *wg = file->private_data;

	atomic_set(&wg->opened, 0);

	return zed_wiegand_do_release(wg);
}

static int zed_wiegand_proc_release(struct inode *inode, struct file *file)
{
	struct zed_wiegand *wg = file->private_data;
	int ret;

	ret = zed_wiegand_do_release(wg);
	module_put(THIS_MODULE);

	return ret;
}

static ssize_t zed_wiegand_read(struct file *file, char __user *buffer,
				size_t count, loff_t *ppos)
{
	struct zed_wiegand *wg = file->private_data;
	char text[13] = {};
	unsigned long flags;
	u32 value;
	int ret;

	if (count < WIEGAND_READ_SIZE)
		return -EINVAL;

	for (;;) {
		spin_lock_irqsave(&wg->lock, flags);
		if (wg->removing) {
			spin_unlock_irqrestore(&wg->lock, flags);
			return -ENODEV;
		}
		if (wg->ready) {
			value = wg->value;
			wg->ready = false;
			spin_unlock_irqrestore(&wg->lock, flags);
			break;
		}
		spin_unlock_irqrestore(&wg->lock, flags);

		if (file->f_flags & O_NONBLOCK)
			return -EAGAIN;
		ret = wait_event_interruptible(wg->read_wait,
				READ_ONCE(wg->ready) || READ_ONCE(wg->removing));
		if (ret)
			return -EPERM;
	}

	snprintf(text, sizeof(text), "%d\n", (s32)value);
	if (copy_to_user(buffer, text, WIEGAND_READ_SIZE))
		return -EFAULT;

	return WIEGAND_READ_SIZE;
}

static __poll_t zed_wiegand_poll(struct file *file, poll_table *wait)
{
	struct zed_wiegand *wg = file->private_data;
	__poll_t mask = 0;
	unsigned long flags;

	poll_wait(file, &wg->read_wait, wait);
	spin_lock_irqsave(&wg->lock, flags);
	if (wg->removing)
		mask = EPOLLERR | EPOLLHUP;
	else if (wg->ready)
		mask = EPOLLIN | EPOLLRDNORM;
	spin_unlock_irqrestore(&wg->lock, flags);

	return mask;
}

static ssize_t zed_wiegand_proc_write(struct file *file,
				      const char __user *buffer, size_t count,
				      loff_t *ppos)
{
	char text[2];
	unsigned int value;

	if (count < sizeof(text))
		return -EINVAL;
	if (copy_from_user(text, buffer, sizeof(text)))
		return -EFAULT;
	if (!isdigit(text[0]) || !isdigit(text[1]))
		return -EINVAL;

	value = (text[0] - '0') * 10 + text[1] - '0';
	pr_info("zed_wiegand: proc write value=%u\n", value);
	if (value == 11)
		pr_info("zed_wiegand: send test requested; output is not implemented\n");

	return count;
}

static const struct file_operations zed_wiegand_fops = {
	.owner = THIS_MODULE,
	.open = zed_wiegand_open,
	.release = zed_wiegand_release,
	.read = zed_wiegand_read,
	.poll = zed_wiegand_poll,
	.llseek = noop_llseek,
};

static const struct proc_ops zed_wiegand_proc_ops = {
	.proc_open = zed_wiegand_proc_open,
	.proc_release = zed_wiegand_proc_release,
	.proc_read = zed_wiegand_read,
	.proc_write = zed_wiegand_proc_write,
	.proc_poll = zed_wiegand_poll,
	.proc_lseek = noop_llseek,
};

static bool zed_wiegand_decode(const u8 *bits, unsigned int count, u32 *value)
{
	unsigned int i;
	unsigned int middle;
	u8 parity = 0;
	u32 result = 0;

	if (count != 26 && count != WIEGAND_MAX_BITS)
		return false;

	middle = count / 2;
	for (i = 1; i < middle; i++)
		parity ^= bits[i];
	if (bits[0] != parity)
		return false;

	parity = 0;
	for (i = middle; i < count - 1; i++)
		parity ^= bits[i];
	if (bits[count - 1] != (parity ^ 1))
		return false;

	for (i = 1; i < count - 1; i++)
		result = (result << 1) | bits[i];
	*value = result;

	return true;
}

static irqreturn_t zed_wiegand_irq(int irq, void *data)
{
	struct zed_wiegand *wg = data;
	unsigned int bit = irq == wg->d1_irq;

	spin_lock(&wg->lock);
	if (wg->removing || !wg->users) {
		spin_unlock(&wg->lock);
		return IRQ_HANDLED;
	}
	if (wg->bit_count < WIEGAND_MAX_BITS)
		wg->bits[wg->bit_count++] = bit;
	else
		wg->overflow = true;
	if (wg->bit_count == 1)
		mod_timer(&wg->timer,
			  jiffies + msecs_to_jiffies(WIEGAND_FRAME_TIMEOUT_MS));
	spin_unlock(&wg->lock);

	return IRQ_HANDLED;
}

static void zed_wiegand_timer(struct timer_list *timer)
{
	struct zed_wiegand *wg = timer_container_of(wg, timer, timer);
	u8 bits[WIEGAND_MAX_BITS];
	unsigned long flags;
	unsigned long generation;
	unsigned int count;
	bool overflow;
	bool wake = false;
	u32 value;

	spin_lock_irqsave(&wg->lock, flags);
	count = wg->bit_count;
	overflow = wg->overflow;
	generation = wg->generation;
	if (count <= WIEGAND_MAX_BITS)
		memcpy(bits, wg->bits, count);
	wg->bit_count = 0;
	wg->overflow = false;
	spin_unlock_irqrestore(&wg->lock, flags);

	if (overflow || !zed_wiegand_decode(bits, count, &value))
		return;

	spin_lock_irqsave(&wg->lock, flags);
	if (!wg->removing && wg->users && wg->generation == generation) {
		wg->value = value;
		wg->ready = true;
		wake = true;
	}
	spin_unlock_irqrestore(&wg->lock, flags);
	if (wake)
		wake_up_interruptible(&wg->read_wait);
}

static int zed_wiegand_request_gpio(struct platform_device *pdev,
				    const char *plural, const char *singular,
				    const char *label, int *irq,
				    irq_handler_t handler)
{
	struct device *dev = &pdev->dev;
	struct zed_wiegand *wg = platform_get_drvdata(pdev);
	struct gpio_desc *desc;
	int gpio;
	int ret;

	gpio = of_get_named_gpio(dev->of_node, plural, 0);
	if (gpio == -ENOENT)
		gpio = of_get_named_gpio(dev->of_node, singular, 0);
	if (gpio < 0)
		return dev_err_probe(dev, gpio, "missing %s/%s\n", plural,
				     singular);

	ret = devm_gpio_request_one(dev, gpio, GPIOF_IN, label);
	if (ret)
		return dev_err_probe(dev, ret, "request %s GPIO %d failed\n",
				     label, gpio);
	desc = gpio_to_desc(gpio);
	if (!desc)
		return -EPROBE_DEFER;
	*irq = gpiod_to_irq(desc);
	if (*irq < 0)
		return dev_err_probe(dev, *irq, "%s has no IRQ\n", label);

	return devm_request_irq(dev, *irq, handler, IRQF_TRIGGER_FALLING,
				label, wg);
}

static int zed_wiegand_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct zed_wiegand *wg;
	int ret;

	wg = kzalloc(sizeof(*wg), GFP_KERNEL);
	if (!wg)
		return -ENOMEM;

	kref_init(&wg->kref);
	atomic_set(&wg->opened, 0);
	spin_lock_init(&wg->lock);
	init_waitqueue_head(&wg->read_wait);
	timer_setup(&wg->timer, zed_wiegand_timer, 0);
	wg->d0_irq = -1;
	wg->d1_irq = -1;
	platform_set_drvdata(pdev, wg);

	ret = zed_wiegand_request_gpio(pdev, "d0-gpios", "d0-gpio",
				       "wiegand_d0", &wg->d0_irq, zed_wiegand_irq);
	if (ret)
		goto err_put;
	ret = zed_wiegand_request_gpio(pdev, "d1-gpios", "d1-gpio",
				       "wiegand_d1", &wg->d1_irq, zed_wiegand_irq);
	if (ret)
		goto err_put;

	wg->miscdev.minor = MISC_DYNAMIC_MINOR;
	wg->miscdev.name = "wiegand";
	wg->miscdev.fops = &zed_wiegand_fops;
	wg->miscdev.parent = dev;
	ret = misc_register(&wg->miscdev);
	if (ret)
		goto err_put;

	wg->proc = proc_create_data("zed_wiegand", 0666, NULL,
				    &zed_wiegand_proc_ops, wg);
	if (!wg->proc) {
		ret = -ENOMEM;
		goto err_misc;
	}

	dev_info(dev, "D0 IRQ %d, D1 IRQ %d, /dev/wiegand and /proc/zed_wiegand ready\n",
		 wg->d0_irq, wg->d1_irq);

	return 0;

err_misc:
	misc_deregister(&wg->miscdev);
err_put:
	platform_set_drvdata(pdev, NULL);
	kref_put(&wg->kref, zed_wiegand_free);
	return ret;
}

static void zed_wiegand_remove(struct platform_device *pdev)
{
	struct zed_wiegand *wg = platform_get_drvdata(pdev);
	unsigned long flags;

	spin_lock_irqsave(&wg->lock, flags);
	wg->removing = true;
	wg->generation++;
	spin_unlock_irqrestore(&wg->lock, flags);
	wake_up_interruptible(&wg->read_wait);

	misc_deregister(&wg->miscdev);
	proc_remove(wg->proc);
	devm_free_irq(&pdev->dev, wg->d1_irq, wg);
	devm_free_irq(&pdev->dev, wg->d0_irq, wg);
	timer_delete_sync(&wg->timer);
	platform_set_drvdata(pdev, NULL);
	kref_put(&wg->kref, zed_wiegand_free);
}

static const struct of_device_id zed_wiegand_of_match[] = {
	{ .compatible = "zed,wiegand" },
	{ }
};
MODULE_DEVICE_TABLE(of, zed_wiegand_of_match);

static struct platform_driver zed_wiegand_driver = {
	.probe = zed_wiegand_probe,
	.remove = zed_wiegand_remove,
	.driver = {
		.name = "zed-wiegand",
		.of_match_table = zed_wiegand_of_match,
	},
};
module_platform_driver(zed_wiegand_driver);

MODULE_DESCRIPTION("GM800 ZED Wiegand D0/D1 receiver");
MODULE_LICENSE("GPL");

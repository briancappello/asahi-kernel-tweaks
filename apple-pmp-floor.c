// SPDX-License-Identifier: GPL-2.0-only OR MIT
/*
 * Standalone demand-driven PMP CPU/GPU memory-floor governor for Apple M2 (T8112)
 * on Fedora Asahi Remix (fairydust) kernels.
 *
 * Ported from aurora-silicon/linux drivers/pmdomain/apple/pmp-floor.c and
 * pmp-floor-gov.h. Keeps PMP active for low idle/battery power while raising
 * the SOC-DEV-DVFS floor on PACC0 (fabric class 0x21 level 2, DCS class 0x25
 * level 4) under load and dropping back to valid level 0 after hold_ms of idle.
 */

#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

#include <linux/atomic.h>
#include <linux/cpu.h>
#include <linux/cpufreq.h>
#include <linux/cpuhotplug.h>
#include <linux/io.h>
#include <linux/jiffies.h>
#include <linux/kernel.h>
#include <linux/kobject.h>
#include <linux/kstrtox.h>
#include <linux/ktime.h>
#include <linux/math64.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/of_address.h>
#include <linux/ratelimit.h>
#include <linux/reboot.h>
#include <linux/slab.h>
#include <linux/suspend.h>
#include <linux/sysfs.h>
#include <linux/tick.h>
#include <linux/workqueue.h>

#include "pmp-floor-gov.h"

#define PMP_REPORT_STATUS_OFF	0x10ULL
#define PMP_REPORT_READY	0x1ULL
#define PMP_T8112_PS_REQ_OFF	0xa00ULL
#define PMP_T8112_PS_ACK_OFF	0xa40ULL
#define PMP_T8112_GFX_PS_BIT	BIT_ULL(4)
#define PMP_T8112_GFX_SMC_OFF	0xea0ULL

#define PMP_FLOOR_CPU_BUSY_PCT		80
#define PMP_FLOOR_CPU_SUM_PCT		90
#define PMP_FLOOR_GPU_ENERGY_THRESH	20000ULL /* gfx_to_smc[0] delta per 30ms (~3.3k idle, ~100k load) */
#define PMP_FLOOR_RAISE_SAMPLES		2
#define PMP_FLOOR_HOLD_MS		500
#define PMP_FLOOR_MIN_INTERVAL_MS	100
#define PMP_FLOOR_SAMPLE_MS		30
#define PMP_FLOOR_START_POLLS		60

struct pmp_floor_idle {
	struct delayed_work work;
	struct pmp_floor_ctx *f;
};

struct pmp_floor_ctx {
	void __iomem *base;
	void __iomem *update_pacc0;
	void __iomem *update_eacc0;
	void __iomem *state;
	struct device_node *rep_np;
	struct device_node *pmp_np;
	struct kobject *kobj;

	struct mutex lock;
	struct delayed_work start_work;
	struct delayed_work work;
	struct pmp_floor_idle __percpu *idle;
	struct hlist_node hp_node;
	int hp_state;
	struct notifier_block reboot_nb;
	struct notifier_block pm_nb;
	struct ratelimit_state rs;

	struct pmp_floor_gov gov;
	struct pmp_floor_gov_cfg cfg;
	struct pmp_floor_layout layout;

	u64 on;
	bool admitted;
	bool enabled;
	bool stopped;
	bool suspended;
	bool all_clients;
	bool gpu_ps_ack;
	const char *why;
	unsigned int start_polls;

	u64 initial;
	u64 word;
	u64 writes;
	u64 resp[4];

	bool primed;
	u64 *cpu_idle;
	u64 *cpu_wall;
	unsigned int *cluster_sum;
	unsigned long next_sample;
	unsigned int cpu_pct;
	unsigned int cpu_sum;
	bool gpu_active;
	u64 gpu_energy_prev;
	u64 gpu_energy_ns;
	u64 gpu_energy_rate;
	u64 gpu_energy_thresh;
	unsigned int reason;
	unsigned int raise_reason;

	u64 samples;
	u64 raises;
	u64 drops;
	u64 held_ns;
	u64 raised_at;
};

static struct pmp_floor_ctx *g_floor;

static void pmp_floor_read_state(struct pmp_floor_ctx *f)
{
	unsigned int i;

	for (i = 0; i < ARRAY_SIZE(f->resp); i++)
		f->resp[i] = readq(f->state + PMP_FLOOR_READ(i));
}

/* Never followed by a read of the request word (PMP SRAM update semantics). */
static void pmp_floor_write(struct pmp_floor_ctx *f, u64 word)
{
	lockdep_assert_held(&f->lock);
	writeq(word, f->update_pacc0);
	if (f->all_clients && f->update_eacc0)
		writeq(word, f->update_eacc0);
	f->word = word;
	f->writes++;
}

static void pmp_floor_raise(struct pmp_floor_ctx *f, u64 now)
{
	pmp_floor_read_state(f);
	pmp_floor_write(f, f->on);
	f->raises++;
	f->raised_at = now;
	f->raise_reason = f->reason;
	if (__ratelimit(&f->rs))
		pr_debug("raise (%s%s cpu=%u%% sum=%u%%) word %#llx DVFS-STATE %#llx\n",
			 f->reason & 1 ? "cpu" : "", f->reason & 2 ? "gpu" : "",
			 f->cpu_pct, f->cpu_sum, f->word, f->resp[0]);
}

static void pmp_floor_release(struct pmp_floor_ctx *f, u64 now, const char *why)
{
	bool was = f->gov.raised;

	lockdep_assert_held(&f->lock);
	if (was) {
		f->held_ns += now - f->raised_at;
		f->drops++;
	}
	pmp_floor_gov_reset(&f->gov, now);
	if (f->word == PMP_FLOOR_VALID || (!f->writes && pmp_floor_initial_ok(f->word)))
		return;
	writeq(PMP_FLOOR_VALID, f->update_pacc0);
	if (f->update_eacc0 && f->all_clients)
		writeq(PMP_FLOOR_VALID, f->update_eacc0);
	f->word = PMP_FLOOR_VALID;
	f->writes++;
	if (was && __ratelimit(&f->rs))
		pr_debug("release (%s) after %llu ms held\n",
			 why, div_u64(now - f->raised_at, NSEC_PER_MSEC));
}

static void pmp_floor_cancel_idle(struct pmp_floor_ctx *f)
{
	unsigned int cpu;

	for_each_possible_cpu(cpu)
		cancel_delayed_work(&per_cpu_ptr(f->idle, cpu)->work);
}

static void pmp_floor_queue(struct pmp_floor_ctx *f)
{
	unsigned int cpu;
	unsigned long delay = msecs_to_jiffies(PMP_FLOOR_SAMPLE_MS);

	lockdep_assert_held(&f->lock);
	if (f->stopped || f->suspended || !f->enabled)
		return;
	if (f->gov.raised || f->gov.streak > 0) {
		pmp_floor_cancel_idle(f);
		mod_delayed_work(system_freezable_power_efficient_wq, &f->work, delay);
	} else {
		cancel_delayed_work(&f->work);
		cpus_read_lock();
		for_each_online_cpu(cpu)
			queue_delayed_work_on(cpu, system_freezable_power_efficient_wq,
					      &per_cpu_ptr(f->idle, cpu)->work, delay);
		cpus_read_unlock();
	}
}

static void pmp_floor_prime(struct pmp_floor_ctx *f)
{
	f->primed = false;
	f->gov.streak = 0;
	f->gpu_energy_prev = 0;
	f->gpu_energy_ns = 0;
	f->gpu_energy_rate = 0;
}

static void pmp_floor_sample_cpus(struct pmp_floor_ctx *f, u64 period,
				  unsigned int *cpct, unsigned int *csum)
{
	unsigned int cpu;

	memset(f->cluster_sum, 0, nr_cpu_ids * sizeof(*f->cluster_sum));
	cpus_read_lock();
	for_each_possible_cpu(cpu)
		if (!cpu_online(cpu))
			f->cpu_wall[cpu] = 0;
	for_each_online_cpu(cpu) {
		u64 wall, idle = get_cpu_idle_time_us(cpu, NULL);

		idle += get_cpu_iowait_time_us(cpu, &wall);
		if (f->primed && f->cpu_wall[cpu] && wall > f->cpu_wall[cpu] &&
		    (wall - f->cpu_wall[cpu]) * NSEC_PER_USEC <= 10 * period) {
			unsigned int pct = pmp_floor_cpu_pct(f->cpu_idle[cpu], f->cpu_wall[cpu],
							     idle, wall);
			struct cpufreq_policy *pol = cpufreq_cpu_get(cpu);
			unsigned int key = pol ? cpumask_first(pol->related_cpus) : 0;

			if (pol)
				cpufreq_cpu_put(pol);

			*cpct = max(*cpct, pct);
			if (key < nr_cpu_ids) {
				f->cluster_sum[key] += pct;
				*csum = max(*csum, f->cluster_sum[key]);
			}
		}
		f->cpu_idle[cpu] = idle;
		f->cpu_wall[cpu] = wall;
	}
	cpus_read_unlock();
}

static void pmp_floor_sample(struct pmp_floor_ctx *f)
{
	u64 now = ktime_get_ns();
	u64 period = (u64)PMP_FLOOR_SAMPLE_MS * NSEC_PER_MSEC;
	u64 gfx0 = readq(f->base + PMP_T8112_GFX_SMC_OFF);
	unsigned int cpct = 0, csum = 0;
	bool gpu_on, gpu_busy = false;
	enum pmp_floor_action act;

	f->samples++;
	pmp_floor_sample_cpus(f, period, &cpct, &csum);
	gpu_on = !!(readq(f->base + PMP_T8112_PS_ACK_OFF) & PMP_T8112_GFX_PS_BIT);

	if (f->primed && f->gpu_energy_ns && now > f->gpu_energy_ns &&
	    gfx0 >= f->gpu_energy_prev && (now - f->gpu_energy_ns) <= 10 * period) {
		u64 dt = now - f->gpu_energy_ns;
		u64 delta = gfx0 - f->gpu_energy_prev;

		f->gpu_energy_rate = div64_u64(delta * period, dt);
		if (f->gpu_energy_thresh && f->gpu_energy_rate >= f->gpu_energy_thresh)
			gpu_busy = true;
	} else {
		f->gpu_energy_rate = 0;
	}
	f->gpu_energy_prev = gfx0;
	f->gpu_energy_ns = now;

	f->cpu_pct = cpct;
	f->cpu_sum = csum;
	f->gpu_active = gpu_on;
	f->reason = (f->primed && pmp_floor_cpu_demand(&f->cfg, cpct, csum)) |
		    ((f->primed && (gpu_busy || (f->gpu_ps_ack && gpu_on))) ? 2U : 0U);
	f->primed = true;

	act = pmp_floor_gov_step(&f->gov, &f->cfg, now, f->reason != 0);
	if (act == PMP_FLOOR_RAISE) {
		pmp_floor_raise(f, now);
	} else if (act == PMP_FLOOR_DROP) {
		f->gov.raised = true;
		pmp_floor_release(f, now, "idle");
	}
}

static void pmp_floor_run(struct pmp_floor_ctx *f)
{
	mutex_lock(&f->lock);
	if (!f->stopped && !f->suspended && f->enabled) {
		if (!f->primed || time_after_eq(jiffies, f->next_sample)) {
			f->next_sample = jiffies + msecs_to_jiffies(PMP_FLOOR_SAMPLE_MS);
			pmp_floor_sample(f);
		}
		pmp_floor_queue(f);
	}
	mutex_unlock(&f->lock);
}

static void pmp_floor_work(struct work_struct *work)
{
	pmp_floor_run(container_of(to_delayed_work(work), struct pmp_floor_ctx, work));
}

static void pmp_floor_idle_work(struct work_struct *work)
{
	struct pmp_floor_idle *i = container_of(to_delayed_work(work),
						struct pmp_floor_idle, work);

	pmp_floor_run(i->f);
}

static int pmp_floor_admit(struct pmp_floor_ctx *f)
{
	const u8 *dev, *rng;
	int dlen = 0, rlen = 0;
	struct resource res;
	u64 status;

	lockdep_assert_held(&f->lock);
	dev = of_get_property(f->pmp_np, "apple,tunable-soc-device", &dlen);
	rng = of_get_property(f->pmp_np, "apple,tunable-ptd-range", &rlen);
	f->why = pmp_floor_tables_check_ordered(dev, dlen > 0 ? dlen : 0,
						rng, rlen > 0 ? rlen : 0,
						&f->layout, true);
	if (f->why)
		return -EINVAL;
	if (of_address_to_resource(f->rep_np, 0, &res) ||
	    resource_size(&res) < pmp_floor_layout_end(&f->layout)) {
		f->why = "report resource too small";
		return -EINVAL;
	}
	status = readq(f->base + PMP_REPORT_STATUS_OFF);
	if (status != PMP_REPORT_READY)
		return -EAGAIN;

	f->update_pacc0 = f->base + pmp_floor_req_update(&f->layout);
	f->update_eacc0 = f->base + PMP_FLOOR_UPDATE(f->layout.cpu_first);
	f->state = f->base + pmp_floor_state_read(&f->layout, 0);
	pmp_floor_read_state(f);

	/* Single pre-write read of PACC0 to verify no other producer owns it. */
	f->initial = readq(f->base + pmp_floor_req_read(&f->layout));
	f->word = f->initial;
	if (!pmp_floor_initial_ok(f->initial)) {
		f->why = "PACC0 request held by another producer";
		return -EBUSY;
	}
	return 0;
}

static void pmp_floor_start_work(struct work_struct *work)
{
	struct pmp_floor_ctx *f = container_of(to_delayed_work(work),
					       struct pmp_floor_ctx, start_work);
	int ret;

	mutex_lock(&f->lock);
	if (f->stopped || f->suspended)
		goto out;
	ret = pmp_floor_admit(f);
	if (ret == -EAGAIN) {
		if (++f->start_polls >= PMP_FLOOR_START_POLLS) {
			f->why = "PMP never reported READY";
			pr_warn("refused: %s\n", f->why);
		} else {
			queue_delayed_work(system_freezable_power_efficient_wq,
					   &f->start_work, HZ);
		}
		goto out;
	}
	if (ret) {
		pr_warn("refused: %s (%d); nothing written\n", f->why, ret);
		goto out;
	}
	f->admitted = true;
	f->why = NULL;
	WRITE_ONCE(f->enabled, true);
	pr_info("admitted: PACC0 update +%#llx, initial %#llx, DVFS-STATE %#llx/%#llx/%#llx/%#llx; on=%#llx cpu>=%u%% sum>=%u%% x%u hold %u ms\n",
		pmp_floor_req_update(&f->layout), f->initial,
		f->resp[0], f->resp[1], f->resp[2], f->resp[3], f->on,
		f->cfg.cpu_busy_pct, f->cfg.cpu_sum_pct,
		f->cfg.raise_samples, f->cfg.hold_ms);
	pmp_floor_prime(f);
	pmp_floor_queue(f);
out:
	mutex_unlock(&f->lock);
}

static int pmp_floor_cpu_online(unsigned int cpu, struct hlist_node *node)
{
	struct pmp_floor_ctx *f = hlist_entry_safe(node, struct pmp_floor_ctx, hp_node);

	if (READ_ONCE(f->enabled) && !READ_ONCE(f->stopped) && !READ_ONCE(f->suspended))
		queue_delayed_work_on(cpu, system_freezable_power_efficient_wq,
				      &per_cpu_ptr(f->idle, cpu)->work,
				      msecs_to_jiffies(PMP_FLOOR_SAMPLE_MS));
	return 0;
}

static int pmp_floor_cpu_offline(unsigned int cpu, struct hlist_node *node)
{
	struct pmp_floor_ctx *f = hlist_entry_safe(node, struct pmp_floor_ctx, hp_node);

	cancel_delayed_work(&per_cpu_ptr(f->idle, cpu)->work);
	return 0;
}

static void pmp_floor_hp_remove(struct pmp_floor_ctx *f)
{
	int state = xchg(&f->hp_state, -1);

	if (state < 0)
		return;
	cpuhp_state_remove_instance_nocalls(state, &f->hp_node);
	cpuhp_remove_multi_state(state);
}

static void pmp_floor_cancel_all(struct pmp_floor_ctx *f)
{
	unsigned int cpu;

	cancel_delayed_work_sync(&f->start_work);
	cancel_delayed_work_sync(&f->work);
	for_each_possible_cpu(cpu)
		cancel_delayed_work_sync(&per_cpu_ptr(f->idle, cpu)->work);
}

static void pmp_floor_stop(struct pmp_floor_ctx *f, const char *why)
{
	mutex_lock(&f->lock);
	if (!f->stopped) {
		WRITE_ONCE(f->stopped, true);
		if (f->admitted)
			pmp_floor_release(f, ktime_get_ns(), why);
	}
	mutex_unlock(&f->lock);
	pmp_floor_hp_remove(f);
	pmp_floor_cancel_all(f);
}

static int pmp_floor_reboot_cb(struct notifier_block *nb, unsigned long action, void *data)
{
	struct pmp_floor_ctx *f = container_of(nb, struct pmp_floor_ctx, reboot_nb);

	pmp_floor_stop(f, "reboot");
	return NOTIFY_DONE;
}

static int pmp_floor_pm_cb(struct notifier_block *nb, unsigned long mode, void *data)
{
	struct pmp_floor_ctx *f = container_of(nb, struct pmp_floor_ctx, pm_nb);

	switch (mode) {
	case PM_SUSPEND_PREPARE:
	case PM_HIBERNATION_PREPARE:
		mutex_lock(&f->lock);
		WRITE_ONCE(f->suspended, true);
		if (f->admitted && !f->stopped)
			pmp_floor_release(f, ktime_get_ns(), "suspend");
		mutex_unlock(&f->lock);
		pmp_floor_cancel_all(f);
		break;
	case PM_POST_SUSPEND:
	case PM_POST_HIBERNATION:
		mutex_lock(&f->lock);
		WRITE_ONCE(f->suspended, false);
		if (f->admitted && f->enabled && !f->stopped) {
			pmp_floor_prime(f);
			pmp_floor_queue(f);
		}
		mutex_unlock(&f->lock);
		break;
	}
	return NOTIFY_DONE;
}

/* Sysfs interface under /sys/kernel/apple_pmp_floor/ */

static ssize_t enable_show(struct kobject *kobj, struct kobj_attribute *attr, char *buf)
{
	return sysfs_emit(buf, "%u\n", READ_ONCE(g_floor->enabled));
}

static ssize_t enable_store(struct kobject *kobj, struct kobj_attribute *attr,
			    const char *buf, size_t count)
{
	struct pmp_floor_ctx *f = g_floor;
	bool on;
	int ret = kstrtobool(buf, &on);

	if (ret)
		return ret;
	mutex_lock(&f->lock);
	if (!f->admitted || f->stopped) {
		ret = -EPERM;
	} else if (on != f->enabled) {
		WRITE_ONCE(f->enabled, on);
		if (on) {
			pmp_floor_prime(f);
			pmp_floor_queue(f);
		} else {
			pmp_floor_release(f, ktime_get_ns(), "disabled");
		}
	}
	mutex_unlock(&f->lock);
	return ret ? ret : count;
}
static struct kobj_attribute attr_enable = __ATTR_RW(enable);

static ssize_t all_clients_show(struct kobject *kobj, struct kobj_attribute *attr, char *buf)
{
	return sysfs_emit(buf, "%u\n", READ_ONCE(g_floor->all_clients));
}

static ssize_t all_clients_store(struct kobject *kobj, struct kobj_attribute *attr,
				 const char *buf, size_t count)
{
	struct pmp_floor_ctx *f = g_floor;
	bool all;
	int ret = kstrtobool(buf, &all);

	if (ret)
		return ret;
	mutex_lock(&f->lock);
	if (f->admitted && !f->stopped && all != f->all_clients) {
		pmp_floor_release(f, ktime_get_ns(), "mode-switch");
		if (!all && f->update_eacc0)
			writeq(PMP_FLOOR_VALID, f->update_eacc0);
		f->all_clients = all;
		if (f->enabled) {
			pmp_floor_prime(f);
			pmp_floor_queue(f);
		}
	}
	mutex_unlock(&f->lock);
	return count;
}
static struct kobj_attribute attr_all_clients = __ATTR_RW(all_clients);

static ssize_t gpu_ps_ack_show(struct kobject *kobj, struct kobj_attribute *attr, char *buf)
{
	return sysfs_emit(buf, "%u\n", READ_ONCE(g_floor->gpu_ps_ack));
}

static ssize_t gpu_ps_ack_store(struct kobject *kobj, struct kobj_attribute *attr,
				const char *buf, size_t count)
{
	struct pmp_floor_ctx *f = g_floor;
	bool on;
	int ret = kstrtobool(buf, &on);

	if (ret)
		return ret;
	mutex_lock(&f->lock);
	f->gpu_ps_ack = on;
	mutex_unlock(&f->lock);
	return count;
}
static struct kobj_attribute attr_gpu_ps_ack = __ATTR_RW(gpu_ps_ack);

static ssize_t gpu_energy_thresh_show(struct kobject *kobj, struct kobj_attribute *attr, char *buf)
{
	return sysfs_emit(buf, "%llu\n", READ_ONCE(g_floor->gpu_energy_thresh));
}

static ssize_t gpu_energy_thresh_store(struct kobject *kobj, struct kobj_attribute *attr,
				       const char *buf, size_t count)
{
	struct pmp_floor_ctx *f = g_floor;
	u64 val;
	int ret = kstrtou64(buf, 0, &val);

	if (ret)
		return ret;
	mutex_lock(&f->lock);
	f->gpu_energy_thresh = val;
	mutex_unlock(&f->lock);
	return count;
}
static struct kobj_attribute attr_gpu_energy_thresh = __ATTR_RW(gpu_energy_thresh);

static ssize_t hold_ms_show(struct kobject *kobj, struct kobj_attribute *attr, char *buf)
{
	return sysfs_emit(buf, "%u\n", READ_ONCE(g_floor->cfg.hold_ms));
}

static ssize_t hold_ms_store(struct kobject *kobj, struct kobj_attribute *attr,
			     const char *buf, size_t count)
{
	struct pmp_floor_ctx *f = g_floor;
	unsigned int ms;
	int ret = kstrtouint(buf, 0, &ms);

	if (ret)
		return ret;
	if (ms < 100 || ms > 60000)
		return -EINVAL;
	mutex_lock(&f->lock);
	f->cfg.hold_ms = ms;
	mutex_unlock(&f->lock);
	return count;
}
static struct kobj_attribute attr_hold_ms = __ATTR_RW(hold_ms);

static ssize_t status_show(struct kobject *kobj, struct kobj_attribute *attr, char *buf)
{
	struct pmp_floor_ctx *f = g_floor;
	u64 now, held, ps_req = 0, ps_ack = 0, gfx[4] = { 0 };
	unsigned int i;
	int n;

	mutex_lock(&f->lock);
	now = ktime_get_ns();
	if (f->admitted && !f->stopped) {
		pmp_floor_read_state(f);
		ps_req = readq(f->base + PMP_T8112_PS_REQ_OFF);
		ps_ack = readq(f->base + PMP_T8112_PS_ACK_OFF);
		for (i = 0; i < 4; i++)
			gfx[i] = readq(f->base + PMP_T8112_GFX_SMC_OFF + i * 16ULL);
	}
	held = f->held_ns + (f->gov.raised ? now - f->raised_at : 0);
	n = sysfs_emit(buf,
		       "admitted=%u enabled=%u stopped=%u suspended=%u why=%s\n"
		       "raised=%u on=%#llx word=%#llx initial=%#llx writes=%llu all_clients=%u gpu_ps_ack=%u\n"
		       "dvfs_state=%#llx/%#llx/%#llx/%#llx\n"
		       "ps_req=%#llx ps_ack=%#llx gfx_to_smc=%#llx/%#llx/%#llx/%#llx\n"
		       "raises=%llu drops=%llu rate_limited=%llu\n"
		       "held_ms_total=%llu held_ms_current=%llu last_raise_reason=%u\n"
		       "samples=%llu cpu_pct=%u cpu_sum=%u gpu_active=%u gpu_energy_rate=%llu gpu_energy_thresh=%llu reason=%u\n",
		       f->admitted, f->enabled, f->stopped, f->suspended, f->why ?: "-",
		       f->gov.raised, f->on, f->word, f->initial, f->writes,
		       f->all_clients, f->gpu_ps_ack,
		       f->resp[0], f->resp[1], f->resp[2], f->resp[3],
		       ps_req, ps_ack, gfx[0], gfx[1], gfx[2], gfx[3],
		       f->raises, f->drops, f->gov.rate_limited,
		       div_u64(held, NSEC_PER_MSEC),
		       f->gov.raised ? div_u64(now - f->raised_at, NSEC_PER_MSEC) : 0,
		       f->raise_reason,
		       f->samples, f->cpu_pct, f->cpu_sum, f->gpu_active,
		       f->gpu_energy_rate, f->gpu_energy_thresh, f->reason);
	mutex_unlock(&f->lock);
	return n;
}
static struct kobj_attribute attr_status = __ATTR_RO(status);

static struct attribute *pmp_floor_attrs[] = {
	&attr_enable.attr,
	&attr_all_clients.attr,
	&attr_gpu_ps_ack.attr,
	&attr_gpu_energy_thresh.attr,
	&attr_hold_ms.attr,
	&attr_status.attr,
	NULL,
};

static const struct attribute_group pmp_floor_group = {
	.attrs = pmp_floor_attrs,
};

static int __init apple_pmp_floor_init(void)
{
	static const unsigned int t8112_floor_cells[] = { 0x21, 2, 0x25, 4 };
	struct pmp_floor_ctx *f;
	struct resource res;
	unsigned int cpu;
	int ret;

	f = kzalloc(sizeof(*f), GFP_KERNEL);
	if (!f)
		return -ENOMEM;

	f->rep_np = of_find_compatible_node(NULL, NULL, "apple,t8112-pmp-v2-report");
	if (!f->rep_np) {
		pr_err("no apple,t8112-pmp-v2-report DT node found\n");
		ret = -ENODEV;
		goto err_free;
	}
	f->pmp_np = of_find_compatible_node(NULL, NULL, "apple,t8112-pmp-v2");
	if (!f->pmp_np)
		f->pmp_np = of_find_compatible_node(NULL, NULL, "apple,t8112-pmp");
	if (!f->pmp_np) {
		pr_err("no apple,t8112-pmp-v2 DT node found\n");
		ret = -ENODEV;
		goto err_of;
	}
	if (!pmp_floor_word_of(t8112_floor_cells, ARRAY_SIZE(t8112_floor_cells), &f->on)) {
		ret = -EINVAL;
		goto err_of;
	}
	ret = of_address_to_resource(f->rep_np, 0, &res);
	if (ret)
		goto err_of;

	f->base = ioremap(res.start, resource_size(&res));
	if (!f->base) {
		ret = -ENOMEM;
		goto err_of;
	}

	f->cpu_idle = kcalloc(nr_cpu_ids, sizeof(u64), GFP_KERNEL);
	f->cpu_wall = kcalloc(nr_cpu_ids, sizeof(u64), GFP_KERNEL);
	f->cluster_sum = kcalloc(nr_cpu_ids, sizeof(unsigned int), GFP_KERNEL);
	f->idle = alloc_percpu(struct pmp_floor_idle);
	if (!f->cpu_idle || !f->cpu_wall || !f->cluster_sum || !f->idle) {
		ret = -ENOMEM;
		goto err_unmap;
	}

	mutex_init(&f->lock);
	ratelimit_state_init(&f->rs, 10 * HZ, 20);
	ratelimit_set_flags(&f->rs, RATELIMIT_MSG_ON_RELEASE);
	INIT_DELAYED_WORK(&f->start_work, pmp_floor_start_work);
	INIT_DELAYED_WORK(&f->work, pmp_floor_work);
	for_each_possible_cpu(cpu) {
		struct pmp_floor_idle *i = per_cpu_ptr(f->idle, cpu);

		INIT_DEFERRABLE_WORK(&i->work, pmp_floor_idle_work);
		i->f = f;
	}

	f->cfg.cpu_busy_pct = PMP_FLOOR_CPU_BUSY_PCT;
	f->cfg.cpu_sum_pct = PMP_FLOOR_CPU_SUM_PCT;
	f->cfg.raise_samples = PMP_FLOOR_RAISE_SAMPLES;
	f->cfg.hold_ms = PMP_FLOOR_HOLD_MS;
	f->cfg.min_interval_ms = PMP_FLOOR_MIN_INTERVAL_MS;
	f->gpu_energy_thresh = PMP_FLOOR_GPU_ENERGY_THRESH;
	f->hp_state = -1;

	ret = cpuhp_setup_state_multi(CPUHP_AP_ONLINE_DYN, "soc/apple/pmp-floor:online",
				      pmp_floor_cpu_online, pmp_floor_cpu_offline);
	if (ret < 0)
		goto err_unmap;
	f->hp_state = ret;
	ret = cpuhp_state_add_instance_nocalls(f->hp_state, &f->hp_node);
	if (ret) {
		cpuhp_remove_multi_state(f->hp_state);
		f->hp_state = -1;
		goto err_unmap;
	}

	g_floor = f;
	f->kobj = kobject_create_and_add("apple_pmp_floor", kernel_kobj);
	if (!f->kobj) {
		ret = -ENOMEM;
		goto err_hp;
	}
	ret = sysfs_create_group(f->kobj, &pmp_floor_group);
	if (ret)
		goto err_kobj;

	f->reboot_nb.notifier_call = pmp_floor_reboot_cb;
	f->reboot_nb.priority = INT_MAX;
	ret = register_reboot_notifier(&f->reboot_nb);
	if (ret)
		goto err_sysfs;

	f->pm_nb.notifier_call = pmp_floor_pm_cb;
	ret = register_pm_notifier(&f->pm_nb);
	if (ret)
		goto err_reboot;

	queue_delayed_work(system_freezable_power_efficient_wq, &f->start_work, 0);
	return 0;

err_reboot:
	unregister_reboot_notifier(&f->reboot_nb);
err_sysfs:
	sysfs_remove_group(f->kobj, &pmp_floor_group);
err_kobj:
	kobject_put(f->kobj);
err_hp:
	pmp_floor_hp_remove(f);
	g_floor = NULL;
err_unmap:
	free_percpu(f->idle);
	kfree(f->cluster_sum);
	kfree(f->cpu_wall);
	kfree(f->cpu_idle);
	iounmap(f->base);
err_of:
	of_node_put(f->pmp_np);
	of_node_put(f->rep_np);
err_free:
	kfree(f);
	return ret;
}

static void __exit apple_pmp_floor_exit(void)
{
	struct pmp_floor_ctx *f = g_floor;

	if (!f)
		return;
	unregister_pm_notifier(&f->pm_nb);
	unregister_reboot_notifier(&f->reboot_nb);
	pmp_floor_stop(f, "remove");
	sysfs_remove_group(f->kobj, &pmp_floor_group);
	kobject_put(f->kobj);
	g_floor = NULL;
	free_percpu(f->idle);
	kfree(f->cluster_sum);
	kfree(f->cpu_wall);
	kfree(f->cpu_idle);
	iounmap(f->base);
	of_node_put(f->pmp_np);
	of_node_put(f->rep_np);
	kfree(f);
	pr_info("unloaded; valid floor 0 published\n");
}

module_init(apple_pmp_floor_init);
module_exit(apple_pmp_floor_exit);

MODULE_LICENSE("Dual MIT/GPL");
MODULE_VERSION("0.2.0");
MODULE_DESCRIPTION("Demand-driven PMP memory-floor governor for Apple M2 (T8112)");
MODULE_AUTHOR("Ported from aurora-silicon/linux");

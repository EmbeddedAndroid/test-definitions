# Basic power management test plan

Power management checks meant to run on every Arm64 SoC, after the Linaro
pm-qa suite (cpufreq, cpuidle, cpuhotplug, cputopology, thermal and
suspend) by Daniel Lezcano, Sanjay Singh Rawat, Hongbo Zhang, Lisa Nguyen,
Amit Daniel Kachhap, Rajagopal Venkat and others. The tests are generic:
each one discovers at run time what the SoC has, prints it, and reports
`skip` for what it does not have. Where the device tree describes a
feature (CPU frequency control, idle states, CPU nodes, thermal zones) the
kernel must provide it, so a missing cpufreq or cpuidle driver, or a
thermal sensor that never registered, fails instead of skipping.

## Test definitions

| Definition | pm-qa | What it checks |
|---|---|---|
| `cpu-topology` | cputopology_01, _02 | Package, cluster and core ids and sibling lists of every present CPU are present and agree; one enabled device tree CPU node per present CPU; `/proc/cpuinfo` lists every online CPU; `cpu_capacity` within 1..1024 with the largest at 1024, and different where the device tree `capacity-dmips-mhz` differ. |
| `cpufreq-governors` | cpufreq_01 to _05, _08, _09 | Per policy: sysfs attributes present and ordered; every available governor selectable (ondemand and conservative with their tunables); userspace holds a requested frequency and powersave the lowest one under load; performance holds the highest one, which is the highest available frequency unless a cooling device throttles the policy. |
| `cpufreq-policy` | cpufreq_04, _06, _07 | Lowest and highest frequency read back, a busy loop timed at both (runtime ratio matches the frequency ratio), scaling up under stress-ng. |
| `cpuidle-states` | cpuidle_01 to _03 | Per CPU: states ordered by exit latency and target residency; every enabled state entered while idle; a state disabled through sysfs not entered; the deepest enabled state entered again after a storm of short sleeps on every CPU and after each hotpluggable CPU went offline and back. |
| `cpuhotplug-state` | cpuhotplug_02 to _07 | Each hotpluggable CPU offline and back once: online control and masks, `/proc/cpuinfo`, a task pinned to the CPU keeps running elsewhere, affinity to the offline CPU refused, no interrupt in use left on it, cpu uevents. |
| `cpu-hotplug` | cpuhotplug_08 | Offline and online rounds per CPU, idle and under load, then all together (`RACE_SECONDS=0` here; the race is a stress test). |
| `thermal-zones` | thermal_00 to _03, _05 | Temperatures and trip points in range, the critical trip a zone's highest and not reached, zones with trips enabled, cooling states and bindings valid, the hottest CPU zone warmer under load, and with a writable `emul_temp` an emulated passive trip raising a cpufreq cooling state. |
| `suspend-idle` | suspend_03 | cpuidle and PSCI domain residency, then one suspend and resume per mem_sleep mode woken by the RTC alarm. Last in the plan: a suspend that never resumes ends the job. |

pm-qa's powertop, dbus and AC power suspend tests and its thermal_04 and
_06 (cooling under sustained load, trip points crossed) are left out: they
need tools, power supplies or heat the boards in a shared lab do not have.

## Negative controls

Each new definition takes `NEGATIVE=true`, which breaks the feature at run
time before the cases run and restores it afterwards:

| Definition | Breakage | Must fail |
|---|---|---|
| `cpufreq-governors` | every policy capped at its lowest frequency | `*-userspace-hold`, `*-performance-top` |
| `cpuidle-states` | every state but the first disabled | `*-entered` for the deeper states |
| `cpuhotplug-state` | SCHED_DEADLINE tasks (`chrt -d`) admitted until admission control refuses one, so the scheduler refuses to take any CPU offline | every `hotplug-*` case (uevent, task and affinity cases skip without udevadm or taskset; without `chrt -d` the run fails `hotplug-negative-control`) |
| `thermal-zones` | the first enabled zone with trips disabled | `thermal-zones-enabled` |

`cpu-topology` reads only, so its failures are shown on a synthetic sysfs
tree: the script reads `SYS_CPU`, `DT` and `CPUINFO` from the environment.

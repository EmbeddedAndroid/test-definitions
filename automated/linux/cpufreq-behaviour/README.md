# cpufreq-behaviour

Checks that cpufreq follows the load and that every OPP runs at its
frequency, on each policy with an online CPU. Runs as root; saves every
policy's governor and min/max limit before changing anything and puts them
back at exit (a `scaling_max_freq` held down by a frequency QoS rather
than a user limit is put back as no limit; a user limit at or above such a
cap cannot be seen and is not restored).

## Cases

| case | pass when |
|------|-----------|
| `cpufreq-policies` | at least one policy has an online CPU. Without one it fails if a devicetree CPU node declares DVFS (OPP table, `qcom,freq-domain`, `performance-domains`, a `perf` power domain: a missing driver), else skips |
| `<policy>-idle` | over `IDLE_SECONDS` of idle under `GOVERNOR`, less than `HIGH_MAX_PCT`% of the time is spent at or above `HIGH_BAND_PCT`% of the effective maximum (`cpuinfo_max_freq`, or `scaling_max_freq` when a frequency QoS holds it lower). Measurement: % of the window in that top band. Skips when the band starts at or below `cpuinfo_min_freq` (every OPP is in it) |
| `<policy>-light-load` | same over `LOAD_SECONDS` while the policy's first CPU spins until the uptime clock advances two ticks (10 to 20 ms) and sleeps 180 ms, repeatedly. Fails if the load cannot be pinned; skips without taskset or a cgroup v2 cpuset, or without a sub-second `sleep` or `usleep` |
| `<policy>-max-limit` | `scaling_max_freq` can be raised to the highest available frequency. A frequency QoS (thermal cooling, a userspace thermal daemon) that holds it lower fails this case with the cap as measurement, and OPPs above the cap are not swept |
| `<policy>-opp-<kHz>` | the fixed loop's throughput per MHz at that OPP is within `TOLERANCE`% of the policy's median. Measurement: loop iterations per second |
| `<policy>-opp-scaling` | every OPP of the policy passes |
| `<policy>-readback` | every OPP reads back as requested while the loop runs (readings outside `cpuinfo_min_freq..cpuinfo_max_freq` are driver limits, such as the qcom-cpufreq-hw LMh vote, and are ignored) |

Residency comes from `stats/time_in_state` (CONFIG_CPU_FREQ_STAT); without
it the frequency is sampled once a second. A policy whose governor is
static (performance, powersave, userspace) and cannot be switched to
`GOVERNOR` skips the residency cases.

The OPP sweep holds every other policy at its lowest OPP (a rail-mate can
otherwise raise the shared rail), requests each frequency with the
userspace governor (or `scaling_min_freq` = `scaling_max_freq`), and times
a shell loop pinned to the policy's first CPU with taskset or, without it,
a cgroup v2 cpuset. The loop is calibrated to at least `MIN_TICKS`
centiseconds at the highest OPP swept. An OPP that comes out too slow is
timed once more and the faster run kept, since another task can only slow
the loop down. The log carries one table per policy:

    INFO: policy0:    opp_kHz   read_kHz   ticks       iter/s    rel_% result

Only `scaling_available_frequencies` is swept: boost frequencies
(`scaling_boost_frequencies`) are left out, though the residency band
counts them when boost is on.

`rel_%` is the OPP's throughput per MHz relative to the policy median: a
clock stuck at one rate shows up as a slope across the table (low OPPs
far above 100%, high OPPs below), a missing OPP as a single outlier.

## Parameters

| param | default | meaning |
|-------|---------|---------|
| `GOVERNOR` | schedutil | governor for the residency windows |
| `IDLE_SECONDS`, `LOAD_SECONDS` | 120 | window lengths |
| `HIGH_BAND_PCT` | 90 | top band, % of the effective maximum (`scaling_max_freq` when a frequency QoS holds it below `cpuinfo_max_freq`) |
| `HIGH_MAX_PCT` | 50 | failing share of a window in the top band |
| `TOLERANCE` | 15 | allowed throughput-per-MHz deviation, % |
| `SETTLE_SECONDS` | 1 | wait after each frequency request |
| `NEGATIVE` | false | negative control: windows under performance, every OPP requested at the top frequency; residency and OPP cases must fail (residency skips where the top band reaches `cpuinfo_min_freq`) |

## Thresholds

`HIGH_BAND_PCT` 90, `HIGH_MAX_PCT` 50: a kernel that holds the CPUs at
the highest OPP spends close to all of a window there; a healthy policy
reaches it only in bursts. A light load can legitimately keep a big core
at its upper-middle OPPs, which is why the band starts at 90% of the
effective maximum rather than lower.

`TOLERANCE` 15: the loop's throughput per MHz stays within a few percent
on out-of-order cores and drifts by about 10% across the range of small
in-order cores; a clock that ignores requests is off by the ratio of the
frequencies, a single wrong OPP by its own error.

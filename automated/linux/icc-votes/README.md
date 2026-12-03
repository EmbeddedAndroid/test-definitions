# icc-votes

Interconnect bandwidth vote diagnostic. Runs as root (mounts debugfs if
needed); read-only unless `FORCE_SYNC=true`.

Until every interconnect provider in the devicetree has probed and had its
sync_state callback run, `icc_sync_state` keeps each node's boot floor
(`init_avg`/`init_peak`, INT_MAX unless the provider reads it from the
hardware) in the aggregate. The count is global: one blocked provider keeps
the floors on all providers. A maximum vote alone does not prove that, a
consumer may request it, so the test separates the two and only reports a
blocked sync on an unsynced provider with a pending consumer.

## Cases

| case | pass when |
|------|-----------|
| `icc-summary` | debugfs `interconnect/interconnect_summary` is readable (skip otherwise) |
| `icc-providers-synced` | every available devicetree node with `#interconnect-cells` has a device with a driver whose `state_synced` is 1. Measurement: providers not synced |
| `icc-sync-chain` | no unsynced provider has a pending consumer (or is unsynced with none, which is unexplained). Measurement: pending consumers, plus one per unsynced provider with no link to follow; the log lists each chain. A provider that never probed or has no sync_state fails only `icc-providers-synced` |
| `icc-boot-floor` | no INT_MAX/UINT_MAX or `OUTSIZED_KBPS` node aggregates more than its requests add up to (sum of averages, largest peak) |
| `icc-max-requests` | no consumer request is INT_MAX/UINT_MAX or `OUTSIZED_KBPS` |
| `devices-deferred` | always passes; measurement: entries in debugfs `devices_deferred` (the ones blocking a provider are named in the chains) |
| `icc-force-sync` | (`FORCE_SYNC=true`) after writing `state_synced` on the unsynced providers no floor node is left |
| `idle-power-before`, `idle-power-after` | (`FORCE_SYNC=true`) measurements, mW, from the powercap energy counters or the online USB/mains supply |

The log ends with `verdict <clean|sync-blocked|unsynced|max-request|unexplained>`.
Chains read

    INFO: chain <provider> <- <consumer> (link <status>): <why>
    INFO: chain <provider> <- <consumer> <- <supplier>: <why>

where `<why>` is the deferred-probe reason, the driver it is bound to,
or `no driver bound` with what this kernel has for the device's
compatibles, tried in order (`module X loaded, probe did not bind`,
`module X not loaded`, `built-in X, probe did not bind`, or `no module or
built-in alias`, from `modules.alias` and `modules.builtin.modinfo`; bool
drivers built in carry no alias, so the last one means a missing driver
or such a built-in one), followed by the probe errors the consumer and
its suppliers logged. Suppliers of the consumer are only listed when they
have no driver themselves.

## Parameters

| param | default | meaning |
|-------|---------|---------|
| `OUTSIZED_KBPS` | 1000000000 | flag votes at or above this (1 TB/s, above any DDR) |
| `FORCE_SYNC` | false | force `state_synced` and compare votes and idle power |
| `POWER_SECONDS` | 60 | each idle power window |

`SYSFS`, `DEBUGFS`, `DT`, `DMESG` and `MODULES` can be set in the environment to run
the script against a captured tree.

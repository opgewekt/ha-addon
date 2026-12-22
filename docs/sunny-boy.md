# Sunny Boy Smart Energy with P1

[Control configurations](../README.md#control-configurations) · [Home Assistant package](../control/sma-sunny-boy-smart-energy.yaml)

Use adapter `sma_sbse` for one Sunny Boy Smart Energy (SBSExx-50, firmware
03.16.xx.R) with no inverter-side grid meter. This is not the Tripower
package. Confirm the model-specific SMA parameter list before commissioning.
The SBSE5.0-50 test installation accepted charging at 500, 1000 and 2000 W,
a change of target, explicit idle and a 500 W discharge command (489–492 W
measured, with export confirmed by P1). Both directions timed out to idle.
Home Assistant charge and discharge scripts also moved power at 500 W
(the first charge attempt had no measured response). A manual 10 s P1
trial briefly exported 1967 W after a load drop. A five-minute live trial
of the compiled 2 s decision logic via HA measured at most 51 W of export
under steadier load. The large drop was replayed in tests, not reproduced
on site. Verify the installed add-on separately during commissioning.

## Before enabling control

1. Stop other battery controllers. Confirm the site permits grid charging
   and export. Verify the battery and inverter limits in both directions.
   Keep Modbus TCP local to the trusted installation network.
2. With the installer, check channel 1 external active power fallback:
   apply fallback values (41193 = 2507), 90 s timeout (41525 = 9000,
   hundredths of a second), battery minimum and maximum fallback both
   0 W. Record the original settings. The channel can also affect PV
   limits: preserve any required site export restrictions. Verify actual
   battery power reaches zero after stopping refreshes; a retained
   setpoint is not proof of actual power. Never write these persistent
   settings cyclically.
3. With control off, put the package in `/config/packages/` and enable
   `packages: !include_dir_named packages` under the existing
   `homeassistant:` key in `configuration.yaml`. Set `opgewekt_sbse_host`
   in `/config/secrets.yaml` to the inverter's local IP. Review unit ID
   (3), port (502), both power limits (5000 W defaults) and minimum SOC
   (10% default). Validate the HA configuration, restart and verify
   `sensor.opgewekt_sbse_soc` matches the battery. If HA assigned a
   different ID, correct it before use.
4. In the portal set the battery's
   integration to `sma_sbse`, disable **Charges to a grid target**, and
   set the actual power limits, hardware SOC floor and site safety limits.
   Map P1 **grid meter** power as import minus export (scale 1000 for
   two kW sensors). Map **battery** `power_charge` and `power_discharge`
   as separate positive W readings, plus `soc` in %. Leave battery
   `power` unmapped: a direct reading overrides the two sensors and the
   hybrid inverter's AC output includes PV.
5. Map all five scripts below with their exact IDs. Never map the
   internal `script.opgewekt_sbse_write`. Check live units, signs and
   availability. With enough SOC for both directions and at least 500 W
   plus losses of import headroom, supervise the `battery_modes` test
   with control on. It requests up to 500 W each way; hold and restore
   request zero. Use a platform and add-on with the SBSE commissioning
   guard below (not in 0.22.1). A passing test enables control; run only
   when ready.
   Verify the P1 response separately to changing load and solar production.
   Stop the loop before manual testing. To request idle, call the normal
   script without fields and check actual power.

| Role | Home Assistant script | Allowed signed setpoint |
|---|---|---|
| mode_normal | `script.opgewekt_sbse_normal` | Either direction |
| mode_hold_charge | `script.opgewekt_sbse_hold_charge` | Zero or positive |
| mode_hold_discharge | `script.opgewekt_sbse_hold_discharge` | Zero or negative |
| mode_charge | `script.opgewekt_sbse_charge` | Zero or negative |
| mode_discharge | `script.opgewekt_sbse_discharge` | Zero or positive |

## Supervised commissioning

The platform sends the sole active grid meter's power mapping and the
site import and SOC limits with the test, even before publishing a
config. Missing safety data fails the test. Stricter stored limits and
the hardware floor still apply. Leave 5% extra import room for charging
losses and enough local load to absorb the discharge pulse.

Before testing, verify that **both** power entities deliver periodic HA
reports, even when zero. A sensor that only emits changes cannot reliably
prove a stop. A missing, invalid or older-than-15 s report on either leg
fails preflight with `missing_power_reports` before any script is called.
For preflight, each test sample and recovery, the box uses one read-only
HA WebSocket `render_template` request for both values and timestamps.
The setup acknowledgement is not a reading. The box unsubscribes after
the first render or a 1 s timeout. Serialized HA states can retain an old
`last_reported` for hours at zero, even as the template timestamp advances.
There is no fallback to cached power, local poll time or `last_updated`.
An advancing heartbeat proves an HA report, **not** an independent
inverter measurement: an integration can republish a retained value.
Use only sources verified to reflect live measurements. The separate
`last_updated` guard still rejects stale nonzero power.

The sequence is normal, hold discharge, charge, hold charge, discharge,
with normal after each non-normal mode (about ten minutes total).
Non-normal commands refresh every 30 s. Power is sampled every 2 s:

| Step | Duration | Judged interval | Required battery power |
|---|---:|---:|---|
| Charge | 120 s | 90–120 s | Above 100 W charging |
| Discharge | 60 s | 40–60 s | Above 100 W discharging |
| Both holds | 60 s | 40–60 s | Within 100 W of idle |
| Normal | 60 s | 40–60 s | Zero |

Every judged sample must pass, including the first. A cold start at
zero PV took about 67 s to show any charge and about 70 s to exceed
100 W. This validation window is independent of the runtime controller
and the inverter watchdog. A pass verifies direction,
not that the inverter reached exactly 500 W. The charge result records
first positive sample time, peak power and judged range.

Safety checks run during wake-up too. Missing or conflicting readings,
stale P1 or active battery power (over 15 s), unsafe grid headroom,
opposite flow during a pulse or failed writes abort the sequence.
Normal requests zero and must settle by the 16 s sample. Every normal
step needs two distinct zero reports on **each** directional sensor after
the script acknowledges the stop. Both `last_reported` timestamps must
advance. Reports must be at most 15 s old, and a missing
or nonzero reading resets the evidence. These are HA power checks, not
inverter register readback.

On failure the runner requests zero and checks for up to 20 s. If idle
is still unconfirmed, check the device immediately. The box retains
`test_restore` on disk, blocks other writing tests and keeps runtime
battery control paused. Recovery (also on cancellation, crash or restart)
requests normal only, then waits for fresh idle evidence before releasing
the lock. A failed stop write leaves the lock in place until recovery
succeeds on HA reconnection or restart. Fix the source of missing reports;
do not clear the lock by hand. No automatic charge retry. Supervision is
still required: load changes between samples can exceed the margin.

## Control loop

The add-on checks cached HA readings about every 2 seconds for this
adapter only; EV and other inverter cycles remain at 10 seconds. P1
import minus battery charging plus battery discharging estimates net
load with the battery idle, in W. Self-consumption aims to leave 75 W of
import when discharging, not to charge from the grid. Surplus solar can
charge the battery. Targets below 50 W in magnitude request idle.

### Self-consumption wake-up

For an idle battery (both power legs zero) and a new nonzero request,
the first successful write starts a 120 s wake window. This is inferred
from power, not a BMS sleep flag. Both solar charging and discharge to
cover local load can wait for the first response. While waiting, P1 can
reduce or cancel the request on the next check, never increase or
reverse it. Neither a reduction nor a 30 s refresh restarts the timer.
Safety limits and telemetry freshness checks still apply on every cycle.

With no response by 120 s, or opposite flow during startup, request
zero and hold self-consumption idle for 120 s (`wake_cooldown`). A
response at the deadline counts. This state is in memory only. Explicit
planned grid charging and selling do not use the wake window or cooldown.

A response inside the initial 6 s settling period uses ordinary tracking
from the original write. A later first response outside tolerance starts
a ramp of at most 60 s. Until the battery tracks, the target can only
shrink or stop. Every 15 s the battery must close at least 50 W of the
remaining gap in the requested direction. Smaller improvements accumulate.
Only a newer battery sample can renew the 15 s timer. Both readings are
compared with the same current target: reducing the request, repeating
a reading or refreshing the command buys no extra time. Neither progress
nor a keepalive extends the 60 s limit. A stall, wrong direction or ramp
timeout requests zero and starts the same 120 s cooldown.

For example, the observed battery ramp from 74 W at 67 s to 125, 202,
283 and 364 W at 87 s reaches the 350 W lower tolerance bound for a
500 W request. Ordinary tracking resumes there. The offline test uses
these battery readings with simulated PV surplus; the supervised field
test was grid charging, not a live self-consumption run.

### Running regulation

A new P1 export during self-consumption reduces discharge on the next
check, even during the 6 s settling period. The controller does not
subtract the same meter report twice or reverse directly into charging.
For ordinary adjustments it waits for fresh feedback after writing and
ignores changes below 50 W between nonzero targets. If power does not
track the command within 150 W or 20% (whichever is larger), it holds
rather than increasing the command, then requests idle after 15 s.
Sensor and inverter latency can still cause transient export.

During a valid connected plan the slot can instead request grid charging
or selling. The export correction does not cancel planned sales. Slot and
hardware power limits, the higher of the site and hardware SOC floors
(at least 10%), and a 98% charge cutoff constrain the result. Charging
uses the quarter-hour import budget, the higher of current and recent
net load, and 5% headroom for losses. This feedback loop cannot guarantee
an instantaneous import or export limit.

Changed targets are sent immediately on the next cycle, unchanged ones
every 30 seconds, including normal. The scripts take `setpoint_w` (negative
charge, positive discharge) and default to zero. The shared writer checks
Modbus SOC and sends the same signed 32-bit W value to 41467 and 41469
in a single four-word FC16 write, high word first.

Loss of the platform connection or no current plan means local balancing,
not replay of a cached sale. Missing readings, conflicting directional
flows or a P1 or active battery power reading older than 15 s request
idle. The HA cache uses last_updated, not a sensor heartbeat: steady
values can age out. Inactive zero legs and unchanged SOC can legitimately
remain unchanged for long periods. Loss of HA or the box relies on the
inverter timeout, **not** autonomous self-consumption.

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
4. Use add-on 0.22.1 or later. In the portal set the battery's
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
   request zero. Each step lasts 60 s. Non-normal commands refresh at
   30 s. To allow for standby wake-up, power readings are judged from
   40 s onward, including the sample at 40 s. A passing test enables
   control; run only when ready.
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

## Control loop

The add-on checks cached HA readings about every 2 seconds for this
adapter only; EV and other inverter cycles remain at 10 seconds. P1
import minus battery charging plus battery discharging estimates net
load with the battery idle, in W. Self-consumption aims to leave 75 W of
import when discharging, not to charge from the grid. Surplus solar can
charge the battery. Targets below 50 W in magnitude request idle.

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

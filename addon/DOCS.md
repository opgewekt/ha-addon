# Opgewekt

Connects the energy devices of this home (meter, solar inverter, battery,
charger) to Opgewekt, which plans when to charge, discharge and consume.

## Installation (for installers)

1. Make sure every device is set up in Home Assistant and reports values.
2. Enter your company's **provisioning secret** from the Opgewekt portal in
   the add-on's configuration, and start the add-on.
3. Open the **Opgewekt** panel in Home Assistant's sidebar (or "Open web
   UI" on the add-on page). It shows a **claim code**. Enter it on the
   installation's page in the Opgewekt portal to link this box. The code
   renews itself before it expires.
4. The panel also shows the box's **name** (such as `opg-7k3m9x`). Set it
   as Home Assistant's hostname in Settings → System → Network, before
   connecting Tailscale, so the box has that name in the Tailscale
   network too.
5. For the solar forecast: add the **Forecast.Solar** integration (one
   entry per roof side, with its orientation, tilt and peak power) and
   link it to the solar panels in Settings → Dashboards → Energy
   ("Forecast production"). Opgewekt plans with that forecast and corrects
   it with what the panels actually produce. Without it, Opgewekt counts on
   the last days' production.

The panel also shows whether the box is connected to Opgewekt and to Home
Assistant, which configuration and plan it has, the readings of the mapped
devices, how many readings wait to be sent, and any problem (for example
a wrong secret).

## What is sent to Opgewekt

- The list of energy-related entities: sensors for power, energy, battery,
  current and voltage, and the `number`, `select` and `switch` entities,
  with their unit, integration and device name. Lights, cameras, people,
  phones and other entities are not sent.
- Once Opgewekt has mapped and activated devices, their readings: power
  every 10 seconds, battery level and energy counters every minute, sent
  once a minute. When the box can't reach Opgewekt, readings are kept on
  the box for up to 24 hours and sent when the connection is back.
- While someone has the installation's overview open in the portal: the
  current power of the mapped devices (and the battery level) every 2
  seconds, for the live energy flow, and the charger's state: whether a
  car is plugged in and charging, and how much it took in its charging
  window. These aren't stored.
- What Home Assistant can update: Home Assistant itself, the operating
  system, the Supervisor, the add-ons, Marketplace and HACS repositories and device
  firmware, with the version installed and the newest one. Opgewekt keeps a
  history of the installed versions, to trace when a problem began. When
  an Opgewekt administrator asks for it in the portal, the add-on has Home
  Assistant install one of these updates (with Home Assistant's backup
  first, where it offers one), as if you pressed Install yourself. It never
  installs anything on its own. On an installation's Software page an
  Opgewekt administrator can review and accept the Marketplace warning for
  the add-on's Home Assistant connection. Checking never accepts the warning
  and accepting it does not install anything.
- Home Assistant's solar forecast (what the Energy dashboard shows), when
  it changes, at most every 15 minutes.
- Events for the installation's activity log: the add-on starting, Home
  Assistant being unreachable for over a minute, and a mapped entity
  without a value for over a minute (and when each is back).
- Every night, a backup of Home Assistant (configuration and add-ons,
  without the history database), so Opgewekt can restore the installation
  on a new box. It is encrypted with a password per installation that
  only Opgewekt's administrators can see, and it contains the logins of
  your devices. For this the add-on may use Home Assistant's backup
  functions (and nothing else of the Supervisor). The add-on removes its
  own copy on this box after the upload; Home Assistant's own backups stay
  as they are.

## Control

The **Control** option decides whether the add-on may change anything:

- `off` (default): it only reads the devices. Tests that change a device
  are refused. (Updates an administrator installs from the portal don't
  depend on this option.)
- `dry_run`: it decides, but only logs what it would change.
- `on`: it controls the devices and runs the tests that change them, for
  example switching the battery between its modes for a few minutes and
  back. Switch to `on` only during commissioning, on Opgewekt's
  instruction.

With `on`, the add-on checks the battery every 10 seconds (about 2 seconds
for direct Sunny Boy control) against the current quarter hour's plan.
It budgets grid import against the installation's quarter-hour maximum
(the capacity tariff counts quarter-hour averages), checks minimum charge,
and normally gives the battery back to the inverter when there is no plan
or the readings stop. On a Sunny Boy configured for direct P1 control, loss
of the platform connection or plan instead switches to local self-consumption.
When covering the house, the Sunny Boy leaves a small import margin
(75 W) and reduces discharge on unexpected export. Meter delays can still
cause brief exports. Missing or conflicting readings and stale power data
request idle. If the box or Home Assistant stops sending commands, the
inverter must have its own tested timeout to idle. The panel shows what
it is doing; `dry_run` shows the same without changing anything.

The car charges in the windows of the charging schedule in the Opgewekt
portal. Outside a window the add-on stops a car that charges, also when
it started by itself after being plugged in. When a window starts, it
starts a plugged-in car, and it stops it when the window ends or the car
has the energy set for that window. In between it only changes the
charging current (lower when a quarter hour would go over the maximum,
never below the minimum; the battery covers the rest). With "Ignore the
schedule" on in the portal, the add-on never stops the car: it charges
whenever it is plugged in, until it is full, kept under the maximum.
Without a plan from Opgewekt the add-on doesn't start or stop the car.

When the car's status comes from the car itself (its own integration), it
also says "charging" at work or at a public charger. Link the charger's
"vehicle connected" sensor (role `connected`) in the portal: the add-on
then leaves a car that isn't plugged into your charger alone.

The charger's test lowers the charging current for a moment and checks
that the car follows. It needs a car plugged in: when the car doesn't
charge, the add-on starts it for the test and stops it again afterwards
(also after a restart mid-test), so the car is left as it was.

A battery is controlled through a few Home Assistant scripts
(`script.opgewekt_battery_*` or `script.opgewekt_sbse_*`) that Opgewekt
provides for your inverter. After a test, cancellation or restart, the
restore command calls normal without a target. For Sunny Boy this requests
zero battery power until the control loop resumes.

Opgewekt then maps the devices and tests them remotely. Don't change the
devices' integrations in Home Assistant without telling Opgewekt.

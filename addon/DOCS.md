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

The panel also shows whether the box is connected to Opgewekt and to Home
Assistant, which configuration and plan it has, the readings of the mapped
devices, and any problem (for example a wrong secret).

## What is sent to Opgewekt

- The list of energy-related entities: sensors for power, energy, battery,
  current and voltage, and the `number`, `select` and `switch` entities,
  with their unit, integration and device name. Lights, cameras, people,
  phones and other entities are not sent.
- Once Opgewekt has mapped devices: their readings (from version 0.4).


Opgewekt then maps the devices and tests them remotely. Don't change the
devices' integrations in Home Assistant without telling Opgewekt.

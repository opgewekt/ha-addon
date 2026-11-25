# Opgewekt

Connects the energy devices of this home (meter, solar inverter, battery,
charger) to Opgewekt, which plans when to charge, discharge and consume.

## Installation (for installers)

1. Make sure every device is set up in Home Assistant and reports values.
2. Enter your company's **provisioning secret** from the Opgewekt portal in
   the add-on's configuration, and start the add-on.
3. The add-on shows a **claim code**. Enter it on the installation's page
   in the Opgewekt portal to link this box.

Opgewekt then maps the devices and tests them remotely. Don't change the
devices' integrations in Home Assistant without telling Opgewekt.

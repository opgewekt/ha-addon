## 0.23.0

- SMA Sunny Boy Smart Energy: the supervised commissioning charge step now lasts 120 seconds to allow a sleeping battery to wake. The required power threshold is unchanged. The updated Opgewekt platform must supply grid and battery safety limits.
- Commissioning requires recent Home Assistant reports from both battery power sensors, even at zero. If a stop cannot be confirmed, battery control stays paused across restarts. Check the inverter and sensor reporting before proceeding. The add-on does not retry the charge pulse.
- Self-consumption allows more time for battery wake-up and gradual increases in power. Scheduled charging and selling are unchanged.
- Only one commissioning test that sends commands can run on a box at a time.

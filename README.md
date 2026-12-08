# TP-Link SmartThing Edge
TP-Link driver for the SmartThings Edge platform

## Invitation Links
Beta: https://bestow-regional.api.smartthings.com/invite/VD2Nra5KoL25

Release: https://bestow-regional.api.smartthings.com/invite/qyMZoGYJD42m

## IP Address setting
Devices are found automatically by a broadcast on the hub's network. A device on a different network or VLAN from the hub can't be found that way: enter its IP address in the device's **IP Address (optional)** setting, and the driver talks to it directly at that address. Give the device a fixed address (a DHCP reservation) so the setting stays correct. Leave the setting blank for automatic discovery.

To **add** a device the broadcast can't reach, run **Scan nearby** once: it also creates a **TP-Link device (set IP)** placeholder. Enter the device's IP address in the placeholder's settings, and the driver adds the device found at that address (remembering the address) and removes the placeholder.

# TP-Link SmartThing Edge
TP-Link driver for the SmartThings Edge platform

## Invitation Links
Beta: https://bestow-regional.api.smartthings.com/invite/VD2Nra5KoL25

Release: https://bestow-regional.api.smartthings.com/invite/qyMZoGYJD42m

## IP Address setting
Devices are found automatically by a broadcast on the hub's network. A device on a different network or VLAN from the hub can't be found that way: enter its IP address in the device's **IP Address (optional)** setting, and the driver talks to it directly at that address. Give the device a fixed address (a DHCP reservation) so the setting stays correct. Leave the setting blank for automatic discovery.

To **add** a device the broadcast can't reach, run **Scan nearby** once: it also creates one **Add TP-Link device by IP** device (later scans don't add another). Enter the device's IP address in its settings, and the driver adds the device found there (remembering the address). To add another, change the address.

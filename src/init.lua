local log = require "log"
local capabilities = require "st.capabilities"
local Driver = require "st.driver"
local command_handlers = require "command_handlers"
local tplink = require "tplink"
local event_handlers = require "event_handlers"

local FIELDS = require "fields"

-- "Add by IP" placeholder: created once by a scan; entering an IP address
-- in its settings adds the device found there (one the broadcast can't
-- reach) and removes the placeholder.
local ADD_BY_IP_DNI = "tplink-add-by-ip"
local ADD_BY_IP_PROFILE = "tplink.add-by-ip.v1"

-- The optional "IP Address" preference: a valid IPv4 address, or nil. Set it
-- for a device the hub's broadcast can't reach (e.g. on another VLAN). A
-- device added by IP remembers that address when the setting is blank.
local function manual_ip(device)
  local ip = device.preferences and device.preferences.ipAddress
  if type(ip) ~= "string" or ip:match("^%s*$") then
    return device:get_field(FIELDS.ADDED_IP)
  end
  ip = ip:match("^%s*(.-)%s*$")
  local a, b, c, d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then
    if ip ~= "" then
      log.warn("Ignoring invalid IP Address setting for " .. device.label .. ": " .. ip)
    end
    return nil
  end
  for _, part in ipairs({a, b, c, d}) do
    if tonumber(part) > 255 then
      log.warn("Ignoring invalid IP Address setting for " .. device.label .. ": " .. ip)
      return nil
    end
  end
  return ip
end

-- `ip` (optional): query that address instead of broadcasting. Returns the
-- number of TP-Link devices that answered.
local function discover(driver, discovery_active, ip)
  local answered = 0
  tplink.discovery.discover(
    5,
    function(tplink_obj)
      if tplink_obj == nil then
        return
      end
      answered = answered + 1
      log.debug("found TP-Link device (" .. tplink_obj.alias .. ") with IP: " .. tplink_obj.ipv4)
      local device = driver.device_dni_map[tplink_obj.id]
      local configured = device and manual_ip(device)
      if device and configured and tplink_obj.ipv4 ~= configured then
        -- A device with an IP Address setting is only used at that address.
        log.debug("Ignoring " .. device.label .. " at " .. tplink_obj.ipv4 .. "; its IP Address setting is " .. configured)
      elseif device then
        -- TODO update vendorName from label
        device:set_field(FIELDS.TPLINK_OBJECT, tplink_obj)
      elseif discovery_active then
        log.info(
          "Discovered new TP-Link device - Name: " ..
            tplink_obj.alias ..
              " test DNI: " ..
                tplink_obj.id ..
                  " IP: " ..
                    tplink_obj.ipv4 ..
                      ":" .. tplink_obj.port .. " Type: " .. tplink_obj.type .. " Model: " .. tplink_obj.model
        )

        local profile_ref = "tplink.plug.v1"
        if tplink_obj.is_bulb() then
          profile_ref = "tplink.dimmer.v1"
          if tplink_obj.is_color_temp then
            profile_ref = "tplink.ct.blub.v1"
          end
          if tplink_obj.is_color then
            profile_ref = "tplink.rgbw.blub.v1"
          end
        elseif tplink_obj.is_switch() then
          if tplink_obj.is_energy_meter then
            profile_ref = "tplink.energy.plug.v1"
          elseif tplink_obj.is_dimmable then
            profile_ref = "tplink.dimmer.switch.v1"
          end
        end

        local metadata = {
          type = "LAN",
          device_network_id = tplink_obj.id,
          label = tplink_obj.alias,
          profile = profile_ref,
          manufacturer = "TP-Link Kasa Home",
          model = tplink_obj.model,
          vendor_provided_label = tplink_obj.alias
        }

        if ip then
          -- Remembered by the new device at init (see device_init).
          driver.pending_ips[tplink_obj.id] = ip
        end
        driver:try_create_device(metadata)
      end
    end,
    ip
  )
  return answered
end

local function update_state(driver, device)
  local tplink_obj = device:get_field(FIELDS.TPLINK_OBJECT)
  if tplink_obj then
    event_handlers.handle_switch_event(driver, device, tplink_obj.state.on_off == 1 and true or false, false)
    if tplink_obj.is_bulb() then
      if tplink_obj.is_dimmable then
        event_handlers.handle_level_event(driver, device, tplink_obj.state.bri, false)
      end
      if tplink_obj.is_color_temp then
        event_handlers.handle_colortemp_event(driver, device, tplink_obj.state.kel, false)
      end
      if tplink_obj.is_color then
        event_handlers.handle_hue_event(driver, device, tplink_obj.state.hue, false)
        event_handlers.handle_saturation_event(driver, device, tplink_obj.state.sat, false)
      end
    elseif tplink_obj.is_switch() then
      if tplink_obj.is_energy_meter then -- TODO: do bulbs have energy meters?
        event_handlers.handle_energy_event(driver, device, tplink_obj.state.energy, false)
        event_handlers.handle_power_event(driver, device, tplink_obj.state.power, false)
      end
    end
  else
    log.debug("No tplink_obj found for device")
  end
end

local function start_poll(device)
  local poll_timer = device:get_field(FIELDS.POLL_TIMER)
  if poll_timer ~= nil then
    log.warn("Poll timer for " .. device.label .. " already started. Skipping...")
    return
  end

  device:set_field(FIELDS.POLL_TIMEOUTS, 0)

  local poll_devices = function()
    local online = device:get_field(FIELDS.ONLINE)

    log.trace("Polling device: " .. device.label)
    local tplink_obj = device:get_field(FIELDS.TPLINK_OBJECT)
    if tplink_obj then
      local response, err = tplink_obj:get_state(.5)
      if response then
        device:set_field(FIELDS.POLL_TIMEOUTS, 0)
        if not online then
          log.info("[" .. device.id .. "] Marking TP-Link device online: " .. device.label)
          device:set_field(FIELDS.ONLINE, true)
          device:online()
        end
        update_state(driver, device)
      else
        log.debug(
          'Error polling device "' ..
            device.label .. " at " .. tplink_obj.ipv4 .. ":" .. tplink_obj.port .. '": ' .. err
        )
        local poll_timeouts = device:get_field(FIELDS.POLL_TIMEOUTS)
        if poll_timeouts >= 5 then
          if online then
            log.info("[" .. device.id .. "] Marking TP-Link device offline: " .. device.label)
            device:set_field(FIELDS.ONLINE, false)
            device:offline()
          end
        else
          device:set_field(FIELDS.POLL_TIMEOUTS, poll_timeouts + 1)
        end
      end
    else
      log.debug("No tplink_obj found for device")
      device:set_field(FIELDS.ONLINE, false)
    end
  end

  poll_timer = device.thread:call_on_schedule(2, poll_devices)
  device:set_field(FIELDS.POLL_TIMER, poll_timer)
end

local function discovery(driver, opts, should_continue)
  log.info("Starting TP-Link Discovery")
  local have_placeholder = false
  for _, device in pairs(driver:get_devices()) do
    if device.device_network_id == ADD_BY_IP_DNI then
      have_placeholder = true
    end
  end
  if not have_placeholder then
    driver:try_create_device({
      type = "LAN",
      device_network_id = ADD_BY_IP_DNI,
      label = "TP-Link device (set IP)",
      profile = ADD_BY_IP_PROFILE,
      manufacturer = "TP-Link Kasa Home",
      model = "Add by IP",
      vendor_provided_label = "TP-Link device (set IP)"
    })
  end
  while should_continue() do
    discover(driver, true)
  end
  log.info("Stopping TP-Link Discovery")
end

local function device_init(driver, device)
  log.info("[" .. device.id .. "] Initializing TP-Link device: " .. device.label)
  if device.device_network_id == ADD_BY_IP_DNI then
    device:online()
    return
  end
  driver.device_dni_map[device.device_network_id] = device
  local pending = driver.pending_ips[device.device_network_id]
  if pending then
    device:set_field(FIELDS.ADDED_IP, pending, {persist = true})
    driver.pending_ips[device.device_network_id] = nil
  end

  local ip = manual_ip(device)
  if ip then
    log.info("Looking for " .. device.label .. " at its IP Address setting " .. ip)
    discover(driver, false, ip)
  elseif device:get_field(FIELDS.TPLINK_OBJECT) == nil then
    log.warn("No TP-Link device object found for " .. device.label .. ". Starting discovery...")
    discover(driver, false)
  end

  start_poll(device)
end

local function add_by_ip(driver, placeholder)
  local ip = manual_ip(placeholder)
  if not ip then
    return
  end
  log.info("Add by IP: looking for a TP-Link device at " .. ip)
  if discover(driver, true, ip) > 0 then
    log.info("Add by IP: found a TP-Link device at " .. ip .. "; removing the placeholder")
    if type(driver.try_delete_device) == "function" then
      driver:try_delete_device(placeholder.id)
    end
  else
    log.warn("Add by IP: no TP-Link device answered at " .. ip .. " (check the address and that UDP 9999 is allowed)")
  end
end

local function device_info_changed(driver, device, event, args)
  local old = args and args.old_st_store and args.old_st_store.preferences or {}
  local new = device.preferences or {}
  if old.ipAddress == new.ipAddress then
    return
  end
  if device.device_network_id == ADD_BY_IP_DNI then
    add_by_ip(driver, device)
    return
  end
  -- A changed IP Address setting: forget the old address and look again.
  device:set_field(FIELDS.TPLINK_OBJECT, nil)
  local ip = manual_ip(device)
  if ip then
    log.info("IP Address setting for " .. device.label .. " changed to " .. ip)
    discover(driver, false, ip)
  else
    log.info("IP Address setting for " .. device.label .. " cleared; finding it by broadcast")
    discover(driver, false)
  end
end

local function device_added(driver, device)
  log.info("[" .. device.id .. "] Adding new TP-Link device: " .. device.label)
  device_init(driver, device)
end

local function device_removed(driver, device)
  --NOTE: Polling timer is on device thread. Timer will be automatically cleaned up.
  log.info("[" .. device.id .. "] Removing TP-Link device: " .. device.label)
  if device.device_network_id == ADD_BY_IP_DNI then
    return
  end
  driver.device_dni_map[device.device_network_id] = nil
end

---------------------------------------------------------------------------------------------------
log.info("Initializing TP-Link Edge Driver")

local tplink_driver =
  Driver(
  "tplink",
  {
    discovery = discovery,
    capability_handlers = {
      [capabilities.switch.ID] = {
        [capabilities.switch.commands.on.NAME] = command_handlers.handle_switch_on,
        [capabilities.switch.commands.off.NAME] = command_handlers.handle_switch_off
      },
      [capabilities.switchLevel.ID] = {
        [capabilities.switchLevel.commands.setLevel.NAME] = command_handlers.handle_set_level
      },
      [capabilities.colorControl.ID] = {
        [capabilities.colorControl.commands.setColor.NAME] = command_handlers.handle_set_color,
        [capabilities.colorControl.commands.setHue.NAME] = command_handlers.handle_set_hue,
        [capabilities.colorControl.commands.setSaturation.NAME] = command_handlers.handle_set_saturation
      },
      [capabilities.colorTemperature.ID] = {
        [capabilities.colorTemperature.commands.setColorTemperature.NAME] = command_handlers.handle_set_color_temp
      }
    },
    lifecycle_handlers = {
      init = device_init,
      added = device_added,
      removed = device_removed,
      infoChanged = device_info_changed
    },
    device_dni_map = {},
    pending_ips = {}
  }
)

function tplink_driver:device_health_check()
  log.debug("Performing periodic device health check")
  local broadcast = false
  for id, device in pairs(self.device_cache) do
    if device:get_field(FIELDS.ONLINE) == false then
      local ip = manual_ip(device)
      if ip then
        log.info("[" .. device.id .. "] Found offline TP-Link device, querying its IP Address setting " .. ip)
        discover(self, false, ip)
      elseif not broadcast then
        log.info("[" .. device.id .. "] Found offline TP-Link device, sending discovery message")
        discover(self, false)
        broadcast = true
      end
    end
  end
end

-- Start 60s periodic health check
tplink_driver.device_health_timer = tplink_driver.call_on_schedule(tplink_driver, 60, tplink_driver.device_health_check)

tplink_driver:run()

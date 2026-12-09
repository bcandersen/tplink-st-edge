local log = require "log"
local capabilities = require "st.capabilities"
local Driver = require "st.driver"
local command_handlers = require "command_handlers"
local tplink = require "tplink"
local event_handlers = require "event_handlers"

local FIELDS = require "fields"

-- "Add another device" (the button on every device): creates a temporary
-- "New TP-Link device (set IP)" device. Entering an IP address in its
-- settings adds the device found there (one the broadcast can't reach) and
-- removes the temporary device.
local ADD_DNI_PREFIX = "tplink-add-"
local ADD_BY_IP_PROFILE = "tplink.add-by-ip.v1"
local ADD_ANOTHER_CAP = capabilities["aboutisland47519.addAnotherDevice"]
local APPLIED_PROFILE = "applied_profile"
local PROFILE_REQUESTED = "profile_requested"

local function is_add_device(device)
  return (device.device_network_id or ""):sub(1, #ADD_DNI_PREFIX) == ADD_DNI_PREFIX
end

-- The profile for a TP-Link device: by type, with or without the
-- "Add another device" button.
local function profile_for(tplink_obj, hide_add)
  local base = "tplink.plug"
  if tplink_obj.is_bulb() then
    base = "tplink.dimmer"
    if tplink_obj.is_color_temp then
      base = "tplink.ct.blub"
    end
    if tplink_obj.is_color then
      base = "tplink.rgbw.blub"
    end
  elseif tplink_obj.is_switch() then
    if tplink_obj.is_energy_meter then
      base = "tplink.energy.plug"
    elseif tplink_obj.is_dimmable then
      base = "tplink.dimmer.switch"
    end
  end
  return base .. (hide_add and "-noadd" or "") .. ".v2"
end

-- Whether the device's live profile already has the layout `want_add`
-- calls for: the Manage section with the button, or a v2 profile without
-- it (v1 profiles have no hideAddDevice preference).
local function layout_matches(device, want_add)
  local comps = device.profile and device.profile.components or {}
  if want_add then
    return comps.management ~= nil
  end
  return comps.management == nil and device.preferences ~= nil and device.preferences.hideAddDevice ~= nil
end

-- Moves a device to its current profile once its type is known. Checked
-- against the live profile (a switch can fail or be reverted); asked for at
-- most once per target per driver run.
local function ensure_profile(device)
  local tplink_obj = device:get_field(FIELDS.TPLINK_OBJECT)
  if not tplink_obj then
    return
  end
  local hide = device.preferences and device.preferences.hideAddDevice
  local target = profile_for(tplink_obj, hide)
  if layout_matches(device, not hide) and device:get_field(APPLIED_PROFILE) == target then
    return
  end
  if device:get_field(PROFILE_REQUESTED) == target then
    return
  end
  log.info("Switching " .. device.label .. " to profile " .. target)
  device:try_update_metadata({profile = target})
  device:set_field(PROFILE_REQUESTED, target)
  device:set_field(APPLIED_PROFILE, target, {persist = true})
end

-- The optional "IP Address" preference: a valid IPv4 address, or nil. Set it
-- for a device the hub's broadcast can't reach (e.g. on another VLAN). A
-- device added by IP remembers that address when the setting is blank.
local function manual_ip(device)
  local ip = device.preferences and device.preferences.ipAddress
  -- An unset text preference can arrive as the text "null" (the app shows
  -- it that way too): blank, like a missing or empty value.
  if type(ip) ~= "string" or ip:match("^%s*$") or ip:match("^%s*null%s*$") then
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
  -- Canonical form ("192.168.004.021" -> "192.168.4.21"): it's compared
  -- with the address a reply comes from.
  return string.format("%d.%d.%d.%d", tonumber(a), tonumber(b), tonumber(c), tonumber(d))
end

-- `ip` (optional): query that address instead of broadcasting. Returns the
-- number of TP-Link devices that answered, and whether a device was added or
-- bound at that address (`ip` with discovery_active: add by IP).
local function discover(driver, discovery_active, ip)
  local answered = 0
  local added = false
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
      local pref = device and device.preferences and device.preferences.ipAddress
      local has_pref = type(pref) == "string" and not pref:match("^%s*$") and not pref:match("^%s*null%s*$")
      if device and ip and discovery_active and configured ~= ip and not has_pref then
        -- Added by IP, but already a device here (e.g. found by broadcast
        -- before it moved to another network): it remembers this address.
        log.info("Add by IP: " .. device.label .. " is already added; it now uses " .. ip)
        device:set_field(FIELDS.ADDED_IP, ip, {persist = true})
        configured = ip
      end
      if device and configured and tplink_obj.ipv4 ~= configured then
        -- A device with an IP Address setting is only used at that address.
        log.debug("Ignoring " .. device.label .. " at " .. tplink_obj.ipv4 .. "; its IP Address setting is " .. configured)
      elseif device then
        -- TODO update vendorName from label
        device:set_field(FIELDS.TPLINK_OBJECT, tplink_obj)
        -- Remembered across restarts: the health check asks this address
        -- directly too, so a device the broadcast can't reach is found
        -- again even if its other remembered address was lost.
        if device:get_field(FIELDS.LAST_IP) ~= tplink_obj.ipv4 then
          device:set_field(FIELDS.LAST_IP, tplink_obj.ipv4, {persist = true})
        end
        ensure_profile(device)
        if ip and tplink_obj.ipv4 == ip then
          added = true
        end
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

        local profile_ref = profile_for(tplink_obj, false)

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
        added = true
      end
    end,
    ip
  )
  return answered, added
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

local function start_poll(driver, device)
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
      if online ~= false then
        -- Not found at its address (e.g. a mistyped IP setting): shown
        -- offline, and the health check keeps looking for it.
        log.info("[" .. device.id .. "] Marking TP-Link device offline (not found): " .. device.label)
        device:offline()
      end
      device:set_field(FIELDS.ONLINE, false)
    end
  end

  poll_timer = device.thread:call_on_schedule(2, poll_devices)
  device:set_field(FIELDS.POLL_TIMER, poll_timer)
end

local function discovery(driver, opts, should_continue)
  log.info("Starting TP-Link Discovery")
  while should_continue() do
    discover(driver, true)
  end
  log.info("Stopping TP-Link Discovery")
end

local function device_init(driver, device)
  log.info("[" .. device.id .. "] Initializing TP-Link device: " .. device.label)
  if is_add_device(device) then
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
    local last = device:get_field(FIELDS.LAST_IP)
    if last then
      log.info("Looking for " .. device.label .. " at its last address " .. last)
      discover(driver, false, last)
    end
    if device:get_field(FIELDS.TPLINK_OBJECT) == nil then
      log.warn("No TP-Link device object found for " .. device.label .. ". Starting discovery...")
      discover(driver, false)
    end
  end

  start_poll(driver, device)
end

local function add_by_ip(driver, placeholder)
  local ip = manual_ip(placeholder)
  if not ip then
    return
  end
  log.info("Add by IP: looking for a TP-Link device at " .. ip)
  local answered, added = discover(driver, true, ip)
  if added then
    log.info("Add by IP: added the TP-Link device at " .. ip .. "; removing " .. placeholder.label)
    if type(driver.try_delete_device) == "function" then
      driver:try_delete_device(placeholder.id)
    end
  elseif answered > 0 then
    log.warn("Add by IP: the TP-Link device at " .. ip .. " is already added with a different IP Address setting; change that setting on its own device")
  else
    log.warn("Add by IP: no TP-Link device answered at " .. ip .. " (check the address and that UDP 9999 is allowed)")
  end
end

local function add_another(driver, device, command)
  local dni = ADD_DNI_PREFIX .. os.time() .. "-" .. math.random(1000, 9999)
  log.info("Add another device: creating " .. dni)
  driver:try_create_device({
    type = "LAN",
    device_network_id = dni,
    label = "New TP-Link device (set IP)",
    profile = ADD_BY_IP_PROFILE,
    manufacturer = "TP-Link Kasa Home",
    model = "Add by IP",
    vendor_provided_label = "New TP-Link device (set IP)"
  })
end

local function handle_refresh(driver, device, command)
  if is_add_device(device) then
    log.info(device.label .. ": enter the device's IP address in Settings to add it")
  end
end

-- A preference value with blank, missing and null treated alike: a profile
-- switch can turn a missing setting into an empty one, which isn't a change.
local function setting(value)
  if type(value) ~= "string" or value:match("^%s*$") or value == "null" then
    return nil
  end
  return value
end

local function device_info_changed(driver, device, event, args)
  local old = args and args.old_st_store and args.old_st_store.preferences or {}
  local new = device.preferences or {}
  if old.hideAddDevice ~= new.hideAddDevice and not is_add_device(device) then
    ensure_profile(device)
  end
  if setting(old.ipAddress) == setting(new.ipAddress) then
    return
  end
  if is_add_device(device) then
    add_by_ip(driver, device)
    return
  end
  -- A changed IP Address setting: forget the old address (and any address
  -- remembered from adding by IP: blank now means automatic discovery) and
  -- look again.
  device:set_field(FIELDS.TPLINK_OBJECT, nil)
  device:set_field(FIELDS.ADDED_IP, nil, {persist = true})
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
  if is_add_device(device) then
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
      },
      [capabilities.refresh.ID] = {
        [capabilities.refresh.commands.refresh.NAME] = handle_refresh
      },
      [ADD_ANOTHER_CAP.ID] = {
        [ADD_ANOTHER_CAP.commands.push.NAME] = add_another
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
      else
        -- Its last address first (a device on another network can only be
        -- found there), then one broadcast for all (a device that moved on
        -- the hub's own network). A reply only binds the device it came from.
        local last = device:get_field(FIELDS.LAST_IP)
        if last then
          log.info("[" .. device.id .. "] Found offline TP-Link device, querying its last address " .. last)
          discover(self, false, last)
        end
        if not broadcast and device:get_field(FIELDS.ONLINE) == false then
          log.info("[" .. device.id .. "] Found offline TP-Link device, sending discovery message")
          discover(self, false)
          broadcast = true
        end
      end
    end
  end
end

-- Start 60s periodic health check
tplink_driver.device_health_timer = tplink_driver.call_on_schedule(tplink_driver, 60, tplink_driver.device_health_check)

tplink_driver:run()

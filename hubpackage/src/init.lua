--[[
  Copyright 2022, 2023 Todd Austin

  Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file
  except in compliance with the License. You may obtain a copy of the License at:

      http://www.apache.org/licenses/LICENSE-2.0

  Unless required by applicable law or agreed to in writing, software distributed under the
  License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND,
  either express or implied. See the License for the specific language governing permissions
  and limitations under the License.


  DESCRIPTION

  MQTT Device Driver - supports receiving MQTT published messages for recognized device types:  switch, button, contact, motion, etc.

--]]

-- Edge libraries
local capabilities = require "st.capabilities"
local Driver = require "st.driver"
local cosock = require "cosock"
local socket = require "cosock.socket"          -- just for time
local log = require "log"

local procmsg = require "procmessages"
local sub = require "subscriptions"
local cmd = require "cmdhandlers"
local mqtt = require "mqtt"


-- Global variables
thisDriver = {}               -- used in the MQTT client module: TODO- pass it in at initialization
SUBSCRIBED_TOPICS = {}        -- referenced by other modules
client = nil                  -- referenced by other modules
client_reset_inprogress = false
creator_device = {}           -- referenced by other modules

typemeta =  {
              ['Switch']       = { ['profile'] = 'mqttswitch.v2b',       ['created'] = 0, ['switch'] = true  },
              ['Button']       = { ['profile'] = 'mqttbutton.v2',        ['created'] = 0, ['switch'] = false },
              ['Contact']      = { ['profile'] = 'mqttcontact.v2',       ['created'] = 0, ['switch'] = false },
              ['Motion']       = { ['profile'] = 'mqttmotion.v2',        ['created'] = 0, ['switch'] = false },
              ['Alarm']        = { ['profile'] = 'mqttalarm.v2',         ['created'] = 0, ['switch'] = false },
              ['Dimmer']       = { ['profile'] = 'mqttdimmer.v5d',       ['created'] = 0, ['switch'] = true },
              ['Acceleration'] = { ['profile'] = 'mqttaccel.v1',         ['created'] = 0, ['switch'] = false },
              ['Lock']         = { ['profile'] = 'mqttlock.v2',          ['created'] = 0, ['switch'] = false },
              ['Presence']     = { ['profile'] = 'mqttpresence.v1',      ['created'] = 0, ['switch'] = false },
              ['Sound']        = { ['profile'] = 'mqttsound.v1',         ['created'] = 0, ['switch'] = false },
              ['Water']        = { ['profile'] = 'mqttwater.v1',         ['created'] = 0, ['switch'] = false },
              ['Temperature']  = { ['profile'] = 'mqtttemp.v2',          ['created'] = 0, ['switch'] = false },
              ['Humidity']     = { ['profile'] = 'mqtthumidity.v1',      ['created'] = 0, ['switch'] = false },
              ['MotionPlus']   = { ['profile'] = 'mqttmotion_plus.v1',   ['created'] = 0, ['switch'] = false },
              ['Energy']       = { ['profile'] = 'mqttenergy.v3d',       ['created'] = 0, ['switch'] = false },
              ['Text']         = { ['profile'] = 'mqtttext.v2',          ['created'] = 0, ['switch'] = false },
              ['Numeric']      = { ['profile'] = 'mqttnumeric.v1',       ['created'] = 0, ['switch'] = false },
              ['CO2']          = { ['profile'] = 'mqttCO2.v1',           ['created'] = 0, ['switch'] = false },
              ['Shade']        = { ['profile'] = 'mqttshade.v1b',        ['created'] = 0, ['switch'] = false },
              ['Battery']      = { ['profile'] = 'mqttbattery.v1',       ['created'] = 0, ['switch'] = false },
              ['Robot']        = { ['profile'] = 'mqttrobot.v1',         ['created'] = 0, ['switch'] = false },
              ['Fan']          = { ['profile'] = 'mqttfan.v1',           ['created'] = 0, ['switch'] = true },
            }

-- Module variables

local initialized = false
local clearcreatemsg_timer
local mqtt_session = 0           -- identifies the current connection attempt; changing it makes older ones stale

local MASTERPROFILE = 'mqttcreator.v9'
local MASTERLABEL = 'MQTT Device Creator V1.9'

local CREATECAPID  = 'partyvoice23922.createmqttdev9'
local CREATECAPID8  = 'partyvoice23922.createmqttdev8'
local CREATECAPID7 = 'partyvoice23922.createmqttdev7'
local CREATECAPID6 = 'partyvoice23922.createmqttdev6'


-- Custom Capabilities
cap_createdev_latest = capabilities[CREATECAPID]
cap_createdev_old8 = capabilities[CREATECAPID8]
cap_createdev_old7 = capabilities[CREATECAPID7]
cap_createdev_old6 = capabilities[CREATECAPID6]
cap_createdev = cap_createdev_old6

cap_status = capabilities["partyvoice23922.status"]
cap_topiclist = capabilities["partyvoice23922.topiclist"]
cap_refresh = capabilities["partyvoice23922.refresh"]
cap_custompublish = capabilities["partyvoice23922.mqttpublish"]

cap_tempset = capabilities["partyvoice23922.vtempset"]
cap_humidityset = capabilities["partyvoice23922.vhumidityset"]
cap_text = capabilities["partyvoice23922.mqtttext2"]
cap_setenergy = capabilities["partyvoice23922.setenergy"]
cap_setpower = capabilities["partyvoice23922.setpower"]
cap_numfield = capabilities["partyvoice23922.numberfield"]
cap_unitfield = capabilities["partyvoice23922.unitfield"]

cap_reset = capabilities["partyvoice23922.resetselect"]



local function create_MQTT_client(device, on_error)

  local connect_args = {}
  connect_args.uri = device.preferences.broker
  connect_args.clean = true
  
  if device.preferences.userid ~= '' and device.preferences.password ~= '' then
    if device.preferences.userid ~= 'xxxxx' and device.preferences.password ~= 'xxxxx' then
      connect_args.username = device.preferences.userid
      connect_args.password = device.preferences.password
    end
  end

  SUBSCRIBED_TOPICS = {}

  -- create mqtt client
  local new_client = mqtt.client(connect_args)
  client = new_client

  new_client:on{
    connect = function(connack)
      if connack.rc ~= 0 then
        log.error ("connection to broker failed:", connack:reason_string(), connack)
        if client == nil then              -- not already replaced by a newer client
          device:emit_event(cap_status.status('Failed to Connect to Broker'))
        end
        return
      end
      if client ~= new_client then           -- replaced while it was still connecting
        new_client:disconnect()
        return
      end
      log.info("Connected to MQTT broker:", connack) -- successful connection
      device:emit_event(cap_status.status('Connected to Broker'))
      client_reset_inprogress = false
      thisDriver:call_with_delay(1, function()
        if client == new_client then
          SUBSCRIBED_TOPICS = {}             -- forget any subscribe attempted before the connection was open
          sub.subscribe_all()
        end
      end)
    end,

    message = function(msg)
      new_client:acknowledge(msg)            -- if this fails, the error event below starts a reconnect

      --log.info("received:", msg, type(msg))
      -- example msg:  PUBLISH{payload="Hello world", topic="testmqtt/pimylifeup", dup=false, type=3, qos=0, retain=false}

      procmsg.process_message(msg.topic, msg.payload)


    end,

    error = function(err)
      log.error("MQTT client error:", err)
      on_error()
    end,
  }

  return new_client

end


-- Connect to the broker. After ANY failure, wait and try again, unless this session has been replaced or ended
local function start_mqtt(device)

  mqtt_session = mqtt_session + 1
  local session = mqtt_session

  local function reconnect()

    if session ~= mqtt_session then; return; end
    mqtt_session = mqtt_session + 1          -- the same failure can be reported more than once
    local waiting_session = mqtt_session

    client = nil
    client_reset_inprogress = true
    device:emit_event(cap_status.status('Reconnecting...'))
    device:emit_event(cap_topiclist.topiclist(' ', { visibility = { displayed = false } }))

    -- pause, then try to create new mqtt client
    cosock.spawn(function()
      cosock.socket.sleep(creator_device.preferences.reconndelay or 15)
      if waiting_session == mqtt_session then
        log.info ('Attempting to reconnect to broker...')
        start_mqtt(device)
      end
    end, 'MQTT reconnect wait')
  end

  -- A failed send is reported only through the client's error event: run_sync may then never return
  local session_client = create_MQTT_client(device, reconnect)

  -- Run MQTT loop in separate thread

  cosock.spawn(function()
    local ok, err = mqtt.run_sync(session_client)
    log.warn ('MQTT run_sync returned: ', err or 'connection closed')
    reconnect()
  end, 'MQTT synch mode')

end


-- Disconnect, and end any pending reconnect
local function stop_mqtt(unsubscribe)

  mqtt_session = mqtt_session + 1

  if client then
    if unsubscribe then; sub.unsubscribe_all(); end

    local rc, err = client:disconnect()
    if rc == false then
      log.error ('\tDisconnect failed with err:', err)
    elseif rc == true then
      log.debug ('\tDisconnected from broker')
    end
    client = nil
  end

end


function init_mqtt(device)

  if device == nil then; device = creator_device; end       -- needed if invoked via driver:call_with_delay() method

  if device.preferences.broker == '192.168.1.xxx' or
     device.preferences.subTopic == 'xxxxx/xxxxx' then

      log.warn ('Device settings not initialized')
      return
  end

  device:emit_event(cap_status.status('Connecting...'))
  
  -- If already connected, then unsubscribe all and disconnect
  stop_mqtt(true)

  start_mqtt(device)

end

------------------------------------------------------------------------
--                REQUIRED EDGE DRIVER HANDLERS
------------------------------------------------------------------------

-- Lifecycle handler to initialize existing devices AND newly discovered devices
local function device_init(driver, device)

  log.debug(device.id .. ": " .. device.device_network_id .. "> INITIALIZING")
  
  if device.device_network_id:find('Master', 1, 'plaintext') then
  
    creator_device = device
    
    if device:supports_capability_by_id(CREATECAPID) then
      cap_createdev = cap_createdev_latest
    elseif device:supports_capability_by_id(CREATECAPID8) then
      cap_createdev = cap_createdev_old8
    elseif device:supports_capability_by_id(CREATECAPID7) then
      cap_createdev = cap_createdev_old7
    else
      cap_createdev = cap_createdev_old6
    end
    
    device:emit_event(cap_createdev.deviceType(' '))
    device:emit_event(cap_status.status('Not Connected'))
    device:emit_event(cap_topiclist.topiclist(' ', { visibility = { displayed = false } }))
    
    initialized = true
    device:set_field('client_thread', false)
    init_mqtt(device)

  else
  ---[[ ***** REMOVE AT NEXT UPDATE ******
    local dtype = device.device_network_id:match('MQTT_(.+)_+')
    if dtype == 'Dimmer' then
      device:try_update_metadata({profile = 'mqttdimmer.v5d'})
    end
  --]]
    device:emit_event(cap_status.status('Not Subscribed'))
  end
  
end


-- Called when device was just created in SmartThings
local function device_added (driver, device)

  log.info(device.id .. ": " .. device.device_network_id .. "> ADDED")

  if not device.device_network_id:find('Master', 1, 'plaintext') then

    local dtype = device.device_network_id:match('MQTT_(.+)_+')

    if (dtype == 'Motion') or (dtype == 'MotionPlus') then
      device:emit_event(capabilities.motionSensor.motion('inactive'))
    end
    
    if dtype == 'Switch' then
      device:emit_event(capabilities.switch.switch('off'))
    elseif dtype == 'Dimmer' then
      device:emit_event(capabilities.switchLevel.level(0))
      device:emit_event(capabilities.switch.switch('off'))
    elseif dtype == 'Contact' then
      device:emit_event(capabilities.contactSensor.contact('closed'))
    elseif dtype == 'MotionPlus' then
      device:emit_event(capabilities.illuminanceMeasurement.illuminance(0))
      device:emit_event(capabilities.battery.battery(100))
      
    elseif dtype == 'Button' then
      local supported_values =  {
                                  capabilities.button.button.pushed.NAME,
                                  capabilities.button.button.held.NAME,
                                  capabilities.button.button.double.NAME,
                                  capabilities.button.button.pushed_3x.NAME,
                                }
      device:emit_event(capabilities.button.supportedButtonValues(supported_values))
    elseif dtype == 'Alarm' then
      device:emit_event(capabilities.alarm.alarm('off'))
      
    elseif dtype == 'Acceleration' then
      device:emit_event(capabilities.accelerationSensor.acceleration('inactive'))
    elseif dtype == 'Lock' then
      device:emit_event(capabilities.lock.lock('unlocked'))
    elseif dtype == 'Presence' then
      device:emit_event(capabilities.presenceSensor.presence('not present'))
    elseif dtype == 'Sound' then
      device:emit_event(capabilities.soundSensor.sound('not detected'))
      device:emit_event(capabilities.audioVolume.volume(0))
    elseif dtype == 'Water' then
      device:emit_event(capabilities.waterSensor.water('dry'))
    elseif dtype == 'Temperature' then
      device:emit_event(capabilities.temperatureMeasurement.temperature({value=20, unit='C'}))
      device:emit_event(cap_tempset.vtemp({value=20, unit='C'}))
    elseif dtype == 'Humidity' then
      device:emit_event(capabilities.relativeHumidityMeasurement.humidity(0))
      device:emit_event(cap_humidityset.vhumidity(0))
    elseif dtype == 'Energy' then
      device:emit_event(capabilities.energyMeter.energy({value = 0, unit = "kWh" }))
      device:emit_event(cap_reset.cmdSelect(' '))
      device:emit_event(capabilities.powerMeter.power(0))
      device:emit_event(cap_setenergy.energyval(0))
      device:emit_event(cap_setpower.powerval(0))
    elseif dtype == 'Text' then
      device:emit_event(cap_text.text(' '))
    elseif dtype == 'Numeric' then
      device:emit_event(cap_numfield.numberval(0))
      device:emit_event(cap_unitfield.unittext(' '))
    elseif dtype == 'CO2' then
      device:emit_event(capabilities.carbonDioxideMeasurement.carbonDioxide(0))
    elseif dtype == 'Shade' then
      device:emit_event(capabilities.windowShade.windowShade('open'))
      device:emit_event(capabilities.windowShadeLevel.shadeLevel(100))
    elseif dtype == 'Battery' then
      device:emit_event(capabilities.battery.battery(100))
    elseif dtype == 'Fan' then
      device:emit_event(capabilities.fanSpeed.fanSpeed(0))
      
    end

    creator_device:emit_event(cap_createdev.deviceType('Device created'))
    clearcreatemsg_timer = driver:call_with_delay(10, function()
        clearcreatemsg_timer = nil
        creator_device:emit_event(cap_createdev.deviceType(' ', { visibility = { displayed = false }}))
      end
    )

  end
end


-- Called when SmartThings thinks the device needs provisioning
local function device_doconfigure (_, device)

  log.info ('Device doConfigure lifecycle invoked')

end


-- Called when device was deleted via mobile app
local function device_removed(driver, device)

  log.warn(device.id .. ": " .. device.device_network_id .. "> removed")

  if not device.device_network_id:find('Master', 1, 'plaintext') then
    local id, topic = sub.get_subscribed_topic(device)

    if topic then
      sub.unsubscribe(id, topic, true)
    end
  else
    stop_mqtt(true)
    initialized = false
  end

  local devicelist = driver:get_devices()

  if #devicelist == 0 then
    stop_mqtt()
  end

end


local function handler_driverchanged(driver, device, event, args)

  log.debug ('*** Driver changed handler invoked ***')

end


local function shutdown_handler(driver, event)

  if event ~= 'shutdown' then; return; end

  log.info ('*** Driver being shut down ***')

  if client then

    --[[
    for _, topic in pairs(SUBSCRIBED_TOPICS) do
      client:unsubscribe{ topic, callback=function(unsuback)
        log.info("\tUnsubscribed from " .. topic)
      end}
    end
    --]]

    stop_mqtt()
    creator_device:emit_event(cap_status.status('Driver Shutdown'))
    log.info("Disconnected from MQTT broker")
  end

  -- When a driver has its own shutdown handler, the hub libraries leave it to that handler to end the
  -- process. Without this the driver stays loaded but disconnected, with status 'Driver Shutdown'.
  os.exit(0)

end


local function handler_infochanged (driver, device, event, args)

  log.debug ('Info changed handler invoked')

  -- Did preferences change?
  if args.old_st_store.preferences then

    local reset_connection = false
    local ip_changed = false
    local uname_changed = false
    local pw_changed = false

    if args.old_st_store.preferences.subTopic ~= device.preferences.subTopic then
      log.info ('Subscribe Topic changed to: ', device.preferences.subTopic)
      local id, topic = sub.get_subscribed_topic(device)
      if topic then
        sub.unsubscribe(id, topic)
        device:emit_event(cap_status.status('Un-Subscribed'))
      end
      
      sub.subscribe_topic(device)
      
    elseif args.old_st_store.preferences.userid ~= device.preferences.userid then
      uname_changed = true
    elseif args.old_st_store.preferences.password ~= device.preferences.password then
      pw_changed = true
    elseif args.old_st_store.preferences.broker ~= device.preferences.broker then
      log.info ('Broker URI changed to: ', device.preferences.broker)
      ip_changed = true
    end
    
    if ip_changed or uname_changed or pw_changed then
      if device.preferences.broker ~= '192.168.1.xxx' then
        init_mqtt(device)
      end
    end

  end
end


-- Create Primary Creator Device
local function discovery_handler(driver, _, should_continue)

  if not initialized then

    log.info("Creating MQTT Creator device")

    local MFG_NAME = 'SmartThings Community'
    local MODEL = 'MQTTCreatorV1'
    local VEND_LABEL = MASTERLABEL           --update; change for testing
    local ID = 'MQTTDev_Masterv1'               --change for testing
    local PROFILE = MASTERPROFILE           --update; change for testing

    -- Create master creator device

    local create_device_msg = {
                                type = "LAN",
                                device_network_id = ID,
                                label = VEND_LABEL,
                                profile = PROFILE,
                                manufacturer = MFG_NAME,
                                model = MODEL,
                                vendor_provided_label = VEND_LABEL,
                              }

    assert (driver:try_create_device(create_device_msg), "failed to create creator device")

    log.debug("Exiting device creation")

  else
    log.info ('MQTT Creator device already created')
  end
end


-----------------------------------------------------------------------
--        DRIVER MAINLINE: Build driver context table
-----------------------------------------------------------------------
thisDriver = Driver("MQTT Devices", {
  discovery = discovery_handler,
  lifecycle_handlers = {
    init = device_init,
    added = device_added,
    driverSwitched = handler_driverchanged,
    infoChanged = handler_infochanged,
    doConfigure = device_doconfigure,
    removed = device_removed
  },
  driver_lifecycle = shutdown_handler,
  capability_handlers = {
    [cap_createdev_latest.ID] = {
      [cap_createdev_latest.commands.setDeviceType.NAME] = cmd.handle_createdevice,
    },
    [cap_createdev_old7.ID] = {
      [cap_createdev_old7.commands.setDeviceType.NAME] = cmd.handle_createdevice,
    },
    [cap_createdev_old6.ID] = {
      [cap_createdev_old6.commands.setDeviceType.NAME] = cmd.handle_createdevice,
    },
    [cap_refresh.ID] = {
      [cap_refresh.commands.push.NAME] = cmd.handle_refresh,
    },
    [cap_tempset.ID] = {
      [cap_tempset.commands.setvTemp.NAME] = cmd.handle_tempset,
    },
    [cap_humidityset.ID] = {
      [cap_humidityset.commands.setvHumidity.NAME] = cmd.handle_humidityset,
    },
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = cmd.handle_switch,
      [capabilities.switch.commands.off.NAME] = cmd.handle_switch,
    },
    [capabilities.switchLevel.ID] = {
      [capabilities.switchLevel.commands.setLevel.NAME] = cmd.handle_dimmer,
    },
    [capabilities.momentary.ID] = {
      [capabilities.momentary.commands.push.NAME] = cmd.handle_button,
    },
    [capabilities.alarm.ID] = {
      [capabilities.alarm.commands.off.NAME] = cmd.handle_alarm,
      [capabilities.alarm.commands.siren.NAME] = cmd.handle_alarm,
      [capabilities.alarm.commands.strobe.NAME] = cmd.handle_alarm,
      [capabilities.alarm.commands.both.NAME] = cmd.handle_alarm,
    },
    [capabilities.lock.ID] = {
      [capabilities.lock.commands.lock.NAME] = cmd.handle_lock,
      [capabilities.lock.commands.unlock.NAME] = cmd.handle_lock,
    },
    [capabilities.audioVolume.ID] = {
      [capabilities.audioVolume.commands.setVolume.NAME] = cmd.handle_volume,
    },
    [capabilities.energyMeter.ID] = {
      [capabilities.energyMeter.commands.resetEnergyMeter.NAME] = cmd.handle_reset,
    },
    [capabilities.windowShade.ID] = {
      [capabilities.windowShade.commands.open.NAME] = cmd.handle_shade,
      [capabilities.windowShade.commands.close.NAME] = cmd.handle_shade,
      [capabilities.windowShade.commands.pause.NAME] = cmd.handle_shade,
    },
    [capabilities.windowShadeLevel.ID] = {
      [capabilities.windowShadeLevel.commands.setShadeLevel.NAME] = cmd.handle_shade,
    },
    [cap_reset.ID] = {
      [cap_reset.commands.setSelect.NAME] = cmd.handle_reset,
    },
    [cap_custompublish.ID] = {
      [cap_custompublish.commands.publish.NAME] = cmd.handle_custompublish,
    },
    [cap_setenergy.ID] = {
      [cap_setenergy.commands.setEnergy.NAME] = cmd.handle_setenergy,
    },
    [cap_setpower.ID] = {
      [cap_setpower.commands.setPower.NAME] = cmd.handle_setpower,
    },
    [cap_numfield.ID] = {
      [cap_numfield.commands.setNumber.NAME] = cmd.handle_setnumeric,
    },
    [cap_unitfield.ID] = {
      [cap_unitfield.commands.setUnit.NAME] = cmd.handle_setnumeric,
    },
    [capabilities.robotCleanerCleaningMode.ID] = {
      [capabilities.robotCleanerCleaningMode.commands.setRobotCleanerCleaningMode.NAME] = cmd.handle_robot,
    },
    [capabilities.robotCleanerMovement.ID] = {
      [capabilities.robotCleanerMovement.commands.setRobotCleanerMovement.NAME] = cmd.handle_robot,
    },
    [capabilities.fanSpeed.ID] = {
      [capabilities.fanSpeed.commands.setFanSpeed.NAME] = cmd.handle_fanspeed,
    },
  }
})

log.info ('MQTT Device Driver V1.8 Started')

thisDriver:run()

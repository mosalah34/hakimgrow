HakimGrow — shared contract (single source of truth for firmware, app, docs)

Decisions by the owner (Dec 2 2026): mobile app = Flutter (APK), backup link = BLE; devices = ESP8266 NodeMCU + ESP32-CAM (AI-Thinker). Backup path: ESP8266 --ESP-NOW--> ESP32-CAM --BLE GATT--> phone. (Not yet tested on hardware; BLE/ESP-NOW code is new.)

Pins (ESP8266 NodeMCU) — Active-LOW relays

A0 soil (0-1V via divider) | D4 DHT11 | D3 digital LDR (LOW=bright) | D5 water level (INPUT_PULLUP; moved off D8) | D0 pump relay | D7 fan relay | D6 grow-light relay | D2=SDA D1=SCL LCD I2C 0x27 16x2 ESP32-CAM: OV2640 camera + flash GPIO4; NO sensors.

MQTT (broker default broker.hivemq.com:1883 TCP from the app; dev id hakimgrow-01)

Topics hakimgrow/<dev>/{sensors,state,status,cmd,ack,image,phone}. sensors/state/status/image retained, QoS1. LWT on status = "offline"; online = "online" (retained).

sensors: {"soil_moisture":0-100 int %, "temperature":C float, "humidity":% float, "light":0|1 (1=bright; sensor is DIGITAL so no lux), "water_level":0|1 (1=ok/water present; digital), "ts":unix-or-millis}
state: {"pump":0|1,"fan":0|1,"light":0|1,"mode":"auto"|"manual","ts":..}
cmd: {"id":"<unique>","device":"pump|fan|light","action":"ON|OFF"} or {"id":..,"set":"mode","value":"auto|manual"} or {"id":..,"set":"capture"} (ESP32-CAM takes photo)
ack: {"id":"<cmd id>","ok":true|false,"reason":"" }
image: {"url":"https://...","ts":..}
phone (app publishes): {"battery":0-100,"charging":bool,"net":"wifi|mobile|none","distance_m":int,"ts":..} Water level: pump forced OFF when water_level==0 (dry-run protection), even in manual mode, ack ok:false reason:"tank_empty". Auto logic (hysteresis): pump ON if soil<30, OFF if soil>=60 (and always OFF if tank empty); fan ON if temp>=30, OFF if <=27; grow light ON when light==0 (dark), OFF when bright. Read sensors every 3s, publish every 5s (and on change of state). Manual mode: auto logic skipped; cmd ON/OFF sets relays.
BLE GATT (ESP32-CAM server, name "HakimGrow-GW")

Service 6e400001-b5a3-f393-e0a9-e50e24dcca9e; TX notify (device->phone) 6e400003-...; RX write (phone->device) 6e400002-... (Nordic-UART style UUIDs). Frames are one-line JSON <=180 bytes, same shapes as MQTT but wrapped: {"t":"sensors"|"state"|"ack"|"status","d":{...}} notify; phone writes {"t":"cmd","d":{...cmd...}}.

ESP-NOW (both on the same channel; fixed fallback channel 1)

ESP8266->ESP32-CAM: struct packet {uint8 type(1=sensors,2=state,3=ack); char json[200]}. ESP32-CAM->ESP8266: type 4 = cmd json. Peers by MAC set in config.h. Commands received while offline are queued (max 10) in the app and executed when the link is back; device dedups by cmd id.

Repo layout: /home/claude/hakimgrow/{firmware/esp8266_node, firmware/esp32cam_gateway, app (Flutter), docs}

Secrets (WiFi, imgbb key) only in config.h / .env style file NOT committed; provide config.example.h.

Honesty rules: nothing here was compiled or run on hardware in the cloud session (no Flutter/Arduino toolchain, no network). Never claim otherwise in docs.
Updates after firmware/app review (binding)
BLE frames: one-line JSON ending "\n", notified in chunks; app reassembles up to "\n" and appends "\n" on write.
ESP32-CAM presence topic: hakimgrow/<dev>/gw/status (separate from ESP8266 status).
ON/OFF cmd for pump/fan/light while mode=auto -> ack ok:false reason:"auto_mode" (manual only). Duplicate cmd id -> ack ok:true reason:"duplicate".
ESP32-CAM forwards ESP-NOW data to MQTT only when ESP8266 status is "offline".
PubSubClient publishes QoS 0 only (subscribe/LWT QoS1 OK). Docs must say "QoS 1 subscribe + LWT; QoS 0 publish" unless espMqttClient is adopted.
D3 (LDR) and D4 are boot-strap pins: keep sensor shaded at power-up or pull D3 up to 3V3.
Grow-lamp light can hit the LDR -> feedback flicker; use a minimum on/off delay or shield the sensor.
Twin "disconnect" does not fire a true LWT (clean disconnect); say so or use a socket kill.
Pinned APIs to verify on first compile: flutter_blue_plus ^1.35.5, flutter_local_notifications ^17.2.4, connectivity_plus 6 (list), geolocator 13, NimBLE-Arduino 1.4.x, esp32-camera pin_sscb_* vs pin_sccb_*, imgbb reply data.url.

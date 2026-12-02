// HakimGrow — Wokwi simulation of the sensor/control node
// NOTE: Wokwi has no ESP8266, so this project uses an ESP32 DevKit with the
// same firmware logic and the same MQTT contract. Pins differ from the real
// ESP8266 board (see README). BLE and the camera are NOT simulated by Wokwi.
#include <WiFi.h>
#include <PubSubClient.h>
#include <DHTesp.h>
#include <Wire.h>
#include <LiquidCrystal_I2C.h>

#define DEVICE_ID "hakimgrow-01"
const char* SSID = "Wokwi-GUEST";
const char* PASS = "";
const char* BROKER = "broker.emqx.io";
const int   PORT = 1883;

#define SOIL_PIN   34   // potentiometer = soil moisture
#define DHT_PIN    15
#define LDR_PIN    35   // photoresistor module
#define WATER_PIN  32   // push button = tank full/empty
#define PUMP_PIN   18   // relay 1 (active LOW)
#define FAN_PIN    19   // relay 2
#define LIGHT_PIN  21   // relay 3

DHTesp dht;
LiquidCrystal_I2C lcd(0x27, 16, 2);
WiFiClient net;
PubSubClient mqtt(net);

char tSensors[64], tState[64], tStatus[64], tCmd[64], tGet[64], tAck[64];

struct S { float soil, temp, hum; int light; bool water; } s;
bool pump = false, fan = false, lightOn = false;
String mode = "AUTO";
unsigned long lastRead = 0, lastPub = 0;

void topics() {
  snprintf(tSensors, 64, "hakimgrow/%s/sensors", DEVICE_ID);
  snprintf(tState,   64, "hakimgrow/%s/state",   DEVICE_ID);
  snprintf(tStatus,  64, "hakimgrow/%s/status",  DEVICE_ID);
  snprintf(tCmd,     64, "hakimgrow/%s/cmd",     DEVICE_ID);
  snprintf(tGet,     64, "hakimgrow/%s/get",     DEVICE_ID);
  snprintf(tAck,     64, "hakimgrow/%s/ack",     DEVICE_ID);
}

void applyOutputs() {
  digitalWrite(PUMP_PIN,  pump ? LOW : HIGH);
  digitalWrite(FAN_PIN,   fan ? LOW : HIGH);
  digitalWrite(LIGHT_PIN, lightOn ? LOW : HIGH);
  lcd.setCursor(0, 0); lcd.print("HakimGrow " + mode);
  lcd.setCursor(0, 1);
  lcd.print("S:" + String((int)s.soil) + "% T:" + String((int)s.temp) + "C");
}

void publishSensors() {
  char buf[220];
  snprintf(buf, sizeof(buf),
    "{\"soil_moisture\":%.1f,\"temperature\":%.1f,\"humidity\":%.0f,\"light\":%d,\"water_level\":%d,\"ts\":%lu}",
    s.soil, s.temp, s.hum, s.light, s.water ? 90 : 12, (unsigned long)millis());
  mqtt.publish(tSensors, buf, true);
  snprintf(buf, sizeof(buf), "{\"pump\":%s,\"fan\":%s,\"light\":%s,\"mode\":\"%s\"}",
    pump ? "true" : "false", fan ? "true" : "false", lightOn ? "true" : "false", mode.c_str());
  mqtt.publish(tState, buf, true);
}

void autoLogic() {
  if (mode != "AUTO") return;
  // pump with hysteresis + dry-run protection
  if (s.soil < 40 && s.water) pump = true;
  if (pump && (s.soil > 55 || !s.water)) pump = false;
  // fan
  if (s.temp > 30) fan = true;
  if (fan && s.temp < 27) fan = false;
  // grow light
  lightOn = s.light < 350;
}

void onMessage(char* topic, byte* payload, unsigned int len) {
  String body;
  for (unsigned int i = 0; i < len; i++) body += (char)payload[i];
  if (String(topic) == String(tCmd)) {
    if (body.indexOf("\"set\":\"mode\"") >= 0) {
      mode = body.indexOf("MANUAL") >= 0 ? "MANUAL" : "AUTO";
    } else if (body.indexOf("\"device\":\"pump\"") >= 0) {
      pump = body.indexOf("\"action\":\"ON\"") >= 0;
      mode = "MANUAL";
    } else if (body.indexOf("\"device\":\"fan\"") >= 0) {
      fan = body.indexOf("\"action\":\"ON\"") >= 0;
      mode = "MANUAL";
    } else if (body.indexOf("\"device\":\"light\"") >= 0) {
      lightOn = body.indexOf("\"action\":\"ON\"") >= 0;
      mode = "MANUAL";
    }
    char ack[96];
    snprintf(ack, sizeof(ack), "{\"device\":\"node\",\"action\":\"%s\",\"by\":\"esp32\"}", pump ? "ON" : "OFF");
    mqtt.publish(tAck, ack);
    applyOutputs();
  } else if (String(topic) == String(tGet)) {
    publishSensors();
  }
}

void connectMqtt() {
  mqtt.setServer(BROKER, PORT);
  mqtt.setCallback(onMessage);
  mqtt.setBufferSize(512);
  while (!mqtt.connected()) {
    if (mqtt.connect(DEVICE_ID, tStatus, 1, true, "offline")) {
      mqtt.publish(tStatus, "online", true);
      mqtt.subscribe(tCmd, 1);
      mqtt.subscribe(tGet, 1);
      publishSensors();
    } else {
      delay(1500);
    }
  }
}

void setup() {
  Serial.begin(115200);
  pinMode(PUMP_PIN, OUTPUT);  digitalWrite(PUMP_PIN, HIGH);
  pinMode(FAN_PIN, OUTPUT);   digitalWrite(FAN_PIN, HIGH);
  pinMode(LIGHT_PIN, OUTPUT); digitalWrite(LIGHT_PIN, HIGH);
  pinMode(WATER_PIN, INPUT_PULLUP);
  dht.setup(DHT_PIN, DHTesp::DHT22);
  Wire.begin(22, 23);
  lcd.init(); lcd.backlight();
  topics();
  WiFi.begin(SSID, PASS);
  while (WiFi.status() != WL_CONNECTED) delay(200);
  connectMqtt();
}

void loop() {
  if (!mqtt.connected()) connectMqtt();
  mqtt.loop();

  unsigned long now = millis();
  if (now - lastRead >= 3000) {           // read every 3 s (firmware contract)
    lastRead = now;
    s.soil  = map(analogRead(SOIL_PIN), 0, 4095, 100, 0);   // pot: dry = low
    TempAndHumidity th = dht.getTempAndHumidity();
    s.temp  = isnan(th.temperature) ? 25 : th.temperature;
    s.hum   = isnan(th.humidity) ? 55 : th.humidity;
    s.light = map(analogRead(LDR_PIN), 0, 4095, 0, 1000);
    s.water = digitalRead(WATER_PIN) == LOW;                 // button held = tank has water
    autoLogic();
    applyOutputs();
  }
  if (now - lastPub >= 5000) {            // publish every 5 s
    lastPub = now;
    publishSensors();
  }
}

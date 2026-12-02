/* ============================================================================
   HakimGrow — الجيت واي (ESP32-CAM / AI-Thinker)  [ESP-NOW / BLE / MQTT]
   ----------------------------------------------------------------------------
   ليه الجيت واي؟
     عقدة الحساسات ESP8266 بتبعت قراءاتها بـ ESP-NOW (لينك محلي سريع، بدون
     إنترنت). الجيت واي بيستقبل القراءة، وبيعمل حاجتين في نفس اللحظة:
       1) ينشرها على MQTT (السيرفر / لوحة الويب).
       2) يبعتها للموبايل عن طريق BLE Notify — فالموبايل بيبقى عقدة في الشبكة
          حتى لو مفيش راوتر/إنترنت، وبيقدر يقرأ القراءات مباشرة من المكان.
   ----------------------------------------------------------------------------
   المسار الكامل:
     ESP8266 (حساسات) --ESP-NOW--> ESP32-CAM (الجيت واي) --BLE--> الموبايل
                                                  \--MQTT--> السيرفر/الويب
     الموبايل --BLE write--> الجيت واي --ESP-NOW--> ESP8266 (أوامر المضخة/المروحة)

   المكتبات المطلوبة (Library Manager):
     PubSubClient  (Nick O'Leary)
     NimBLE-Arduino (h2zero)   <- نسخة خفيفة من BLE
   ========================================================================== */

#include <WiFi.h>
#include <PubSubClient.h>
#include <esp_now.h>
#include <esp_wifi.h>
#include <NimBLEDevice.h>

/* ------------------------------ إعدادات ------------------------------ */
const char* WIFI_SSID     = "momo";
const char* WIFI_PASSWORD = "12345678";
const char* DEVICE_ID     = "hakimgrow-01";     // نفس معرّف العقدة
const char* MQTT_HOST     = "broker.hivemq.com";
const int   MQTT_PORT     = 1883;

// UUIDs — لازم تكون نفسها في تطبيق Flutter
#define SERVICE_UUID  "6f1a0001-8b1c-4b3e-9f1a-1a2b3c4d5e6f"
#define TX_UUID       "6f1a0002-8b1c-4b3e-9f1a-1a2b3c4d5e6f"  // Notify: قراءات
#define RX_UUID       "6f1a0003-8b1c-4b3e-9f1a-1a2b3c4d5e6f"  // Write : أوامر

char topicSensors[80], topicState[80], topicStatus[80], topicCmd[80];

WiFiClient net;
PubSubClient mqtt(net);

NimBLECharacteristic* pTx = nullptr;

// MAC العقدة (ESP8266) — سيبها broadcast لو مش عارفها
uint8_t NODE_MAC[6] = {0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF};

unsigned long lastMqttTry = 0;
unsigned long lastStatus  = 0;

/* ------------------------------ BLE: أوامر من الموبايل ------------------------------ */
class RxCallbacks : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic* c) override {
    std::string v = c->getValue();
    if (v.empty()) return;
    const char* cmd = v.c_str();
    Serial.printf("[BLE] cmd: %s\n", cmd);

    if (pTx) { pTx->setValue(std::string("{\"ack\":\"") + cmd + "\"}"); pTx->notify(); }
    esp_now_send(NODE_MAC, (uint8_t*)cmd, strlen(cmd));
    if (mqtt.connected()) mqtt.publish(topicCmd, cmd);
  }
};

/* ------------------------------ ESP-NOW: قراءات من العقدة ------------------------------ */
void onEspNowRecv(const uint8_t* mac, const uint8_t* data, int len) {
  if (len <= 0 || len > 250) return;
  char json[251];
  memcpy(json, data, len);
  json[len] = 0;
  Serial.printf("[ESP-NOW] %s\n", json);

  if (mqtt.connected()) mqtt.publish(topicSensors, json, true);
  if (pTx) { pTx->setValue(std::string(json)); pTx->notify(); }
}

/* ------------------------------ MQTT: أوامر من الويب ------------------------------ */
void onMqtt(char* topic, byte* payload, unsigned int len) {
  String t(topic);
  if (t != topicCmd) return;
  char cmd[64];
  unsigned int n = len < sizeof(cmd) - 1 ? len : sizeof(cmd) - 1;
  memcpy(cmd, payload, n); cmd[n] = 0;

  esp_now_send(NODE_MAC, (uint8_t*)cmd, n);
  if (pTx) { pTx->setValue(std::string(cmd)); pTx->notify(); }
}

/* ------------------------------ WiFi + ESP-NOW ------------------------------ */
void connectWifi() {
  if (WiFi.status() == WL_CONNECTED) return;
  WiFi.mode(WIFI_STA);
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  unsigned long t0 = millis();
  while (WiFi.status() != WL_CONNECTED && millis() - t0 < 15000) delay(300);
  Serial.printf("[WiFi] %s\n", WiFi.status() == WL_CONNECTED ? "connected" : "offline");
}

void espnowInit() {
  if (esp_now_init() != ESP_OK) { Serial.println("[ESP-NOW] init failed"); return; }
  esp_now_register_recv_cb(onEspNowRecv);

  esp_now_peer_info_t peer = {};
  memcpy(peer.peer_addr, NODE_MAC, 6);
  peer.channel = 0;
  peer.encrypt = false;
  if (!esp_now_is_peer_exist(NODE_MAC)) esp_now_add_peer(&peer);
  Serial.println("[ESP-NOW] ready");
}

void bleInit() {
  NimBLEDevice::init("HakimGrow-GW");
  NimBLEServer* srv = NimBLEDevice::createServer();
  NimBLEService* svc = srv->createService(SERVICE_UUID);

  pTx = svc->createCharacteristic(TX_UUID, NIMBLE_PROPERTY::NOTIFY);
  NimBLECharacteristic* pRx = svc->createCharacteristic(
      RX_UUID, NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR);
  pRx->setCallbacks(new RxCallbacks());

  svc->start();
  NimBLEAdvertising* adv = NimBLEDevice::getAdvertising();
  adv->addServiceUUID(SERVICE_UUID);
  adv->start();
  Serial.println("[BLE] advertising as HakimGrow-GW");
}

/* ------------------------------ MQTT connect ------------------------------ */
void connectMqtt() {
  if (mqtt.connected() || millis() - lastMqttTry < 5000) return;
  lastMqttTry = millis();
  String cid = String("hg-gw-") + DEVICE_ID;
  if (mqtt.connect(cid.c_str(), topicStatus, 1, true, "offline")) {
    mqtt.subscribe(topicCmd, 1);
    mqtt.publish(topicStatus, "online", true);
    Serial.println("[MQTT] connected");
  }
}

/* ------------------------------ setup / loop ------------------------------ */
void setup() {
  Serial.begin(115200);
  delay(300);

  snprintf(topicSensors, sizeof(topicSensors), "hakimgrow/%s/sensors", DEVICE_ID);
  snprintf(topicState,   sizeof(topicState),   "hakimgrow/%s/state",   DEVICE_ID);
  snprintf(topicStatus,  sizeof(topicStatus),  "hakimgrow/%s/status",  DEVICE_ID);
  snprintf(topicCmd,     sizeof(topicCmd),     "hakimgrow/%s/cmd",     DEVICE_ID);

  connectWifi();
  espnowInit();
  bleInit();

  mqtt.setServer(MQTT_HOST, MQTT_PORT);
  mqtt.setCallback(onMqtt);
  mqtt.setBufferSize(512);
}

void loop() {
  if (WiFi.status() != WL_CONNECTED) connectWifi();
  connectMqtt();
  mqtt.loop();

  if (millis() - lastStatus > 30000) {
    lastStatus = millis();
    if (mqtt.connected()) mqtt.publish(topicStatus, "online", true);
  }
  delay(10);
}

/* ============================================================================
   HakimGrow — الجيت واي (ESP32-CAM / AI-Thinker)   ESP-NOW / BLE / MQTT
   المرجع: CONTRACT.md
   ----------------------------------------------------------------------------
   - يستقبل من ESP8266 حزم ESP-NOW (type 1=sensors, 2=state, 3=ack)
   - يبعتها للموبايل BLE (Nordic-UART، إطار {"t":..,"d":..} مع سطر جديد)
   - ينشرها على MQTT بس لما ESP8266 يبقى offline (وإلا العقدة نفسها بتنشر)
   - أوامر الموبايل/الويب: تروح للعقدة ESP-NOW (type 4) + تنشر على topic cmd
   - ينشر gw/status منفصل، وصورة على topic image لما يتطلب capture
   المكتبات: PubSubClient, NimBLE-Arduino
   ========================================================================== */
#include <WiFi.h>
#include <PubSubClient.h>
#include <esp_now.h>
#include <esp_wifi.h>
#include <NimBLEDevice.h>
#include <Preferences.h>
#include "esp_camera.h"
#include <HTTPClient.h>
#include <WiFiClientSecure.h>
#include "config.h"

/* ------------------------------ BLE (Nordic UART) ------------------------------ */
#define SERVICE_UUID "6e400001-b5a3-f393-e0a9-e50e24dcca9e"
#define TX_UUID      "6e400003-b5a3-f393-e0a9-e50e24dcca9e"   /* notify: جهاز -> موبايل */
#define RX_UUID      "6e400002-b5a3-f393-e0a9-e50e24dcca9e"   /* write : موبايل -> جهاز */

/* ------------------------------ ESP-NOW packet ------------------------------ */
typedef struct __attribute__((packed)) {
  uint8_t type;        /* 1 sensors, 2 state, 3 ack, 4 cmd */
  char json[200];
} HgPacket;

uint8_t NODE[6] = NODE_MAC;

WiFiClient net;
PubSubClient mqtt(net);
NimBLECharacteristic* pTx = nullptr;

/* ------------------------------ WiFi provisioning ------------------------------ */
Preferences prefs;
String gwSsid, gwPsk;

String jsonVal(const String& s, const char* key) {
  String pat = String("\"") + key + "\":";
  int i = s.indexOf(pat);
  if (i < 0) return "";
  i += pat.length();
  while (i < (int)s.length() && s[i] == ' ') i++;
  if (i >= (int)s.length()) return "";
  if (s[i] == '"') {
    int j = s.indexOf('"', i + 1);
    if (j < 0) return "";
    return s.substring(i + 1, j);
  }
  int j = i;
  while (j < (int)s.length() && s[j] != ',' && s[j] != '}') j++;
  return s.substring(i, j);
}

void loadGwWifi() {
  prefs.begin("hg", true);
  gwSsid = prefs.getString("ssid", WIFI_SSID);
  gwPsk  = prefs.getString("psk",  WIFI_PASSWORD);
  prefs.end();
  Serial.printf("gw wifi ssid=%s (from %s)\n", gwSsid.c_str(), gwSsid == String(WIFI_SSID) ? "config" : "flash");
}

void saveGwWifi(const String& ssid, const String& psk) {
  prefs.begin("hg", false);
  prefs.putString("ssid", ssid);
  prefs.putString("psk", psk);
  prefs.end();
  gwSsid = ssid; gwPsk = psk;
}

char topicSensors[80], topicState[80], topicStatus[80], topicCmd[80], topicAck[80],
     topicImage[80], topicGwStatus[80];

bool nodeOnline = false;
unsigned long nodeLastSeen = 0;

/* ------------------------------ دبابيس كاميرا AI-Thinker ------------------------------ */
#define PWDN_GPIO_NUM     32
#define RESET_GPIO_NUM    -1
#define XCLK_GPIO_NUM      0
#define SIOD_GPIO_NUM     26
#define SIOC_GPIO_NUM     27
#define Y9_GPIO_NUM       35
#define Y8_GPIO_NUM       34
#define Y7_GPIO_NUM       39
#define Y6_GPIO_NUM       36
#define Y5_GPIO_NUM       21
#define Y4_GPIO_NUM       19
#define Y3_GPIO_NUM       18
#define Y2_GPIO_NUM        5
#define VSYNC_GPIO_NUM    25
#define HREF_GPIO_NUM     23
#define PCLK_GPIO_NUM     22
#define FLASH_LED_PIN      4

bool camOk = false;

void camInit() {
  camera_config_t c = {};
  c.ledc_channel = LEDC_CHANNEL_0;
  c.ledc_timer   = LEDC_TIMER_0;
  c.pin_d0 = Y2_GPIO_NUM; c.pin_d1 = Y3_GPIO_NUM; c.pin_d2 = Y4_GPIO_NUM; c.pin_d3 = Y5_GPIO_NUM;
  c.pin_d4 = Y6_GPIO_NUM; c.pin_d5 = Y7_GPIO_NUM; c.pin_d6 = Y8_GPIO_NUM; c.pin_d7 = Y9_GPIO_NUM;
  c.pin_xclk = XCLK_GPIO_NUM; c.pin_pclk = PCLK_GPIO_NUM; c.pin_vsync = VSYNC_GPIO_NUM;
  c.pin_href = HREF_GPIO_NUM; c.pin_sscb_sda = SIOD_GPIO_NUM; c.pin_sscb_scl = SIOC_GPIO_NUM;
  c.pin_pwdn = PWDN_GPIO_NUM; c.pin_reset = RESET_GPIO_NUM;
  c.xclk_freq_hz = 20000000;
  c.pixel_format = PIXFORMAT_JPEG;
  c.frame_size   = FRAMESIZE_QVGA;
  c.jpeg_quality = 12;
  c.fb_count     = 1;
  camOk = (esp_camera_init(&c) == ESP_OK);
  Serial.printf("camera: %s\n", camOk ? "ok" : "failed");
}

/* ------------------------------ BLE helpers ------------------------------ */
void bleNotifyFrame(const char* type, const char* json) {
  if (!pTx) return;
  String f = String("{\"t\":\"") + type + "\",\"d\":" + json + "}\n";
  for (size_t i = 0; i < f.length(); i += 180) {
    String chunk = f.substring(i, min(i + 180, (size_t)f.length()));
    pTx->setValue(std::string(chunk.c_str()));
    pTx->notify();
    delay(20);
  }
}

class RxCallbacks : public NimBLECharacteristicCallbacks {
  /* نسختين من onWrite: NimBLE 1.x و 2.x — من غير override عشان تترجم على الاتنين */
  void onWrite(NimBLECharacteristic* c) { handle(c); }
  void onWrite(NimBLECharacteristic* c, NimBLEConnInfo& info) { handle(c); }

  void handle(NimBLECharacteristic* c) {
    std::string v = c->getValue();
    if (v.empty()) return;
    String s(v.c_str());
    int i = s.indexOf("\"d\":");
    String inner = (i >= 0) ? s.substring(i + 4) : s;
    inner.trim();
    if (!inner.endsWith("}")) return;      /* إطار ناقص — التطبيق بيبعت الإطار كامل بسطر جديد */

    /* ---- WiFi provisioning: الموبايل → BLE → هنا → ESP-NOW → ESP8266 ---- */
    if (inner.indexOf("\"set\":\"wifi\"") >= 0) {
      String ssid = jsonVal(inner, "ssid");
      String psk  = jsonVal(inner, "psk");
      if (ssid.length() == 0) { bleNotifyFrame("wifi", "{\"status\":\"fail\",\"msg\":\"no_ssid\"}"); return; }
      saveGwWifi(ssid, psk);
      bleNotifyFrame("wifi", (String("{\"status\":\"stored\",\"ssid\":\"") + ssid + "\"}").c_str());
      HgPacket pw; pw.type = 4; memset(pw.json, 0, sizeof(pw.json));
      strncpy(pw.json, inner.c_str(), sizeof(pw.json) - 1);
      esp_now_send(NODE, (uint8_t*)&pw, sizeof(pw));
      Serial.printf("[BLE] wifi provisioning -> %s\n", ssid.c_str());
      /* الجيت واي نفسه بينتقل على نفس الشبكة */
      WiFi.disconnect();
      WiFi.begin(gwSsid.c_str(), gwPsk.c_str());
      unsigned long t0 = millis();
      while (WiFi.status() != WL_CONNECTED && millis() - t0 < 15000) { delay(300); }
      if (WiFi.status() == WL_CONNECTED) {
        String ip = WiFi.localIP().toString();
        bleNotifyFrame("wifi", (String("{\"status\":\"ok\",\"ssid\":\"") + ssid + "\",\"ip\":\"" + ip + "\"}").c_str());
      } else {
        bleNotifyFrame("wifi", "{\"status\":\"fail\",\"msg\":\"gw_wifi_failed\"}");
      }
      return;
    }

    char cmd[201];
    inner.toCharArray(cmd, sizeof(cmd));

    HgPacket p; p.type = 4; memset(p.json, 0, sizeof(p.json));
    strncpy(p.json, cmd, sizeof(p.json) - 1);
    esp_now_send(NODE, (uint8_t*)&p, sizeof(p));
    if (mqtt.connected()) mqtt.publish(topicCmd, cmd);
    Serial.printf("[BLE] cmd %s\n", cmd);
  }
};

/* ------------------------------ ESP-NOW recv ------------------------------ */
/* esp32 core 3.x/4.x بيستخدم esp_now_recv_info_t، و 2.x بيستخدم MAC خام */
#if defined(ESP_ARDUINO_VERSION_MAJOR) && ESP_ARDUINO_VERSION_MAJOR >= 3
void onEspNowRecv(const esp_now_recv_info_t* info, const uint8_t* data, int len) {
#else
void onEspNowRecv(const uint8_t* mac, const uint8_t* data, int len) {
#endif
  if (len < (int)sizeof(HgPacket)) return;
  const HgPacket* p = (const HgPacket*)data;
  char json[201];
  memcpy(json, p->json, sizeof(json) - 1);
  json[sizeof(json) - 1] = 0;

  bool wasOffline = !nodeOnline;
  nodeLastSeen = millis();

  const char* t = "sensors";
  const char* topic = topicSensors;
  if (p->type == 2) { t = "state"; topic = topicState; }
  else if (p->type == 3) { t = "ack"; topic = topicAck; }

  if (mqtt.connected() && wasOffline) mqtt.publish(topic, json, true);

  bleNotifyFrame(t, json);
  /* نتيجة provisioning من العقدة بترجع للموبايل كإطار wifi */
  if (p->type == 3 && strstr(json, "wifi_") != NULL) {
    const char* st = strstr(json, "wifi_ok") ? "ok" : (strstr(json, "wifi_fail") ? "fail" : "stored");
    String f = String("{\"status\":\"") + st + "\"}";
    bleNotifyFrame("wifi", f.c_str());
  }
  Serial.printf("[ESP-NOW] type=%d %s\n", p->type, json);
}

/* ------------------------------ الصورة ------------------------------ */
void publishImage() {
  if (!camOk) { mqtt.publish(topicAck, "{\"id\":\"capture\",\"ok\":false,\"reason\":\"camera_failed\"}"); return; }
  if (String(IMGBB_KEY) == "PUT_YOUR_IMGBB_KEY_HERE") {
    mqtt.publish(topicAck, "{\"id\":\"capture\",\"ok\":false,\"reason\":\"no_imgbb_key\"}"); return;
  }
  digitalWrite(FLASH_LED_PIN, HIGH);
  camera_fb_t* fb = esp_camera_fb_get();
  digitalWrite(FLASH_LED_PIN, LOW);
  if (!fb) { mqtt.publish(topicAck, "{\"id\":\"capture\",\"ok\":false,\"reason\":\"capture_failed\"}"); return; }

  size_t outLen = 4 * ((fb->len + 2) / 3) + 1;
  char* b64 = (char*)malloc(outLen);
  if (!b64) { esp_camera_fb_return(fb); return; }
  const char* tbl = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  size_t k = 0;
  for (size_t i = 0; i < fb->len; i += 3) {
    uint32_t v = fb->buf[i] << 16;
    if (i + 1 < fb->len) v |= fb->buf[i + 1] << 8;
    if (i + 2 < fb->len) v |= fb->buf[i + 2];
    b64[k++] = tbl[(v >> 18) & 63];
    b64[k++] = tbl[(v >> 12) & 63];
    b64[k++] = (i + 1 < fb->len) ? tbl[(v >> 6) & 63] : '=';
    b64[k++] = (i + 2 < fb->len) ? tbl[v & 63] : '=';
  }
  b64[k] = 0;
  esp_camera_fb_return(fb);

  WiFiClientSecure sc; sc.setInsecure();
  HTTPClient http;
  String url = String("https://api.imgbb.com/1/upload?key=") + IMGBB_KEY;
  if (http.begin(sc, url)) {
    http.addHeader("Content-Type", "application/x-www-form-urlencoded");
    String body = String("image=") + b64;
    int code = http.POST(body);
    String resp = http.getString();
    http.end();
    int i = resp.indexOf("\"url\":\"");
    if (code == 200 && i > 0) {
      int j = resp.indexOf('"', i + 7);
      String imgUrl = resp.substring(i + 7, j);
      char ib[260];
      snprintf(ib, sizeof(ib), "{\"url\":\"%s\",\"ts\":%lu}", imgUrl.c_str(), (unsigned long)millis());
      mqtt.publish(topicImage, ib, true);
      mqtt.publish(topicAck, "{\"id\":\"capture\",\"ok\":true,\"reason\":\"\"}");
    } else {
      mqtt.publish(topicAck, "{\"id\":\"capture\",\"ok\":false,\"reason\":\"upload_failed\"}");
    }
  }
  free(b64);
}

/* ------------------------------ MQTT ------------------------------ */
void onMqtt(char* topic, byte* payload, unsigned int len) {
  char buf[220];
  unsigned int n = len < sizeof(buf) - 1 ? len : sizeof(buf) - 1;
  memcpy(buf, payload, n); buf[n] = 0;
  String t(topic);

  if (t == String(topicStatus)) {
    nodeOnline = (String(buf) == "online");
    nodeLastSeen = millis();
    return;
  }
  if (t != String(topicCmd)) return;

  if (strstr(buf, "\"capture\"") != NULL && strstr(buf, "\"set\"") != NULL) { publishImage(); return; }

  HgPacket p; p.type = 4; memset(p.json, 0, sizeof(p.json));
  strncpy(p.json, buf, sizeof(p.json) - 1);
  esp_now_send(NODE, (uint8_t*)&p, sizeof(p));
  bleNotifyFrame("cmd", buf);
}

/* ------------------------------ WiFi / ESP-NOW / BLE ------------------------------ */
void connectWifi() {
  if (WiFi.status() == WL_CONNECTED) return;
  WiFi.mode(WIFI_STA);
  WiFi.begin(gwSsid.c_str(), gwPsk.c_str());
  unsigned long t0 = millis();
  while (WiFi.status() != WL_CONNECTED && millis() - t0 < 15000) delay(300);
}

void espnowInit() {
  if (esp_now_init() != ESP_OK) { Serial.println("ESP-NOW init failed"); return; }
  esp_now_register_recv_cb(onEspNowRecv);
  esp_now_peer_info_t peer = {};
  memcpy(peer.peer_addr, NODE, 6);
  peer.channel = 1;
  peer.encrypt = false;
  if (!esp_now_is_peer_exist(NODE)) esp_now_add_peer(&peer);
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
  Serial.println("BLE: HakimGrow-GW");
}

void connectMqtt() {
  static unsigned long lastTry = 0;
  if (mqtt.connected() || millis() - lastTry < 5000) return;
  lastTry = millis();
  String cid = String("hg-gw-") + DEVICE_ID;
  if (mqtt.connect(cid.c_str(), topicGwStatus, 1, true, "offline")) {
    mqtt.subscribe(topicCmd, 1);
    mqtt.subscribe(topicStatus, 1);
    mqtt.publish(topicGwStatus, "online", true);
  }
}

void setup() {
  Serial.begin(115200);
  pinMode(FLASH_LED_PIN, OUTPUT); digitalWrite(FLASH_LED_PIN, LOW);

  snprintf(topicSensors,  sizeof(topicSensors),  "hakimgrow/%s/sensors", DEVICE_ID);
  snprintf(topicState,    sizeof(topicState),    "hakimgrow/%s/state",   DEVICE_ID);
  snprintf(topicStatus,   sizeof(topicStatus),   "hakimgrow/%s/status",  DEVICE_ID);
  snprintf(topicCmd,      sizeof(topicCmd),      "hakimgrow/%s/cmd",     DEVICE_ID);
  snprintf(topicAck,      sizeof(topicAck),      "hakimgrow/%s/ack",     DEVICE_ID);
  snprintf(topicImage,    sizeof(topicImage),    "hakimgrow/%s/image",   DEVICE_ID);
  snprintf(topicGwStatus, sizeof(topicGwStatus), "hakimgrow/%s/gw/status", DEVICE_ID);

  loadGwWifi();
  connectWifi();
  camInit();
  espnowInit();
  bleInit();

  mqtt.setServer(MQTT_HOST, MQTT_PORT);
  mqtt.setCallback(onMqtt);
  mqtt.setBufferSize(1024);
}

void loop() {
  if (WiFi.status() != WL_CONNECTED) connectWifi();
  connectMqtt();
  mqtt.loop();
  delay(5);
}

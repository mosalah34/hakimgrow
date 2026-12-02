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
#include "img_converters.h"
#include <WebServer.h>   /* fmt2jpg: RGB565 -> JPEG */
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
pixformat_t camFmt = PIXFORMAT_JPEG;
WebServer httpSrv(80);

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
  c.frame_size   = FRAMESIZE_QVGA;
  c.jpeg_quality = 12;
  c.fb_count     = 1;

  /* جرّب JPEG الأول (أخف وأسرع). لو السينسور رفضه (موديول RHYX M21-45 رفض JPEG)،
     نصوّر RGB565 ونحوّله JPEG في السوفتوير وقت الطلب — مش بنحط الفريم الخام في String. */
  c.pixel_format = PIXFORMAT_JPEG;
  camOk = (esp_camera_init(&c) == ESP_OK);
  camFmt = PIXFORMAT_JPEG;
  if (!camOk) {
    Serial.println("camera: JPEG init failed, retrying RGB565");
    c.pixel_format = PIXFORMAT_RGB565;
    camOk = (esp_camera_init(&c) == ESP_OK);
    camFmt = PIXFORMAT_RGB565;
  }
  Serial.printf("camera: %s (%s)\n", camOk ? "ok" : "failed",
                camFmt == PIXFORMAT_JPEG ? "JPEG" : "RGB565");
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

/* ------------------------------ Firestore (camera doc + gallery) ------------------------------ */
/* نفس مشروع فايربيز بتاع التطبيق: hakimgrow-724ee. مفيش RTDB ومفيش database secret. */
String fsToken = "";
unsigned long fsTokenAt = 0;

bool httpsJson(const String& host, const String& path, const String& method,
               const String& body, const String& bearer, String* out) {
  WiFiClientSecure sc; sc.setInsecure(); sc.setTimeout(12000);
  HTTPClient http;
  if (!http.begin(sc, "https://" + host + path)) return false;
  http.addHeader("Content-Type", "application/json");
  if (bearer.length()) http.addHeader("Authorization", "Bearer " + bearer);
  int code = (method == "POST") ? http.POST(body) : http.PATCH(body);
  String resp = http.getString();
  http.end();
  if (out) *out = resp;
  return code >= 200 && code < 300;
}

bool firebaseLogin() {
  String body = "{\"email\":\"" + String(FB_EMAIL) + "\",\"password\":\"" + String(FB_PASSWORD) +
                "\",\"returnSecureToken\":true}";
  String resp;
  if (!httpsJson("identitytoolkit.googleapis.com",
                 "/v1/accounts:signInWithPassword?key=" + String(FB_API_KEY),
                 "POST", body, "", &resp)) { Serial.println("fb login failed"); return false; }
  int i = resp.indexOf("\"idToken\":\"");
  if (i < 0) return false;
  i += 11;
  fsToken = resp.substring(i, resp.indexOf('"', i));
  fsTokenAt = millis();
  Serial.println("fb login ok");
  return true;
}

String fsBase() {
  return "/v1/projects/" + String(FB_PROJECT_ID) + "/databases/(default)/documents";
}

bool fsPatchCamera(const String& fieldsJson) {
  if (fsToken.length() == 0 || millis() - fsTokenAt > 3000000UL) { if (!firebaseLogin()) return false; }
  String body = "{\"fields\":{" + fieldsJson + "}}";
  String mask = "?";
  int i = 0;
  while (true) {
    int k = fieldsJson.indexOf("\"", i);
    if (k < 0) break;
    int e = fieldsJson.indexOf("\":", k + 1);
    if (e < 0) break;
    mask += "updateMask.fieldPaths=" + fieldsJson.substring(k + 1, e) + "&";
    i = e + 1;
  }
  return httpsJson("firestore.googleapis.com", fsBase() + "/devices/" + String(DEVICE_ID) + mask,
                   "PATCH", body, fsToken, nullptr);
}

bool fsAddGallery(const String& fieldsJson) {
  if (fsToken.length() == 0 || millis() - fsTokenAt > 3000000UL) { if (!firebaseLogin()) return false; }
  String body = "{\"fields\":{" + fieldsJson + "}}";
  return httpsJson("firestore.googleapis.com", fsBase() + "/gallery", "POST", body, fsToken, nullptr);
}

void fsCameraStatus(const char* status) {
  String f = "\"cam_status\":{\"stringValue\":\"" + String(status) + "\"},";
  f += "\"cam_lastUpdate\":{\"integerValue\":\"" + String(millis() / 1000) + "\"}";
  fsPatchCamera(f);
  Serial.printf("Firestore camera status=%s\n", status);
}

/* ------------------------------ الصورة: كاميرا -> freeimage.host -> Firestore + MQTT ------------------------------ */
const char* FREEIMAGE_UPLOAD_URL = "https://freeimage.host/api/1/upload";

String uploadToFreeImage(const String& b64) {
  if (String(FREEIMAGE_KEY) == "PUT_YOUR_FREEIMAGE_KEY_HERE") {
    Serial.println("freeimage key missing");
    return "";
  }
  WiFiClientSecure sc; sc.setInsecure(); sc.setTimeout(20000);
  HTTPClient http;
  if (!http.begin(sc, String(FREEIMAGE_UPLOAD_URL))) return "";
  http.addHeader("Content-Type", "application/x-www-form-urlencoded");
  String body = "key=" + String(FREEIMAGE_KEY) + "&source=" + b64 + "&format=json";
  int code = http.POST(body);
  String resp = http.getString();
  http.end();
  Serial.printf("freeimage HTTP %d\n", code);
  if (code != 200) return "";
  int s1 = resp.indexOf("\"url\":\"");
  if (s1 < 0) s1 = resp.indexOf("\"display_url\":\"");
  if (s1 < 0) return "";
  s1 = resp.indexOf('"', s1 + 5) + 1;
  int e1 = resp.indexOf('"', s1);
  if (s1 <= 0 || e1 <= s1) return "";
  String u = resp.substring(s1, e1);
  u.replace("\\/", "/");
  return u;
}

/* ------------------------------ LAN capture endpoint (المسار الأساسي) ------------------------------ */
/* GET /capture -> فريم واحد بـ Content-Type و Content-Length، متبعت من بافر الفريم نفسه.
   مفيش base64 ومفيش String للصورة. الموبايل بياخد الـ JPEG ويرفعه هو. */
void handleCapture() {
  unsigned long heapBefore = ESP.getFreeHeap();
  digitalWrite(FLASH_LED_PIN, HIGH);
  camera_fb_t* fb = esp_camera_fb_get();
  digitalWrite(FLASH_LED_PIN, LOW);
  if (!fb) {
    httpSrv.send(500, "text/plain", "capture_failed");
    Serial.printf("[HTTP] capture failed, heap=%u\n", (unsigned)ESP.getFreeHeap());
    return;
  }
  Serial.printf("[HTTP] frame %ux%u %u bytes fmt=%d heap %u -> %u\n",
                fb->width, fb->height, (unsigned)fb->len, (int)fb->format,
                (unsigned)heapBefore, (unsigned)ESP.getFreeHeap());

  httpSrv.sendHeader("Access-Control-Allow-Origin", "*");
  httpSrv.sendHeader("Cache-Control", "no-store");
  if (fb->format == PIXFORMAT_JPEG) {
    httpSrv.setContentLength(fb->len);
    httpSrv.send(200, "image/jpeg", "");
    WiFiClient cl = httpSrv.client();
    cl.write(fb->buf, fb->len);
  } else {
    uint8_t* jpg = nullptr;
    size_t jpgLen = 0;
    if (fmt2jpg(fb->buf, fb->len, fb->width, fb->height, PIXFORMAT_RGB565, 80, &jpg, &jpgLen)) {
      httpSrv.setContentLength(jpgLen);
      httpSrv.send(200, "image/jpeg", "");
      WiFiClient cl = httpSrv.client();
      cl.write(jpg, jpgLen);
      Serial.printf("[HTTP] sent JPEG %u bytes (converted), heap=%u\n",
                    (unsigned)jpgLen, (unsigned)ESP.getFreeHeap());
      free(jpg);
    } else {
      httpSrv.setContentLength(fb->len);
      httpSrv.send(200, "application/octet-stream", "");
      WiFiClient cl = httpSrv.client();
      cl.write(fb->buf, fb->len);
      Serial.printf("[HTTP] sent RAW %u bytes, heap=%u\n", (unsigned)fb->len, (unsigned)ESP.getFreeHeap());
    }
  }
  esp_camera_fb_return(fb);
}

void handleInfo() {
  String j = "{\"gw\":\"" + String(DEVICE_ID) + "-gw\",\"ip\":\"" + WiFi.localIP().toString() +
             "\",\"camera\":" + (camOk ? "true" : "false") +
             ",\"format\":\"" + String(camFmt == PIXFORMAT_JPEG ? "JPEG" : "RGB565") +
             "\",\"heap\":" + String((unsigned)ESP.getFreeHeap()) + "}";
  httpSrv.send(200, "application/json", j);
}

void publishCaptureUrl() {
  if (WiFi.status() != WL_CONNECTED) return;
  String ip = WiFi.localIP().toString();
  String url = "http://" + ip + "/capture";
  char b[220];
  snprintf(b, sizeof b, "{\"url\":\"%s\",\"ip\":\"%s\",\"port\":80,\"ts\":%lu}",
           url.c_str(), ip.c_str(), (unsigned long)(millis() / 1000));
  mqtt.publish(topicImage, b, true);
  bleNotifyFrame("image", b);
  Serial.printf("[LAN] capture url %s\n", url.c_str());
}

void publishImage() {
  if (!camOk) { mqtt.publish(topicAck, "{\"id\":\"capture\",\"ok\":false,\"reason\":\"camera_failed\"}"); return; }
  fsCameraStatus("capturing");

  digitalWrite(FLASH_LED_PIN, HIGH);
  camera_fb_t* fb = esp_camera_fb_get();
  digitalWrite(FLASH_LED_PIN, LOW);
  if (!fb) {
    fsCameraStatus("error");
    mqtt.publish(topicAck, "{\"id\":\"capture\",\"ok\":false,\"reason\":\"capture_failed\"}");
    return;
  }

  /* RGB565 -> JPEG عشان اللي بيترفع يبقى صورة حقيقية */
  uint8_t* jpg = nullptr;
  size_t jpgLen = 0;
  bool converted = fmt2jpg(fb->buf, fb->len, fb->width, fb->height, PIXFORMAT_RGB565, 80, &jpg, &jpgLen);
  const uint8_t* payload = converted ? jpg : fb->buf;
  size_t payloadLen = converted ? jpgLen : fb->len;
  int width = fb->width, height = fb->height;
  esp_camera_fb_return(fb);

  size_t outLen = 4 * ((payloadLen + 2) / 3) + 1;
  char* b64 = (char*)malloc(outLen);
  if (!b64) {
    if (jpg) free(jpg);
    fsCameraStatus("encode_error");
    mqtt.publish(topicAck, "{\"id\":\"capture\",\"ok\":false,\"reason\":\"no_mem\"}");
    return;
  }
  const char* tbl = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  size_t k = 0;
  for (size_t i = 0; i < payloadLen; i += 3) {
    uint32_t v = (uint32_t)payload[i] << 16;
    if (i + 1 < payloadLen) v |= (uint32_t)payload[i + 1] << 8;
    if (i + 2 < payloadLen) v |= (uint32_t)payload[i + 2];
    b64[k++] = tbl[(v >> 18) & 63];
    b64[k++] = tbl[(v >> 12) & 63];
    b64[k++] = (i + 1 < payloadLen) ? tbl[(v >> 6) & 63] : '=';
    b64[k++] = (i + 2 < payloadLen) ? tbl[v & 63] : '=';
  }
  b64[k] = 0;
  if (jpg) free(jpg);

  String b64s(b64);
  free(b64);
  Serial.printf("captured %dx%d, %u bytes, base64 %u\n", width, height,
                (unsigned)payloadLen, (unsigned)b64s.length());

#if DIRECT_UPLOAD_ENABLED
  String imgUrl = uploadToFreeImage(b64s);
  b64s = "";
  if (imgUrl.length() == 0) {
    fsCameraStatus("upload_failed");
    mqtt.publish(topicAck, "{\"id\":\"capture\",\"ok\":false,\"reason\":\"upload_failed\"}");
    return;
  }

  unsigned long ts = millis() / 1000;
  String fmt = converted ? "JPEG" : "RGB565";
  String f = "\"latestImageUrl\":{\"stringValue\":\"" + imgUrl + "\"},";
  f += "\"latestImageTime\":{\"integerValue\":\"" + String(ts) + "\"},";
  f += "\"latestImageSize\":{\"integerValue\":\"" + String((unsigned)payloadLen) + "\"},";
  f += "\"latestImageFormat\":{\"stringValue\":\"" + fmt + "\"},";
  f += "\"cam_status\":{\"stringValue\":\"ready\"},";
  f += "\"cam_lastUpdate\":{\"integerValue\":\"" + String(ts) + "\"}";
  fsPatchCamera(f);

  String g = "\"url\":{\"stringValue\":\"" + imgUrl + "\"},";
  g += "\"timestamp\":{\"integerValue\":\"" + String(ts) + "\"},";
  g += "\"size\":{\"integerValue\":\"" + String((unsigned)payloadLen) + "\"},";
  g += "\"format\":{\"stringValue\":\"" + fmt + "\"},";
  g += "\"source\":{\"stringValue\":\"esp32cam\"}";
  fsAddGallery(g);

  char ib[300];
  snprintf(ib, sizeof ib, "{\"url\":\"%s\",\"ts\":%lu,\"bytes\":%u}", imgUrl.c_str(), ts, (unsigned)payloadLen);
  mqtt.publish(topicImage, ib, true);
  mqtt.publish(topicAck, "{\"id\":\"capture\",\"ok\":true,\"reason\":\"\"}");
  Serial.printf("uploaded: %s\n", imgUrl.c_str());
#else
  /* المسار المباشر متقفل: البورد مش بيرفع. الموبايل هو اللي بيرفع من /capture. */
  Serial.printf("[DIRECT] disabled, frame %u bytes dropped, heap=%u\n",
                (unsigned)payloadLen, (unsigned)ESP.getFreeHeap());
  publishCaptureUrl();
#endif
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

  httpSrv.on("/capture", HTTP_GET, handleCapture);
  httpSrv.on("/info", HTTP_GET, handleInfo);
  httpSrv.begin();
  Serial.printf("HTTP server on 80, heap=%u\n", (unsigned)ESP.getFreeHeap());

  firebaseLogin();
  fsCameraStatus(camOk ? "ready" : "error");
  publishCaptureUrl();
}

unsigned long lastCapture = 0;

void loop() {
  if (WiFi.status() != WL_CONNECTED) connectWifi();
  connectMqtt();
  mqtt.loop();

  /* كل CAPTURE_INTERVAL_MS ننشر رابط التصوير على MQTT/BLE (مش بنرفع إحنا) */
  if (millis() - lastCapture > CAPTURE_INTERVAL_MS) {
    lastCapture = millis();
    publishCaptureUrl();
  }
  httpSrv.handleClient();
  delay(5);
}

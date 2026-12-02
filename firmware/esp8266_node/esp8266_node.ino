/* ============================================================================
   HakimGrow — عقدة الحساسات والمشغلات (ESP8266 / NodeMCU)
   المرجع: CONTRACT.md (المواضيع، شكل الرسائل، الدبابيس، منطق التحكم)
   ----------------------------------------------------------------------------
   المكتبات: PubSubClient, DHT sensor library, Adafruit Unified Sensor,
             LiquidCrystal_I2C
   قبل الرفع: انسخ config.example.h إلى config.h وحط الواي فاي والـ MAC.
   ========================================================================== */
#include <ESP8266WiFi.h>
#include <PubSubClient.h>
#include <espnow.h>
#include <Wire.h>
#include <LiquidCrystal_I2C.h>
#include <DHT.h>
#include "config.h"
#include <WiFiClientSecure.h>

/* ------------------------------ WiFi مخزّن في الفلاش (BLE provisioning) ------------------------------ */
#include <EEPROM.h>
#define WIFI_MAGIC 0x48475731UL            /* "HGW1" */
struct WifiCreds { uint32_t magic; char ssid[33]; char psk[65]; } creds;

void loadWifiCreds() {
  EEPROM.begin(512);
  EEPROM.get(0, creds);
  if (creds.magic != WIFI_MAGIC) {
    memset(&creds, 0, sizeof(creds));
    strncpy(creds.ssid, WIFI_SSID, sizeof(creds.ssid) - 1);
    strncpy(creds.psk, WIFI_PASSWORD, sizeof(creds.psk) - 1);
  }
  EEPROM.end();
}

bool saveWifiCreds(const String& ssid, const String& psk) {
  if (ssid.length() == 0 || ssid.length() > 32 || psk.length() > 64) return false;
  EEPROM.begin(512);
  creds.magic = WIFI_MAGIC;
  memset(creds.ssid, 0, sizeof(creds.ssid));
  memset(creds.psk, 0, sizeof(creds.psk));
  strncpy(creds.ssid, ssid.c_str(), sizeof(creds.ssid) - 1);
  strncpy(creds.psk, psk.c_str(), sizeof(creds.psk) - 1);
  EEPROM.put(0, creds);
  bool ok = EEPROM.commit();
  EEPROM.end();
  return ok;
}

/* ------------------------------ الدبابيس (Active LOW) ------------------------------ */
#define SOIL_PIN   A0
#define DHT_PIN    D4
#define LDR_PIN    D5      /* GPIO14: آمن. مش D3 (GPIO0 بيوقف الإقلاع) ومش D9 (GPIO3 = RX بتاع السيريال) */
#define WATER_PIN  D8      /* GPIO15: INPUT_PULLUP، LOW = فيه مياه (محتاج مقاومة 10k لـ GND على الهارد) */
#define PUMP_PIN   D0
#define FAN_PIN    D7
#define LIGHT_PIN  D6
#define I2C_SDA    D1
#define I2C_SCL    D2

DHT dht(DHT_PIN, DHT_TYPE);
LiquidCrystal_I2C lcd(0x27, 16, 2);
WiFiClient net;
PubSubClient mqtt(net);

/* ------------------------------ الحالة ------------------------------ */
int   soil = 0;
float temperature = NAN, humidity = NAN;
int   lightLevel = 0;        /* 0|1 */
int   waterOk = 1;           /* 1 = فيه مياه */
bool  pump = false, fan = false, lightOn = false;
bool  autoMode = true;
unsigned long tsMs = 0;

/* DHT: عدّاد أخطاء + آخر قراءة صحيحة (متوّرث من السكتش القديم) */
bool  dhtOk = false;
int   dhtErrorCount = 0;
float lastValidTemp = 25.0, lastValidHum = 50.0;
unsigned long dhtLastGood = 0;

char topicSensors[80], topicState[80], topicStatus[80], topicCmd[80], topicAck[80];
uint8_t GW_MAC[6] = GATEWAY_MAC;

/* عتبات الهيستيريسيس */
const int SOIL_ON = 30, SOIL_OFF = 60;
const float TEMP_ON = 30.0, TEMP_OFF = 27.0;
const unsigned long MIN_HOLD_MS = 30000;   /* أقل مدة تشغيل/إطفاء للمشغلات (ضد الوميض) */
unsigned long lastPumpChange = 0, lastFanChange = 0, lastLightChange = 0;

/* آخر 8 أوامر (لمنع تنفيذ نفس الأمر مرتين) */
#define MAX_IDS 8
String seenIds[MAX_IDS];
int seenIdx = 0;

/* ------------------------------ ESP-NOW ------------------------------ */
/* نفس الـ struct على الجيت واي: type(1=sensors,2=state,3=ack,4=cmd) + json */
typedef struct __attribute__((packed)) {
  uint8_t type;
  char json[200];
} HgPacket;

void espnowSend(uint8_t type, const char* json) {
  HgPacket p;
  p.type = type;
  memset(p.json, 0, sizeof(p.json));
  strncpy(p.json, json, sizeof(p.json) - 1);
  esp_now_send(GW_MAC, (uint8_t*)&p, sizeof(p));
}

void onEspNowRecv(uint8_t* mac, uint8_t* data, uint8_t len) {
  if (len < sizeof(HgPacket)) return;
  HgPacket* p = (HgPacket*)data;
  if (p->type != 4) return;                  /* 4 = أمر من الجيت واي */
  char cmd[201];
  memcpy(cmd, p->json, sizeof(cmd) - 1);
  cmd[sizeof(cmd) - 1] = 0;
  handleCommand(cmd);
}

void espnowInit() {
  if (esp_now_init() != 0) { Serial.println("ESP-NOW init failed"); return; }
  esp_now_set_self_role(ESP_NOW_ROLE_COMBO);
  esp_now_register_recv_cb(onEspNowRecv);
  esp_now_add_peer(GW_MAC, ESP_NOW_ROLE_COMBO, 1, NULL, 0);   /* قناة 1 */
  Serial.println("ESP-NOW ready");
}

/* ------------------------------ قراءة الحساسات ------------------------------ */
void readSensors() {
  int raw = analogRead(SOIL_PIN);
  soil = constrain(map(raw, 950, 300, 0, 100), 0, 100);   /* 950 جاف / 300 في الماء */

  float t = dht.readTemperature();
  float h = dht.readHumidity();
  if (!isnan(t) && !isnan(h)) {
    temperature = t; humidity = h;
    lastValidTemp = t; lastValidHum = h;
    dhtErrorCount = 0; dhtOk = true; dhtLastGood = millis();
  } else {
    dhtErrorCount++; dhtOk = false;
    if (dhtErrorCount <= 3) {              /* آخر قراءة صحيحة بدل ما ننشر أرقام غلط */
      temperature = lastValidTemp; humidity = lastValidHum;
    } else {
      temperature = 25.0; humidity = 50.0; /* خطأ مستمر: قيم افتراضية معلّمة */
    }
    Serial.printf("DHT error %d (using %.1f/%.1f)\n", dhtErrorCount, temperature, humidity);
  }

  lightLevel = (digitalRead(LDR_PIN) == LOW) ? 1 : 0;     /* 1 = مضيء */
  waterOk    = (digitalRead(WATER_PIN) == LOW) ? 1 : 0;   /* 1 = فيه مياه */
  tsMs = millis();
}

/* ------------------------------ المشغلات ------------------------------ */
void applyOutputs() {
  digitalWrite(PUMP_PIN,  pump    ? LOW : HIGH);
  digitalWrite(FAN_PIN,   fan     ? LOW : HIGH);
  digitalWrite(LIGHT_PIN, lightOn ? LOW : HIGH);
}

void setPump(bool on) {
  if (on && !waterOk) on = false;                    /* حماية من التشغيل الجاف */
  if (pump == on) return;
  pump = on; lastPumpChange = millis(); applyOutputs();
}

/* ------------------------------ MQTT publish ------------------------------ */
void publishSensors() {
  char buf[220];
  snprintf(buf, sizeof(buf),
    "{\"soil_moisture\":%d,\"temperature\":%.1f,\"humidity\":%.1f,\"light\":%d,\"water_level\":%d,\"dht_ok\":%s,\"ts\":%lu}",
    soil, isnan(temperature) ? 0.0 : temperature, isnan(humidity) ? 0.0 : humidity,
    lightLevel, waterOk, dhtOk ? "true" : "false", (unsigned long)tsMs);
  mqtt.publish(topicSensors, buf, true);   /* QoS 0 + retained */
  espnowSend(1, buf);
}

void publishState() {
  char buf[160];
  snprintf(buf, sizeof(buf),
    "{\"pump\":%d,\"fan\":%d,\"light\":%d,\"mode\":\"%s\",\"ts\":%lu}",
    pump ? 1 : 0, fan ? 1 : 0, lightOn ? 1 : 0,
    autoMode ? "auto" : "manual", (unsigned long)millis());
  mqtt.publish(topicState, buf, true);
  espnowSend(2, buf);
}

void sendAck(const char* id, bool ok, const char* reason) {
  char buf[200];
  snprintf(buf, sizeof(buf), "{\"id\":\"%s\",\"ok\":%s,\"reason\":\"%s\"}",
           id, ok ? "true" : "false", reason);
  mqtt.publish(topicAck, buf, false);
  espnowSend(3, buf);
  Serial.printf("ACK %s\n", buf);
}

/* ------------------------------ الأوامر ------------------------------ */
bool alreadySeen(const String& id) {
  for (int i = 0; i < MAX_IDS; i++) if (seenIds[i] == id) return true;
  seenIds[seenIdx] = id; seenIdx = (seenIdx + 1) % MAX_IDS;
  return false;
}

/* استخراج قيمة نصية بسيط من JSON بدون مكتبة */
String jsonStr(const String& s, const char* key) {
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

void handleCommand(const char* raw) {
  String s(raw);
  String id = jsonStr(s, "id");
  if (id.length() == 0) { sendAck("", false, "bad_json"); return; }
  if (alreadySeen(id)) { sendAck(id.c_str(), true, "duplicate"); return; }

  String set = jsonStr(s, "set");
  if (set == "wifi") {
    String ssid = jsonStr(s, "ssid");
    String psk  = jsonStr(s, "psk");
    if (ssid.length() == 0) { sendAck(id.c_str(), false, "no_ssid"); return; }
    if (!saveWifiCreds(ssid, psk)) { sendAck(id.c_str(), false, "save_failed"); return; }
    sendAck(id.c_str(), true, "wifi_saved");     /* الباكت ده بيرجع للجيت واي بـ ESP-NOW */
    lcdLine(0, "WiFi new creds");
    WiFi.disconnect();
    WiFi.begin(creds.ssid, creds.psk);
    unsigned long t0 = millis();
    while (WiFi.status() != WL_CONNECTED && millis() - t0 < 15000) { delay(300); yield(); }
    if (WiFi.status() == WL_CONNECTED) {
      sendAck(id.c_str(), true, "wifi_ok");
      connectMqtt();
    } else {
      sendAck(id.c_str(), false, "wifi_fail");
    }
    return;
  }
  if (set == "mode") {
    String v = jsonStr(s, "value");
    if (v == "auto") { autoMode = true; publishState(); sendAck(id.c_str(), true, ""); }
    else if (v == "manual") { autoMode = false; publishState(); sendAck(id.c_str(), true, ""); }
    else sendAck(id.c_str(), false, "bad_value");
    return;
  }

  String device = jsonStr(s, "device");
  String action = jsonStr(s, "action");
  bool on = (action == "ON");
  if (action != "ON" && action != "OFF") { sendAck(id.c_str(), false, "bad_action"); return; }
  if (autoMode) { sendAck(id.c_str(), false, "auto_mode"); return; }

  if (device == "pump") {
    if (on && !waterOk) { setPump(false); sendAck(id.c_str(), false, "tank_empty"); publishState(); return; }
    setPump(on);
  } else if (device == "fan") {
    fan = on; lastFanChange = millis(); applyOutputs();
  } else if (device == "light") {
    lightOn = on; lastLightChange = millis(); applyOutputs();
  } else { sendAck(id.c_str(), false, "bad_device"); return; }

  publishState();
  sendAck(id.c_str(), true, "");
  showCommand(String(device) + (on ? "_ON" : "_OFF"), true);
}

/* ------------------------------ التحكم التلقائي (هيستيريسيس) ------------------------------ */
void autoControl() {
  if (!autoMode) return;
  unsigned long now = millis();

  /* المضخة: تشتغل لو التربة جافة، تقف لو وصلت الرطوبة. والخزان الفاضي بيقفلها فوراً */
  if (!waterOk) { if (pump) setPump(false); }
  else if (!pump && soil < SOIL_ON && now - lastPumpChange > MIN_HOLD_MS) setPump(true);
  else if (pump && soil >= SOIL_OFF && now - lastPumpChange > MIN_HOLD_MS) setPump(false);

  if (!fan && temperature >= TEMP_ON && now - lastFanChange > MIN_HOLD_MS) { fan = true; lastFanChange = now; applyOutputs(); }
  else if (fan && temperature <= TEMP_OFF && now - lastFanChange > MIN_HOLD_MS) { fan = false; lastFanChange = now; applyOutputs(); }

  /* إضاءة النمو: لمبة النمو نفسها بتنوّر الحساس (feedback).
     الحل: dead band 120 ثانية — ممنوع أي تغيير في أول دقيقتين بعد أي تبديل،
     وبعدها بس نقارن. كده مايحصلش وميض سريع، واللمبة ما تفصلش بسبب نورها هي. */
  const unsigned long LIGHT_HOLD_MS = 120000;
  if (now - lastLightChange > LIGHT_HOLD_MS) {
    if (!lightOn && lightLevel == 0) { lightOn = true; lastLightChange = now; applyOutputs(); publishState(); }
    else if (lightOn && lightLevel == 1 && !pump) { lightOn = false; lastLightChange = now; applyOutputs(); publishState(); }
  }
}

/* ------------------------------ LCD ------------------------------ */
void lcdLine(int row, const String& s) {
  lcd.setCursor(0, row);
  String t = s;
  while (t.length() < 16) t += ' ';
  lcd.print(t.substring(0, 16));
}

void showSensors() {
  lcdLine(0, "S:" + String(soil) + "% T:" + String((int)temperature) + "C");
  lcdLine(1, String(pump ? "PUMP " : "     ") + (fan ? "FAN " : "    ") + (waterOk ? "W:ok" : "W:EMPTY"));
}

void showWelcome() {
  lcd.clear();
  lcdLine(0, "HakimGrow");
  lcdLine(1, "ESP8266 Ready");
}

void showCommand(const String& cmd, bool ok) {
  lcd.clear();
  String c = cmd;
  c.replace("_ON", " ON");
  c.replace("_OFF", " OFF");
  lcdLine(0, c);
  lcdLine(1, ok ? "Executed OK" : "Failed!");
  delay(1000);
  showSensors();
}

void showConnection(bool connected) {
  lcd.clear();
  lcdLine(0, connected ? "Cloud OK" : "Connection Lost");
  lcdLine(1, connected ? "ESP Connected" : "Retrying...");
  delay(1500);
  showSensors();
}

/* ------------------------------ MQTT ------------------------------ */
void onMqtt(char* topic, byte* payload, unsigned int len) {
  if (String(topic) != String(topicCmd)) return;
  char buf[220];
  unsigned int n = len < sizeof(buf) - 1 ? len : sizeof(buf) - 1;
  memcpy(buf, payload, n); buf[n] = 0;
  handleCommand(buf);
}

void connectWifi() {
  if (WiFi.status() == WL_CONNECTED) return;
  WiFi.mode(WIFI_STA);
  WiFi.begin(creds.ssid, creds.psk);   /* بيانات الشبكة المحفوظة (أو config.h لو مفيش) */
  lcdLine(0, "WiFi...");
  unsigned long t0 = millis();
  while (WiFi.status() != WL_CONNECTED && millis() - t0 < 15000) delay(300);
  if (WiFi.status() == WL_CONNECTED) lcdLine(0, WiFi.localIP().toString());
}

void connectMqtt() {
  if (mqtt.connected()) return;
  String cid = String("hg-node-") + DEVICE_ID;
  if (mqtt.connect(cid.c_str(), topicStatus, 1, true, "offline")) {
    mqtt.subscribe(topicCmd, 1);          /* subscribe QoS 1 (الـ publish نفسه QoS 0) */
    mqtt.publish(topicStatus, "online", true);
    publishSensors(); publishState();
  }
}

/* ------------------------------ Firestore mirror ------------------------------ */
/* نفس الأرقام اللي بتروح MQTT بتروح Firestore كمان، عشان التطبيق والداشبورد يشوفوا نفس البيانات.
   الدخول بحساب التطبيق (ايميل/باسورد) -> idToken -> Firestore REST PATCH. */
String fsToken = "";
unsigned long fsTokenAt = 0;
bool cloudOk = false;

bool httpsJson(const String& host, const String& path, const String& method,
               const String& body, const String& bearer, String* out) {
  WiFiClientSecure c;
  c.setInsecure();
  c.setTimeout(8000);
  if (!c.connect(host.c_str(), 443)) return false;
  String req = method + " " + path + " HTTP/1.1\r\nHost: " + host + "\r\n";
  req += "Content-Type: application/json\r\nConnection: close\r\n";
  if (bearer.length()) req += "Authorization: Bearer " + bearer + "\r\n";
  req += "Content-Length: " + String(body.length()) + "\r\n\r\n" + body;
  c.print(req);
  String resp = c.readString();
  c.stop();
  int sp = resp.indexOf(' ');
  if (sp < 0) return false;
  int code = resp.substring(sp + 1, sp + 4).toInt();
  if (out) *out = resp;
  return code >= 200 && code < 300;
}

bool firebaseLogin() {
  String body = "{\"email\":\"" + String(FB_EMAIL) + "\",\"password\":\"" + String(FB_PASSWORD) +
                "\",\"returnSecureToken\":true}";
  String resp;
  if (!httpsJson("identitytoolkit.googleapis.com",
                 "/v1/accounts:signInWithPassword?key=" + String(FB_API_KEY),
                 "POST", body, "", &resp)) {
    Serial.println("Firebase login failed");
    return false;
  }
  int i = resp.indexOf("\"idToken\":\"");
  if (i < 0) return false;
  i += 11;
  fsToken = resp.substring(i, resp.indexOf('"', i));
  fsTokenAt = millis();
  Serial.println("Firebase login ok");
  return true;
}

bool firebaseWrite() {
  if (fsToken.length() == 0 || millis() - fsTokenAt > 3000000UL) {
    if (!firebaseLogin()) return false;
  }
  String body = "{\"fields\":{";
  body += "\"soil_moisture\":{\"integerValue\":\"" + String(soil) + "\"},";
  body += "\"temperature\":{\"doubleValue\":" + String(temperature, 1) + "},";
  body += "\"humidity\":{\"doubleValue\":" + String(humidity, 1) + "},";
  body += "\"water_level\":{\"integerValue\":\"" + String(waterOk) + "\"},";
  body += "\"light\":{\"integerValue\":\"" + String(lightLevel) + "\"},";
  body += "\"pump\":{\"booleanValue\":" + String(pump ? "true" : "false") + "},";
  body += "\"fan\":{\"booleanValue\":" + String(fan ? "true" : "false") + "},";
  body += "\"grow_light\":{\"booleanValue\":" + String(lightOn ? "true" : "false") + "},";
  body += "\"mode\":{\"stringValue\":\"" + String(autoMode ? "auto" : "manual") + "\"},";
  body += "\"dht_ok\":{\"booleanValue\":" + String(dhtOk ? "true" : "false") + "},";
  body += "\"device\":{\"stringValue\":\"" + String(DEVICE_ID) + "\"},";
  body += "\"updated_ms\":{\"integerValue\":\"" + String(millis()) + "\"}}}";
  String path = "/v1/projects/" + String(FB_PROJECT_ID) +
                "/databases/(default)/documents/devices/" + String(DEVICE_ID);
  String resp;
  bool ok = httpsJson("firestore.googleapis.com", path, "PATCH", body, fsToken, &resp);
  if (!ok) Serial.println("Firestore write failed");
  return ok;
}

void checkCloud() {
  bool before = cloudOk;
  cloudOk = mqtt.connected();
  if (cloudOk != before) showConnection(cloudOk);
  if (!cloudOk) { connectMqtt(); cloudOk = mqtt.connected(); }
}

/* ------------------------------ setup / loop ------------------------------ */
void setup() {
  /* الريلايات Active LOW — تقفل (HIGH) أول حاجة قبل أي حاجة تانية */
  pinMode(PUMP_PIN, OUTPUT);  digitalWrite(PUMP_PIN, HIGH);
  pinMode(FAN_PIN, OUTPUT);   digitalWrite(FAN_PIN, HIGH);
  pinMode(LIGHT_PIN, OUTPUT); digitalWrite(LIGHT_PIN, HIGH);

  Serial.begin(115200);
  pinMode(LDR_PIN, INPUT);             /* D9/GPIO3: مش دبوس بوت، مفيش خطر */
  pinMode(WATER_PIN, INPUT_PULLUP);

  Wire.begin(I2C_SDA, I2C_SCL);
  lcd.init(); lcd.backlight();
  showWelcome();
  dht.begin();
  delay(2000);

  snprintf(topicSensors, sizeof(topicSensors), "hakimgrow/%s/sensors", DEVICE_ID);
  snprintf(topicState,   sizeof(topicState),   "hakimgrow/%s/state",   DEVICE_ID);
  snprintf(topicStatus,  sizeof(topicStatus),  "hakimgrow/%s/status",  DEVICE_ID);
  snprintf(topicCmd,     sizeof(topicCmd),     "hakimgrow/%s/cmd",     DEVICE_ID);
  snprintf(topicAck,     sizeof(topicAck),     "hakimgrow/%s/ack",     DEVICE_ID);

  loadWifiCreds();        /* اللي محفوظ من provisioning، وإلا config.h */
  connectWifi();
  espnowInit();

  mqtt.setServer(MQTT_HOST, MQTT_PORT);
  mqtt.setCallback(onMqtt);
  mqtt.setBufferSize(512);

  readSensors();
  firebaseLogin();
  firebaseWrite();
  showSensors();
  Serial.println("ready");
}

/* فواصل زمنية صريحة (زي السكتش القديم) */
const unsigned long SENSOR_INTERVAL = 5000;    /* الحساسات كل 5 ثواني */
const unsigned long CMD_INTERVAL    = 500;     /* فحص الأوامر كل 0.5 ثانية */
const unsigned long CONN_INTERVAL   = 30000;   /* فحص الاتصال كل 30 ثانية */
const unsigned long LCD_INTERVAL    = 2000;    /* شاشة LCD كل 2 ثانية */
const unsigned long CLOUD_INTERVAL  = 3000;    /* إرسال للسحابة كل 3 ثواني */
unsigned long lastRead = 0, lastPub = 0, lastLcd = 0;
unsigned long lastCmd = 0, lastConn = 0, lastCloud = 0;
String lastStateSent = "";

void loop() {
  if (WiFi.status() != WL_CONNECTED) connectWifi();
  if (!mqtt.connected()) connectMqtt();
  mqtt.loop();

  /* الحساسات كل 5 ثواني */
  if (millis() - lastRead > SENSOR_INTERVAL) {
    lastRead = millis();
    readSensors();
    autoControl();
  }

  /* فحص الأوامر/الاتصال كل 0.5 ثانية (الاتصال الحقيقي كل 30 ثانية) */
  if (millis() - lastCmd > CMD_INTERVAL) {
    lastCmd = millis();
    if (!mqtt.connected()) connectMqtt();
  }
  if (millis() - lastConn > CONN_INTERVAL) {
    lastConn = millis();
    checkCloud();
  }

  /* النشر للسحابة كل 3 ثواني: MQTT + Firestore */
  if (millis() - lastCloud > CLOUD_INTERVAL) {
    lastCloud = millis();
    publishSensors();
    String st = String(pump) + fan + lightOn + autoMode;
    if (st != lastStateSent) { lastStateSent = st; publishState(); }
    firebaseWrite();
  }

  /* شاشة LCD كل 2 ثانية */
  if (millis() - lastLcd > LCD_INTERVAL) { lastLcd = millis(); showSensors(); }
  delay(10);
}

/* ============================================================================
   HakimGrow — عقدة الحساسات والمشغلات (ESP8266 / NodeMCU)
   ----------------------------------------------------------------------------
   الوظيفة:
     - تقرأ: رطوبة التربة، DHT11 (حرارة ورطوبة الجو)، حساس ضوء، منسوب المياه
     - تتحكم: مضخة، مروحة، إضاءة نمو (ريلاي Active LOW)
     - تكلّم: MQTT (نشر قراءات + حالة، استقبال أوامر، LWT للاتصال)
     - تعرض: شاشة LCD 16x2 على I2C
   ----------------------------------------------------------------------------
   المكتبات المطلوبة (Library Manager):
     PubSubClient      (Nick O'Leary)
     DHT sensor library (Adafruit) + Adafruit Unified Sensor
     LiquidCrystal_I2C (Frank de Brabander)
   ----------------------------------------------------------------------------
   ملاحظات إصلاح مقارنة بالسكتش القديم:
     - مكتبة Firebase_ESP_Client كانت ESP32-only → اتشالت، والاتصال بقى MQTT.
     - حساس المياه كان على D8 = GPIO15 (بوت) → اتنقل لـ D5 = GPIO14.
     - حماية المضخة: كان الشرط >= 20 وقيمة المنسوب 100 أو 20 → عمرها ما اشتغلت.
       دلوقتي المنسوب بيتقاس بمستوى متغير والشرط > 20.
     - القيم كانت بتتبعت بأسماء مختلفة عن اللي الويب بيقرأها → اتوحّدت.
   ========================================================================== */

#include <ESP8266WiFi.h>
#include <PubSubClient.h>
#include <ESP8266HTTPClient.h>
#include <WiFiClientSecure.h>
#include <Wire.h>
#include <LiquidCrystal_I2C.h>
#include <DHT.h>
#include <espnow.h>   // ESP-NOW: بعت نفس قراءة JSON للجيت واي

/* ------------------------------ إعدادات ------------------------------ */
const char* WIFI_SSID     = "momo";
const char* WIFI_PASSWORD = "12345678";

// معرّف الجهاز — لازم يكون نفسه اللي في التطبيق
const char* DEVICE_ID = "hakimgrow-01";

// بروكر MQTT (TCP عادي من الجهاز)
const char* MQTT_HOST = "broker.hivemq.com";
const int   MQTT_PORT = 1883;

/* اختياري: نسخة من القراءات على Firebase عشان لوحة الويب القديمة تفضل شغالة.
   فعّلها وحط رابط قاعدتك + توكن/سيكرت (Database secret) أو سيبها 0. */
#define ENABLE_FIREBASE 0
#if ENABLE_FIREBASE
  const char* FB_HOST  = "https://your-project-default-rtdb.firebaseio.com";
  const char* FB_TOKEN = "PUT_DATABASE_SECRET_OR_ID_TOKEN";
#endif

// القيم المثالية (نفس قيم النبات في التطبيق)
float IDEAL_SOIL  = 55.0;
float IDEAL_TEMP  = 25.0;
float IDEAL_LIGHT = 500.0;

/* ------------------------------ الدبابيس ------------------------------ */
#define SOIL_PIN   A0     // تناظري
#define DHT_PIN    D4     // DHT11
#define LDR_PIN    D3     // رقمي: LOW = مضيء
#define WATER_PIN  D5     // منسوب المياه (D8/GPIO15 كان بيوقف البوت)

#define PUMP_PIN   D0     // ريلاي 1 (Active LOW)
#define FAN_PIN    D7     // ريلاي 2
#define LIGHT_PIN  D6     // ريلاي 3

#define I2C_SDA D2
#define I2C_SCL D1

/* ------------------------------ كائنات ------------------------------ */
DHT dht(DHT_PIN, DHT11);
LiquidCrystal_I2C lcd(0x27, 16, 2);
WiFiClient   net;
PubSubClient mqtt(net);

/* ------------------------------ الحالة ------------------------------ */
float soil = 0, airTemp = 0, humidity = 0, lightLux = 0;
int   waterPct = 0;
bool  pump = false, fan = false, lightOn = false;
bool  autoMode = true;

unsigned long lastRead = 0, lastPublish = 0, lastMqttTry = 0, lastLcd = 0;
const unsigned long READ_MS = 3000, PUBLISH_MS = 5000, LCD_MS = 2000;

char topicSensors[80], topicState[80], topicStatus[80], topicCmd[80], topicGet[80], topicAck[80];

/* ------------------------------ LCD ------------------------------ */
void lcdLine(int row, String text){
  if(text.length() > 16) text = text.substring(0, 16);
  while(text.length() < 16) text += " ";
  lcd.setCursor(0, row);
  lcd.print(text);
}

void showSensors(){
  lcdLine(0, "S:" + String((int)soil) + "% T:" + String((int)airTemp) + "C");
  lcdLine(1, "W:" + String(waterPct) + "% " + (autoMode ? "AUTO" : "MAN"));
}

/* ------------------------------ القراءة ------------------------------ */
void readSensors(){
  // التربة: 950 جاف في الهوا، 300 في الماء (ظبطها على حساسك)
  int raw = analogRead(SOIL_PIN);
  soil = constrain(map(raw, 950, 300, 0, 100), 0, 100);

  float t = dht.readTemperature();
  float h = dht.readHumidity();
  if(!isnan(t) && !isnan(h)){ airTemp = t; humidity = h; }

  lightLux = (digitalRead(LDR_PIN) == LOW) ? 650 : 80;

  // منسوب المياه: 0..100 حسب قراءة الحساس الرقمي (بيتقري مرة كل 4 قراءات)
  static int reads = 0;
  if(++reads % 4 == 0){
    waterPct = (digitalRead(WATER_PIN) == LOW) ? 85 : 15;
  }
}

/* ------------------------------ المشغلات ------------------------------ */
void applyOutputs(){
  digitalWrite(PUMP_PIN,  pump    ? LOW : HIGH);   // Active LOW
  digitalWrite(FAN_PIN,   fan     ? LOW : HIGH);
  digitalWrite(LIGHT_PIN, lightOn ? LOW : HIGH);
}

/* ------------------------------ التحكم التلقائي ------------------------------ */
void autoControl(){
  if(!autoMode) return;

  bool wantPump  = (soil < IDEAL_SOIL - 8) && (waterPct > 20);
  bool wantFan   = (airTemp > IDEAL_TEMP + 5);
  bool wantLight = (lightLux < IDEAL_LIGHT * 0.7);

  if(wantPump != pump || wantFan != fan || wantLight != lightOn){
    pump = wantPump; fan = wantFan; lightOn = wantLight;
    applyOutputs();
    publishState();
  }
}

/* ------------------------------ MQTT ------------------------------ */
/* ------------------------------ ESP-NOW (لينك للجيت واي) ------------------------------ */
/* العقدة بتبعت نفس JSON على ESP-NOW للجيت واي (ESP32-CAM) اللي بيحوّله BLE للموبايل
   و MQTT للويب. لينك محلي شغال حتى بدون إنترنت. */
uint8_t GATEWAY_MAC[6] = {0xFF,0xFF,0xFF,0xFF,0xFF,0xFF};   // broadcast

void onEspNowRecv(uint8_t *mac, uint8_t *data, uint8_t len){
  char cmd[64];
  uint8_t n = len < sizeof(cmd)-1 ? len : sizeof(cmd)-1;
  memcpy(cmd, data, n); cmd[n] = 0;
  onCommand(cmd, n);            // نفس مسار أوامر MQTT
}

void espnowInit(){
  if(esp_now_init() != 0){ Serial.println("ESP-NOW init failed"); return; }
  esp_now_set_self_role(ESP_NOW_ROLE_COMBO);
  esp_now_register_recv_cb(onEspNowRecv);
  esp_now_add_peer(GATEWAY_MAC, ESP_NOW_ROLE_COMBO, 1, NULL, 0);
  Serial.println("ESP-NOW ready");
}

void espnowSendJson(const char* json){
  esp_now_send(GATEWAY_MAC, (uint8_t*)json, strlen(json));
}

void publishSensors(){
  char buf[220];
  snprintf(buf, sizeof(buf),
    "{\"soil_moisture\":%.1f,\"air_temp\":%.1f,\"humidity\":%.1f,\"light\":%.0f,\"water_level\":%d,\"ts\":%lu}",
    soil, airTemp, humidity, lightLux, waterPct, (unsigned long)(millis()/1000));
  mqtt.publish(topicSensors, buf, true);
  espnowSendJson(buf);
}

#if ENABLE_FIREBASE
// PUT بسيط على Realtime Database (REST) — بيشتغل مع ?auth=
void pushFirebase(){
  if(WiFi.status() != WL_CONNECTED) return;
  WiFiClientSecure client;
  client.setInsecure();                       // للتبسيط؛ في الإنتاج حط الشهادة
  HTTPClient http;
  String url = String(FB_HOST) + "/sensors/latest.json?auth=" + FB_TOKEN;
  if(!http.begin(client, url)) return;
  http.addHeader("Content-Type", "application/json");
  char buf[220];
  snprintf(buf, sizeof(buf),
    "{\"soil_moisture\":%.1f,\"air_temp\":%.1f,\"humidity\":%.1f,\"light\":%.0f,\"water_level\":%d}",
    soil, airTemp, humidity, lightLux, waterPct);
  http.PUT(buf);
  http.end();
}
#endif

void publishState(){
  char buf[120];
  snprintf(buf, sizeof(buf), "{\"pump\":%s,\"fan\":%s,\"light\":%s,\"mode\":\"%s\"}",
    pump?"true":"false", fan?"true":"false", lightOn?"true":"false", autoMode?"AUTO":"MANUAL");
  mqtt.publish(topicState, buf, true);
}

void onCommand(char* payload, unsigned int len){
  // {device:"pump", action:"ON"}  أو  {set:"mode", value:"AUTO"}  أو  {set:"capture"}
  String s;
  for(unsigned int i = 0; i < len; i++) s += (char)payload[i];

  int d = s.indexOf("\"device\"");
  int a = s.indexOf("\"action\"");
  if(d >= 0 && a >= 0){
    String dev = s.substring(s.indexOf(':', d) + 2, s.indexOf('"', s.indexOf(':', d) + 2));
    String act = s.substring(s.indexOf(':', a) + 2, s.indexOf('"', s.indexOf(':', a) + 2));
    bool on = (act == "ON");

    if(dev == "pump"){ pump = on; }
    else if(dev == "fan"){ fan = on; }
    else if(dev == "light"){ lightOn = on; }

    autoMode = false;              // أي أمر يدوي بيحوّل الوضع ليدوي
    applyOutputs();
    publishState();

    char ack[90];
    snprintf(ack, sizeof(ack), "{\"device\":\"%s\",\"action\":\"%s\",\"ok\":true}", dev.c_str(), act.c_str());
    mqtt.publish(topicAck, ack);
    return;
  }

  int setIdx = s.indexOf("\"set\"");
  if(setIdx >= 0){
    if(s.indexOf("mode") >= 0){
      autoMode = s.indexOf("AUTO") >= 0;
      publishState();
    }
    // أي set تاني (capture) مش شغل العقدة دي
  }
}

void onMessage(char* topic, byte* payload, unsigned int len){
  String t(topic);
  if(t == topicCmd) onCommand((char*)payload, len);
  else if(t == topicGet){ publishSensors(); publishState(); mqtt.publish(topicStatus, "online", true); }
}

void connectMqtt(){
  if(mqtt.connected()) return;
  if(millis() - lastMqttTry < 3000) return;
  lastMqttTry = millis();

  String clientId = String("esp8266-") + DEVICE_ID;
  // LWT: البروكر يعلن offline لو الجهاز فصل
  if(mqtt.connect(clientId.c_str(), topicStatus, 1, true, "offline")){
    mqtt.subscribe(topicCmd, 1);
    mqtt.subscribe(topicGet, 1);
    mqtt.publish(topicStatus, "online", true);
    publishSensors();
    publishState();
    lcdLine(1, "MQTT OK");
  }
}

/* ------------------------------ WiFi ------------------------------ */
void connectWifi(){
  if(WiFi.status() == WL_CONNECTED) return;
  WiFi.mode(WIFI_STA);
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  lcdLine(0, "WiFi...");
  unsigned long t0 = millis();
  while(WiFi.status() != WL_CONNECTED && millis() - t0 < 15000) delay(300);
  if(WiFi.status() == WL_CONNECTED) lcdLine(0, WiFi.localIP().toString());
}

/* ------------------------------ setup ------------------------------ */
void setup(){
  Serial.begin(115200);
  delay(500);

  pinMode(PUMP_PIN, OUTPUT);  digitalWrite(PUMP_PIN, HIGH);
  pinMode(FAN_PIN, OUTPUT);   digitalWrite(FAN_PIN, HIGH);
  pinMode(LIGHT_PIN, OUTPUT); digitalWrite(LIGHT_PIN, HIGH);
  pinMode(LDR_PIN, INPUT);
  pinMode(WATER_PIN, INPUT_PULLUP);

  Wire.begin(I2C_SDA, I2C_SCL);
  lcd.init();
  lcd.backlight();
  lcdLine(0, "HakimGrow node");
  lcdLine(1, DEVICE_ID);

  dht.begin();
  connectWifi();
  espnowInit();

  snprintf(topicSensors, sizeof(topicSensors), "hakimgrow/%s/sensors", DEVICE_ID);
  snprintf(topicState,   sizeof(topicState),   "hakimgrow/%s/state",   DEVICE_ID);
  snprintf(topicStatus,  sizeof(topicStatus),  "hakimgrow/%s/status",  DEVICE_ID);
  snprintf(topicCmd,     sizeof(topicCmd),     "hakimgrow/%s/cmd",     DEVICE_ID);
  snprintf(topicGet,     sizeof(topicGet),     "hakimgrow/%s/get",     DEVICE_ID);
  snprintf(topicAck,     sizeof(topicAck),     "hakimgrow/%s/ack",     DEVICE_ID);

  mqtt.setServer(MQTT_HOST, MQTT_PORT);
  mqtt.setCallback(onMessage);
  mqtt.setBufferSize(512);

  readSensors();
  showSensors();
}

/* ------------------------------ loop ------------------------------ */
void loop(){
  if(WiFi.status() != WL_CONNECTED){ connectWifi(); }
  connectMqtt();
  mqtt.loop();

  if(millis() - lastRead > READ_MS){
    lastRead = millis();
    readSensors();
    autoControl();
  }

  if(millis() - lastPublish > PUBLISH_MS){
    lastPublish = millis();
    if(mqtt.connected()) publishSensors();
#if ENABLE_FIREBASE
    pushFirebase();
#endif
  }

  if(millis() - lastLcd > LCD_MS){
    lastLcd = millis();
    showSensors();
  }

  delay(10);
}

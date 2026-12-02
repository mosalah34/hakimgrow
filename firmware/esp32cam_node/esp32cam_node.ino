/* ============================================================================
   HakimGrow — عقدة الكاميرا (ESP32-CAM / AI-Thinker, OV2640)
   ----------------------------------------------------------------------------
   الوظيفة:
     - تصوّر صورة JPEG كل 60 ثانية أو لما التطبيق يطلب
     - ترفعها على imgbb وترجّع الرابط
     - تنشر الرابط على MQTT + تعرض حالتها (online/offline) بـ LWT
   ----------------------------------------------------------------------------
   المكتبات: PubSubClient (Library Manager)
   ----------------------------------------------------------------------------
   ملاحظات إصلاح مقارنة بالكود القديم:
     - الكاميرا كانت بتشتغل RGB565 وترفع البايتات الخام كأنها صورة → بقت JPEG.
     - الفلاش كان بيولّع بعد التقاط الصورة → بقى قبلها.
     - الرفع كان بيكتب على الستريم وبعدين ينادي POST → هيدرز مكررة. بقى buffer واحد.
     - دبابيس الحساسات (34/35/32/33) كانت متعارضة مع الكاميرا → اتشالت من هنا،
       الحساسات بقت على عقدة ESP8266 المستقلة.
     - Firebase/Firestore اتشال من هنا: العقدة بتنشر على MQTT، والتخزين مسؤولية
       البروكر/الواجهة.
   ========================================================================== */

#include "esp_camera.h"
#include <WiFi.h>
#include <PubSubClient.h>
#include <HTTPClient.h>
#include "soc/soc.h"
#include "soc/rtc_cntl_reg.h"

/* ------------------------------ إعدادات ------------------------------ */
const char* WIFI_SSID     = "momo";
const char* WIFI_PASSWORD = "12345678";

const char* DEVICE_ID = "hakimgrow-01";          // نفس معرّف عقدة الحساسات
const char* MQTT_HOST = "broker.hivemq.com";
const int   MQTT_PORT = 1883;

const char* IMGBB_KEY = "PUT_YOUR_IMGBB_KEY_HERE";   // مفتاحك من imgbb
const unsigned long CAPTURE_MS = 60000;

/* ------------------------------ دبابيس AI-Thinker ------------------------------ */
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

WiFiClient net;
PubSubClient mqtt(net);

char topicStatus[80], topicCmd[80], topicImage[80], topicGet[80];
unsigned long lastCapture = 0;
bool captureRequested = false;

/* ------------------------------ الكاميرا ------------------------------ */
bool initCamera(){
  camera_config_t c;
  memset(&c, 0, sizeof(c));   // كل الحقول تبدأ صفر بدل قيم عشوائية
  c.ledc_channel = LEDC_CHANNEL_0;
  c.ledc_timer   = LEDC_TIMER_0;
  c.pin_d0 = Y2_GPIO_NUM;  c.pin_d1 = Y3_GPIO_NUM;
  c.pin_d2 = Y4_GPIO_NUM;  c.pin_d3 = Y5_GPIO_NUM;
  c.pin_d4 = Y6_GPIO_NUM;  c.pin_d5 = Y7_GPIO_NUM;
  c.pin_d6 = Y8_GPIO_NUM;  c.pin_d7 = Y9_GPIO_NUM;
  c.pin_xclk = XCLK_GPIO_NUM;
  c.pin_pclk = PCLK_GPIO_NUM;
  c.pin_vsync = VSYNC_GPIO_NUM;
  c.pin_href = HREF_GPIO_NUM;
  c.pin_sscb_sda = SIOD_GPIO_NUM;
  c.pin_sscb_scl = SIOC_GPIO_NUM;
  c.pin_pwdn = PWDN_GPIO_NUM;
  c.pin_reset = RESET_GPIO_NUM;
  c.xclk_freq_hz = 20000000;
  c.pixel_format = PIXFORMAT_JPEG;     // JPEG مش RGB565
  c.frame_size   = FRAMESIZE_QVGA;     // 320x240 — كفاية للمراقبة وخفيف على الرام
  c.jpeg_quality = 12;
  c.fb_count     = 1;

  esp_err_t err = esp_camera_init(&c);
  if(err != ESP_OK){ Serial.printf("camera init failed 0x%x\n", err); return false; }
  return true;
}

/* ------------------------------ الرفع على imgbb ------------------------------ */
String uploadToImgbb(uint8_t* data, size_t len){
  if(String(IMGBB_KEY) == "PUT_YOUR_IMGBB_KEY_HERE"){
    Serial.println("imgbb key missing");
    return "";
  }
  const String boundary = "----HakimGrowBoundary";
  String head = "--" + boundary + "\r\n"
                "Content-Disposition: form-data; name=\"image\"; filename=\"plant.jpg\"\r\n"
                "Content-Type: image/jpeg\r\n\r\n";
  String tail = "\r\n--" + boundary + "--\r\n";
  size_t total = head.length() + len + tail.length();

  uint8_t* body = (uint8_t*)malloc(total);
  if(!body){ Serial.println("no mem for body"); return ""; }
  memcpy(body, head.c_str(), head.length());
  memcpy(body + head.length(), data, len);
  memcpy(body + head.length() + len, tail.c_str(), tail.length());

  HTTPClient http;
  http.begin(String("https://api.imgbb.com/1/upload?key=") + IMGBB_KEY);
  http.addHeader("Content-Type", "multipart/form-data; boundary=" + boundary);
  int code = http.POST(body, total);
  String resp = http.getString();
  http.end();
  free(body);

  if(code != 200){ Serial.printf("imgbb http %d\n", code); return ""; }

  int i = resp.indexOf("\"url\":\"");
  if(i < 0) return "";
  i += 7;
  int j = resp.indexOf('"', i);
  String url = resp.substring(i, j);
  url.replace("\\/", "/");
  return url;
}

/* ------------------------------ التصوير ------------------------------ */
void captureAndPublish(){
  digitalWrite(FLASH_LED_PIN, HIGH);      // الفلاش قبل التصوير
  delay(150);

  camera_fb_t* fb = esp_camera_fb_get();
  digitalWrite(FLASH_LED_PIN, LOW);

  if(!fb){ Serial.println("capture failed"); return; }
  Serial.printf("captured %u bytes\n", fb->len);

  String url = uploadToImgbb(fb->buf, fb->len);
  esp_camera_fb_return(fb);

  if(url.length()){
    String payload = "{\"url\":\"" + url + "\",\"src\":\"esp32cam\",\"ts\":" + String(millis()/1000) + "}";
    mqtt.publish(topicImage, payload.c_str(), true);
    Serial.println(url);
  }
}

/* ------------------------------ MQTT ------------------------------ */
void onMessage(char* topic, byte* payload, unsigned int len){
  String t(topic), s;
  for(unsigned int i = 0; i < len; i++) s += (char)payload[i];

  if(t == topicCmd && s.indexOf("capture") >= 0) captureRequested = true;
  if(t == topicGet){
    mqtt.publish(topicStatus, "online", true);
    captureRequested = true;
  }
}

void connectMqtt(){
  if(mqtt.connected()) return;
  String cid = String("esp32cam-") + DEVICE_ID;
  if(mqtt.connect(cid.c_str(), topicStatus, 1, true, "offline")){
    mqtt.subscribe(topicCmd, 1);
    mqtt.subscribe(topicGet, 1);
    mqtt.publish(topicStatus, "online", true);
  }
}

/* ------------------------------ WiFi ------------------------------ */
void connectWifi(){
  if(WiFi.status() == WL_CONNECTED) return;
  WiFi.mode(WIFI_STA);
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  unsigned long t0 = millis();
  while(WiFi.status() != WL_CONNECTED && millis() - t0 < 20000) delay(300);
  Serial.println(WiFi.status() == WL_CONNECTED ? "wifi ok" : "wifi fail");
}

/* ------------------------------ setup / loop ------------------------------ */
void setup(){
  Serial.begin(115200);
  WRITE_PERI_REG(RTC_CNTL_BROWN_OUT_REG, 0);   // الكاميرا بتسحب تيار عالي لحظياً

  pinMode(FLASH_LED_PIN, OUTPUT);
  digitalWrite(FLASH_LED_PIN, LOW);

  if(!initCamera()) Serial.println("camera not ready");

  connectWifi();

  snprintf(topicStatus, sizeof(topicStatus), "hakimgrow/%s/status", DEVICE_ID);
  snprintf(topicCmd,    sizeof(topicCmd),    "hakimgrow/%s/cmd",    DEVICE_ID);
  snprintf(topicImage,  sizeof(topicImage),  "hakimgrow/%s/image",  DEVICE_ID);
  snprintf(topicGet,    sizeof(topicGet),    "hakimgrow/%s/get",    DEVICE_ID);

  mqtt.setServer(MQTT_HOST, MQTT_PORT);
  mqtt.setCallback(onMessage);
  mqtt.setBufferSize(512);

  lastCapture = millis() - CAPTURE_MS;   // صورة أولى فوراً
}

void loop(){
  if(WiFi.status() != WL_CONNECTED) connectWifi();
  connectMqtt();
  mqtt.loop();

  if(captureRequested || millis() - lastCapture > CAPTURE_MS){
    captureRequested = false;
    lastCapture = millis();
    if(WiFi.status() == WL_CONNECTED) captureAndPublish();
  }

  delay(20);
}

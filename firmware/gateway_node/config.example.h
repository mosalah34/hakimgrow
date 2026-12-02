/* config.example.h (gateway) — انسخه config.h. متحطش أي مفتاح حقيقي في الريبو. */
#pragma once

#define WIFI_SSID     "YOUR_WIFI_SSID"
#define WIFI_PASSWORD "YOUR_WIFI_PASSWORD"
#define MQTT_HOST     "broker.emqx.io"
#define MQTT_PORT     1883
#define DEVICE_ID     "hakimgrow-01"

/* MAC عقدة ESP8266 (ESP-NOW) */
#define NODE_MAC      {0x24,0x0A,0xC4,0x11,0x22,0x33}

/* المسار الأساسي: البورد بيخدم /capture على الشبكة المحلية والموبايل يرفع.
   المسار المباشر (البورد يرفع بنفسه) متقفل ومتحققش منه. */
#define CAPTURE_INTERVAL_MS 60000UL
#define DIRECT_UPLOAD_ENABLED 0
#define FREEIMAGE_KEY "PUT_YOUR_FREEIMAGE_KEY_HERE"

/* Firestore — نفس مشروع التطبيق، مفيش RTDB ومفيش database secret */
#define FB_API_KEY    "YOUR_FIREBASE_WEB_API_KEY"
#define FB_PROJECT_ID "hakimgrow-724ee"
#define FB_EMAIL      "gateway@hakimgrow.local"
#define FB_PASSWORD   "YOUR_GATEWAY_ACCOUNT_PASSWORD"

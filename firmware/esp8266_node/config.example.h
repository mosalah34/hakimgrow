/* config.example.h (node) — انسخه config.h. متحطش أي مفتاح حقيقي في الريبو. */
#pragma once

/* WiFi الافتراضي (لو مفيش provisioning محفوظ في الفلاش) */
#define WIFI_SSID     "YOUR_WIFI_SSID"
#define WIFI_PASSWORD "YOUR_WIFI_PASSWORD"

/* MQTT — نفس الهوست والبورت في التطبيق والجيت واي */
#define MQTT_HOST     "broker.emqx.io"
#define MQTT_PORT     1883

/* معرّف العقدة (نفسه في المواضيع hakimgrow/<id>/...) */
#define DEVICE_ID     "hakimgrow-01"

/* MAC الجيت واي (ESP-NOW). غيّره للي هيطلعلك في السيريال */
#define GATEWAY_MAC   {0x24,0x0A,0xC4,0x11,0x22,0x33}

/* نوع حساس الحرارة: DHT22 أو DHT11 */
#define DHT_TYPE      DHT22

/* مرايا Firestore (نفس مشروع التطبيق) — اختياري لكن شغال افتراضياً */
#define FB_API_KEY    "YOUR_FIREBASE_WEB_API_KEY"
#define FB_PROJECT_ID "hakimgrow-724ee"
#define FB_EMAIL      "node@hakimgrow.local"
#define FB_PASSWORD   "YOUR_NODE_ACCOUNT_PASSWORD"

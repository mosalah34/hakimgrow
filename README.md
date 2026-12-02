# HakimGrow — بيئة زراعية ذكية (IoT Mobile Technology)

مشروع مادة **IoT Mobile Technology**: عقدة ESP8266 بحساسات ومشغلات + جيت واي ESP32-CAM
(ESP-NOW / BLE / MQTT) + تطبيق موبايل Flutter. الموبايل **عقدة** في الشبكة، مش مجرد واجهة:
بيقرا قراءات مباشرة عن طريق BLE لما الإنترنت يقطع، وبينشر حالة الموبايل على topic `phone`.

## المسارات
- الأساسي: `ESP8266 → WiFi/MQTT ← التطبيق`
- الاحتياطي: `ESP8266 → ESP-NOW → ESP32-CAM → BLE → التطبيق`

## الملفات
| المسار | إيه ده |
|---|---|
| `firmware/esp8266_node/` | فيرموير العقدة (حساسات + ريلايات + LCD + MQTT + ESP-NOW) |
| `firmware/gateway_node/` | فيرموير الجيت واي ESP32-CAM (ESP-NOW / BLE NUS / MQTT + كاميرا) |
| `flutter/` | تطبيق Flutter (MQTT + BLE + طابور أوامر) |
| `index.html` + `sim.js` | لوحة ويب + محاكاة فيزيائية شغالة على GitHub Pages |
| `sim/wokwi/` | مشروع Wokwi للمحاكاة الدورية |
| `CONTRACT.md` | مرجع التصميم: الدبابيس، المواضيع، شكل الرسائل، BLE، ESP-NOW |
| `docs/TESTED-AR.md` | إيه اللي اتجرّب فعلاً وإيه اللي لأ |
| `docs/DEMO-AR.md` | سكربت الديمو |

## قبل ما تبني الفيرموير (مهم)
كل سكتش فيه `config.example.h`. انسخه مرة واحدة:

```bash
cd firmware/esp8266_node   && cp config.example.h config.h
cd firmware/gateway_node   && cp config.example.h config.h
```

وبعدين حط الواي فاي والـ MAC ومفتاح imgbb جوه `config.h`. **`config.h` مش مرفوع في الريبو**
(فيه أسرار)، ولو نسيته السكتش بيوقف بخطأ واضح: `config.h is missing - copy config.example.h to config.h`.

## روابط
- المحاكاة الحية: https://mosalah34.github.io/hakimgrow/
- آخر APK: https://github.com/mosalah34/hakimgrow/releases/latest
  (`app-arm64-v8a-release.apk` لأغلب الموبايلات، `app-armeabi-v7a-release.apk` للأقدم)

## ملاحظات صدق
- **Wokwi مبيحاكيش ESP8266 أصلاً** (https://docs.wokwi.com/getting-started/supported-hardware — ESP32/AVR/STM32/RP2040 بس).
  فالمحاكاة بتشغّل **نفس منطق العقدة** على بورد ESP32؛ الفيرموير الحقيقي متجمّع ومختبر الترجمة لهدف `esp8266:esp8266:nodemcuv2`.
- **BLE و ESP-NOW**: كود + ترجمة ناجحة، **ماتجربوش على هاردوير** لحد دلوقتي.
- **QoS**: PubSubClient بينشر **QoS 0** بس؛ الاشتراك و LWT بـ QoS 1.
- حساس الضوء **رقمي (0|1)**، مفيش lux.

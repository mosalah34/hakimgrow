/* =====================================================================
   HakimGrow — محاكاة كاملة للنظام (Digital Twin)
   ---------------------------------------------------------------------
   الفكرة: الصوبة نفسها متحاكاة كنموذج فيزيائي (رطوبة تربة بتقل بالتبخير،
   خزان بيفضى مع المضخة، حرارة بتتأثر بالشمس والمروحة)، ومنطق الجهاز
   (ESP8266) هو نفسه المكتوب في الفيرموير: قراءة كل 3 ثواني، نشر كل 5،
   تحكم تلقائي بحدود، LWT، رسائل retained.

   الاتصال: نفس عقد MQTT بتاع الفيرموير على نفس البروكر، فالموبايل
   (نفس التطبيق) بيقرأ البيانات دي كأنها جاية من جهاز حقيقي، والأوامر
   اللي بتتداس في شاشة التحكم بترجع للمحاكاة عن طريق البروكر.
   لو مفيش إنترنت/بروكر، المحاكاة بتغذي الشاشة محليًا وبتقول كده.
   ===================================================================== */
(function(){
'use strict';

const SIM = {
  on:false, offline:false, speed:600, timer:null, mq:null, mqState:'—',
  log:[], t:0,
  phys:{ soil:58, temp:26.5, hum:62, light:520, tank:74 },
  out:{ pump:false, fan:false, light:false, mode:'AUTO' },
  sun:1, heat:0, targetSoil:null,
  published:0, readCount:0, startedAt:0
};

const IDEAL = () => (window.PLANTS && PLANTS[window.S && S.plant]) || {soil:55, temp:25, hum:65, light:500};
const cl = (v,a,b)=>Math.max(a,Math.min(b,v));
const f1 = v => Math.round(v*10)/10;

/* ---------------------------- واجهة ---------------------------- */
const CSS = `
#v-sim .scene{position:relative;border-radius:20px;overflow:hidden;border:1px solid var(--line);
  background:linear-gradient(180deg,#0a2a1c 0%,#0d3524 42%,#123f2a 100%);height:250px}
#v-sim .sky{position:absolute;inset:0;background:radial-gradient(120px 90px at 78% 18%,rgba(245,182,66,.30),transparent 70%)}
#v-sim .sun{position:absolute;top:16px;left:22px;width:46px;height:46px;border-radius:50%;
  background:radial-gradient(circle,#ffd97a,#f5b642 60%,rgba(245,182,66,0));filter:drop-shadow(0 0 14px rgba(245,182,66,.55))}
#v-sim .gh{position:absolute;inset:44px 16px 12px;border:2px solid rgba(180,230,200,.35);border-radius:10px 10px 4px 4px}
#v-sim .gh:before{content:"";position:absolute;left:50%;top:0;bottom:0;width:2px;background:rgba(180,230,200,.22)}
#v-sim .lamp{position:absolute;top:52px;left:50%;transform:translateX(-50%);width:64px;height:8px;border-radius:4px;
  background:#2b4436;transition:.3s}
#v-sim .lamp.on{background:#ffe08a;box-shadow:0 0 22px rgba(255,224,138,.75)}
#v-sim .pot{position:absolute;bottom:16px;right:26px;width:78px;height:58px;border-radius:8px 8px 14px 14px;
  background:linear-gradient(180deg,#6b4a2f,#4a3320);border:1px solid #7a5637;overflow:hidden}
#v-sim .soil{position:absolute;left:0;right:0;bottom:0;height:70%;background:linear-gradient(180deg,#5b4630,#33251a);
  transition:background .6s}
#v-sim .plant{position:absolute;bottom:64px;right:52px;width:26px;height:52px;transform-origin:bottom center;
  animation:sway 4.5s ease-in-out infinite}
#v-sim .plant span{position:absolute;left:50%;bottom:0;width:4px;height:34px;background:#2f9e63;border-radius:2px;transform:translateX(-50%)}
#v-sim .plant i{position:absolute;width:18px;height:11px;background:#37b273;border-radius:50% 50% 50% 50%/60% 60% 40% 40%}
#v-sim .plant i:nth-child(2){left:-12px;bottom:16px;transform:rotate(-18deg)}
#v-sim .plant i:nth-child(3){right:-12px;bottom:24px;transform:rotate(18deg)}
#v-sim .plant i:nth-child(4){left:50%;bottom:34px;transform:translateX(-50%) rotate(0)}
@keyframes sway{0%,100%{transform:rotate(-3deg)}50%{transform:rotate(3deg)}}
#v-sim .tank{position:absolute;bottom:16px;left:22px;width:56px;height:96px;border:2px solid #9fd3e8;border-radius:8px;
  background:rgba(120,190,220,.08);overflow:hidden}
#v-sim .tank .water{position:absolute;left:0;right:0;bottom:0;background:linear-gradient(180deg,#4aa8ff,#2b7fd6);transition:height .5s}
#v-sim .pump{position:absolute;bottom:16px;left:86px;width:30px;height:30px;border-radius:50%;border:2px solid #6f8a7c;
  display:grid;place-items:center;font-size:11px;color:#9fb8ab;transition:.2s}
#v-sim .pump.on{border-color:var(--green);color:var(--green);box-shadow:0 0 14px rgba(53,208,127,.45);animation:spin 1.1s linear infinite}
@keyframes spin{to{transform:rotate(360deg)}}
#v-sim .fanbox{position:absolute;top:60px;right:20px;width:34px;height:34px;border-radius:50%;border:2px solid #6f8a7c;
  display:grid;place-items:center;color:#9fb8ab;font-size:13px}
#v-sim .fanbox.on{border-color:var(--blue);color:var(--blue);animation:spin 1s linear infinite}
#v-sim .hud{position:absolute;top:12px;right:12px;font-size:11px;color:#cfe9da;background:rgba(4,14,9,.55);
  padding:5px 9px;border-radius:999px;border:1px solid rgba(255,255,255,.10)}
#v-sim .lcd{position:absolute;bottom:16px;left:50%;transform:translateX(-50%);width:150px;background:#0a2a19;
  border:1px solid #2f7a52;border-radius:6px;padding:6px 8px;font-family:ui-monospace,Menlo,monospace;
  font-size:10px;line-height:1.5;color:#7dffb0;direction:ltr;text-align:left;box-shadow:inset 0 0 12px rgba(53,208,127,.15)}
#v-sim .grid5{display:grid;grid-template-columns:repeat(3,1fr);gap:8px;margin-top:10px}
#v-sim .cell{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:9px 10px}
#v-sim .cell b{display:block;font-size:17px;letter-spacing:-.3px}
#v-sim .cell small{color:var(--muted);font-size:11px}
#v-sim .cell .bar{height:5px;border-radius:3px;background:#1b3325;margin-top:6px;overflow:hidden}
#v-sim .cell .bar i{display:block;height:100%;border-radius:3px;background:var(--green)}
#v-sim .scen{display:grid;grid-template-columns:1fr 1fr;gap:8px;margin-top:8px}
#v-sim .scen button{font-size:13px;padding:11px 8px;border-radius:12px;border:1px solid var(--line);
  background:var(--card2);color:var(--txt);font-weight:600}
#v-sim .scen button:active{transform:scale(.98)}
#v-sim .mqlog{list-style:none;margin:8px 0 0;padding:0;font-family:ui-monospace,Menlo,monospace;direction:ltr;
  font-size:10.5px;color:#9fd3b6;max-height:170px;overflow:auto;background:#08150f;border:1px solid var(--line);border-radius:12px}
#v-sim .mqlog li{padding:6px 9px;border-bottom:1px solid #12251b;word-break:break-all}
#v-sim .mqlog li b{color:#7dffb0;font-weight:600}
#v-sim .big{width:100%;margin-top:10px;padding:13px;border-radius:14px;border:0;font-weight:800;font-size:15px;
  background:linear-gradient(145deg,var(--green),var(--green2));color:#04140c}
#v-sim .big.stop{background:linear-gradient(145deg,#f2564d,#b93a34);color:#fff}
#v-sim .seg2{display:flex;gap:6px;margin-top:8px}
#v-sim .seg2 button{flex:1;padding:9px;border-radius:10px;border:1px solid var(--line);background:var(--card);
  color:var(--muted);font-weight:700;font-size:12.5px}
#v-sim .seg2 button.on{background:rgba(53,208,127,.14);border-color:rgba(53,208,127,.4);color:var(--green)}
#v-sim .twin{display:flex;align-items:center;gap:8px;font-size:12px;color:var(--muted);margin-top:8px}
#v-sim .twin .dot2{width:8px;height:8px;border-radius:50%;background:var(--muted)}
#v-sim .twin.ok .dot2{background:var(--green);box-shadow:0 0 0 4px rgba(53,208,127,.15)}
`;

function inject(){
  const st = document.createElement('style'); st.textContent = CSS; document.head.appendChild(st);

  const nav = document.querySelector('nav .nav');
  if(nav && !nav.querySelector('[data-v="v-sim"]')){
    const b = document.createElement('button');
    b.dataset.v = 'v-sim'; b.setAttribute('onclick',"location.hash='sim'");
    b.innerHTML = '<svg viewBox="0 0 24 24"><rect x="3" y="4" width="18" height="13" rx="2"/><path d="M8 21h8M12 17v4"/><path d="M7 11l2.5-2.5L12 11l3-3"/></svg>المحاكاة';
    nav.appendChild(b);
  }

  const main = document.querySelector('main');
  const sec = document.createElement('section');
  sec.className = 'view'; sec.id = 'v-sim';
  sec.innerHTML = `
    <div class="sect"><h2>محاكاة النظام</h2><span id="simPill">متوقفة</span></div>
    <div class="note">الصوبة هنا نموذج فيزيائي حقيقي: الرطوبة بتنشف بالتبخير، والخزان بيفضى لما المضخة تشتغل، والحرارة بتتأثر بالشمس والمروحة. نفس منطق الفيرموير (قراءة كل 3 ث، نشر كل 5 ث، تحكم تلقائي بحدود) ونفس رسائل MQTT — يعني اللي بتشوفه على الشاشة جاي من الجهاز المتحاكي عن طريق البروكر، والأوامر بترجعله.</div>

    <div class="scene">
      <div class="sky"></div><div class="sun" id="simSun"></div>
      <div class="gh"></div>
      <div class="lamp" id="simLamp"></div>
      <div class="fanbox" id="simFan">✳</div>
      <div class="hud" id="simHud">—</div>
      <div class="tank"><div class="water" id="simTank" style="height:74%"></div></div>
      <div class="pump" id="simPump">M</div>
      <div class="pot"><div class="soil" id="simSoil"></div></div>
      <div class="plant"><span></span><i></i><i></i><i></i></div>
      <div class="lcd"><div id="simLcd1">HakimGrow AUTO</div><div id="simLcd2">S:58% T:26C</div></div>
    </div>

    <div class="grid5">
      <div class="cell"><b id="simSoilV">58%</b><small>رطوبة التربة</small><div class="bar"><i id="simSoilB" style="width:58%"></i></div></div>
      <div class="cell"><b id="simTempV">26.5°</b><small>الحرارة</small><div class="bar"><i id="simTempB" style="width:60%;background:var(--amber)"></i></div></div>
      <div class="cell"><b id="simHumV">62%</b><small>الرطوبة</small><div class="bar"><i id="simHumB" style="width:62%;background:var(--blue)"></i></div></div>
      <div class="cell"><b id="simLightV">520</b><small>الإضاءة lux</small><div class="bar"><i id="simLightB" style="width:52%;background:#ffe08a"></i></div></div>
      <div class="cell"><b id="simTankV">74%</b><small>المياه</small><div class="bar"><i id="simTankB" style="width:74%;background:#4aa8ff"></i></div></div>
      <div class="cell"><b id="simDevV">—</b><small>المضخة/المروحة/الإضاءة</small></div>
    </div>

    <div class="sect"><h2>السرعة</h2><span id="simSpeedTxt">×600</span></div>
    <div class="seg2" id="simSpeed">
      <button data-s="1">×1 حقيقي</button>
      <button data-s="60">×60</button>
      <button data-s="600" class="on">×600</button>
    </div>
    <div class="note">×600 يعني كل ثانية عندك = 10 دقايق في الصوبة، فالتربة تنشف وتتسقى وتشوف التنبيه في دقيقة.</div>

    <div class="sect"><h2>مواقف للعرض</h2></div>
    <div class="scen">
      <button onclick="HGSim.scenario('dry')">جفّف التربة</button>
      <button onclick="HGSim.scenario('heat')">موجة حر</button>
      <button onclick="HGSim.scenario('tank')">فرّغ الخزان</button>
      <button onclick="HGSim.scenario('night')">بالليل</button>
      <button onclick="HGSim.scenario('sun')">شمس قوية</button>
      <button onclick="HGSim.scenario('reset')">إعادة ضبط</button>
    </div>

    <div class="sect"><h2>فصل الجهاز</h2></div>
    <button class="btn ghost" id="simFault" onclick="HGSim.toggleOffline()">افصل الجهاز (LWT)</button>
    <div class="note">بيفصل النشر ويبعت last-will على البروكر — التطبيق هيقول "الجهاز فصل" ويطلع تنبيه، زي ما بيحصل لو الكهربا قطعت.</div>

    <div class="sect"><h2>رسائل MQTT</h2><span id="simPub">0</span></div>
    <div class="twin" id="simMq"><span class="dot2"></span><span id="simMqTxt">المحاكاة متوقفة</span></div>
    <ul class="mqlog" id="simLog"><li>—</li></ul>

    <button class="big" id="simBtn" onclick="HGSim.toggle()">شغّل المحاكاة</button>
    <div class="note">نفس الجهاز (dev) اللي في الإعدادات. لو فتحت التطبيق على موبايل تاني بنفس المعرّف هتشوف نفس القراءات.</div>
  `;
  main.appendChild(sec);

  // القسم اتضاف بعد ما boot رسم الصفحة، فلو إحنا على #sim نظهره فورًا
  window.addEventListener('hashchange', ()=>{ try{ if(window.route) route(); }catch(e){} paintAll(); });
  if(location.hash === '#sim'){ try{ if(window.route) route(); }catch(e){} }
}

/* ---------------------------- الفيزياء ---------------------------- */
function step(dt){           // dt = ثواني محاكاة
  const P = SIM.phys, I = IDEAL();
  const tempC = P.temp;

  // الشمس والنهار
  SIM.t = SIM.t + dt;
  const dayPhase = (SIM.t % 86400) / 86400;              // 0..1 يوم كامل
  const daylight = Math.max(0, Math.sin((dayPhase - 0.25) * 2 * Math.PI));
  const sunNow = SIM.sun * (0.25 + 1.55 * daylight);

  // الحرارة: الشمس ترفع، المروحة تنزّل، والوسط بيسحب للجو
  const amb = 21 + 7 * daylight + SIM.heat;
  let tTarget = amb + sunNow * 4.2;
  if(SIM.out.fan) tTarget -= 6.5;
  P.temp += (tTarget - P.temp) * Math.min(1, dt / 900);

  // التبخير: حرارة أعلى + شمس أقوى = نشفان أسرع
  const evap = 0.00042 * (1 + Math.max(0, tempC - 22) / 18) * (0.55 + 0.45 * sunNow);
  P.soil -= evap * dt;

  // المضخة: بتسقي وبتفضي الخزان
  if(SIM.out.pump && P.tank > 0.5){
    P.soil += 0.0016 * dt;
    P.tank -= 0.0011 * dt;
  }
  P.tank = cl(P.tank, 0, 100);
  P.soil = cl(P.soil, 0, 100);

  // الرطوبة الجوية: عكس الحرارة، والمضخة/SIM.heat ترفعها
  const hTarget = 96 - (P.temp - 18) * 2.4 + (SIM.out.pump ? 5 : 0);
  P.hum += (hTarget - P.hum) * Math.min(1, dt / 700);

  // الإضاءة
  let lx = 60 + sunNow * 620;
  if(SIM.out.light) lx += 340;
  P.light += (lx - P.light) * Math.min(1, dt / 240);

  // ------------------- منطق الجهاز (نفس الفيرموير) -------------------
  if(SIM.out.mode === 'AUTO'){
    // مضخة: تربة ناشفة + فيه مياه، بتقف عند الحد المثالي (hysteresis)
    if(P.soil < I.soil - 12 && P.tank > 20) SIM.out.pump = true;
    if(SIM.out.pump && (P.soil >= I.soil - 2 || P.tank <= 15)) SIM.out.pump = false;
    // مروحة
    if(P.temp > I.temp + 5) SIM.out.fan = true;
    if(SIM.out.fan && P.temp < I.temp + 2) SIM.out.fan = false;
    // إضاءة النمو
    SIM.out.light = P.light < I.light * 0.7;
  }
}

/* ---------------------------- النشر ---------------------------- */
function payloadSensors(){
  return {
    soil_moisture: f1(SIM.phys.soil),
    temperature: f1(SIM.phys.temp),
    humidity: Math.round(SIM.phys.hum),
    light: Math.round(SIM.phys.light),
    water_level: Math.round(SIM.phys.tank),
    ts: Date.now()
  };
}
function payloadState(){
  return {pump: SIM.out.pump, fan: SIM.out.fan, light: SIM.out.light, mode: SIM.out.mode, ts: Date.now()};
}

function mqttLog(topic, msg){
  SIM.log.unshift({t:new Date().toLocaleTimeString('en-GB',{hour12:false}), topic, msg});
  SIM.log = SIM.log.slice(0,14);
  const ul = document.getElementById('simLog');
  if(ul) ul.innerHTML = SIM.log.map(l=>`<li><b>${l.topic.split('/').pop()}</b> ${l.msg}</li>`).join('');
}

function publishAll(){
  const sensors = payloadSensors(), state = payloadState();
  // 1) تغذية الشاشة مباشرة (تشتغل حتى بدون إنترنت)
  try{
    if(window.applySensors) applySensors(sensors);
    if(window.applyState) applyState(state);
  }catch(e){}
  // 2) نفس الرسائل على البروكر
  if(SIM.mq && SIM.mq.connected && !SIM.offline){
    SIM.mq.publish(`hakimgrow/${S.dev}/sensors`, JSON.stringify(sensors), {qos:1, retain:true});
    SIM.mq.publish(`hakimgrow/${S.dev}/state`, JSON.stringify(state), {qos:1, retain:true});
    SIM.published++;
    mqttLog(`hakimgrow/${S.dev}/sensors`, JSON.stringify(sensors));
  }
  const p = document.getElementById('simPub'); if(p) p.textContent = SIM.published + ' رسالة';
}

/* ---------------------------- اتصال MQTT للمحاكاة ---------------------------- */
function loadMqtt(){
  return new Promise((res, rej)=>{
    if(window.mqtt) return res();
    const s = document.createElement('script');
    s.src = 'https://unpkg.com/mqtt@5.10.1/dist/mqtt.min.js';
    s.onload = ()=> res(); s.onerror = ()=> rej(new Error('no mqtt'));
    document.head.appendChild(s);
  });
}

async function connect(){
  try{ await loadMqtt(); }catch(e){ SIM.mqState='مفيش مكتبة MQTT — محلي'; paintMq(); return; }
  const broker = (window.S && S.broker) || 'wss://broker.hivemq.com:8884/mqtt';
  const id = 'hgsim-' + Math.random().toString(16).slice(2,9);
  const c = window.mqtt.connect(broker, {
    clientId:id, clean:true, keepalive:20, reconnectPeriod:4000, connectTimeout:8000,
    will:{ topic:`hakimgrow/${S.dev}/status`, payload:'offline', qos:1, retain:true }
  });
  SIM.mq = c;
  c.on('connect', ()=>{
    SIM.mqState = 'متصل بالبروكر';
    c.subscribe(`hakimgrow/${S.dev}/cmd`, {qos:1});
    c.publish(`hakimgrow/${S.dev}/status`, 'online', {qos:1, retain:true});
    mqttLog(`hakimgrow/${S.dev}/status`, 'online');
    publishAll(); paintMq();
    // الشريط فوق لازم يقول الحقيقة: فيه اتصال MQTT شغال فعلاً
    try{
      if(window.setPill) setPill('ok', 'MQTT متصل');
      const tn = document.getElementById('transportNote');
      if(tn) tn.textContent = 'متصل بالبروكر: ' + broker + ' — الجهاز: ' + S.dev + ' (المحاكاة بتبعت عليه)';
    }catch(e){}
  });
  c.on('reconnect', ()=>{ SIM.mqState='بيعيد الاتصال…'; paintMq(); });
  c.on('close', ()=>{ SIM.mqState='انقطع — محلي'; paintMq(); });
  c.on('error', ()=>{ SIM.mqState='خطأ اتصال — محلي'; paintMq(); });
  c.on('message', (t, buf)=>{
    let m; try{ m = JSON.parse(buf.toString()); }catch(e){ return; }
    mqttLog(t, buf.toString().slice(0,90));
    command(m);
  });
}

function command(m){
  if(!m) return;
  if(m.device && m.action){
    const on = m.action === 'ON';
    SIM.out[m.device] = on;
    if(m.device === 'pump' && on) SIM.out.mode = SIM.out.mode; // المضخة اليدوية بتحتاج وضع يدوي
    if(SIM.out.mode === 'AUTO') SIM.out.mode = 'MANUAL';
    if(SIM.mq && SIM.mq.connected){
      SIM.mq.publish(`hakimgrow/${S.dev}/ack`, JSON.stringify({device:m.device, action:m.action, by:'sim'}), {qos:1});
    }
    paintAll();
  }
  if(m.set === 'mode' && (m.value === 'AUTO' || m.value === 'MANUAL')){ SIM.out.mode = m.value; paintAll(); }
  if(m.set === 'capture'){ snap(); }
  if(m.req){ publishAll(); }
}

/* ---------------------------- لقطة الكاميرا ---------------------------- */
function snap(){
  try{
    const c = document.createElement('canvas'); c.width = 480; c.height = 340;
    const g = c.getContext('2d');
    const sky = g.createLinearGradient(0,0,0,340); sky.addColorStop(0,'#0b2a1c'); sky.addColorStop(1,'#123f2a');
    g.fillStyle = sky; g.fillRect(0,0,480,340);
    // نبات
    g.strokeStyle = '#2f9e63'; g.lineWidth = 8; g.beginPath(); g.moveTo(240,300); g.lineTo(240,150); g.stroke();
    for(let i=0;i<6;i++){
      const a = -Math.PI/2 + (i-2.5)*0.5, r = 60 + (i%2)*22;
      g.fillStyle = i%2 ? '#37b273' : '#2f9e63';
      g.beginPath(); g.ellipse(240+Math.cos(a)*r, 150+Math.sin(a)*r, 34, 20, a, 0, Math.PI*2); g.fill();
    }
    g.fillStyle = '#6b4a2f'; g.fillRect(196,300,88,34);
    // بيانات
    g.fillStyle = 'rgba(0,0,0,.55)'; g.fillRect(0,0,480,34);
    g.fillStyle = '#7dffb0'; g.font = '16px monospace'; g.textAlign = 'left';
    g.fillText(`ESP32-CAM  S:${f1(SIM.phys.soil)}%  T:${f1(SIM.phys.temp)}C  ${new Date().toLocaleTimeString('en-GB',{hour12:false})}`, 10, 23);
    const url = c.toDataURL('image/jpeg', 0.7);
    const img = document.getElementById('camShot');
    if(img){ img.src = url; }
    const ct = document.getElementById('camTime'); if(ct) ct.textContent = new Date().toLocaleTimeString('ar-EG',{hour:'2-digit',minute:'2-digit',second:'2-digit'});
    const gal = JSON.parse(localStorage.getItem('hg_gallery') || '[]');
    gal.unshift(url); localStorage.setItem('hg_gallery', JSON.stringify(gal.slice(0,12)));
    if(window.renderGallery) renderGallery();
    mqttLog(`hakimgrow/${S.dev}/image`, 'frame (simulated camera)');
  }catch(e){}
}

/* ---------------------------- الرسم ---------------------------- */
function paintMq(){
  const el = document.getElementById('simMq');
  const txt = document.getElementById('simMqTxt');
  if(el) el.classList.toggle('ok', /متصل/.test(SIM.mqState));
  if(txt) txt.textContent = 'MQTT: ' + SIM.mqState;
}

function paintAll(){
  const P = SIM.phys, I = IDEAL();
  const set = (id, v)=>{ const e = document.getElementById(id); if(e) e.textContent = v; };
  const bar = (id, pct, color)=>{ const e = document.getElementById(id); if(e){ e.style.width = cl(pct,2,100) + '%'; if(color) e.style.background = color; } };

  set('simSoilV', Math.round(P.soil) + '%');   bar('simSoilB', P.soil, P.soil < I.soil-12 ? 'var(--red)' : P.soil < I.soil-6 ? 'var(--amber)' : 'var(--green)');
  set('simTempV', f1(P.temp) + '°');           bar('simTempB', (P.temp/50)*100, P.temp > I.temp+5 ? 'var(--red)' : 'var(--amber)');
  set('simHumV', Math.round(P.hum) + '%');     bar('simHumB', P.hum, 'var(--blue)');
  set('simLightV', Math.round(P.light));       bar('simLightB', (P.light/1200)*100, '#ffe08a');
  set('simTankV', Math.round(P.tank) + '%');   bar('simTankB', P.tank, P.tank < 20 ? 'var(--red)' : '#4aa8ff');
  set('simDevV', [SIM.out.pump?'مضخة':'', SIM.out.fan?'مروحة':'', SIM.out.light?'إضاءة':''].filter(Boolean).join(' ') || 'كلهم مقفولين');

  const soil = document.getElementById('simSoil');
  if(soil){
    const dry = cl(P.soil/100, 0, 1);
    soil.style.background = `linear-gradient(180deg, rgb(${Math.round(120-40*dry)},${Math.round(95-30*dry)},${Math.round(64-20*dry)}), #33251a)`;
  }
  const tank = document.getElementById('simTank'); if(tank) tank.style.height = cl(P.tank,1,100) + '%';
  const pump = document.getElementById('simPump'); if(pump) pump.classList.toggle('on', SIM.out.pump && P.tank > 0.5);
  const fan = document.getElementById('simFan'); if(fan) fan.classList.toggle('on', SIM.out.fan);
  const lamp = document.getElementById('simLamp'); if(lamp) lamp.classList.toggle('on', SIM.out.light);
  const sunEl = document.getElementById('simSun'); if(sunEl) sunEl.style.opacity = String(cl(SIM.sun * (0.35 + (P.light/900)), 0.15, 1));
  const hud = document.getElementById('simHud');
  if(hud) hud.textContent = (SIM.offline ? 'الجهاز مفصول' : 'يعمل') + ' · ×' + SIM.speed + ' · ' + SIM.out.mode;
  const l1 = document.getElementById('simLcd1'), l2 = document.getElementById('simLcd2');
  if(l1) l1.textContent = 'HakimGrow ' + SIM.out.mode;
  if(l2) l2.textContent = `S:${Math.round(P.soil)}% T:${Math.round(P.temp)}C W:${Math.round(P.tank)}%`;
  const pill = document.getElementById('simPill');
  if(pill) pill.textContent = SIM.on ? (SIM.offline ? 'مفصول' : 'شغالة') : 'متوقفة';
  const btn = document.getElementById('simBtn');
  if(btn){ btn.textContent = SIM.on ? 'أوقف المحاكاة' : 'شغّل المحاكاة'; btn.classList.toggle('stop', SIM.on); }
  const f = document.getElementById('simFault');
  if(f) f.textContent = SIM.offline ? 'وصّل الجهاز تاني' : 'افصل الجهاز (LWT)';
  document.querySelectorAll('#simSpeed button').forEach(b=> b.classList.toggle('on', Number(b.dataset.s) === SIM.speed));
  set('simSpeedTxt', '×' + SIM.speed);
  paintMq();
}

/* ---------------------------- التشغيل ---------------------------- */
const TICK = 250;  // ms حقيقية

function loop(){
  const dt = (TICK/1000) * SIM.speed;
  if(!SIM.offline){
    step(dt);
    SIM.readCount++;
    // نشر كل 5 ثواني حقيقية (نفس إيقاع الفيرموير)
    if(Date.now() - (SIM.lastPub||0) >= 5000){ SIM.lastPub = Date.now(); publishAll(); }
    // تحديث الشاشة كل ربع ثانية
    paintAll();
  } else {
    paintAll();
  }
}

function start(){
  if(SIM.on) return;
  SIM.on = true;
  if(!SIM.startedAt) SIM.startedAt = Date.now();
  if(!SIM.timer) SIM.timer = setInterval(loop, TICK);
  connect();
  publishAll();
  paintAll();
  // وصّل التطبيق نفسه على البروكر (نفس الاتصال اللي المحاكاة بتستخدمه)
  try{
    if(window.S && S.transport !== 'mqtt'){ S.transport = 'mqtt'; try{ localStorage.setItem('hg_transport', JSON.stringify('mqtt')); }catch(e){} }
    if(window.paintTransport) paintTransport();
  }catch(e){}
  loadMqtt().then(()=>{
    try{ if(window.S && !S.connected && window.connectMqtt) connectMqtt(); }catch(e){}
  });
  try{ if(window.toast) toast('المحاكاة اشتغلت — ×' + SIM.speed); }catch(e){}
}

function stop(){
  SIM.on = false;
  if(SIM.timer){ clearInterval(SIM.timer); SIM.timer = null; }
  if(SIM.mq && SIM.mq.connected){
    SIM.mq.publish(`hakimgrow/${S.dev}/status`, 'offline', {qos:1, retain:true});
  }
  paintAll();
}

window.HGSim = {
  start, stop,
  toggle(){ SIM.on ? stop() : start(); },
  scenario(k){
    const P = SIM.phys;
    if(k === 'dry'){ P.soil = 22; SIM.sun = 1.2; }
    if(k === 'heat'){ SIM.heat = 8; }
    if(k === 'tank'){ P.tank = 4; }
    if(k === 'night'){ SIM.sun = 0.15; P.light = 40; }
    if(k === 'sun'){ SIM.sun = 1.7; SIM.heat = 0; }
    if(k === 'reset'){ P.soil = 58; P.temp = 26.5; P.hum = 62; P.light = 520; P.tank = 74; SIM.sun = 1; SIM.heat = 0; SIM.out.mode = 'AUTO'; SIM.offline = false; }
    if(!SIM.on) start(); else { publishAll(); paintAll(); }
    try{ if(window.toast) toast('الموقف: ' + k); }catch(e){}
  },
  toggleOffline(){
    SIM.offline = !SIM.offline;
    if(SIM.mq && SIM.mq.connected){
      SIM.mq.publish(`hakimgrow/${S.dev}/status`, SIM.offline ? 'offline' : 'online', {qos:1, retain:true});
      mqttLog(`hakimgrow/${S.dev}/status`, SIM.offline ? 'offline (LWT)' : 'online');
    }
    try{ if(window.applyState) applyState({}); }catch(e){}
    if(SIM.offline && window.S){ S.online = false; if(window.paint) paint(); }
    paintAll();
  },
  setSpeed(s){ SIM.speed = Number(s) || 600; paintAll(); },
  snap,
  state: SIM
};

/* ---------------------------- الإقلاع ---------------------------- */
function boot(){
  inject();
  document.querySelectorAll('#simSpeed button').forEach(b=>{
    b.addEventListener('click', ()=> window.HGSim.setSpeed(b.dataset.s));
  });
  // أوامر شاشة التحكم توصل للمحاكاة حتى لو التطبيق مش متصل
  try{
    const _send = window.sendCmd;
    window.sendCmd = function(device, on){
      const r = _send ? _send.apply(this, arguments) : undefined;
      if(SIM.on) command({device, action: on ? 'ON' : 'OFF'});
      return r;
    };
    const _mode = window.setMode;
    window.setMode = function(m){
      const r = _mode ? _mode.apply(this, arguments) : undefined;
      if(SIM.on) command({set:'mode', value:m});
      return r;
    };
    const _cap = window.captureNow;
    window.captureNow = function(){
      const r = _cap ? _cap.apply(this, arguments) : undefined;
      if(SIM.on) snap();
      return r;
    };
  }catch(e){}

  paintAll();
  // تشغيل تلقائي (يتوقف بـ ?sim=0)
  const q = new URLSearchParams(location.search);
  if(q.get('sim') !== '0') setTimeout(start, 900);
}

if(document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot);
else boot();
})();

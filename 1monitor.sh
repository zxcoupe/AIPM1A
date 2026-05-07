#!/bin/bash

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

# Настройки
OLLAMA_TARGET="http://192.168.0.93:11435"
PROXY_PORT=8000
WEB_PORT=8001
VENV_DIR="$HOME/final_working_venv"
PROXY_SCRIPT="$HOME/final_working_proxy.py"
WEB_SCRIPT="$HOME/final_working_web.py"

# IP сервера
SERVER_IP=$(hostname -I | awk '{print $1}')
[ -z "$SERVER_IP" ] && SERVER_IP=$(ip route get 1 | awk '{print $7;exit}')
[ -z "$SERVER_IP" ] && SERVER_IP="127.0.0.1"
echo -e "${GREEN}IP сервера: $SERVER_IP${NC}"

# Очистка портов
echo -e "${YELLOW}Останавливаем процессы на портах $PROXY_PORT и $WEB_PORT...${NC}"
sudo fuser -k $PROXY_PORT/tcp $WEB_PORT/tcp 2>/dev/null || true
sleep 2

# Подготовка окружения
if [ ! -d "$VENV_DIR" ]; then
    python3 -m venv "$VENV_DIR"
fi
source "$VENV_DIR/bin/activate"
pip install --upgrade pip >/dev/null 2>&1
pip install aiohttp fastapi uvicorn httpx >/dev/null 2>&1

# ----- Прокси (слушает localhost:8000) -----
cat > "$PROXY_SCRIPT" << 'EOF'
import asyncio, time, json
from collections import deque
from contextlib import asynccontextmanager
from fastapi import FastAPI, Request, Response
from fastapi.responses import JSONResponse
from aiohttp import ClientSession, ClientError
import uvicorn, os

OLLAMA_TARGET = os.environ.get("OLLAMA_TARGET", "http://192.168.0.92:11434")
PROXY_PORT = int(os.environ.get("PROXY_PORT", "8000"))
MAX_LOG = 50

logs = deque(maxlen=MAX_LOG)
last_complexity = {}
session = None

def complexity(prompt, resp):
    tokens = resp.get("eval_count", 0) + resp.get("prompt_eval_count", 0)
    if tokens == 0:
        tokens = len(prompt) // 4
    return min(100, int(tokens / 4096 * 100))

@asynccontextmanager
async def lifespan(app):
    global session
    session = ClientSession()
    print(f"✅ Прокси запущен на порту {PROXY_PORT} → {OLLAMA_TARGET}", flush=True)
    yield
    await session.close()

app = FastAPI(lifespan=lifespan)

@app.get("/logs")
async def get_logs():
    return list(logs)

@app.get("/metrics")
async def get_metrics():
    return {
        "last_complexity": last_complexity,
        "total_requests": len(logs),
        "active_ips": list(set(l["ip"] for l in logs))
    }

@app.api_route("/{path:path}", methods=["GET","POST","PUT","DELETE"])
async def proxy(request: Request, path: str):
    # Реальный IP клиента из заголовка X-Forwarded-For, если есть
    real_ip = request.headers.get("X-Forwarded-For", request.client.host)
    prompt = ""
    if request.method == "POST" and path == "api/generate":
        try:
            body = await request.json()
            prompt = body.get("prompt", "") or str(body)
        except: pass

    url = f"{OLLAMA_TARGET}/{path}"
    headers = {k:v for k,v in request.headers.items() if k.lower() not in ["host","content-length"]}
    data = await request.body()
    try:
        start = time.time()
        async with session.request(method=request.method, url=url, headers=headers, data=data, timeout=60) as r:
            body = await r.read()
            dur_ms = (time.time() - start) * 1000
            if request.method == "POST" and path == "api/generate":
                try:
                    j = json.loads(body)
                    comp = complexity(prompt, j)
                    logs.append({
                        "timestamp": time.time(), "ip": real_ip,
                        "prompt": prompt,
                        "complexity": comp,
                        "duration_ms": round(dur_ms, 1),
                        "tokens": j.get("eval_count",0) + j.get("prompt_eval_count",0)
                    })
                    last_complexity[real_ip] = comp
                except: pass
            return Response(content=body, status_code=r.status, headers=dict(r.headers))
    except ClientError:
        return JSONResponse(502, {"error": "Ollama недоступен"})

if __name__ == "__main__":
    uvicorn.run(app, host="127.0.0.1", port=PROXY_PORT)
EOF

# ----- Веб-сервер (порт 8001, проксирует API-запросы к прокси) -----
cat > "$WEB_SCRIPT" << 'EOF'
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse
import httpx
import uvicorn, os

WEB_PORT = int(os.environ.get("WEB_PORT", "8001"))
PROXY_URL = "http://localhost:8000"
SERVER_IP = os.environ.get("SERVER_IP", "127.0.0.1")

app = FastAPI()
from fastapi.middleware.cors import CORSMiddleware
app.add_middleware(CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"])

async def _proxy(request: Request, path: str):
    client_ip = request.client.host
    headers = dict(request.headers)
    headers["X-Forwarded-For"] = client_ip
    body = await request.body()
    async with httpx.AsyncClient(timeout=120.0) as client:
        resp = await client.request(
            method=request.method,
            url=f"{PROXY_URL}/{path}",
            headers=headers,
            content=body
        )
        return JSONResponse(content=resp.json(), status_code=resp.status_code)

@app.post("/api/generate")
async def proxy_generate(request: Request):
    return await _proxy(request, "api/generate")

@app.get("/api/show")
async def proxy_show(request: Request):
    return await _proxy(request, "api/show")

@app.get("/logs")
async def proxy_logs(request: Request):
    return await _proxy(request, "logs")

@app.get("/metrics")
async def proxy_metrics(request: Request):
    return await _proxy(request, "metrics")

# HTML (3D-сцена, полностью рабочая)
HTML = """<!DOCTYPE html>
<html lang="ru">
<head>
    <meta charset="UTF-8">
    <title>AI 3D Monitor – Working</title>
    <style>
        body { margin:0; overflow:hidden; font-family:monospace; }
        #panel { position:absolute; top:20px; left:20px; width:320px; background:#000c; color:#0f0; border:2px solid #0f0; border-radius:8px; padding:8px 10px; z-index:20; backdrop-filter:blur(4px); max-height:60%; overflow-y:auto; }
        #panel h3 { margin:5px 0; font-size:14px; text-align:center; border-bottom:1px solid #0f0; }
        .form-group { margin-bottom:6px; }
        label { font-size:11px; }
        input, textarea, select { width:100%; background:#111; color:#0f0; border:1px solid #0f0; padding:4px; border-radius:4px; font-size:11px; }
        button { background:#0f0; color:black; border:none; padding:4px 8px; cursor:pointer; border-radius:4px; margin-right:4px; margin-top:4px; font-size:11px; }
        .quick-group { margin-top:8px; border-top:1px solid #0f0; padding-top:6px; }
        #response-area { background:#111; border:1px solid #0f0; border-radius:4px; padding:4px; height:140px; overflow-y:auto; font-size:10px; white-space:pre-wrap; margin-top:6px; }
        #log-panel { position:absolute; top:20px; right:20px; width:280px; max-height:75%; background:#000c; border:2px solid #0f0; border-radius:8px; padding:8px; overflow-y:auto; font-size:10px; z-index:10; }
        #log-panel h3 { margin:0 0 8px 0; font-size:12px; text-align:center; border-bottom:1px solid #0f0; }
        .log-entry { border-bottom:1px solid #333; margin-bottom:6px; padding-bottom:4px; }
        .log-ip { color:#fa6; font-weight:bold; }
        .log-prompt { color:#ccc; font-size:9px; margin-top:2px; word-break:break-all; }
        .log-complexity { color:#f66; }
        .log-time { color:#888; font-size:9px; float:right; }
        #stats-bar { position:absolute; bottom:20px; left:20px; background:#000c; color:#0f0; padding:4px 8px; border-radius:8px; font-size:10px; border:1px solid #0f0; }
        #flash { position:fixed; top:0; left:0; width:100%; height:100%; background:white; pointer-events:none; opacity:0; transition:0.1s; z-index:999; }
        #enable-sound-btn { position:fixed; bottom:20px; right:20px; background:#0f0; color:black; border:none; padding:6px 12px; cursor:pointer; border-radius:4px; }
    </style>
</head>
<body>
<div id="flash"></div>
<div id="panel">
    <h3>🎛️ Monitor (Proxy через Web)</h3>
    <div class="form-group"><label>Model:</label><input type="text" id="model" value="qwen3-coder:30b"></div>
    <div><label>Temp:</label><input type="number" id="temperature" step="0.1" value="0.7" style="width:60px"> <label>Max tokens:</label><input type="number" id="max_tokens" value="1024" style="width:80px"></div>
    <div class="form-group"><label>Prompt:</label><textarea id="prompt" rows="2"></textarea></div>
    <button id="send-btn">🚀 Send</button>
    <div class="quick-group"><h4>🔧 Tests</h4>
        <button class="quick" data-prompt="Just say OK">Ping</button>
        <button class="quick" data-prompt="model_info">Info</button>
        <button class="quick" data-prompt="robots">12 robots</button>
        <button class="quick" data-prompt="essay">Essay 2k</button>
        <button class="quick" data-prompt="math">Math</button>
        <button class="quick" data-type="load5">Load5</button>
    </div>
    <div id="response-area">(ready)</div>
</div>
<div id="log-panel"><h3>📡 LIVE REQUESTS</h3><div id="log-container">Waiting...</div></div>
<div id="stats-bar"><span id="req-count">0</span> req | IPs: <span id="active-ips">0</span></div>
<button id="enable-sound-btn">🔊 Enable Sound</button>

<script type="importmap">{"imports":{"three":"https://unpkg.com/three@0.128.0/build/three.module.js"}}</script>
<script type="module">
import * as THREE from 'three';
import { OrbitControls } from 'https://unpkg.com/three@0.128.0/examples/jsm/controls/OrbitControls.js';
import { CSS2DRenderer, CSS2DObject } from 'https://unpkg.com/three@0.128.0/examples/jsm/renderers/CSS2DRenderer.js';

const API_BASE = ""; // относительно текущего хоста

// 3D сцена
const scene = new THREE.Scene();
scene.background = new THREE.Color(0x050b1a);
scene.fog = new THREE.FogExp2(0x050b1a, 0.008);
const camera = new THREE.PerspectiveCamera(45, window.innerWidth / window.innerHeight, 0.1, 1000);
camera.position.set(5, 4, 6);
const renderer = new THREE.WebGLRenderer({ antialias: true });
renderer.setSize(window.innerWidth, window.innerHeight);
renderer.shadowMap.enabled = true;
document.body.appendChild(renderer.domElement);
const labelRenderer = new CSS2DRenderer();
labelRenderer.setSize(window.innerWidth, window.innerHeight);
labelRenderer.domElement.style.position = 'absolute';
labelRenderer.domElement.style.top = '0px';
labelRenderer.domElement.style.left = '0px';
labelRenderer.domElement.style.pointerEvents = 'none';
document.body.appendChild(labelRenderer.domElement);
const controls = new OrbitControls(camera, renderer.domElement);
controls.enableDamping = true;
controls.target.set(0, 0, 0);

const ambient = new THREE.AmbientLight(0x404060, 0.6);
scene.add(ambient);
const mainLight = new THREE.DirectionalLight(0xffffff, 1.2);
mainLight.position.set(3, 5, 2);
mainLight.castShadow = true;
scene.add(mainLight);
const backLight = new THREE.PointLight(0x88aaff, 0.5);
backLight.position.set(-2, 1, -3);
scene.add(backLight);

const cubeGeo = new THREE.BoxGeometry(1.2, 1.2, 1.2);
const cubeMat = new THREE.MeshStandardMaterial({ color: 0x33aaff, metalness: 0.8, roughness: 0.2 });
const serverCube = new THREE.Mesh(cubeGeo, cubeMat);
serverCube.castShadow = true;
scene.add(serverCube);
const ringGeo = new THREE.TorusGeometry(0.9, 0.05, 32, 100);
const ringMat = new THREE.MeshStandardMaterial({ color: 0x33aaff });
const ring = new THREE.Mesh(ringGeo, ringMat);
ring.rotation.x = Math.PI / 2;
serverCube.add(ring);
const grid = new THREE.GridHelper(12, 20, 0x88aaff, 0x335588);
grid.position.y = -0.8;
scene.add(grid);

const starGeo = new THREE.BufferGeometry();
const starCount = 1500;
const starPos = new Float32Array(starCount * 3);
for (let i = 0; i < starCount; i++) {
    starPos[i*3] = (Math.random() - 0.5) * 2000;
    starPos[i*3+1] = (Math.random() - 0.5) * 1000;
    starPos[i*3+2] = (Math.random() - 0.5) * 500 - 200;
}
starGeo.setAttribute('position', new THREE.BufferAttribute(starPos, 3));
const stars = new THREE.Points(starGeo, new THREE.PointsMaterial({ color: 0xffffff, size: 0.3 }));
scene.add(stars);

const clients = new Map();
let previousIps = new Set();

function pos(i, t) {
    const angle = (i / t) * Math.PI * 2;
    const radius = 2.8;
    return new THREE.Vector3(Math.cos(angle) * radius, Math.sin(angle) * radius * 0.6, Math.sin(angle) * radius * 0.8);
}
function createLightning(s, e, int) {
    const points = [], steps = 12;
    for (let i = 0; i <= steps; i++) {
        const t = i / steps;
        let x = s.x*(1-t)+e.x*t, y = s.y*(1-t)+e.y*t, z = s.z*(1-t)+e.z*t;
        if (i>0 && i<steps) {
            const off = (Math.random()-0.5)*0.3*(1-Math.abs(t-0.5)*2)*int;
            x += off; y += off; z += off;
        }
        points.push(new THREE.Vector3(x, y, z));
    }
    return new THREE.Line(new THREE.BufferGeometry().setFromPoints(points), new THREE.LineBasicMaterial({ color: 0xffaa66 }));
}
function updateLightning(line, s, e, int) {
    const points = [], steps = 12;
    for (let i = 0; i <= steps; i++) {
        const t = i / steps;
        let x = s.x*(1-t)+e.x*t, y = s.y*(1-t)+e.y*t, z = s.z*(1-t)+e.z*t;
        if (i>0 && i<steps) {
            const off = (Math.random()-0.5)*0.3*(1-Math.abs(t-0.5)*2)*int;
            x += off; y += off; z += off;
        }
        points.push(new THREE.Vector3(x, y, z));
    }
    const newGeo = new THREE.BufferGeometry().setFromPoints(points);
    line.geometry.dispose();
    line.geometry = newGeo;
}
function makeLabel(ip) {
    const div = document.createElement('div');
    div.textContent = ip;
    div.style.cssText = 'color:#ffaa66; font-size:10px; background:rgba(0,0,0,0.7); padding:2px 5px; border-radius:10px; border:1px solid #ffaa66; white-space:nowrap;';
    return new CSS2DObject(div);
}
function autoScroll() { const p = document.getElementById('log-panel'); if (p) p.scrollTop = p.scrollHeight; }

let audioCtx = null;
let soundEnabled = false;
document.getElementById('enable-sound-btn').onclick = () => {
    if (!audioCtx) audioCtx = new (window.AudioContext || window.webkitAudioContext)();
    if (audioCtx.state === 'suspended') audioCtx.resume();
    soundEnabled = true;
    document.getElementById('enable-sound-btn').style.display = 'none';
    playSound();
};
function playSound() {
    if (!soundEnabled || !audioCtx) return;
    const now = audioCtx.currentTime;
    const osc = audioCtx.createOscillator();
    const gain = audioCtx.createGain();
    osc.connect(gain); gain.connect(audioCtx.destination);
    osc.frequency.value = 180;
    gain.gain.setValueAtTime(0.5, now);
    gain.gain.exponentialRampToValueAtTime(0.0001, now + 0.4);
    osc.start(); osc.stop(now + 0.4);
    const bufSize = 4096;
    const noise = audioCtx.createBufferSource();
    const buffer = audioCtx.createBuffer(1, bufSize, audioCtx.sampleRate);
    const data = buffer.getChannelData(0);
    for (let i = 0; i < bufSize; i++) data[i] = Math.random() * 2 - 1;
    noise.buffer = buffer;
    const noiseGain = audioCtx.createGain();
    noise.connect(noiseGain); noiseGain.connect(audioCtx.destination);
    noiseGain.gain.setValueAtTime(0.4, now);
    noiseGain.gain.exponentialRampToValueAtTime(0.0001, now + 0.3);
    noise.start(now); noise.stop(now + 0.3);
}
function flash() { const d = document.getElementById('flash'); d.style.opacity = '0.8'; setTimeout(() => d.style.opacity = '0', 150); }

async function refresh() {
    try {
        const logsRes = await fetch('/logs');
        if (!logsRes.ok) throw new Error(`HTTP ${logsRes.status}`);
        const logs = await logsRes.json();
        const metricsRes = await fetch('/metrics');
        const metrics = await metricsRes.json();
        const container = document.getElementById('log-container');
        if (logs.length === 0) container.innerHTML = '<div>Нет запросов.</div>';
        else {
            container.innerHTML = logs.map(log => `
                <div class="log-entry">
                    <div><span class="log-ip">${log.ip}</span> <span class="log-time">${new Date(log.timestamp*1000).toLocaleTimeString()}</span></div>
                    <div class="log-prompt">${log.prompt.replace(/</g,'&lt;').replace(/>/g,'&gt;')}</div>
                    <div>⚡ <span class="log-complexity">${log.complexity}%</span> (${log.duration_ms}ms, ${log.tokens} токенов)</div>
                </div>
            `).join('');
            autoScroll();
        }
        document.getElementById('req-count').innerText = logs.length;
        document.getElementById('active-ips').innerText = metrics.active_ips.length;
        const currentIps = new Set(logs.map(l => l.ip));
        const newIps = [...currentIps].filter(ip => !previousIps.has(ip));
        if (newIps.length) { flash(); playSound(); }
        previousIps = currentIps;
        const uniqueIps = [...currentIps];
        for (let [ip, obj] of clients) if (!uniqueIps.includes(ip)) { scene.remove(obj.sphere); scene.remove(obj.line); scene.remove(obj.label); obj.sphere.material.dispose(); obj.line.geometry.dispose(); clients.delete(ip); }
        uniqueIps.forEach((ip, idx) => {
            const comp = metrics.last_complexity[ip] || 0;
            const p = pos(idx, uniqueIps.length);
            if (!clients.has(ip)) {
                const sphere = new THREE.Mesh(new THREE.SphereGeometry(0.22, 32, 32), new THREE.MeshStandardMaterial({ color: 0xff8844, emissive: 0x442200 }));
                sphere.position.copy(p); scene.add(sphere);
                const line = createLightning(p, serverCube.position, comp / 100);
                scene.add(line);
                const label = makeLabel(ip); label.position.copy(p); label.position.y += 0.35;
                scene.add(label);
                clients.set(ip, { sphere, line, label, complexity: comp });
            } else {
                const client = clients.get(ip);
                client.sphere.position.lerp(p, 0.1);
                client.label.position.lerp(p.clone().add(new THREE.Vector3(0, 0.35, 0)), 0.1);
                client.complexity = comp;
                const intensity = comp / 100;
                const hue = 0.33 * (1 - intensity);
                client.sphere.material.color.setHSL(hue, 1, 0.6);
                client.sphere.material.emissiveIntensity = intensity * 0.8;
                updateLightning(client.line, client.sphere.position, serverCube.position, intensity);
            }
        });
        let total = 0; for (let c of clients.values()) total += c.complexity;
        const avg = clients.size ? total / clients.size : 0;
        const emit = 0.1 + (avg / 100) * 0.8;
        serverCube.material.emissiveIntensity = emit;
        ring.material.emissiveIntensity = emit * 1.5;
    } catch (e) {
        console.error(e);
        document.getElementById('log-container').innerHTML = `<div style="color:#f66;">❌ Ошибка: ${e.message}</div>`;
    }
}

async function send(model, prompt, temp, max_t) {
    const respDiv = document.getElementById('response-area');
    respDiv.innerText = '⏳ Отправка...';
    try {
        const r = await fetch('/api/generate', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ model, prompt, stream: false, options: { temperature: parseFloat(temp), num_predict: parseInt(max_t) } })
        });
        if (!r.ok) throw new Error(`HTTP ${r.status}`);
        const data = await r.json();
        respDiv.innerText = JSON.stringify(data, null, 2);
    } catch (err) {
        respDiv.innerText = '❌ ' + err.message;
    }
}
async function modelInfo() {
    const respDiv = document.getElementById('response-area');
    respDiv.innerText = '⏳ Информация...';
    try {
        const r = await fetch('/api/show');
        if (!r.ok) throw new Error(`HTTP ${r.status}`);
        const data = await r.json();
        respDiv.innerText = JSON.stringify(data, null, 2);
    } catch (err) {
        respDiv.innerText = '❌ ' + err.message;
    }
}
async function load5() {
    const respDiv = document.getElementById('response-area');
    respDiv.innerText = '🚦 Тест нагрузки...';
    const times = [];
    const model = document.getElementById('model').value;
    for (let i = 0; i < 5; i++) {
        const start = performance.now();
        await fetch('/api/generate', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ model, prompt: "Just say OK", stream: false })
        });
        times.push(performance.now() - start);
        await new Promise(r => setTimeout(r, 200));
    }
    const avg = times.reduce((a, b) => a + b, 0) / times.length;
    respDiv.innerText = `Load 5: avg ${avg.toFixed(1)} ms, min ${Math.min(...times).toFixed(1)}, max ${Math.max(...times).toFixed(1)}`;
}

document.getElementById('send-btn').onclick = () => {
    const model = document.getElementById('model').value;
    const prompt = document.getElementById('prompt').value;
    if (prompt.trim()) send(model, prompt, document.getElementById('temperature').value, document.getElementById('max_tokens').value);
};
document.querySelectorAll('.quick').forEach(btn => {
    btn.onclick = () => {
        const type = btn.getAttribute('data-type');
        const p = btn.getAttribute('data-prompt');
        const model = document.getElementById('model').value;
        const temp = document.getElementById('temperature').value;
        const max_t = document.getElementById('max_tokens').value;
        if (type === 'load5') load5();
        else if (p === 'model_info') modelInfo();
        else if (p === 'robots') send(model, "Generate 12 random robot parameter sets in a JSON list. Each robot: hue (0-360), body_scale (three floats 0.5-1.5), head_radius (0.3-0.7), arm_len (0.5-1.1), leg_len (0.4-0.9), has_gun (bool). Output ONLY valid JSON list.", temp, max_t);
        else if (p === 'essay') send(model, "Write a detailed essay of about 2000 tokens on the impact of artificial intelligence on modern society.", temp, 2000);
        else if (p === 'math') send(model, "Calculate factorial of 30 and sum of all prime numbers up to 1000. Show step by step reasoning, then output the final numbers.", temp, max_t);
        else if (p) send(model, p, temp, max_t);
    };
});

let angle = 0;
function animate() {
    requestAnimationFrame(animate);
    angle += 0.02;
    ring.rotation.z = angle * 0.5;
    ring.rotation.y = angle * 0.3;
    controls.update();
    renderer.render(scene, camera);
    labelRenderer.render(scene, camera);
}
animate();
setInterval(refresh, 1500);
refresh();
window.addEventListener('resize', () => {
    camera.aspect = window.innerWidth / window.innerHeight;
    camera.updateProjectionMatrix();
    renderer.setSize(window.innerWidth, window.innerHeight);
    labelRenderer.setSize(window.innerWidth, window.innerHeight);
});
</script>
</body>
</html>"""

@app.get("/")
async def root():
    return HTMLResponse(content=HTML, media_type="text/html")

if __name__ == "__main__":
    uvicorn.run(app, host="0.0.0.0", port=WEB_PORT)
EOF

# Запуск
export OLLAMA_TARGET="$OLLAMA_TARGET"
export PROXY_PORT="$PROXY_PORT"
export WEB_PORT="$WEB_PORT"
export SERVER_IP="$SERVER_IP"

echo -e "${GREEN}[1/2] Запуск прокси на порту $PROXY_PORT (только localhost)...${NC}"
"$VENV_DIR/bin/python" "$PROXY_SCRIPT" &
PROXY_PID=$!
sleep 3

if ! kill -0 $PROXY_PID 2>/dev/null; then
    echo -e "${RED}Ошибка: прокси не запустился.${NC}"
    exit 1
fi

echo -e "${GREEN}[2/2] Запуск веб-сервера на порту $WEB_PORT...${NC}"
echo -e "${GREEN}🌐 Локальный доступ: http://localhost:$WEB_PORT${NC}"
echo -e "${GREEN}🌐 Удалённый доступ: http://$SERVER_IP:$WEB_PORT${NC}"
echo -e "${GREEN}✅ Прокси не виден извне, все запросы идут через веб-сервер.${NC}"
echo -e "${GREEN}🔊 Включите звук кнопкой Enable Sound.${NC}"
echo -e "${GREEN}🛑 Для остановки нажмите Ctrl+C${NC}"

"$VENV_DIR/bin/python" "$WEB_SCRIPT"

kill $PROXY_PID 2>/dev/null
echo -e "${GREEN}Остановлено.${NC}"

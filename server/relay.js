const { WebSocketServer, WebSocket } = require('ws');
const http = require('http');
const fs = require('fs');
const path = require('path');

const PORT = process.env.PORT || 3001;

// token -> { host: WebSocket | null, client: WebSocket | null }
const sessions = new Map();

const server = http.createServer((req, res) => {
  if (req.method !== 'GET') { res.writeHead(405); res.end(); return; }

  const url = new URL(req.url, 'http://localhost');

  if (url.pathname === '/scan') {
    const token = Array.from({ length: 16 }, () =>
      Math.floor(Math.random() * 256).toString(16).padStart(2, '0')
    ).join('');
    res.writeHead(302, { 'Location': `/read/${token}` });
    res.end();
    return;
  }

  if (url.pathname === '/' || url.pathname.startsWith('/read/')) {
    const html = fs.readFileSync(path.join(__dirname, 'public', 'index.html'));
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
    res.end(html);
    return;
  }

  res.writeHead(404); res.end('Not found');
});

const wss = new WebSocketServer({ server, path: '/ws' });

wss.on('connection', (ws, req) => {
  const url = new URL(req.url, 'http://localhost');
  const token = url.searchParams.get('token');
  const role  = url.searchParams.get('role');   // 'host' | 'client'

  if (!token || (role !== 'host' && role !== 'client')) {
    ws.close(1008, 'missing token or role');
    return;
  }

  if (!sessions.has(token)) sessions.set(token, { host: null, client: null });
  const s = sessions.get(token);

  ws.on('error', () => {});

  if (role === 'host') {
    // Replace any stale host.
    s.host?.close(1001, 'replaced');
    s.host = ws;

    // If client was already waiting, let the host know immediately.
    if (s.client?.readyState === WebSocket.OPEN) {
      ws.send(JSON.stringify({ type: 'client_joined' }));
    }

    ws.on('message', (data, isBinary) => {
      s.client?.readyState === WebSocket.OPEN && s.client.send(data, { binary: isBinary });
    });

    ws.on('close', () => {
      if (s.host !== ws) return;
      s.client?.close(1001, 'host left');
      sessions.delete(token);
    });

  } else {
    s.client?.close(1001, 'replaced');
    s.client = ws;

    // Tell host a client arrived.
    if (s.host?.readyState === WebSocket.OPEN) {
      s.host.send(JSON.stringify({ type: 'client_joined' }));
    }

    ws.on('message', (data, isBinary) => {
      s.host?.readyState === WebSocket.OPEN && s.host.send(data, { binary: isBinary });
    });

    ws.on('close', () => {
      if (s.client !== ws) return;
      s.client = null;
      s.host?.readyState === WebSocket.OPEN &&
        s.host.send(JSON.stringify({ type: 'client_left' }));
    });
  }
});

server.listen(PORT, () => console.log(`Marginalia relay on :${PORT}`));

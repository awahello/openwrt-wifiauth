// 预览用的小代理：把 http://localhost:18210 的请求转给 QEMU hostfwd 的 127.0.0.1:8081
// （= 虚拟机 OpenWrt 里 wifiauth 的认证页 8080 端口）。只在本机 127.0.0.1 上监听。
const http = require('http');

const LISTEN = 18210;
const TARGET = { host: '127.0.0.1', port: 8081 };

http.createServer((req, res) => {
  const headers = Object.assign({}, req.headers, { host: TARGET.host + ':' + TARGET.port });
  const p = http.request({
    host: TARGET.host,
    port: TARGET.port,
    method: req.method,
    path: req.url,
    headers: headers
  }, (r) => {
    res.writeHead(r.statusCode || 502, r.headers);
    r.pipe(res);
  });
  p.on('error', (e) => {
    res.writeHead(502, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('proxy error: ' + e.message + '\n（QEMU 虚拟机还开着吗？hostfwd 127.0.0.1:8081 还通吗？）');
  });
  req.pipe(p);
}).listen(LISTEN, '127.0.0.1', () => console.log('wifiauth preview proxy on http://localhost:' + LISTEN + ' -> ' + TARGET.host + ':' + TARGET.port));

import { createServer } from 'node:http';
import { readFileSync } from 'node:fs';

const page = readFileSync(new URL('index.html', import.meta.url));
const reloadCheck = process.argv.includes('--reload-check');
const slowDownload = process.argv.includes('--slow-download');
let loads = 0;
createServer((req, res) => {
  switch (req.url) {
    case '/':
      if (reloadCheck) {
        // Alternating COOP replaces the browser while old instances with
        // the same ID are still alive. Then keep the policy stable so an
        // ordinary reload reuses the surviving browser.
        const step = ++loads;
        if (step <= 12 && step % 2 === 0) res.setHeader('Cross-Origin-Opener-Policy', 'same-origin');
        res.writeHead(200, {'Content-Type': 'text/html', 'Cache-Control': 'no-store'});
        res.write(page);
        return res.end(`<script>
          addEventListener('load', async () => {
            const step = ${step};
            try {
              const reply = await window.zero.invoke('native.ping', {});
              report('Bridge load ' + step, reply);
              if (reply === 'pong' && step < 13) setTimeout(() => location.reload(), 200);
            } catch (error) {
              report('Bridge load ' + step, error.name);
            }
          });
        </script>`);
      }
      res.writeHead(200, {'Content-Type': 'text/html'});
      return res.end(page);
    case '/child':
      res.writeHead(200, {'Content-Type': 'text/html'});
      return res.end('<p>Same-origin child loaded</p>');
    case '/frame':
      res.writeHead(200, {'Content-Type': 'text/html'});
      return res.end(`<script>
        navigator.mediaDevices.getUserMedia({video:true}).then(stream => {
          stream.getTracks().forEach(track => track.stop());
          parent.postMessage('unexpected grant', 'http://127.0.0.1:5173');
        }, error => parent.postMessage(error.name, 'http://127.0.0.1:5173'));
      </script>`);
    case '/report':
      res.writeHead(200, {'Content-Type': 'text/csv'});
      if (slowDownload) {
        res.write('kind\n');
        const timer = setTimeout(() => res.end('link'), 30000);
        res.once('close', () => clearTimeout(timer));
        return;
      }
      return res.end('kind\nlink');
    case '/attachment':
      res.writeHead(200, {'Content-Type': 'text/plain', 'Content-Disposition': 'attachment; filename="cef-report.csv"'});
      return res.end('kind\nattachment');
    case '/unknown.bin':
      res.writeHead(200, {'Content-Type': 'application/octet-stream', 'X-Content-Type-Options':'nosniff'});
      return res.end(Buffer.from([0, 1, 2]));
    default:
      res.writeHead(404).end();
  }
}).listen(5173, '127.0.0.1', () => console.log('http://127.0.0.1:5173/'));

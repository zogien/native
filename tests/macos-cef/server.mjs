import { createServer } from 'node:http';
import { readFileSync } from 'node:fs';

const page = readFileSync(new URL('index.html', import.meta.url));
createServer((req, res) => {
  switch (req.url) {
    case '/':
      res.writeHead(200, {'Content-Type': 'text/html'});
      return res.end(page);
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

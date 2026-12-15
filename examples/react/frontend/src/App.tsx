import { useEffect, useState } from "react";

export default function App() {
  const [bridge, setBridge] = useState("checking...");

  useEffect(() => {
    const zero = (window as any).zero;
    setBridge(zero ? "available" : "not enabled");
    return zero?.app.onLaunch(() => zero.windows.focus("main"));
  }, []);

  return (
    <main>
      <p className="eyebrow">Native SDK + React</p>
      <h1>React</h1>
      <p className="lede">A React frontend running inside the system WebView.</p>
      <div className="card">
        <span>Native bridge</span>
        <strong>{bridge}</strong>
      </div>
    </main>
  );
}

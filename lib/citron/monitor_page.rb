module Citron
  # Self-contained HTML monitor page (inline CSS, vanilla JS, no external assets).
  # Served verbatim at GET /monitor; polls the JSON /metrics?all_requests=true.
  module MonitorPage
    def self.monitor_page
      <<~HTML
        <!DOCTYPE html>
        <html lang="en" data-theme="dark">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Citron Monitor</title>
        <style>
          :root, html[data-theme="dark"] {
            --bg: #0f1115; --fg: #e6e6e6; --muted: #9aa0a6; --card: #181b21;
            --border: #2a2e36; --accent: #4f8cff; --busy: #ffb347; --idle: #4caf7d;
          }
          html[data-theme="light"] {
            --bg: #f7f8fa; --fg: #1a1d23; --muted: #5f6670; --card: #ffffff;
            --border: #d8dce3; --accent: #2461d9; --busy: #b06e00; --idle: #1e7e4d;
          }
          * { box-sizing: border-box; }
          body { margin: 0; background: var(--bg); color: var(--fg);
                 font: 14px/1.5 system-ui, -apple-system, sans-serif; }
          header { display: flex; align-items: center; gap: 12px;
                   padding: 12px 20px; border-bottom: 1px solid var(--border); }
          header h1 { font-size: 18px; margin: 0; flex: 1; }
          button#theme { background: var(--card); color: var(--fg);
                         border: 1px solid var(--border); border-radius: 6px;
                         padding: 6px 12px; cursor: pointer; }
          .cards { display: grid; grid-template-columns: repeat(auto-fit, minmax(150px, 1fr));
                   gap: 12px; padding: 16px 20px; }
          .card { background: var(--card); border: 1px solid var(--border);
                  border-radius: 8px; padding: 12px; }
          .card .label { color: var(--muted); font-size: 12px; }
          .card .value { font-size: 18px; font-weight: 600; margin-top: 4px; }
          .state.busy { color: var(--busy); }
          .state.idle { color: var(--idle); }
          table { width: calc(100% - 40px); margin: 0 20px 20px; border-collapse: collapse;
                  background: var(--card); border: 1px solid var(--border); border-radius: 8px; }
          th, td { text-align: left; padding: 8px 12px; border-bottom: 1px solid var(--border); }
          th { color: var(--muted); font-size: 12px; }
          tr.req { cursor: pointer; }
          tr.detail td { color: var(--muted); font-size: 12px; }
        </style>
        </head>
        <body>
        <header>
          <h1>Citron Monitor</h1>
          <span id="model">&mdash;</span>
          <span class="value state" id="state">unknown</span>
          <button id="theme" type="button">Theme</button>
        </header>
        <section class="cards">
          <div class="card"><div class="label">Requests kept</div><div class="value" id="requests-kept">&mdash;</div></div>
          <div class="card"><div class="label">Last wall time</div><div class="value" id="last-wall">&mdash;</div></div>
          <div class="card"><div class="label">Decode speed</div><div class="value" id="decode-speed">&mdash;</div></div>
        </section>
        <table>
          <thead><tr><th>id</th><th>time</th><th>finish</th><th>prompt</th><th>cached</th><th>generated</th><th>tok/s</th></tr></thead>
          <tbody id="requests"></tbody>
        </table>
        <script>
        const $ = (id) => document.getElementById(id);

        function applyTheme(theme) {
          document.documentElement.dataset.theme = theme;
          localStorage.setItem('citron-monitor-theme', theme);
        }
        $('theme').addEventListener('click', () => {
          const next = document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark';
          applyTheme(next);
        });
        applyTheme(localStorage.getItem('citron-monitor-theme') === 'light' ? 'light' : 'dark');

        const fmt = (n, digits = 1) => (n === null || n === undefined || !isFinite(n))
          ? '\u2014' : Number(n).toFixed(digits);
        const timeLabel = (epoch) => epoch ? new Date(epoch * 1000).toLocaleTimeString() : '\u2014';

        async function poll() {
          try {
            const res = await fetch('/metrics?all_requests=true');
            const data = await res.json();
            $('model').textContent = data.engine ? data.engine.model : '\u2014';
            const busy = Boolean(data.live && data.live.busy);
            const state = $('state');
            state.textContent = data.live ? data.live.state : 'unknown';
            state.className = 'value state ' + (busy ? 'busy' : 'idle');
            $('requests-kept').textContent = data.requests_kept ?? '\u2014';
            const requests = data.requests || [];
            const newest = requests[0];
            $('last-wall').textContent = newest ? fmt(newest.duration_s, 2) + ' s' : '\u2014';
            const totals = data.totals || {};
            $('decode-speed').textContent = (totals.decode_ms > 0)
              ? fmt(totals.output_tokens / (totals.decode_ms / 1000), 1) + ' tok/s' : '\u2014';
            const tbody = $('requests');
            tbody.textContent = '';
            requests.forEach((r) => {
              const row = document.createElement('tr');
              row.className = 'req';
              row.append(
                document.createElement('td'), document.createElement('td'), document.createElement('td'),
                document.createElement('td'), document.createElement('td'), document.createElement('td'),
                document.createElement('td'));
              const cells = row.children;
              cells[0].textContent = r.id;
              cells[1].textContent = timeLabel(r.time);
              cells[2].textContent = r.finish;
              cells[3].textContent = r.prompt_tokens;
              cells[4].textContent = r.cached_tokens;
              cells[5].textContent = r.output_tokens;
              cells[6].textContent = fmt(r.decode_tok_s, 1);
              const detail = document.createElement('tr');
              detail.className = 'detail';
              detail.hidden = true;
              const dcell = document.createElement('td');
              dcell.colSpan = 7;
              detail.append(dcell);
              row.addEventListener('click', () => { detail.hidden = !detail.hidden; });
              tbody.append(row, detail);
              dcell.textContent = `prompt_ms ${fmt(r.prompt_ms, 1)} \u00b7 decode_ms ${fmt(r.decode_ms, 1)} \u00b7 duration_s ${fmt(r.duration_s, 2)}`;
            });
          } catch (e) { /* keep the previous snapshot on poll failures */ }
        }
        poll();
        setInterval(poll, 2000);
        </script>
        </body>
        </html>
      HTML
    end
  end
end
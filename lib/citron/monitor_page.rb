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
          .logs { margin: 0 20px 20px; background: var(--card); border: 1px solid var(--border);
                  border-radius: 8px; padding: 12px; }
          .logs h2 { font-size: 14px; margin: 0 0 8px; display: flex; gap: 10px; align-items: center; flex-wrap: wrap; }
          .logs select, .logs input { font: inherit; font-size: 12px; background: var(--bg);
                  color: var(--fg); border: 1px solid var(--border); border-radius: 6px; padding: 3px 6px; }
          .log-counts { color: var(--muted); font-size: 12px; margin: 0 0 8px; }
          .log-row { display: flex; gap: 12px; padding: 4px 0; font-size: 12px; }
          .log-row .muted { color: var(--muted); }
          .log-row .warn { color: var(--busy); white-space: pre-wrap; word-break: break-word; flex: 1; }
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
          <div class="card"><div class="label">Decode mean tok/s</div><div class="value" id="decode-mean">&mdash;</div></div>
          <div class="card"><div class="label">Decode median tok/s</div><div class="value" id="decode-median">&mdash;</div></div>
          <div class="card"><div class="label">Decode p95 tok/s</div><div class="value" id="decode-p95">&mdash;</div></div>
          <div class="card"><div class="label">Prompt mean tok/s</div><div class="value" id="prompt-mean">&mdash;</div></div>
        </section>
        <section class="logs">
          <h2>Logs
            <select id="log-filter">
              <option value="">Toutes</option>
              <option value="error">Erreurs</option>
              <option value="disconnect">Déconnexions</option>
              <option value="rejected">Rejets</option>
            </select>
            <input id="log-search" type="search" placeholder="id ou message…">
          </h2>
          <div class="log-counts" id="log-counts"></div>
          <div id="logs-list"><p>No log entries.</p></div>
        </section>
        <table>
          <thead><tr><th>id</th><th>time</th><th>finish</th><th>prompt</th><th>cached</th><th>generated</th><th>tok/s</th></tr></thead>
          <tbody id="requests"></tbody>
        </table>
        <script>
        const $ = (id) => document.getElementById(id);
        const NOTEWORTHY = ['error', 'disconnect', 'rejected'];
        let lastData = null;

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
        const fmtAgg = (agg, key, digits = 1) =>
          (agg && agg.n > 0) ? fmt(agg[key], digits) + ' tok/s' : '\u2014';

        function renderLogs(data) {
          const counts = data.finish_counts || {};
          $('log-counts').textContent = NOTEWORTHY
            .map((k) => `${k} ${counts[k] || 0}`).join(' \u00b7 ');
          const kind = $('log-filter').value;
          const q = $('log-search').value.trim().toLowerCase();
          const all = (data.requests || []).filter((r) => NOTEWORTHY.includes(r.finish));
          const entries = all.filter((r) =>
            (!kind || r.finish === kind) &&
            (!q || (r.id || '').toLowerCase().includes(q) ||
             (r.error_message || '').toLowerCase().includes(q))).slice(0, 20);
          const box = $('logs-list');
          box.textContent = '';
          if (!entries.length) {
            const p = document.createElement('p');
            p.textContent = 'No log entries.';
            box.append(p);
          } else {
            entries.forEach((r) => {
              const row = document.createElement('div');
              row.className = 'log-row';
              const time = document.createElement('span');
              time.className = 'muted';
              time.textContent = timeLabel(r.time);
              const kindSpan = document.createElement('span');
              kindSpan.className = 'muted';
              kindSpan.textContent = r.finish;
              const id = document.createElement('span');
              id.className = 'muted';
              id.textContent = r.id;
              const msg = document.createElement('span');
              msg.className = 'warn';
              msg.textContent = r.error_message || '(no message)';
              row.append(time, kindSpan, id, msg);
              box.append(row);
            });
          }
        }

        async function poll() {
          try {
            const res = await fetch('/metrics?all_requests=true');
            const data = await res.json();
            lastData = data;
            $('model').textContent = data.engine ? data.engine.model : '\u2014';
            const busy = Boolean(data.live && data.live.busy);
            const state = $('state');
            state.textContent = data.live ? data.live.state : 'unknown';
            state.className = 'value state ' + (busy ? 'busy' : 'idle');
            $('requests-kept').textContent = data.requests_kept ?? '\u2014';
            const requests = (data.requests || []).slice(0, 100);
            const newest = requests[0];
            $('last-wall').textContent = newest ? fmt(newest.duration_s, 2) + ' s' : '\u2014';
            const stats = data.stats || {};
            const decode = stats.decode_tok_s || {};
            const prompt = stats.prompt_tok_s || {};
            $('decode-mean').textContent = fmtAgg(decode, 'mean');
            $('decode-median').textContent = fmtAgg(decode, 'median');
            $('decode-p95').textContent = fmtAgg(decode, 'p95');
            $('prompt-mean').textContent = fmtAgg(prompt, 'mean');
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
            renderLogs(data);
          } catch (e) { /* keep the previous snapshot on poll failures */ }
        }
        $('log-filter').addEventListener('change', () => { if (lastData) renderLogs(lastData); });
        $('log-search').addEventListener('input', () => { if (lastData) renderLogs(lastData); });
        poll();
        setInterval(poll, 2000);
        </script>
        </body>
        </html>
      HTML
    end
  end
end
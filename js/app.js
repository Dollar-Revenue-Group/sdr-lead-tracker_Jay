// SDR Lead Tracker web app. Screens read the Supabase views; every write goes through
// the database functions (import_lead_batch, ingest_enrollments, map_platform_user, ...).
(function () {
  'use strict';
  const { read, rpc, write, auth, DEMO } = window.API;

  // ---------- helpers ----------
  const $ = id => document.getElementById(id);
  const esc = v => String(v ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const nf = new Intl.NumberFormat('en-US');
  const n = v => (v === null || v === undefined || v === '' || isNaN(v)) ? '—' : nf.format(Math.round(Number(v) * 10) / 10);
  const n0 = v => (v === null || v === undefined || isNaN(v)) ? '—' : nf.format(Math.round(Number(v)));
  const signed = v => (v === null || v === undefined || isNaN(v)) ? '—' : (v > 0 ? '+' : '') + nf.format(Math.round(v));
  const pct = v => (v === null || v === undefined || isNaN(v)) ? '—' : `${nf.format(Math.round(v * 10) / 10)}%`;
  const day = d => d ? new Date(String(d).slice(0, 10) + 'T12:00:00').toLocaleDateString('en-US', { weekday: 'short', month: 'short', day: 'numeric' }) : '—';
  const dayShort = d => new Date(String(d).slice(0, 10) + 'T12:00:00').toLocaleDateString('en-US', { month: 'short', day: 'numeric' });
  const when = t => t ? new Date(t).toLocaleString('en-US', { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit', timeZone: 'America/New_York' }) + ' ET' : '—';
  const addDays = (d, k) => { const x = new Date(d + 'T12:00:00'); x.setDate(x.getDate() + k); return x.toISOString().slice(0, 10); };

  // Series colours: validated for colour-blind separation on the DRG dark surface; fixed per SDR (alphabetical).
  const SERIES = ['#17A63A', '#0E8FD0', '#A3A60F', '#D6336C', '#8B5CF6', '#D9620E'];
  let sdrColor = {};
  const STATUS = { critical: ['critical', 'Critical'], low: ['low', 'Low'], healthy: ['healthy', 'Healthy'], 'at target': ['at-target', 'At target'], 'no data': ['', 'No data yet'] };
  const statusPill = s => { const [c, l] = STATUS[s] || ['', s || '—']; const icon = s === 'critical' ? '▲' : s === 'low' ? '●' : s === 'no data' ? '○' : '✓'; return `<span class="pill ${c}">${icon} ${esc(l)}</span>`; };
  const flagPill = f => f ? `<span class="pill flag-${esc(f)}">${f === 'high' ? '▲ High' : f === 'low' ? '▼ Low' : '○ Zero'}</span>` : '';
  const trendTxt = t => t === 'up' ? '<span class="up">▲ up</span>' : t === 'down' ? '<span class="down">▼ down</span>' : t === 'flat' ? '<span class="mute">— flat</span>' : '—';

  function toast(msg, bad) {
    const t = $('toast'); t.textContent = msg; t.className = 'toast' + (bad ? ' bad' : '');
    clearTimeout(toast._t); toast._t = setTimeout(() => t.classList.add('hidden'), 4500);
  }

  // ---------- charts ----------
  let charts = [];
  function chart(canvas, cfg) { const c = new Chart(canvas, cfg); charts.push(c); return c; }
  if (window.Chart) {
    Chart.defaults.color = '#9A9A9A';
    Chart.defaults.font.family = 'Montserrat, Arial, sans-serif';
    Chart.defaults.font.size = 11.5;
    Chart.defaults.borderColor = '#262626';
    Chart.defaults.plugins.tooltip.backgroundColor = '#202020';
    Chart.defaults.plugins.tooltip.borderColor = '#333';
    Chart.defaults.plugins.tooltip.borderWidth = 1;
    Chart.defaults.plugins.tooltip.titleColor = '#FFFFFF';
    Chart.defaults.plugins.tooltip.bodyColor = '#EDEDED';
    Chart.defaults.plugins.tooltip.padding = 10;
    Chart.defaults.plugins.legend.display = false;
    Chart.defaults.maintainAspectRatio = false;
  }
  const axisY = { beginAtZero: true, grid: { color: '#222' }, ticks: { precision: 0 } };
  const axisX = { grid: { display: false } };

  // ---------- shell ----------
  const ROUTES = {
    dashboard: ['Daily usage', 'How many leads the SDRs are using, day by day', renderDashboard],
    tam: ['TAM & runway', 'Leads left, how long they will last, and what to add', renderTam],
    burn: ['TAM burn', 'Leads used per day, week and month', renderBurn],
    sdrs: ['SDRs', 'Each SDR\'s daily usage, rate and consume ratio', renderSdrs],
    lists: ['Lead lists', 'Upload lead lists (CSV) and see what is left in each', renderLists],
    sync: ['Sync', 'Enrollments read from the sequence platform', renderSync],
    settings: ['Settings', 'SDR mapping, holidays and rules', renderSettings]
  };
  const state = { sdr: null, burn: 'daily' };
  let base = null; // shared lookups for every screen

  async function loadBase() {
    const [runway, sdrs] = await Promise.all([read('v_team_runway'), read('sdrs', { order: ['full_name', true] })]);
    sdrColor = {}; sdrs.forEach((s, i) => { sdrColor[s.id] = SERIES[i % SERIES.length]; });
    base = { runway: runway[0] || {}, sdrs };
    $('today').textContent = base.runway.today ? `Today: ${day(base.runway.today)} (US Eastern)` : '';
    renderBanners();
  }

  function renderBanners() {
    const r = base.runway, out = [];
    if (r.last_sync_status === 'failed') out.push(`<div class="banner bad">▲ <div><b>The last sync failed</b> (${when(r.last_sync_at)}). Numbers may be behind the sequence platform. <a href="#sync">See sync</a></div></div>`);
    else if (r.last_success_at && (Date.now() - new Date(r.last_success_at)) > 26 * 3600e3) out.push(`<div class="banner warn">● <div><b>No successful sync for over a day</b> (last: ${when(r.last_success_at)}). <a href="#sync">See sync</a></div></div>`);
    else if (!r.last_sync_at) out.push(`<div class="banner warn">● <div><b>No enrollments synced yet.</b> Connect the sequence platform or import an enrollment CSV on the <a href="#sync">Sync</a> screen.</div></div>`);
    if (r.unmapped_users > 0) out.push(`<div class="banner warn">● <div><b>${n0(r.unmapped_users)} platform user${r.unmapped_users > 1 ? 's are' : ' is'} not mapped to an SDR</b>, so their enrollments are not credited to anyone. <a href="#settings">Map users</a></div></div>`);
    if (r.outside_tam_15d > 0) out.push(`<div class="banner warn">● <div><b>${n0(r.outside_tam_15d)} enrollment${r.outside_tam_15d > 1 ? 's' : ''} in the last 15 working days</b> did not match any uploaded lead list (outside TAM). Upload the missing list on <a href="#lists">Lead lists</a>.</div></div>`);
    $('banners').innerHTML = out.join('');
  }

  async function route() {
    const key = (location.hash.replace('#', '').split(':')[0]) || 'dashboard';
    const r = ROUTES[key] || ROUTES.dashboard;
    if (location.hash.startsWith('#sdrs:')) state.sdr = location.hash.split(':')[1];
    document.querySelectorAll('#nav a').forEach(a => a.classList.toggle('active', a.dataset.route === (ROUTES[key] ? key : 'dashboard')));
    $('page-title').textContent = r[0]; $('page-sub').textContent = r[1];
    charts.forEach(c => c.destroy()); charts = [];
    $('view').innerHTML = '<div class="skeleton">Loading…</div>';
    try {
      if (!base) await loadBase();
      await r[2]($('view'));
    } catch (e) {
      $('view').innerHTML = `<div class="banner bad">▲ <div><b>Could not load this screen.</b> ${esc(e.message)}</div></div>`;
    }
  }

  // ---------- Daily usage (dashboard) ----------
  async function renderDashboard(v) {
    const r = base.runway, since = addDays(r.today, -50);
    const [stats, daily, analytics, lists] = await Promise.all([
      read('v_sdr_stats', { order: ['full_name', true] }),
      read('v_usage_daily_sdr', { gte: ['day', since], order: ['day', true] }),
      read('v_usage_analytics', { gte: ['day', since], order: ['day', true] }),
      read('v_burn_by_list', { order: ['uploaded_at', true] })
    ]);
    const team = analytics.filter(a => !a.sdr_id);
    const days = team.map(a => a.day).slice(-30);
    const lastDays = team.filter(a => a.day < r.today).map(a => a.day).slice(-15);
    const active = stats.filter(s => s.is_active);

    v.innerHTML = `
      <div class="grid kpis">
        ${kpi('Leads used today', n0(r.used_today), `<b>${pct(r.today_vs_rate_pct)}</b> of the ${n(r.team_daily_rate)}/day team rate · in progress`, true)}
        ${kpi('Last working day', n0(r.used_last_day), `vs team rate: <b class="${r.used_last_day >= r.team_daily_rate ? 'up' : 'down'}">${signed(r.used_last_day - r.team_daily_rate)}</b>`)}
        ${kpi('Week to date', n0(r.used_wtd), `pace: <b class="${r.pace_wtd >= 0 ? 'up' : 'down'}">${signed(r.pace_wtd)}</b> vs ${n0(r.expected_wtd)} expected`)}
        ${kpi('Month to date', n0(r.used_mtd), `pace: <b class="${r.pace_mtd >= 0 ? 'up' : 'down'}">${signed(r.pace_mtd)}</b> vs ${n0(r.expected_mtd)} expected`)}
        ${kpi('Leads left (TAM)', n0(r.remaining_tam), `of ${n0(r.total_tam)} · <b>${pct(r.pct_tam_used)}</b> used`)}
        ${kpi('Days left', n(r.runway_days), `${statusPill(r.stock_status)} run-out ${r.projected_run_out_date ? dayShort(r.projected_run_out_date) : '—'}`)}
      </div>

      <div class="card">
        <div class="card-head"><div><h2>Leads used per working day</h2><p class="mute small">Last 30 working days, stacked by SDR. Click a day for its enrollments.</p></div></div>
        <div class="legend">${active.map(s => `<span><i class="sw" style="background:${sdrColor[s.sdr_id]}"></i>${esc(s.full_name)}</span>`).join('')}
          <span><i class="sw line" style="background:#FFFFFF"></i>Team 7-day average</span><span><i class="sw dash"></i>Team 15-day average</span></div>
        <div class="fig"><canvas id="c-daily" aria-label="Leads used per working day by SDR"></canvas></div>
      </div>

      <div class="card">
        <div class="card-head"><div><h2>SDRs today</h2><p class="mute small">Rate = average leads used per working day over the last 15 working days. Consume ratio = share of the team's enrollments (15 days).</p></div></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>SDR</th><th class="n">Today</th><th class="n">Last day</th><th class="n">15-day rate</th><th class="n">7-day avg</th><th>Trend</th><th class="n">Share of today</th><th class="n">Consume ratio</th><th class="n">Rate vs team avg</th><th>Last day flag</th></tr></thead>
          <tbody>${active.map(s => `<tr class="click" data-sdr="${esc(s.sdr_id)}">
            <td><span class="dot" style="background:${sdrColor[s.sdr_id]}"></span>${esc(s.full_name)}</td>
            <td class="n">${n0(s.used_today)}</td><td class="n">${n0(s.used_last_day)}</td><td class="n">${n(s.daily_rate)}</td><td class="n">${n(s.avg_7)}</td>
            <td>${trendTxt(s.trend)}</td><td class="n">${pct(s.share_of_today_pct)}</td><td class="n">${pct(s.consume_ratio_pct)}</td><td class="n">${pct(s.rate_vs_team_avg_pct)}</td>
            <td>${flagPill(s.last_day_flag) || '<span class="mute">—</span>'}</td></tr>`).join('') || '<tr><td colspan="10" class="empty">No SDR activity yet.</td></tr>'}
          </tbody></table></div>
      </div>

      <div class="grid two">
        <div class="card">
          <div class="card-head"><div><h2>SDR × day</h2><p class="mute small">Leads used, last 15 completed working days. Outlined = flagged day.</p></div></div>
          <div id="heat"></div>
        </div>
        <div class="card">
          <div class="card-head"><h2>Pace</h2></div>
          ${paceRow('Week to date', r.used_wtd, r.expected_wtd)}
          ${paceRow('Month to date', r.used_mtd, r.expected_mtd)}
          <p class="mute small">Expected = team rate × working days so far (today included).</p>
          <div class="card-head" style="margin-top:18px"><h2>Flags</h2><span class="mute small">last 10 working days</span></div>
          <div id="flags"></div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><div><h2>Usage by list</h2><p class="mute small">Leads used from each uploaded list, and what is left.</p></div><a href="#lists" class="link">Lead lists →</a></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>List</th><th class="n">Today</th><th class="n">This week</th><th class="n">This month</th><th class="n">Left</th><th style="width:28%">Used</th></tr></thead>
          <tbody>${lists.map(l => `<tr><td>${esc(l.list_name || l.file_name)}</td><td class="n">${n0(l.used_today)}</td><td class="n">${n0(l.used_wtd)}</td><td class="n">${n0(l.used_mtd)}</td><td class="n">${n0(l.remaining)}</td>
            <td><div class="meter" title="${pct(l.pct_used)} used"><i style="width:${Math.min(100, l.pct_used || 0)}%"></i></div><span class="mute small">${pct(l.pct_used)} of ${n0(l.tam_leads)}</span></td></tr>`).join('') || '<tr><td colspan="6" class="empty">No lead lists uploaded yet.</td></tr>'}</tbody>
        </table></div>
      </div>`;

    // daily chart
    const byKey = {}; daily.forEach(d => { byKey[d.sdr_id + '|' + d.day] = d; });
    const teamBy = {}; team.forEach(t => { teamBy[t.day] = t; });
    const ds = active.map(s => ({
      type: 'bar', label: s.full_name, stack: 'used', backgroundColor: sdrColor[s.sdr_id], borderColor: '#1A1A1A', borderWidth: { top: 2 },
      borderRadius: 3, borderSkipped: false, data: days.map(dd => (byKey[s.sdr_id + '|' + dd] || {}).leads_used || 0)
    }));
    ds.push({ type: 'line', label: 'Team 7-day average', stack: 'a7', data: days.map(dd => teamBy[dd]?.avg_7 ?? null), borderColor: '#FFFFFF', borderWidth: 2, pointRadius: 0, tension: .25 });
    ds.push({ type: 'line', label: 'Team 15-day average', stack: 'a15', data: days.map(dd => teamBy[dd]?.avg_15 ?? null), borderColor: '#D9E021', borderDash: [6, 4], borderWidth: 2, pointRadius: 0, tension: .25 });
    chart($('c-daily'), {
      data: { labels: days.map(d => dayShort(d) + (d === r.today ? ' (today)' : '')), datasets: ds },
      options: {
        interaction: { mode: 'index', intersect: false },
        scales: { x: { ...axisX, stacked: true, ticks: { maxRotation: 0, autoSkipPadding: 12 } }, y: { ...axisY, stacked: true, title: { display: true, text: 'Leads used' } } },
        plugins: { tooltip: { callbacks: { footer: items => { const tot = items.filter(i => i.dataset.type === 'bar').reduce((a, i) => a + i.raw, 0); return `Team total: ${nf.format(tot)}`; } } } },
        onClick: (e, els) => { if (els.length) openDay(days[els[0].index]); }
      }
    });

    // heatmap
    const max = Math.max(1, ...daily.filter(d => lastDays.includes(d.day)).map(d => d.leads_used));
    const flagBy = {}; analytics.forEach(a => { if (a.flag && a.sdr_id) flagBy[a.sdr_id + '|' + a.day] = a.flag; });
    $('heat').innerHTML = `<div class="heat" style="grid-template-columns:120px repeat(${lastDays.length},minmax(0,1fr))">
      <div></div>${lastDays.map(d => `<div class="h" title="${day(d)}">${dayShort(d).split(' ')[1]}</div>`).join('')}
      ${active.map(s => `<div class="name" title="${esc(s.full_name)}">${esc(s.full_name.split(' ')[0])}</div>` + lastDays.map(d => {
        const v = (byKey[s.sdr_id + '|' + d] || {}).leads_used || 0, a = .1 + .8 * (v / max), f = flagBy[s.sdr_id + '|' + d];
        return `<div class="c ${f === 'zero' ? 'zero' : f ? 'flag' : ''}" style="background:rgba(27,223,77,${a.toFixed(2)});color:${a > .55 ? '#0E0E0E' : '#EDEDED'}" title="${esc(s.full_name)} · ${day(d)}: ${v} leads${f ? ' · flagged ' + f : ''}">${v}</div>`;
      }).join('')).join('')}
    </div><p class="mute small" style="margin:8px 0 0">Darker green = more leads used (max ${n0(max)} in a day).</p>`;

    // flags
    const recent = new Set(team.map(t => t.day).filter(d => d < r.today).slice(-10));
    const flags = analytics.filter(a => a.flag && recent.has(a.day)).sort((a, b) => b.day.localeCompare(a.day));
    $('flags').innerHTML = flags.length ? `<table><tbody>${flags.slice(0, 12).map(f => `<tr><td>${day(f.day)}</td><td>${esc(f.full_name)}</td><td class="n">${n0(f.leads_used)}</td><td class="n mute">avg ${n(f.avg_15)}</td><td>${flagPill(f.flag)}</td></tr>`).join('')}</tbody></table>` : '<div class="empty">No flags. Every day was within the normal range.</div>';

    v.querySelectorAll('tr[data-sdr]').forEach(tr => tr.addEventListener('click', () => { location.hash = 'sdrs:' + tr.dataset.sdr; }));
  }

  function kpi(label, value, sub, hero) { return `<div class="card kpi ${hero ? 'hero' : ''}"><div class="label">${label}</div><div class="value">${value}</div><div class="sub">${sub}</div></div>`; }
  function paceRow(label, used, expected) {
    const top = Math.max(used || 0, expected || 0, 1) * 1.1, diff = (used || 0) - (expected || 0);
    return `<div class="pace-row"><strong>${label}</strong>
      <div class="meter" title="Used ${n0(used)} · expected ${n0(expected)}"><i style="width:${(100 * (used || 0) / top).toFixed(1)}%"></i><b style="left:${(100 * (expected || 0) / top).toFixed(1)}%"></b></div>
      <span class="small"><b class="num">${n0(used)}</b> / ${n0(expected)} · <span class="${diff >= 0 ? 'up' : 'down'}">${diff >= 0 ? 'ahead' : 'behind'} ${n0(Math.abs(diff))}</span></span></div>`;
  }

  async function openDay(d) {
    $('drawer').classList.remove('hidden');
    $('drawer-title').textContent = `Enrollments on ${day(d)}`;
    $('drawer-body').innerHTML = '<div class="skeleton">Loading…</div>';
    try {
      const rows = await read('v_day_detail', { eq: ['day', d], order: ['enrolled_at', false], limit: 2000 });
      const by = {}; rows.forEach(x => { const k = x.sdr; by[k] = by[k] || { e: 0, u: 0, o: 0 }; by[k].e++; if (x.counted_as_lead_used) by[k].u++; if (x.outside_tam) by[k].o++; });
      $('drawer-body').innerHTML = rows.length ? `
        <table><thead><tr><th>SDR</th><th class="n">Enrollments</th><th class="n">Leads used</th><th class="n">Outside TAM</th></tr></thead>
        <tbody>${Object.entries(by).map(([k, x]) => `<tr><td>${esc(k)}</td><td class="n">${x.e}</td><td class="n">${x.u}</td><td class="n">${x.o}</td></tr>`).join('')}</tbody></table>
        <h3 style="margin:20px 0 8px">Enrollments${rows.length > 300 ? ' (latest 300)' : ''}</h3>
        <div class="tbl-wrap"><table><thead><tr><th>Time (ET)</th><th>SDR</th><th>Contact</th><th>Sequence</th><th>List</th><th>Counted</th></tr></thead>
        <tbody>${rows.slice(0, 300).map(x => `<tr><td class="n">${new Date(x.enrolled_at).toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit', timeZone: 'America/New_York' })}</td>
          <td>${esc(x.sdr)}</td><td>${esc(x.contact_name || x.email)}</td><td>${esc(x.sequence_name || '—')}</td><td>${esc(x.list_name || x.file_name || (x.outside_tam ? 'Outside TAM' : '—'))}</td>
          <td>${x.is_deleted ? '<span class="mute">deleted</span>' : x.counted_as_lead_used ? 'Lead used' : x.outside_tam ? '<span class="mute">outside TAM</span>' : '<span class="mute">re-enrollment</span>'}</td></tr>`).join('')}</tbody></table></div>`
        : '<div class="empty">No enrollments on this day.</div>';
    } catch (e) { $('drawer-body').innerHTML = `<div class="banner bad">${esc(e.message)}</div>`; }
  }

  // ---------- TAM & runway ----------
  async function renderTam(v) {
    const r = base.runway, f = await rpc('runway_forecast', { p_days: 10 });
    const max = 12, at = Math.min(Number(r.runway_days) || 0, max);
    v.innerHTML = `
      <div class="grid kpis">
        ${kpi('Leads left (TAM)', n0(r.remaining_tam), `of ${n0(r.total_tam)} uploaded · <b>${pct(r.pct_tam_used)}</b> used`, true)}
        ${kpi('Team rate', n(r.team_daily_rate), `leads per working day · ${n0(r.sdrs_with_rate)} of ${n0(r.active_sdrs)} SDRs active`)}
        ${kpi('Days left', n(r.runway_days), `${statusPill(r.stock_status)}`)}
        ${kpi('Run-out date', r.projected_run_out_date ? dayShort(r.projected_run_out_date) : '—', 'at the current team rate')}
        ${kpi('Leads to add', n0(r.leads_to_add), `to reach the ${n0(r.target_days)}-day target of <b>${n0(r.target_stock)}</b>`)}
        ${kpi('Weekly need', n0(r.weekly_requirement), 'leads per 5 working days')}
      </div>
      <div class="card">
        <div class="card-head"><h2>Stock level</h2><span>${statusPill(r.stock_status)}</span></div>
        <div class="gauge" role="img" aria-label="Runway ${n(r.runway_days)} working days">
          <i style="flex:3;background:#F0524A"></i><i style="flex:4;background:#F5A524"></i><i style="flex:3;background:#1BDF4D"></i><i style="flex:2;background:#D9E021"></i>
          <span class="gauge-marker" style="left:calc(${(100 * at / max).toFixed(1)}% - 1px)"></span>
        </div>
        <div class="ticks"><span style="left:0;transform:none">0 days</span><span style="left:25%">3 · Critical below</span><span style="left:58.3%">7 · Low below</span><span style="left:83.3%">10 · Target</span><span style="right:0;transform:none">12+</span></div>
      </div>
      <div class="card">
        <div class="card-head"><div><h2>Next 10 working days</h2><p class="mute small">Leads left at the end of each day at the current team rate. Today counts only what is still expected.</p></div></div>
        <div class="fig short"><canvas id="c-fc" aria-label="Forecast of leads left"></canvas></div>
        <div class="tbl-wrap" style="margin-top:12px"><table><thead><tr><th>Day</th><th class="n">Opening</th><th class="n">Expected use</th><th class="n">Closing</th><th class="n">Covered</th><th class="n">Leads still to source</th></tr></thead>
        <tbody>${f.map(x => `<tr><td>${day(x.forecast_date)}</td><td class="n">${n0(x.opening_tam)}</td><td class="n">${n0(x.expected_use)}</td><td class="n">${n0(x.closing_tam)}</td><td class="n">${x.covered_pct < 100 ? `<span class="down">${n0(x.covered_pct)}%</span>` : '100%'}</td><td class="n">${n0(x.leads_to_source)}</td></tr>`).join('')}</tbody></table></div>
      </div>`;
    chart($('c-fc'), {
      type: 'bar',
      data: { labels: f.map(x => dayShort(x.forecast_date)), datasets: [{ label: 'Leads left at end of day', data: f.map(x => Math.round(x.closing_tam)), backgroundColor: f.map(x => x.covered_pct < 100 ? '#F0524A' : '#17A63A'), borderRadius: 4 }] },
      options: { scales: { x: axisX, y: { ...axisY, title: { display: true, text: 'Leads left' } } } }
    });
  }

  // ---------- TAM burn ----------
  async function renderBurn(v) {
    const mode = state.burn, r = base.runway;
    const src = { daily: ['v_tam_burn_daily', 'day'], weekly: ['v_tam_burn_weekly', 'week_start'], monthly: ['v_tam_burn_monthly', 'month_start'] }[mode];
    let rows = await read(src[0], { order: [src[1], true] });
    if (mode === 'daily') rows = rows.filter(x => x.is_working_day).slice(-30);
    const label = x => mode === 'daily' ? day(x.day) : mode === 'weekly' ? 'Week of ' + dayShort(x.week_start) : new Date(x.month_start + 'T12:00:00').toLocaleDateString('en-US', { month: 'long', year: 'numeric' });
    const isOpen = x => mode === 'daily' ? x.day === r.today : x.in_progress;
    v.innerHTML = `
      <div class="card">
        <div class="card-head"><div><h2>Leads used from the TAM</h2><p class="mute small">A lead counts once, on its first enrollment. The current ${mode === 'daily' ? 'day' : mode === 'weekly' ? 'week' : 'month'} is still in progress (lighter bar).</p></div>
          <div class="tabs" role="tablist">${['daily', 'weekly', 'monthly'].map(m => `<button role="tab" data-m="${m}" class="${m === mode ? 'on' : ''}" aria-selected="${m === mode}">${m[0].toUpperCase() + m.slice(1)}</button>`).join('')}</div></div>
        <div class="fig"><canvas id="c-burn" aria-label="TAM burn"></canvas></div>
      </div>
      <div class="card"><div class="tbl-wrap"><table>
        <thead><tr><th>${mode === 'daily' ? 'Day' : mode === 'weekly' ? 'Week' : 'Month'}</th><th class="n">Leads used</th><th class="n">Enrollments</th>${mode !== 'daily' ? '<th class="n">Working days</th><th class="n">Avg per working day</th>' : ''}<th class="n">Change vs previous</th><th class="n">Cumulative used</th><th class="n">% of TAM used</th></tr></thead>
        <tbody>${rows.slice().reverse().map(x => {
          const ch = mode === 'daily' ? x.change : x.change_pct;
          return `<tr><td>${label(x)}${isOpen(x) ? ' <span class="pill demo">in progress</span>' : ''}</td><td class="n">${n0(x.leads_used)}</td><td class="n">${n0(x.enrollments)}</td>
          ${mode !== 'daily' ? `<td class="n">${n0(x.working_days)}</td><td class="n">${n(x.avg_per_working_day)}</td>` : ''}
          <td class="n ${ch > 0 ? 'up' : ch < 0 ? 'down' : ''}">${ch === null || ch === undefined ? '—' : mode === 'daily' ? signed(ch) : (ch > 0 ? '+' : '') + pct(ch)}</td>
          <td class="n">${n0(x.cumulative_used)}</td><td class="n">${pct(x.pct_tam_used)}</td></tr>`;
        }).join('') || '<tr><td colspan="8" class="empty">No usage yet.</td></tr>'}</tbody></table></div></div>`;
    v.querySelectorAll('.tabs button').forEach(b => b.addEventListener('click', () => { state.burn = b.dataset.m; route(); }));
    chart($('c-burn'), {
      type: 'bar',
      data: { labels: rows.map(x => mode === 'daily' ? dayShort(x.day) : mode === 'weekly' ? dayShort(x.week_start) : new Date(x.month_start + 'T12:00:00').toLocaleDateString('en-US', { month: 'short', year: '2-digit' })),
        datasets: [{ label: 'Leads used', data: rows.map(x => x.leads_used), backgroundColor: rows.map(x => isOpen(x) ? 'rgba(27,223,77,.35)' : '#17A63A'), borderRadius: 4, maxBarThickness: 46 }] },
      options: { scales: { x: { ...axisX, ticks: { maxRotation: 0, autoSkipPadding: 12 } }, y: { ...axisY, title: { display: true, text: 'Leads used' } } } }
    });
  }

  // ---------- SDRs ----------
  async function renderSdrs(v) {
    const r = base.runway;
    const stats = (await read('v_sdr_stats', { order: ['full_name', true] }));
    if (!state.sdr || !stats.find(s => s.sdr_id === state.sdr)) state.sdr = (stats.find(s => s.is_active) || stats[0] || {}).sdr_id;
    const s = stats.find(x => x.sdr_id === state.sdr);
    const rows = s ? await read('v_usage_analytics', { eq: ['sdr_id', s.sdr_id], gte: ['day', addDays(r.today, -50)], order: ['day', true] }) : [];
    const last = rows.slice(-30);
    v.innerHTML = `
      <div class="grid" style="grid-template-columns:repeat(auto-fill,minmax(220px,1fr))">
        ${stats.map(x => `<button class="card kpi" data-sdr="${esc(x.sdr_id)}" style="text-align:left;cursor:pointer;${x.sdr_id === state.sdr ? 'border-color:' + sdrColor[x.sdr_id] : ''};font:inherit;color:inherit">
          <div class="label"><span class="dot" style="background:${sdrColor[x.sdr_id]}"></span>${esc(x.full_name)}${x.is_active ? '' : ' · inactive'}</div>
          <div class="value">${n(x.daily_rate)}<span class="mute small"> /day</span></div>
          <div class="sub">Today <b>${n0(x.used_today)}</b> · consume ratio <b>${pct(x.consume_ratio_pct)}</b> · ${trendTxt(x.trend)}</div></button>`).join('')}
      </div>
      ${s ? `<div class="card">
        <div class="card-head"><div><h2>${esc(s.full_name)}</h2><p class="mute small">${n0(s.platform_users)} platform user(s) mapped · first activity ${day(s.first_activity_on)} · last ${day(s.last_activity_on)}</p></div>${flagPill(s.last_day_flag)}</div>
        <div class="grid kpis">
          ${kpi('15-day rate', n(s.daily_rate), 'leads used per working day', true)}
          ${kpi('7-day average', n(s.avg_7), trendTxt(s.trend))}
          ${kpi('Week / month to date', `${n0(s.used_wtd)} / ${n0(s.used_mtd)}`, 'leads used')}
          ${kpi('Consume ratio', pct(s.consume_ratio_pct), 'share of team enrollments (15 days)')}
          ${kpi('Rate vs team avg', pct(s.rate_vs_team_avg_pct), '100% = average SDR')}
          ${kpi('Re-enrollments', n0(s.reenrollments), `outside TAM (15d): <b>${n0(s.outside_tam_15d)}</b>`)}
        </div>
        <div class="legend" style="margin-top:14px"><span><i class="sw" style="background:${sdrColor[s.sdr_id]}"></i>Leads used</span><span><i class="sw dash"></i>15-day average</span></div>
        <div class="fig short"><canvas id="c-sdr" aria-label="Daily usage for ${esc(s.full_name)}"></canvas></div>
        <div class="tbl-wrap" style="margin-top:12px"><table><thead><tr><th>Day</th><th class="n">Leads used</th><th class="n">Enrollments</th><th class="n">vs 15-day avg</th><th class="n">Same day last week</th><th>Flag</th></tr></thead>
        <tbody>${rows.slice(-15).reverse().map(a => `<tr><td>${day(a.day)}${a.day === r.today ? ' <span class="pill demo">today</span>' : ''}</td><td class="n">${n0(a.leads_used)}</td><td class="n">${n0(a.enrollments)}</td>
          <td class="n ${a.pct_vs_avg_15 > 0 ? 'up' : a.pct_vs_avg_15 < 0 ? 'down' : ''}">${a.pct_vs_avg_15 === null ? '—' : (a.pct_vs_avg_15 > 0 ? '+' : '') + pct(a.pct_vs_avg_15)}</td><td class="n">${n0(a.same_weekday_last_week)}</td><td>${flagPill(a.flag)}</td></tr>`).join('')}</tbody></table></div>
      </div>` : '<div class="card empty">No SDRs yet.</div>'}`;
    v.querySelectorAll('button[data-sdr]').forEach(b => b.addEventListener('click', () => { location.hash = 'sdrs:' + b.dataset.sdr; }));
    if (s) chart($('c-sdr'), {
      data: { labels: last.map(a => dayShort(a.day)), datasets: [
        { type: 'bar', label: 'Leads used', data: last.map(a => a.leads_used), backgroundColor: last.map(a => a.flag ? '#F5A524' : sdrColor[s.sdr_id]), borderRadius: 4, maxBarThickness: 30 },
        { type: 'line', label: '15-day average', data: last.map(a => a.avg_15), borderColor: '#D9E021', borderDash: [6, 4], borderWidth: 2, pointRadius: 0 }] },
      options: { interaction: { mode: 'index', intersect: false }, scales: { x: { ...axisX, ticks: { maxRotation: 0, autoSkipPadding: 10 } }, y: axisY } }
    });
  }

  // ---------- CSV helpers ----------
  const normKey = k => String(k).toLowerCase().replace(/[^a-z0-9]/g, '');
  const LIST_FIELDS = {
    Email: ['email', 'emailaddress', 'workemail', 'contactemail', 'businessemail', 'primaryemail'],
    Phone: ['phone', 'phonenumber', 'mobile', 'mobilephone', 'mobilenumber', 'mobilephonenumber', 'cellphone', 'cell', 'personphone', 'directphone', 'directdial', 'directnumber', 'workphone', 'workdirectphone', 'phonenumbers', 'phones', 'corporatephone', 'companyphone', 'otherphone'],
    LinkedIn: ['linkedin', 'linkedinurl', 'personlinkedinurl', 'linkedinprofile', 'linkedinprofileurl'],
    Name: ['fullname', 'name', 'contactname', 'firstname'],
    Company: ['company', 'companyname', 'account', 'accountname', 'organization', 'organizationname']
  };
  const ENR_FIELDS = {
    'Enrollment ID': ['enrollmentid', 'sequenceenrollmentid', 'id', 'recordid'],
    'SDR / user': ['userid', 'ownerid', 'enrolledbyid', 'senderid', 'useremail', 'owneremail', 'senderemail', 'enrolledbyemail', 'username', 'ownername', 'enrolledby', 'sendername', 'sdr', 'sdrname'],
    'Contact': ['email', 'contactemail', 'emailaddress', 'prospectemail', 'leademail', 'phone', 'phonenumber', 'mobile', 'mobilephone', 'mobilephonenumber', 'contactphone', 'directphone', 'linkedin', 'linkedinurl', 'contactlinkedin'],
    'Enrolled at': ['enrolledat', 'enrollmentdate', 'enrolleddate', 'enrolledon', 'createdat', 'addedat', 'date'],
    'Sequence': ['sequencename', 'sequence', 'campaignname', 'campaign', 'sequenceid', 'campaignid']
  };
  function detect(fields, headers) {
    const keys = headers.map(h => [h, normKey(h)]);
    return Object.fromEntries(Object.entries(fields).map(([f, al]) => [f, (keys.find(([, k]) => al.includes(k)) || [null])[0]]));
  }
  function parseCsv(file) {
    return new Promise((res, rej) => Papa.parse(file, { header: true, skipEmptyLines: 'greedy', complete: r => res(r), error: rej }));
  }
  function dropZone(zone, input, onFile) {
    zone.addEventListener('dragover', e => { e.preventDefault(); zone.classList.add('over'); });
    zone.addEventListener('dragleave', () => zone.classList.remove('over'));
    zone.addEventListener('drop', e => { e.preventDefault(); zone.classList.remove('over'); if (e.dataTransfer.files[0]) onFile(e.dataTransfer.files[0]); });
    input.addEventListener('change', () => { if (input.files[0]) onFile(input.files[0]); });
  }
  function preview(rows, headers) {
    const cols = headers.slice(0, 7);
    return `<div class="tbl-wrap"><table><thead><tr>${cols.map(h => `<th>${esc(h)}</th>`).join('')}</tr></thead><tbody>${rows.slice(0, 5).map(r => `<tr>${cols.map(h => `<td>${esc(r[h])}</td>`).join('')}</tr>`).join('')}</tbody></table></div>`;
  }
  const chunks = (a, size) => Array.from({ length: Math.ceil(a.length / size) }, (_, i) => a.slice(i * size, i * size + size));

  // ---------- Lead lists ----------
  async function renderLists(v) {
    const lists = await read('v_burn_by_list', { order: ['uploaded_at', false] });
    v.innerHTML = `
      <div class="card">
        <div class="card-head"><div><h2>Upload a lead list</h2><p class="mute small">CSV from any source. Rows without a phone number are rejected; duplicates (email, then phone, then LinkedIn) are skipped against every list ever uploaded.</p></div></div>
        <div class="drop" id="drop"><p><strong style="color:#fff">Drop a CSV here</strong> or <label style="display:inline;color:var(--g);cursor:pointer">choose a file<input type="file" id="file" accept=".csv,text/csv" hidden></label></p></div>
        <div id="up-step" class="hidden" style="margin-top:14px"></div>
      </div>
      <div class="card"><div class="card-head"><h2>Uploaded lists</h2></div><div class="tbl-wrap"><table>
        <thead><tr><th>List</th><th>Uploaded</th><th class="n">Rows</th><th class="n">New leads</th><th class="n">Duplicates</th><th class="n">Invalid</th><th class="n">Used</th><th class="n">Left</th><th class="n">% used</th><th class="n">Avg/day (15d)</th></tr></thead>
        <tbody>${lists.map(l => `<tr><td><strong>${esc(l.list_name || '—')}</strong><div class="mute small">${esc(l.file_name)}</div></td><td>${when(l.uploaded_at)}</td><td class="n">${n0(l.total_rows)}</td><td class="n">${n0(l.inserted_rows)}</td><td class="n">${n0(l.duplicate_rows)}</td><td class="n">${n0(l.invalid_rows)}</td><td class="n">${n0(l.used)}</td><td class="n">${n0(l.remaining)}</td><td class="n">${pct(l.pct_used)}</td><td class="n">${n(l.avg_daily_used_15d)}</td></tr>`).join('') || '<tr><td colspan="10" class="empty">No lists yet.</td></tr>'}</tbody></table></div></div>`;
    dropZone($('drop'), $('file'), async file => {
      const step = $('up-step'); step.classList.remove('hidden'); step.innerHTML = '<div class="skeleton">Reading file…</div>';
      const p = await parseCsv(file), headers = p.meta.fields || [], rows = p.data;
      const det = detect(LIST_FIELDS, headers), noPhone = !det.Phone;
      step.innerHTML = `
        <p><strong style="color:#fff">${esc(file.name)}</strong> · ${n0(rows.length)} rows</p>
        <div class="chips">${Object.entries(det).map(([f, c]) => `<span class="chip ${c ? 'ok' : (f === 'Phone' ? 'miss' : '')}">${f}: ${c ? esc(c) : 'not found'}</span>`).join('')}</div>
        ${noPhone ? '<div class="banner bad" style="margin-top:10px">▲ <div><b>No phone column found.</b> Every row would be rejected, because calling leads need a phone number.</div></div>' : ''}
        <div style="margin:12px 0">${preview(rows, headers)}</div>
        <div class="row"><label style="flex:1 1 260px">List name<input id="list-name" value="${esc(file.name.replace(/\.csv$/i, ''))}"></label>
          <button class="btn primary" id="do-upload" ${noPhone || !rows.length ? 'disabled' : ''}>Upload ${n0(rows.length)} rows</button></div>
        <div class="progress hidden" id="up-prog" style="margin-top:12px"><i></i></div><div id="up-res" style="margin-top:12px"></div>`;
      $('do-upload').addEventListener('click', async () => {
        const btn = $('do-upload'); btn.disabled = true; $('up-prog').classList.remove('hidden');
        const parts = chunks(rows, 2000); let batch = null, tot = { total: 0, inserted: 0, duplicates: 0, invalid: 0 }, last = null;
        try {
          for (let i = 0; i < parts.length; i++) {
            last = await rpc('import_lead_batch', { p_file_name: file.name, p_rows: parts[i], p_list_name: $('list-name').value || null, p_batch_id: batch });
            batch = last.batch_id; ['total', 'inserted', 'duplicates', 'invalid'].forEach(k => tot[k] += last[k]);
            $('up-prog').firstElementChild.style.width = `${(100 * (i + 1) / parts.length).toFixed(0)}%`;
          }
          $('up-res').innerHTML = `<div class="result"><div>Rows<strong>${n0(tot.total)}</strong></div><div>New leads<strong>${n0(tot.inserted)}</strong></div><div>Duplicates<strong>${n0(tot.duplicates)}</strong></div><div>Invalid (no phone / ID)<strong>${n0(tot.invalid)}</strong></div></div>
            <p class="mute small">${n0(last.already_enrolled_now)} of the new leads were already enrolled in the platform. Leads left now: <b>${n0(last.remaining_tam_now)}</b>.</p>`;
          toast('List uploaded.'); base = null; await loadBase();
        } catch (e) { toast(e.message, true); btn.disabled = false; }
      });
    });
  }

  // ---------- Sync ----------
  async function renderSync(v) {
    const [runs, settings] = await Promise.all([read('v_sync_status', { order: ['started_at', false], limit: 50 }), read('settings')]);
    const platform = ((settings.find(s => s.key === 'platform_name') || {}).value) || 'sequence_platform';
    const lastOk = runs.find(r => r.status === 'success');
    v.innerHTML = `
      <div class="grid kpis" style="grid-template-columns:repeat(3,minmax(0,1fr))">
        ${kpi('Last run', runs[0] ? when(runs[0].started_at) : '—', runs[0] ? (runs[0].status === 'failed' ? `<span class="down">▲ failed</span> · ${esc(runs[0].error || '')}` : `<span class="up">✓ ${esc(runs[0].status)}</span> · ${esc(runs[0].source)}`) : 'no runs yet', true)}
        ${kpi('Last successful run', lastOk ? when(lastOk.finished_at) : '—', lastOk ? `${n0(lastOk.rows_new)} new · ${n0(lastOk.rows_updated)} updated` : '')}
        ${kpi('Platform name', esc(platform), 'set in Settings; the API connector must use the same name')}
      </div>
      <div class="card">
        <div class="card-head"><div><h2>Import enrollments from a CSV export</h2><p class="mute small">Until the platform's API is connected, export enrollments from the sequence platform and import them here. Importing the same file again changes nothing.</p></div></div>
        <div class="drop" id="drop"><p><strong style="color:#fff">Drop an enrollment export here</strong> or <label style="display:inline;color:var(--g);cursor:pointer">choose a file<input type="file" id="file" accept=".csv,text/csv" hidden></label></p></div>
        <div id="enr-step" class="hidden" style="margin-top:14px"></div>
      </div>
      <div class="card"><div class="card-head"><h2>Sync runs</h2></div><div class="tbl-wrap"><table>
        <thead><tr><th>Started</th><th>Source</th><th>Status</th><th class="n">Read</th><th class="n">New</th><th class="n">Updated</th><th class="n">Rejected</th><th class="n">Deleted</th><th class="n">Matched</th><th class="n">Outside TAM</th><th class="n">Unmapped</th><th>Error</th></tr></thead>
        <tbody>${runs.map(x => `<tr><td>${when(x.started_at)}</td><td>${esc(x.source)}</td><td>${x.status === 'failed' ? '<span class="pill critical">▲ failed</span>' : x.status === 'running' ? '<span class="pill low">● running</span>' : '<span class="pill healthy">✓ success</span>'}</td>
          <td class="n">${n0(x.rows_read)}</td><td class="n">${n0(x.rows_new)}</td><td class="n">${n0(x.rows_updated)}</td><td class="n">${n0(x.rows_rejected)}</td><td class="n">${n0(x.rows_deleted)}</td><td class="n">${n0(x.matched)}</td><td class="n">${n0(x.outside_tam)}</td><td class="n">${n0(x.unmapped)}</td><td class="small">${esc(x.error || '')}</td></tr>`).join('') || '<tr><td colspan="12" class="empty">No sync runs yet.</td></tr>'}</tbody></table></div></div>`;
    dropZone($('drop'), $('file'), async file => {
      const step = $('enr-step'); step.classList.remove('hidden'); step.innerHTML = '<div class="skeleton">Reading file…</div>';
      const p = await parseCsv(file), headers = p.meta.fields || [], rows = p.data, det = detect(ENR_FIELDS, headers);
      const missing = !det['Contact'] || !det['Enrolled at'];
      step.innerHTML = `
        <p><strong style="color:#fff">${esc(file.name)}</strong> · ${n0(rows.length)} enrollments · platform <b>${esc(platform)}</b></p>
        <div class="chips">${Object.entries(det).map(([f, c]) => `<span class="chip ${c ? 'ok' : (f === 'Contact' || f === 'Enrolled at' ? 'miss' : '')}">${f}: ${c ? esc(c) : 'not found'}</span>`).join('')}</div>
        ${!det['SDR / user'] ? '<div class="banner warn" style="margin-top:10px">● <div><b>No SDR / user column found.</b> Enrollments will import but won\'t be credited to an SDR.</div></div>' : ''}
        ${missing ? '<div class="banner bad" style="margin-top:10px">▲ <div><b>A contact column and an enrolled date are required.</b></div></div>' : ''}
        <div style="margin:12px 0">${preview(rows, headers)}</div>
        <button class="btn primary" id="do-enr" ${missing || !rows.length ? 'disabled' : ''}>Import ${n0(rows.length)} enrollments</button>
        <div class="progress hidden" id="enr-prog" style="margin-top:12px"><i></i></div><div id="enr-res" style="margin-top:12px"></div>`;
      $('do-enr').addEventListener('click', async () => {
        const btn = $('do-enr'); btn.disabled = true; $('enr-prog').classList.remove('hidden');
        let run = null; const tot = { read: 0, new: 0, updated: 0, unchanged: 0, rejected: 0, matched: 0, outside_tam: 0, unmapped: 0 };
        try {
          run = await rpc('start_sync', { p_platform: platform, p_source: 'csv' });
          const parts = chunks(rows, 1000);
          for (let i = 0; i < parts.length; i++) {
            const res = await rpc('ingest_enrollments', { p_rows: parts[i], p_platform: platform, p_run_id: run, p_actor: 'admin' });
            Object.keys(tot).forEach(k => tot[k] += res[k] || 0);
            $('enr-prog').firstElementChild.style.width = `${(100 * (i + 1) / parts.length).toFixed(0)}%`;
          }
          await rpc('finish_sync', { p_run_id: run });
          $('enr-res').innerHTML = `<div class="result"><div>New<strong>${n0(tot.new)}</strong></div><div>Updated<strong>${n0(tot.updated)}</strong></div><div>Matched to TAM<strong>${n0(tot.matched)}</strong></div><div>Outside TAM<strong>${n0(tot.outside_tam)}</strong></div></div>
            <p class="mute small">Unchanged ${n0(tot.unchanged)} · rejected (no date or contact) ${n0(tot.rejected)} · not credited to an SDR yet ${n0(tot.unmapped)}${tot.unmapped ? ' — <a href="#settings">map users</a>' : ''}.</p>`;
          toast('Enrollments imported.'); base = null; await loadBase();
        } catch (e) {
          if (run) { try { await rpc('finish_sync', { p_run_id: run, p_error: e.message }); } catch (_) { } }
          toast(e.message, true); btn.disabled = false;
        }
      });
    });
  }

  // ---------- Settings ----------
  async function renderSettings(v) {
    const [users, sdrs, holidays, settings] = await Promise.all([read('v_platform_users', { order: ['platform_user_id', true] }), read('sdrs', { order: ['full_name', true] }), read('holidays', { order: ['holiday_date', true] }), read('settings', { order: ['key', true] })]);
    const S = Object.fromEntries(settings.map(s => [s.key, s]));
    const EDIT = [['lookback_days', 'Rate lookback (working days)', 'number'], ['target_days', 'Target stock (days)', 'number'], ['low_days', 'Low below (days)', 'number'], ['critical_days', 'Critical below (days)', 'number'],
      ['flag_threshold_pct', 'Flag a day this % above/below average', 'number'], ['require_phone', 'Reject list rows without a phone', 'bool'], ['reverse_deleted_enrollments', 'Deleted enrollments return the lead to the TAM', 'bool'], ['platform_name', 'Sequence platform name', 'text']];
    v.innerHTML = `
      <div class="card">
        <div class="card-head"><div><h2>Platform users → SDRs</h2><p class="mute small">Each user seen in the sequence platform. Unmapped users' enrollments are not credited to any SDR; mapping one re-credits their past enrollments.</p></div></div>
        <div class="tbl-wrap"><table><thead><tr><th>Platform user</th><th>Name / email</th><th class="n">Enrollments</th><th>Last seen</th><th>SDR</th></tr></thead>
        <tbody>${users.map(u => `<tr><td><code>${esc(u.platform_user_id)}</code><div class="mute small">${esc(u.platform)}</div></td><td>${esc(u.display_name || '—')}<div class="mute small">${esc(u.email || '')}</div></td><td class="n">${n0(u.enrollments)}</td><td>${when(u.last_seen_at)}</td>
          <td><select data-map="${esc(u.platform_user_id)}" data-platform="${esc(u.platform)}" aria-label="SDR for ${esc(u.platform_user_id)}"><option value="">Not mapped</option>${sdrs.map(s => `<option value="${esc(s.id)}" ${s.id === u.sdr_id ? 'selected' : ''}>${esc(s.full_name)}</option>`).join('')}</select></td></tr>`).join('') || '<tr><td colspan="5" class="empty">No platform users yet. They appear after the first sync.</td></tr>'}</tbody></table></div>
      </div>
      <div class="grid halves">
        <div class="card">
          <div class="card-head"><h2>SDRs</h2></div>
          <table><tbody>${sdrs.map(s => `<tr><td><span class="dot" style="background:${sdrColor[s.id] || '#555'}"></span>${esc(s.full_name)}</td><td class="n"><label style="flex-direction:row;align-items:center;gap:8px;color:var(--ink)"><input type="checkbox" data-active="${esc(s.id)}" ${s.is_active ? 'checked' : ''} style="min-height:auto"> Active</label></td></tr>`).join('')}</tbody></table>
          <form class="row" id="add-sdr" style="margin-top:12px"><label style="flex:1">New SDR<input id="sdr-name" placeholder="Full name" required></label><button class="btn small" type="submit">Add</button></form>
        </div>
        <div class="card">
          <div class="card-head"><div><h2>Holidays</h2><p class="mute small">Skipped like weekends in every working-day number.</p></div></div>
          <table><tbody>${holidays.map(h => `<tr><td>${day(h.holiday_date)}</td><td>${esc(h.name)}</td><td class="n"><button class="btn ghost small" data-hol="${esc(h.holiday_date)}">Remove</button></td></tr>`).join('') || '<tr><td class="empty">No holidays added.</td></tr>'}</tbody></table>
          <form class="row" id="add-hol" style="margin-top:12px"><label>Date<input type="date" id="hol-date" required></label><label style="flex:1">Name<input id="hol-name" required></label><button class="btn small" type="submit">Add</button></form>
        </div>
      </div>
      <div class="card">
        <div class="card-head"><div><h2>Rules</h2><p class="mute small">"Today" and day boundaries use ${esc(S.timezone ? S.timezone.value : 'America/New_York')} time.</p></div></div>
        <form id="rules" class="grid" style="grid-template-columns:repeat(auto-fill,minmax(240px,1fr))">
          ${EDIT.map(([k, l, t]) => S[k] ? `<label>${l}${t === 'bool' ? `<select data-key="${k}" data-type="bool"><option value="true" ${S[k].value === true ? 'selected' : ''}>Yes</option><option value="false" ${S[k].value === false ? 'selected' : ''}>No</option></select>` : `<input data-key="${k}" data-type="${t}" type="${t === 'number' ? 'number' : 'text'}" value="${esc(S[k].value)}" ${t === 'number' ? 'min="0" step="1"' : ''}>`}</label>` : '').join('')}
          <div style="align-self:end"><button class="btn primary" type="submit">Save rules</button></div>
        </form>
      </div>`;
    const done = async msg => { toast(msg); base = null; await route(); };
    const safe = fn => async e => { e.preventDefault && e.target.tagName === 'FORM' && e.preventDefault(); try { await fn(e); } catch (err) { toast(err.message, true); } };
    v.querySelectorAll('select[data-map]').forEach(s => s.addEventListener('change', safe(async () => {
      await rpc('map_platform_user', { p_platform: s.dataset.platform, p_platform_user_id: s.dataset.map, p_sdr_id: s.value || null }); await done('Mapping saved.');
    })));
    v.querySelectorAll('input[data-active]').forEach(c => c.addEventListener('change', safe(async () => { await write('sdrs', 'update', { is_active: c.checked }, { id: c.dataset.active }); await done('SDR updated.'); })));
    $('add-sdr').addEventListener('submit', safe(async () => { await write('sdrs', 'insert', { full_name: $('sdr-name').value.trim() }); await done('SDR added.'); }));
    v.querySelectorAll('button[data-hol]').forEach(b => b.addEventListener('click', safe(async () => { await write('holidays', 'delete', null, { holiday_date: b.dataset.hol }); await done('Holiday removed.'); })));
    $('add-hol').addEventListener('submit', safe(async () => { await write('holidays', 'insert', { holiday_date: $('hol-date').value, name: $('hol-name').value.trim() }); await done('Holiday added.'); }));
    $('rules').addEventListener('submit', safe(async () => {
      for (const el of $('rules').querySelectorAll('[data-key]')) {
        const t = el.dataset.type, val = t === 'number' ? Number(el.value) : t === 'bool' ? el.value === 'true' : el.value.trim();
        if (JSON.stringify(val) !== JSON.stringify(S[el.dataset.key].value)) await write('settings', 'update', { value: val, updated_at: new Date().toISOString() }, { key: el.dataset.key });
      }
      await done('Rules saved.');
    }));
  }

  // ---------- boot ----------
  async function showApp() {
    const s = await auth.session();
    if (!s) { $('login').classList.remove('hidden'); $('app').classList.add('hidden'); return; }
    $('login').classList.add('hidden'); $('app').classList.remove('hidden');
    $('who').textContent = DEMO ? 'Sample data' : s.user.email;
    $('demo-badge').classList.toggle('hidden', !DEMO);
    $('signout').textContent = DEMO ? 'Exit sample data' : 'Sign out';
    await route();
  }
  $('login-form').addEventListener('submit', async e => {
    e.preventDefault(); $('login-error').textContent = '';
    try { await auth.signIn($('login-email').value.trim(), $('login-password').value); await showApp(); }
    catch (err) { $('login-error').textContent = err.message; }
  });
  $('signout').addEventListener('click', async () => { if (DEMO) { location.href = location.pathname; return; } await auth.signOut(); base = null; showApp(); });
  $('refresh').addEventListener('click', async () => { base = null; await route(); toast('Data refreshed.'); });
  $('drawer-close').addEventListener('click', () => $('drawer').classList.add('hidden'));
  $('drawer').addEventListener('click', e => { if (e.target.id === 'drawer') $('drawer').classList.add('hidden'); });
  document.addEventListener('keydown', e => { if (e.key === 'Escape') $('drawer').classList.add('hidden'); });
  window.addEventListener('hashchange', () => { if (!$('app').classList.contains('hidden')) route(); });
  showApp();
})();

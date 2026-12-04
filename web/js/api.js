// Data layer: Supabase in normal use, a read-only JSON snapshot in demo mode (?demo=1).
(function () {
  const cfg = window.APP_CONFIG;
  const DEMO = !!cfg.FORCE_DEMO || new URLSearchParams(location.search).has('demo');
  let sb = null, demo = null;

  if (!DEMO) sb = window.supabase.createClient(cfg.SUPABASE_URL, cfg.SUPABASE_KEY);

  async function loadDemo() {
    if (!demo) demo = await (await fetch(cfg.DEMO_DATA_URL)).json();
    return demo;
  }

  function fail(error) {
    const msg = (error && (error.message || error.hint || error.details)) || String(error);
    throw new Error(msg);
  }

  // Read a view/table. opts: { order: [col, asc], gte: [col, val], eq: [col, val], limit }
  async function read(name, opts = {}) {
    if (DEMO) {
      const d = await loadDemo();
      let rows = (d[name] || []).slice();
      if (opts.gte) rows = rows.filter(r => r[opts.gte[0]] >= opts.gte[1]);
      if (opts.eq) rows = rows.filter(r => String(r[opts.eq[0]]) === String(opts.eq[1]));
      if (opts.order) {
        const [c, asc] = opts.order;
        rows.sort((a, b) => (a[c] > b[c] ? 1 : a[c] < b[c] ? -1 : 0) * (asc ? 1 : -1));
      }
      if (opts.limit) rows = rows.slice(0, opts.limit);
      return rows;
    }
    let q = sb.from(name).select('*');
    if (opts.gte) q = q.gte(opts.gte[0], opts.gte[1]);
    if (opts.eq) q = q.eq(opts.eq[0], opts.eq[1]);
    if (opts.order) q = q.order(opts.order[0], { ascending: !!opts.order[1] });
    q = q.limit(opts.limit || 5000);
    const { data, error } = await q;
    if (error) fail(error);
    return data || [];
  }

  async function rpc(name, args = {}) {
    if (DEMO) {
      if (name === 'runway_forecast') return (await loadDemo()).runway_forecast;
      throw new Error('Sample data is read-only. Sign in to make changes.');
    }
    const { data, error } = await sb.rpc(name, args);
    if (error) fail(error);
    return data;
  }

  async function write(table, op, values, match) {
    if (DEMO) throw new Error('Sample data is read-only. Sign in to make changes.');
    let q;
    if (op === 'insert') q = sb.from(table).insert(values);
    if (op === 'update') q = sb.from(table).update(values).match(match);
    if (op === 'delete') q = sb.from(table).delete().match(match);
    const { error } = await q;
    if (error) fail(error);
  }

  const auth = {
    async session() {
      if (DEMO) return { user: { email: 'sample data' } };
      const { data } = await sb.auth.getSession();
      return data.session;
    },
    async signIn(email, password) {
      const { error } = await sb.auth.signInWithPassword({ email, password });
      if (error) fail(error);
    },
    async signOut() { if (!DEMO) await sb.auth.signOut(); }
  };

  window.API = { DEMO, read, rpc, write, auth };
})();

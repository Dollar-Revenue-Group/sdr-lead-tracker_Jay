// Public settings for the web app. The publishable key is designed to be shipped in
// browser code; data stays protected because every table requires a signed-in user.
// Never put the secret / service_role key here.
window.APP_CONFIG = {
  SUPABASE_URL: 'https://uzxrvxxtnisfzrzahhxy.supabase.co',
  SUPABASE_KEY: 'sb_publishable_7KciUrV9naQVdfe8JCwejw_WATqgzJB',
  // Open the app with ?demo=1 to explore it with built-in sample data (read-only, no login).
  DEMO_DATA_URL: 'demo/demo-data.json',
  // true = always show the sample data (used for preview links where the live database is not reachable)
  FORCE_DEMO: false
};

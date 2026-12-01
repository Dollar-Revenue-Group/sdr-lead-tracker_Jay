-- Initial SDR roster
insert into sdrs (full_name) values
  ('Regina Hirsch'),
  ('Alexander Skodras'),
  ('Duane Berry'),
  ('Jimmy Oaks')
on conflict (full_name) do nothing;

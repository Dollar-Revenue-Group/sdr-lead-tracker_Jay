-- =====================================================================
-- SDR Lead Tracker — 004 access
-- Simple sign-in gate (not per-row permissions): any signed-in user of the
-- web app can read and write everything; the public anon key alone gets
-- nothing, so the data isn't exposed to anyone who opens the page.
-- The scheduled sync uses the service_role key (server-side only).
-- =====================================================================

do $$
declare t text;
begin
  foreach t in array array['settings','sdrs','sdr_platform_users','holidays','lead_batches','leads',
                           'sync_runs','enrollments','activity_log'] loop
    execute format('alter table %I enable row level security', t);
    execute format('drop policy if exists %I on %I', t || '_signed_in', t);
    execute format('create policy %I on %I for all to authenticated using (true) with check (true)',
                   t || '_signed_in', t);
  end loop;
end $$;

revoke all on all tables    in schema public from anon;
revoke all on all functions in schema public from anon;
revoke all on all sequences in schema public from anon;

grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage on all sequences in schema public to authenticated;
grant execute on all functions in schema public to authenticated;

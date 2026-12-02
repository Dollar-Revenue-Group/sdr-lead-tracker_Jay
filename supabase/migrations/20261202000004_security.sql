-- =====================================================================
-- SDR Lead Tracker — 004 security
-- Row Level Security on every table. Only signed-in users (Supabase Auth,
-- role `authenticated`) can read or write. The public `anon` key alone gets
-- nothing, so the frontend requires a login.
-- =====================================================================

do $$
declare t text;
begin
  foreach t in array array['settings','sdrs','holidays','lead_batches','assignments','assignment_returns',
                           'leads','usage_logs','activity_log'] loop
    execute format('alter table %I enable row level security', t);
    execute format('drop policy if exists %I on %I', t || '_authenticated_all', t);
    execute format('create policy %I on %I for all to authenticated using (true) with check (true)',
                   t || '_authenticated_all', t);
  end loop;
end $$;

-- Activity log and return history are append-only for users
drop policy if exists activity_log_authenticated_all on activity_log;
create policy activity_log_read   on activity_log for select to authenticated using (true);
create policy activity_log_insert on activity_log for insert to authenticated with check (true);
drop policy if exists assignment_returns_authenticated_all on assignment_returns;
create policy assignment_returns_read   on assignment_returns for select to authenticated using (true);
create policy assignment_returns_insert on assignment_returns for insert to authenticated with check (true);

revoke all on all tables    in schema public from anon;
revoke all on all functions in schema public from anon;
revoke all on all sequences in schema public from anon;

grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage on all sequences in schema public to authenticated;
grant execute on all functions in schema public to authenticated;

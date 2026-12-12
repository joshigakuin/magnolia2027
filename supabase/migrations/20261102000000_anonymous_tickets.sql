-- Anonymous, server-authoritative festival ticketing.
-- Apply this migration only after the existing organizations have stable IDs.
create extension if not exists pgcrypto;

create table if not exists public.festival_periods (
  id text primary key check (id in ('d1-am','d1-pm','d2-am','d2-pm')),
  label text not null,
  starts_at timestamptz not null,
  ends_at timestamptz not null check (ends_at > starts_at),
  enabled boolean not null default false,
  check (id in ('d1-am','d1-pm','d2-am','d2-pm'))
);
alter table public.festival_periods add constraint festival_periods_no_overlap
  exclude using gist (tstzrange(starts_at, ends_at, '[)') with &&) where (enabled);

create table if not exists public.ticket_organizations (
  organization_id text primary key,
  enabled boolean not null default false,
  description text not null default '',
  notice text not null default ''
);

create table if not exists public.ticket_sessions (
  id uuid primary key default gen_random_uuid(),
  organization_id text not null references public.ticket_organizations(organization_id),
  period_id text not null references public.festival_periods(id),
  session_number integer not null check (session_number > 0),
  acceptance_starts_at timestamptz not null,
  acceptance_ends_at timestamptz not null,
  gather_at timestamptz not null,
  program_starts_at timestamptz not null,
  program_ends_at timestamptz not null,
  capacity_people integer not null check (capacity_people > 0),
  participants_per_ticket integer not null check (participants_per_ticket in (1,2)),
  meeting_place text not null,
  enabled boolean not null default true,
  next_ticket_number integer not null default 1 check (next_ticket_number > 0),
  check (acceptance_ends_at >= acceptance_starts_at),
  check (program_ends_at > program_starts_at),
  check (gather_at <= program_starts_at),
  unique (organization_id, period_id, session_number)
);

create table if not exists public.tickets (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.ticket_sessions(id),
  display_number text not null,
  attendee_count integer not null check (attendee_count in (1,2)),
  owner_token_hash bytea not null,
  idempotency_key uuid not null,
  status text not null default 'active' check (status in ('active','cancelled')),
  issued_at timestamptz not null default clock_timestamp(),
  cancelled_at timestamptz,
  unique (session_id, display_number),
  unique (session_id, owner_token_hash, idempotency_key),
  check ((status = 'active' and cancelled_at is null) or (status = 'cancelled' and cancelled_at is not null))
);
create index if not exists tickets_session_active_idx on public.tickets(session_id) where status='active';
create index if not exists tickets_owner_idx on public.tickets(owner_token_hash, issued_at desc);

-- This deliberately contains no ticket number, owner, or personal data. It is the
-- only table exposed for anon Realtime subscriptions; authoritative catalog data
-- and issue/cancel decisions are returned only by trusted RPC calls.
create table if not exists public.ticket_availability (
  session_id uuid primary key references public.ticket_sessions(id) on delete cascade,
  version bigint not null default 0,
  changed_at timestamptz not null default clock_timestamp()
);

create or replace function public.validate_ticket_session_period()
returns trigger language plpgsql set search_path=public as $$
declare p public.festival_periods;
begin
  select * into p from public.festival_periods where id=new.period_id;
  if not found or new.acceptance_starts_at < p.starts_at or new.acceptance_ends_at > p.ends_at
    or new.gather_at < p.starts_at or new.program_starts_at < p.starts_at or new.program_ends_at > p.ends_at then
    raise exception 'session_outside_period';
  end if;
  return new;
end $$;
drop trigger if exists ticket_session_period_guard on public.ticket_sessions;
create trigger ticket_session_period_guard before insert or update on public.ticket_sessions
for each row execute function public.validate_ticket_session_period();

create or replace function public.bump_ticket_availability()
returns trigger language plpgsql security definer set search_path=public as $$
declare sid uuid;
begin
  sid := case when tg_op='DELETE' then old.session_id else new.session_id end;
  insert into public.ticket_availability(session_id, version, changed_at)
  values (sid, 1, clock_timestamp())
  on conflict (session_id) do update set version=ticket_availability.version+1, changed_at=clock_timestamp();
  if tg_op='DELETE' then return old; end if;
  return new;
end $$;
drop trigger if exists tickets_availability_changed on public.tickets;
create trigger tickets_availability_changed after insert or update of status or delete on public.tickets
for each row execute function public.bump_ticket_availability();

create or replace function public.ticket_catalog()
returns jsonb language plpgsql security definer set search_path=public as $$
declare current_period public.festival_periods; next_period public.festival_periods; result jsonb; v_now timestamptz := clock_timestamp();
begin
  select * into current_period from public.festival_periods p
    where p.enabled and v_now >= p.starts_at and v_now < p.ends_at
    order by p.starts_at limit 1;
  if current_period.id is null then
    select * into next_period from public.festival_periods p where p.enabled and p.starts_at > v_now order by p.starts_at limit 1;
  end if;
  select jsonb_build_object(
    'serverNow', v_now,
    'period', case when current_period.id is null then null else jsonb_build_object('id',current_period.id,'label',current_period.label,'startsAt',current_period.starts_at,'endsAt',current_period.ends_at) end,
    'nextPeriod', case when next_period.id is null then null else jsonb_build_object('id',next_period.id,'label',next_period.label,'startsAt',next_period.starts_at,'endsAt',next_period.ends_at) end,
    'organizations', coalesce((select jsonb_agg(jsonb_build_object(
      'organizationId',o.organization_id,'enabled',o.enabled,'description',o.description,'notice',o.notice,
      'sessions', coalesce((select jsonb_agg(jsonb_build_object(
        'id',s.id,'number',s.session_number,'acceptanceStartsAt',s.acceptance_starts_at,
        'acceptanceEndsAt',s.acceptance_ends_at,'gatherAt',s.gather_at,'programStartsAt',s.program_starts_at,
        'programEndsAt',s.program_ends_at,'capacityPeople',s.capacity_people,
        'participantsPerTicket',s.participants_per_ticket,'meetingPlace',s.meeting_place,
        'reservedPeople',coalesce((select sum(t.attendee_count) from public.tickets t where t.session_id=s.id and t.status='active'),0),
        'remainingPeople',greatest(0,s.capacity_people-coalesce((select sum(t.attendee_count) from public.tickets t where t.session_id=s.id and t.status='active'),0)),
        'available', s.period_id=current_period.id and s.enabled and v_now >= s.acceptance_starts_at and v_now <= s.acceptance_ends_at and v_now < s.gather_at and s.capacity_people-coalesce((select sum(t.attendee_count) from public.tickets t where t.session_id=s.id and t.status='active'),0) >= s.participants_per_ticket
      ) order by s.gather_at,s.session_number) from public.ticket_sessions s where s.organization_id=o.organization_id and s.period_id=coalesce(current_period.id,next_period.id) and s.enabled), '[]'::jsonb)
    )) from public.ticket_organizations o where o.enabled), '[]'::jsonb)
  ) into result;
  return result;
end $$;

create or replace function public.issue_ticket(p_session_id uuid,p_owner_hash text,p_idempotency_key uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare s public.ticket_sessions; org_enabled boolean; active_period text; existing public.tickets; reserved integer; earliest uuid; new_ticket public.tickets; v_now timestamptz;
begin
  if p_owner_hash !~ '^[0-9a-f]{64}$' then raise exception 'invalid_owner_token'; end if;
  select * into s from public.ticket_sessions where id=p_session_id;
  if not found then raise exception 'ticket_session_not_found'; end if;
  -- One lock order per organization and period serializes issuance and cancel.
  perform 1 from public.ticket_sessions x where x.organization_id=s.organization_id and x.period_id=s.period_id order by x.session_number for update;
  v_now := clock_timestamp();
  select * into existing from public.tickets where session_id=p_session_id and owner_token_hash=decode(p_owner_hash,'hex') and idempotency_key=p_idempotency_key;
  if found then return jsonb_build_object('ticket',jsonb_build_object('id',existing.id,'displayNumber',existing.display_number,'status',existing.status)); end if;
  select id into active_period from public.festival_periods where enabled and v_now>=starts_at and v_now<ends_at order by starts_at limit 1;
  if active_period is null or active_period <> s.period_id then raise exception 'period_not_active'; end if;
  select enabled into org_enabled from public.ticket_organizations where organization_id=s.organization_id;
  if not coalesce(org_enabled,false) or not s.enabled then raise exception 'ticketing_disabled'; end if;
  if v_now<s.acceptance_starts_at or v_now>s.acceptance_ends_at or v_now>=s.gather_at then raise exception 'outside_acceptance_window'; end if;
  select x.id into earliest from public.ticket_sessions x
    where x.organization_id=s.organization_id and x.period_id=s.period_id and x.enabled
      and v_now>=x.acceptance_starts_at and v_now<=x.acceptance_ends_at and v_now<x.gather_at
      and x.capacity_people-coalesce((select sum(t.attendee_count) from public.tickets t where t.session_id=x.id and t.status='active'),0)>=x.participants_per_ticket
    order by x.gather_at,x.session_number limit 1;
  if earliest is distinct from s.id then raise exception 'session_not_current'; end if;
  select coalesce(sum(attendee_count),0) into reserved from public.tickets where session_id=s.id and status='active';
  if reserved+s.participants_per_ticket>s.capacity_people then raise exception 'session_full'; end if;
  insert into public.tickets(session_id,display_number,attendee_count,owner_token_hash,idempotency_key)
    values(s.id,s.session_number||'-'||s.next_ticket_number,s.participants_per_ticket,decode(p_owner_hash,'hex'),p_idempotency_key)
    returning * into new_ticket;
  update public.ticket_sessions set next_ticket_number=next_ticket_number+1 where id=s.id;
  return jsonb_build_object('ticket',jsonb_build_object('id',new_ticket.id,'displayNumber',new_ticket.display_number,'status',new_ticket.status));
end $$;

create or replace function public.cancel_ticket(p_ticket_id uuid,p_owner_hash text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare t public.tickets; s public.ticket_sessions; active_period text; v_now timestamptz;
begin
  if p_owner_hash !~ '^[0-9a-f]{64}$' then raise exception 'invalid_owner_token'; end if;
  select * into t from public.tickets where id=p_ticket_id;
  if not found or t.owner_token_hash<>decode(p_owner_hash,'hex') then raise exception 'ticket_not_found'; end if;
  select * into s from public.ticket_sessions where id=t.session_id;
  perform 1 from public.ticket_sessions x where x.organization_id=s.organization_id and x.period_id=s.period_id order by x.session_number for update;
  select * into t from public.tickets where id=p_ticket_id for update;
  if t.status='cancelled' then return jsonb_build_object('status','cancelled','alreadyCancelled',true); end if;
  v_now := clock_timestamp();
  select id into active_period from public.festival_periods where enabled and v_now>=starts_at and v_now<ends_at order by starts_at limit 1;
  if active_period is distinct from s.period_id or v_now>s.acceptance_ends_at or v_now>=s.gather_at or v_now>=s.program_starts_at then raise exception 'cancellation_closed'; end if;
  update public.tickets set status='cancelled',cancelled_at=clock_timestamp() where id=t.id;
  return jsonb_build_object('status','cancelled','alreadyCancelled',false);
end $$;

create or replace function public.my_tickets(p_owner_hash text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare active_period text; result jsonb; v_now timestamptz := clock_timestamp();
begin
  if p_owner_hash !~ '^[0-9a-f]{64}$' then raise exception 'invalid_owner_token'; end if;
  select id into active_period from public.festival_periods where enabled and v_now>=starts_at and v_now<ends_at order by starts_at limit 1;
  select jsonb_build_object('serverNow',v_now,'activePeriodId',active_period,'tickets',coalesce(jsonb_agg(jsonb_build_object(
    'id',t.id,'displayNumber',t.display_number,'attendeeCount',t.attendee_count,'status',t.status,'issuedAt',t.issued_at,
    'organizationId',s.organization_id,'periodId',s.period_id,'sessionNumber',s.session_number,'gatherAt',s.gather_at,
    'programStartsAt',s.program_starts_at,'programEndsAt',s.program_ends_at,'meetingPlace',s.meeting_place,'notice',o.notice,'description',o.description,
    'canCancel',t.status='active' and s.period_id=active_period and v_now<=s.acceptance_ends_at and v_now<s.gather_at and v_now<s.program_starts_at
  ) order by s.gather_at) filter(where t.id is not null),'[]'::jsonb)) into result
  from public.tickets t join public.ticket_sessions s on s.id=t.session_id join public.ticket_organizations o on o.organization_id=s.organization_id
  where t.owner_token_hash=decode(p_owner_hash,'hex');
  return result;
end $$;

alter table public.festival_periods enable row level security;
alter table public.ticket_organizations enable row level security;
alter table public.ticket_sessions enable row level security;
alter table public.tickets enable row level security;
alter table public.ticket_availability enable row level security;
drop policy if exists ticket_availability_public_read on public.ticket_availability;
create policy ticket_availability_public_read on public.ticket_availability for select to anon using (true);
revoke all on public.festival_periods,public.ticket_organizations,public.ticket_sessions,public.tickets from anon,authenticated;
revoke all on public.ticket_availability from anon,authenticated;
grant select on public.ticket_availability to anon;
revoke all on function public.ticket_catalog(), public.issue_ticket(uuid,text,uuid), public.cancel_ticket(uuid,text), public.my_tickets(text) from public,anon,authenticated;
grant execute on function public.ticket_catalog(), public.issue_ticket(uuid,text,uuid), public.cancel_ticket(uuid,text), public.my_tickets(text) to service_role;
do $$ begin
  alter publication supabase_realtime add table public.ticket_availability;
exception when duplicate_object then null; when undefined_object then null;
end $$;

-- Upgrade the already deployed anonymous ticket system without deleting issued
-- tickets, periods, organizations, sessions, or the owner-token hashes.
-- Ticket numbers may be reused after cancellation; UUID ticket IDs never are.

alter table public.tickets
  drop constraint if exists tickets_attendee_count_check;
alter table public.tickets
  add constraint tickets_attendee_count_check check (attendee_count between 1 and 4) not valid;
alter table public.tickets validate constraint tickets_attendee_count_check;
alter table public.tickets
  add column if not exists all_attendees_confirmed boolean not null default true;
alter table public.ticket_sessions
  drop column if exists participants_per_ticket;

alter table public.tickets
  drop constraint if exists tickets_session_id_display_number_key;
create unique index if not exists tickets_active_display_number_uidx
  on public.tickets(session_id, display_number) where status = 'active';
create index if not exists tickets_owner_time_overlap_idx
  on public.tickets(owner_token_hash, status, session_id);

-- Fail closed for the old fixed-party-size RPC. Only the new function accepting
-- an explicit, validated attendee count may issue a ticket.
revoke execute on function public.issue_ticket(uuid,text,uuid) from public,anon,authenticated,service_role;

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
        'reservedPeople',coalesce((select sum(t.attendee_count) from public.tickets t where t.session_id=s.id and t.status='active'),0),
        'remainingPeople',greatest(0,s.capacity_people-coalesce((select sum(t.attendee_count) from public.tickets t where t.session_id=s.id and t.status='active'),0)),
        'available',s.period_id=current_period.id and s.enabled and v_now>=s.acceptance_starts_at and v_now<=s.acceptance_ends_at and v_now<s.gather_at and s.capacity_people-coalesce((select sum(t.attendee_count) from public.tickets t where t.session_id=s.id and t.status='active'),0)>0
      ) order by s.gather_at,s.session_number) from public.ticket_sessions s where s.organization_id=o.organization_id and s.period_id=coalesce(current_period.id,next_period.id) and s.enabled),'[]'::jsonb)
    )) from public.ticket_organizations o where o.enabled),'[]'::jsonb)
  ) into result;
  return result;
end $$;

create or replace function public.issue_ticket(
  p_session_id uuid,
  p_owner_hash text,
  p_idempotency_key uuid,
  p_attendee_count integer,
  p_all_attendees_confirmed boolean
)
returns jsonb language plpgsql security definer set search_path=public as $$
declare
  s public.ticket_sessions;
  existing public.tickets;
  new_ticket public.tickets;
  org_enabled boolean;
  active_period text;
  reserved integer;
  earliest uuid;
  number_slot integer;
  v_now timestamptz;
begin
  if p_owner_hash !~ '^[0-9a-f]{64}$' then raise exception 'invalid_owner_token'; end if;
  if p_attendee_count is null or p_attendee_count < 1 or p_attendee_count > 4 then raise exception 'invalid_attendee_count'; end if;
  if p_all_attendees_confirmed is distinct from true then raise exception 'attendance_condition_required'; end if;
  -- Bound database lock waits; the client retries only timed-out idempotent calls.
  perform set_config('lock_timeout','8s',true);
  select * into s from public.ticket_sessions where id=p_session_id;
  if not found then raise exception 'ticket_session_not_found'; end if;

  -- Serialize this device across all organizations so overlapping reservations
  -- cannot both pass the conflict check. Then serialize capacity for the group.
  perform pg_advisory_xact_lock(hashtextextended(p_owner_hash, 0));
  perform 1 from public.ticket_sessions x where x.organization_id=s.organization_id and x.period_id=s.period_id order by x.session_number for update;
  v_now := clock_timestamp();

  select * into existing from public.tickets where session_id=p_session_id and owner_token_hash=decode(p_owner_hash,'hex') and idempotency_key=p_idempotency_key;
  if found then
    return jsonb_build_object('ticket',jsonb_build_object('id',existing.id,'displayNumber',existing.display_number,'status',existing.status,'attendeeCount',existing.attendee_count));
  end if;

  select id into active_period from public.festival_periods where enabled and v_now>=starts_at and v_now<ends_at order by starts_at limit 1;
  if active_period is null or active_period<>s.period_id then raise exception 'period_not_active'; end if;
  select enabled into org_enabled from public.ticket_organizations where organization_id=s.organization_id;
  if not coalesce(org_enabled,false) or not s.enabled then raise exception 'ticketing_disabled'; end if;
  if v_now<s.acceptance_starts_at or v_now>s.acceptance_ends_at or v_now>=s.gather_at then raise exception 'outside_acceptance_window'; end if;

  select x.id into earliest from public.ticket_sessions x
    where x.organization_id=s.organization_id and x.period_id=s.period_id and x.enabled
      and v_now>=x.acceptance_starts_at and v_now<=x.acceptance_ends_at and v_now<x.gather_at
      and x.capacity_people-coalesce((select sum(t.attendee_count) from public.tickets t where t.session_id=x.id and t.status='active'),0)>0
    order by x.gather_at,x.session_number limit 1;
  if earliest is distinct from s.id then raise exception 'session_not_current'; end if;

  select coalesce(sum(attendee_count),0) into reserved from public.tickets where session_id=s.id and status='active';
  if p_attendee_count > s.capacity_people-reserved then raise exception 'session_full'; end if;
  if exists (
    select 1 from public.tickets t join public.ticket_sessions other on other.id=t.session_id
    where t.owner_token_hash=decode(p_owner_hash,'hex') and t.status='active'
      and other.program_starts_at<s.program_ends_at and other.program_ends_at>s.program_starts_at
  ) then raise exception 'overlapping_ticket_exists'; end if;

  -- Reuse the lowest free visible number; cancelled UUIDs and rows remain intact.
  select slots.slot_number into number_slot from generate_series(1,
    (select count(*)::integer+1 from public.tickets where session_id=s.id and status='active')) as slots(slot_number)
    where not exists (select 1 from public.tickets t where t.session_id=s.id and t.status='active' and t.display_number=s.session_number||'-'||slots.slot_number::text)
    order by slots.slot_number limit 1;
  insert into public.tickets(session_id,display_number,attendee_count,owner_token_hash,idempotency_key,all_attendees_confirmed)
    values(s.id,s.session_number||'-'||number_slot,p_attendee_count,decode(p_owner_hash,'hex'),p_idempotency_key,true)
    returning * into new_ticket;
  return jsonb_build_object('ticket',jsonb_build_object('id',new_ticket.id,'displayNumber',new_ticket.display_number,'status',new_ticket.status,'attendeeCount',new_ticket.attendee_count));
end $$;

create or replace function public.cancel_ticket(p_ticket_id uuid,p_owner_hash text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare t public.tickets; s public.ticket_sessions; active_period text; v_now timestamptz;
begin
  if p_owner_hash !~ '^[0-9a-f]{64}$' then raise exception 'invalid_owner_token'; end if;
  select * into t from public.tickets where id=p_ticket_id;
  if not found or t.owner_token_hash<>decode(p_owner_hash,'hex') then raise exception 'ticket_not_found'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_owner_hash, 0));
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

-- The "my tickets" view needs only current, active tickets; omit old and
-- cancelled records from the response to reduce client transfer and stale UI.
create or replace function public.my_tickets(p_owner_hash text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare active_period text; result jsonb; v_now timestamptz := clock_timestamp();
begin
  if p_owner_hash !~ '^[0-9a-f]{64}$' then raise exception 'invalid_owner_token'; end if;
  select id into active_period from public.festival_periods
    where enabled and v_now>=starts_at and v_now<ends_at order by starts_at limit 1;
  select jsonb_build_object('serverNow',v_now,'activePeriodId',active_period,
    'tickets',coalesce(jsonb_agg(jsonb_build_object(
      'id',t.id,'displayNumber',t.display_number,'attendeeCount',t.attendee_count,
      'status',t.status,'sessionId',s.id,'organizationId',s.organization_id,'periodId',s.period_id,
      'sessionNumber',s.session_number,'gatherAt',s.gather_at,
      'programStartsAt',s.program_starts_at,'programEndsAt',s.program_ends_at,
      'meetingPlace',s.meeting_place,'notice',o.notice,
      'canCancel',v_now<=s.acceptance_ends_at and v_now<s.gather_at and v_now<s.program_starts_at
    ) order by s.gather_at) filter(where t.id is not null),'[]'::jsonb))
    into result
    from public.tickets t
      join public.ticket_sessions s on s.id=t.session_id
      join public.ticket_organizations o on o.organization_id=s.organization_id
    where t.owner_token_hash=decode(p_owner_hash,'hex')
      and t.status='active' and s.period_id=active_period;
  return result;
end $$;

create or replace function public.ticket_detail(p_ticket_id uuid,p_owner_hash text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare result jsonb; active_period text; v_now timestamptz := clock_timestamp();
begin
  if p_owner_hash !~ '^[0-9a-f]{64}$' then raise exception 'invalid_owner_token'; end if;
  select id into active_period from public.festival_periods where enabled and v_now>=starts_at and v_now<ends_at order by starts_at limit 1;
  select jsonb_build_object('id',t.id,'displayNumber',t.display_number,'attendeeCount',t.attendee_count,'status',t.status,
    'organizationId',s.organization_id,'periodId',s.period_id,'sessionNumber',s.session_number,'gatherAt',s.gather_at,
    'programStartsAt',s.program_starts_at,'programEndsAt',s.program_ends_at,'meetingPlace',s.meeting_place,
    'notice',o.notice,'description',o.description)
    into result from public.tickets t join public.ticket_sessions s on s.id=t.session_id
      join public.ticket_organizations o on o.organization_id=s.organization_id
    where t.id=p_ticket_id and t.owner_token_hash=decode(p_owner_hash,'hex') and t.status='active' and s.period_id=active_period;
  if result is null then raise exception 'ticket_invalid_or_cancelled'; end if;
  return result;
end $$;

revoke all on function public.issue_ticket(uuid,text,uuid,integer,boolean),public.ticket_detail(uuid,text) from public,anon,authenticated;
grant execute on function public.issue_ticket(uuid,text,uuid,integer,boolean),public.ticket_detail(uuid,text) to service_role;

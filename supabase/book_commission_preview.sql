-- Atomic open-payout booking for the commission report (v12.35).
-- Applied to the existing SolarUniverse Supabase project on 2026-12-18.
create or replace function public.book_commission_preview(
 p_org uuid, p_rows jsonb, p_vat numeric, p_first numeric, p_report uuid, p_date date
) returns jsonb
language plpgsql security invoker set search_path = ''
as $$
declare
 item jsonb; proj public.projects%rowtype; fin public.project_financials%rowtype;
 a public.advisors%rowtype; actual_snapshot jsonb; versions jsonb := '[]'::jsonb;
 new_version bigint; project_id_arg uuid; adviser_id_arg uuid; kind_arg text;
 net_arg numeric; gross_arg numeric;
begin
 if auth.uid() is null or not exists (
   select 1 from public.organization_members m where m.organization_id=p_org
    and m.user_id=auth.uid() and m.active and m.role='admin'
 ) then raise exception 'Nur Administratoren dürfen Provisionsvorschläge erfassen.' using errcode='42501'; end if;
 if p_rows is null or jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) not between 1 and 1000
    or p_report is null or p_date is null then raise exception 'Ungültige Provisionsauswahl.'; end if;
 if not exists(select 1 from public.app_settings s where s.organization_id=p_org
   and s.vat_rate=p_vat and s.first_payout_rate=p_first) then
   raise exception 'Provisionseinstellungen wurden geändert. Bitte neu laden.' using errcode='40001';
 end if;
 if (select count(distinct x->>'projectId') from jsonb_array_elements(p_rows) x) <> jsonb_array_length(p_rows)
   or (select count(distinct x->>'advisorId') from jsonb_array_elements(p_rows) x) <> 1 then
   raise exception 'Nur eine Position je Projekt und ein Berater pro Report sind erlaubt.';
 end if;
 for item in select x from jsonb_array_elements(p_rows) x order by x->>'projectId' loop
   project_id_arg := (item->>'projectId')::uuid; adviser_id_arg := (item->>'advisorId')::uuid;
   kind_arg := item->>'type'; net_arg := (item->>'net')::numeric; gross_arg := (item->>'gross')::numeric;
   if net_arg is null or gross_arg is null or net_arg <= 0 or gross_arg < net_arg
     or net_arg <> round(net_arg,2) or gross_arg <> round(gross_arg,2)
     or net_arg = 'NaN'::numeric or gross_arg = 'NaN'::numeric
     or net_arg > 1000000000 or gross_arg > 1000000000
     or kind_arg is null or kind_arg not in ('80 % Abschlag','Schlusszahlung') then
     raise exception 'Ungültiger Provisionsbetrag oder Typ.';
   end if;
   select * into proj from public.projects p where p.id=project_id_arg
      and p.organization_id=p_org and p.archived_at is null for update;
   if not found or proj.row_version is distinct from (item->>'projectVersion')::bigint
      or lower(trim(proj.status))='storniert'
      or (lower(trim(proj.status))='abgeschlossen') is distinct from (kind_arg='Schlusszahlung') then
      raise exception 'Projekt wurde geändert. Bitte neu laden und Auswahl prüfen.' using errcode='40001';
   end if;
   select * into fin from public.project_financials f where f.project_id=project_id_arg for update;
   if not found or fin.row_version is distinct from (item->>'financialVersion')::bigint then
      raise exception 'Kalkulation wurde geändert. Bitte neu laden und Auswahl prüfen.' using errcode='40001';
   end if;
   select * into a from public.advisors b where b.id=adviser_id_arg and b.organization_id=p_org;
   if not found then raise exception 'Berater nicht gefunden.'; end if;
   -- Compare all existing payouts, including paid and already-open items.
   perform 1 from public.payouts p where p.project_id=project_id_arg order by p.id for update;
   select coalesce(jsonb_agg(jsonb_build_object(
     'id',p.id,'advisorId',p.advisor_id,'net',round(p.net_amount*100),
     'gross',round(p.gross_amount*100),'status',p.status) order by p.id),'[]'::jsonb)
     into actual_snapshot from public.payouts p where p.project_id=project_id_arg;
   if actual_snapshot is distinct from item->'snapshot' then
      raise exception 'Auszahlungen wurden geändert. Bitte neu laden und Auswahl prüfen.' using errcode='40001';
   end if;
   insert into public.payouts(id,project_id,advisor_id,advisor_name_snapshot,payout_date,payout_type,gross_amount,net_amount,status,notes)
   values ((item->>'id')::uuid,project_id_arg,adviser_id_arg,a.name,p_date,kind_arg,gross_arg,net_arg,'Offen',
     'Provisionsübersicht ' || p_report::text || ' – Fälligkeit prüfen');
   -- Existing optimistic concurrency mechanism: invalidate stale project editors.
   -- The trigger updates the technical row_version, not the project status.
   update public.projects set row_version=proj.row_version where id=project_id_arg returning row_version into new_version;
   if not found then raise exception 'Projektversion konnte nicht aktualisiert werden.'; end if;
   versions := versions || jsonb_build_array(jsonb_build_object('projectId',project_id_arg,'version',new_version));
 end loop;
 return versions;
end;
$$;
revoke all on function public.book_commission_preview(uuid,jsonb,numeric,numeric,uuid,date) from public, anon;
grant execute on function public.book_commission_preview(uuid,jsonb,numeric,numeric,uuid,date) to authenticated;

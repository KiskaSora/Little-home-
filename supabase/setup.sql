-- Little Home 0.2. Run once in a fresh Supabase project SQL editor.
begin;
create schema if not exists lh_private;
revoke all on schema lh_private from public, anon, authenticated;
create table if not exists lh_private.worlds(
 id uuid primary key default gen_random_uuid(), owner uuid not null references auth.users(id),
 name text not null check(char_length(name) between 1 and 80),
 invite uuid unique not null default gen_random_uuid(),
 minute integer not null default 480, running boolean not null default false,
 last_tick timestamptz not null default now(), created timestamptz not null default now()
);
create table if not exists lh_private.members(
 world uuid references lh_private.worlds(id) on delete cascade,
 user_id uuid references auth.users(id), nick text not null check(char_length(nick) between 1 and 40),
 primary key(world,user_id)
);
create table if not exists lh_private.residents(
 id uuid primary key default gen_random_uuid(), world uuid not null references lh_private.worlds(id) on delete cascade,
 owner uuid not null references auth.users(id), name text not null check(char_length(name) between 1 and 40),
 job text not null default 'Без работы', traits jsonb not null default '[]', likes jsonb not null default '{}',
 avatar text not null default '', room text not null default 'living', action text not null default 'Осваивается дома',
 hunger integer not null default 75, energy integer not null default 75, social integer not null default 65, mood integer not null default 70
);
create index if not exists lh_residents_world on lh_private.residents(world);
create table if not exists lh_private.relations(
 a uuid references lh_private.residents(id) on delete cascade,b uuid references lh_private.residents(id) on delete cascade,
 affinity integer not null default 35, romance integer not null default 0, allowed boolean not null default false,
 primary key(a,b), check(a<>b)
);
create table if not exists lh_private.events(
 id bigint generated always as identity primary key,world uuid not null references lh_private.worlds(id) on delete cascade,
 minute integer not null, body text not null
);
create index if not exists lh_events_world on lh_private.events(world,id desc);
alter table lh_private.worlds enable row level security;
alter table lh_private.members enable row level security;
alter table lh_private.residents enable row level security;
alter table lh_private.relations enable row level security;
alter table lh_private.events enable row level security;
revoke all on all tables in schema lh_private from public,anon,authenticated;

create or replace function public.lh_house(op text, arg jsonb default '{}')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
 u uuid:=auth.uid(); w uuid; wid uuid; wr lh_private.worlds%rowtype;
 p lh_private.residents%rowtype; q lh_private.residents%rowtype;
 ra uuid; rb uuid; n text; player_nick text; v text; action_name text; room_name text;
 steps integer; i integer; used uuid[]; h integer; e integer; s integer; m integer;
 score numeric; best numeric; candidate record; nowtime timestamptz:=clock_timestamp();
 tr jsonb; lk jsonb; av text; jb text;
begin
 if u is null then raise exception 'Нужен вход в аккаунт'; end if;
 if op='list' then
  return coalesce((select jsonb_agg(jsonb_build_object('id',x.id,'name',x.name,'host',x.owner=u) order by x.created desc) from lh_private.worlds x join lh_private.members y on y.world=x.id where y.user_id=u),'[]');
 end if;
 if op in ('create','join') then
  player_nick:=left(btrim(coalesce(arg->>'nick','')),40);
  if player_nick='' then raise exception 'Введите имя игрока'; end if;
  if op='create' then
   perform pg_advisory_xact_lock(hashtext(u::text)::bigint);
   if (select count(*) from lh_private.worlds where owner=u)>=10 then raise exception 'Лимит домов: 10'; end if;
   n:=left(btrim(coalesce(arg->>'name','')),80);
   if n='' then raise exception 'Введите название'; end if;
   insert into lh_private.worlds(owner,name) values(u,n) returning id into w;
  else
   select id into w from lh_private.worlds where invite=(arg->>'code')::uuid for update;
   if w is null then raise exception 'Приглашение недействительно'; end if;
   if not exists(select 1 from lh_private.members where world=w and user_id=u) and (select count(*) from lh_private.members where world=w)>=12 then raise exception 'Дом заполнен'; end if;
  end if;
  insert into lh_private.members(world,user_id,nick) values(w,u,player_nick) on conflict(world,user_id) do nothing;
  return jsonb_build_object('id',w);
 end if;
 w:=(arg->>'world')::uuid;
 select * into wr from lh_private.worlds where id=w for update;
 if not found or not exists(select 1 from lh_private.members where world=w and user_id=u) then raise exception 'Нет доступа к дому'; end if;
 if op in ('start','pause','step','rotate','rename') and wr.owner<>u then raise exception 'Только хозяин дома'; end if;
 if op='rotate' then update lh_private.worlds set invite=gen_random_uuid() where id=w;
 elsif op='rename' then
  n:=left(btrim(coalesce(arg->>'name','')),80); if n='' then raise exception 'Введите название'; end if;
  update lh_private.worlds set name=n where id=w;
 elsif op in ('add','edit') then
  n:=left(btrim(coalesce(arg->>'name','')),40); if n='' then raise exception 'Введите имя'; end if;
  jb:=left(coalesce(arg->>'job','Без работы'),40);
  tr:=coalesce(arg->'traits','[]'); lk:=coalesce(arg->'likes','{}'); av:=coalesce(arg->>'avatar','');
  if jsonb_typeof(tr)<>'array' or jsonb_array_length(tr)>30 or length(tr::text)>2000 or jsonb_typeof(lk)<>'object' or length(lk::text)>2000 then raise exception 'Некорректный профиль'; end if;
  if exists(select 1 from jsonb_each(lk) x where x.value not in ('-1'::jsonb,'0'::jsonb,'1'::jsonb)) then raise exception 'Некорректные предпочтения'; end if;
  if length(av)>120000 or (av<>'' and av !~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$') then raise exception 'Некорректный аватар'; end if;
  if op='add' then
   if (select count(*) from lh_private.residents where world=w)>=12 then raise exception 'Лимит жильцов: 12'; end if;
   insert into lh_private.residents(world,owner,name,job,traits,likes,avatar) values(w,u,n,jb,tr,lk,av);
   insert into lh_private.events(world,minute,body) values(w,wr.minute,n||' заселяется в дом.');
  else
   update lh_private.residents set name=n,job=jb,traits=tr,likes=lk,avatar=av where id=(arg->>'id')::uuid and world=w and owner=u;
   if not found then raise exception 'Можно менять только своих жильцов'; end if;
  end if;
 elsif op='delete' then
  delete from lh_private.residents where id=(arg->>'id')::uuid and world=w and owner=u;
  if not found then raise exception 'Можно удалять только своих жильцов'; end if;
 elsif op='relation' then
  ra:=(arg->>'a')::uuid; rb:=(arg->>'b')::uuid;
  if ra=rb or not exists(select 1 from lh_private.residents where id=ra and world=w and owner=u) or not exists(select 1 from lh_private.residents where id=rb and world=w) then raise exception 'Нет права менять отношения'; end if;
  insert into lh_private.relations(a,b,allowed) values(ra,rb,coalesce((arg->>'allowed')::boolean,false)) on conflict(a,b) do update set allowed=excluded.allowed;
 elsif op not in ('get','start','pause','step') then raise exception 'Неизвестная команда';
 end if;
 nowtime:=clock_timestamp();
 steps:=case when wr.running then least(96,greatest(0,floor(extract(epoch from (nowtime-wr.last_tick))/10)::integer)) else 0 end;
 if op='start' and not wr.running then wr.running:=true;wr.last_tick:=nowtime; end if;
 if op='step' and not wr.running then steps:=1; end if;
 if steps>0 then
  for i in 1..steps loop
   wr.minute:=wr.minute+15; used:='{}';
   update lh_private.residents set hunger=greatest(0,hunger-5),energy=greatest(0,energy-4),social=greatest(0,social-3),mood=greatest(0,mood-case when hunger<20 or energy<20 then 4 else 1 end) where world=w;
   for p in select * from lh_private.residents where world=w order by random() loop
    if p.id=any(used) then continue; end if;
    used:=array_append(used,p.id); h:=0;e:=0;s:=0;m:=0;
    if p.hunger<35 then action_name:='Готовит еду';room_name:='kitchen';h:=35;
    elsif p.energy<35 then action_name:='Отдыхает';room_name:='bed';e:=32;
    else
     select * into q from lh_private.residents z where z.world=w and z.id<>p.id and not(z.id=any(used)) and z.hunger>=25 and z.energy>=25 order by random() limit 1;
     if found and random()<(case when p.traits ? 'Застенчивость' then .30 else .55 end+(100-p.social)*.003) then
      insert into lh_private.relations(a,b) values(p.id,q.id),(q.id,p.id) on conflict do nothing;
      if exists(select 1 from lh_private.relations r join lh_private.relations z on z.a=r.b and z.b=r.a where r.a=p.id and r.b=q.id and r.allowed and z.allowed and r.affinity>=45 and z.affinity>=45) and coalesce(p.likes->>'Объятия','0')<>'-1' and coalesce(q.likes->>'Объятия','0')<>'-1' and random()<(case when p.traits ? 'Тактильность' then .8 else .45 end) then
       action_name:='Обнимается с '; update lh_private.relations set romance=least(100,romance+3) where (a=p.id and b=q.id) or (a=q.id and b=p.id);
      else action_name:='Беседует с '; end if;
      update lh_private.relations set affinity=least(100,affinity+2) where (a=p.id and b=q.id) or (a=q.id and b=p.id);
      update lh_private.residents set action=action_name||p.name,social=least(100,social+20),mood=least(100,mood+4) where id=q.id;
      used:=array_append(used,q.id);room_name:=q.room;action_name:=action_name||q.name;s:=24;m:=5;
     else
      select x.act,x.rm into action_name,room_name from (values
       ('Пьёт чай','kitchen','Чай'),('Читает книгу','living','Чтение'),('Рисует','studio','Рисование'),('Гуляет в саду','garden','Прогулки'),('Занимается рукоделием','studio','Рукоделие'),('Наводит порядок','living','Уборка'),('Умывается','bath',''),('Отдыхает в одиночестве','bed','Сон')) x(act,rm,lk)
       order by random()*40+case p.likes->>x.lk when '1' then 20 when '-1' then -40 else 0 end+case when x.lk='Рисование' and p.job='Художник' then 12 else 0 end desc limit 1;
      m:=5; if room_name='bed' then e:=12; end if;
     end if;
    end if;
    update lh_private.residents set room=room_name,action=action_name,hunger=least(100,hunger+h),energy=least(100,energy+e),social=least(100,social+s),mood=least(100,mood+m) where id=p.id;
    insert into lh_private.events(world,minute,body) values(w,wr.minute,p.name||' · '||action_name);
   end loop;
  end loop;
  if wr.running then wr.last_tick:=case when steps=96 then nowtime else wr.last_tick+make_interval(secs=>steps*10) end; else wr.last_tick:=nowtime; end if;
 end if;
 if op='pause' then wr.running:=false;wr.last_tick:=nowtime; end if;
 if steps>0 or op in ('start','pause') then update lh_private.worlds set minute=wr.minute,running=wr.running,last_tick=wr.last_tick where id=w; end if;
 delete from lh_private.events where world=w and id < coalesce((select id from lh_private.events where world=w order by id desc offset 249 limit 1),0);
 return jsonb_build_object(
 'world',(select jsonb_build_object('id',x.id,'name',x.name,'minute',x.minute,'running',x.running,'host',x.owner=u,'invite',case when x.owner=u then x.invite else null end) from lh_private.worlds x where x.id=w),
 'members',coalesce((select jsonb_agg(jsonb_build_object('id',user_id,'nick',members.nick,'me',user_id=u)) from lh_private.members where world=w),'[]'),
 'residents',coalesce((select jsonb_agg(to_jsonb(z)||jsonb_build_object('mine',z.owner=u) order by z.name) from lh_private.residents z where z.world=w),'[]'),
 'relations',coalesce((select jsonb_agg(to_jsonb(r)) from lh_private.relations r join lh_private.residents x on x.id=r.a where x.world=w),'[]'),
 'events',coalesce((select jsonb_agg(to_jsonb(t) order by t.id desc) from (select id,minute,body from lh_private.events where world=w order by id desc limit 60)t),'[]'));
end $$;
revoke all on function public.lh_house(text,jsonb) from public,anon,authenticated;
grant execute on function public.lh_house(text,jsonb) to authenticated;
commit;
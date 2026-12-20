-- Extension additive du schéma koki_sport existant. À appliquer après les migrations Clubs.
begin;
create table koki_sport.basket_rules (
 competition_id uuid primary key references koki_sport.competitions(id) on delete cascade,
 win_points integer not null default 2 check(win_points between 0 and 10),
 loss_points integer not null default 1 check(loss_points between 0 and 10),
 forfeit_points integer not null default 0 check(forfeit_points between 0 and 10),
 regulation_periods integer not null default 4 check(regulation_periods between 2 and 8),
 period_seconds integer not null default 600 check(period_seconds between 60 and 3600),
 overtime_seconds integer not null default 300 check(overtime_seconds between 60 and 1800),
 revision integer not null default 1
);
create table koki_sport.basket_games (
 match_id uuid primary key references koki_sport.matches(id) on delete cascade,
 periods jsonb not null default '[]' check(jsonb_typeof(periods)='array'),
 current_period integer not null default 1 check(current_period between 1 and 12),
 clock_seconds integer not null default 0 check(clock_seconds between 0 and 3600),
 possession text check(possession in ('home','away','unknown')),
 forfeit text check(forfeit in ('home','away')),
 revision integer not null default 1,
 updated_at timestamptz not null default now()
);
create table koki_sport.basket_stats (
 match_id uuid not null references koki_sport.matches(id) on delete cascade,
 player_id uuid not null references koki_sport.players(id) on delete cascade,
 stats jsonb not null,
 revision integer not null default 1,
 primary key(match_id,player_id)
);
create table koki_sport.basket_plays (
 id uuid primary key default gen_random_uuid(),
 match_id uuid not null references koki_sport.matches(id) on delete cascade,
 player_id uuid references koki_sport.players(id) on delete set null,
 period integer not null check(period between 1 and 12),
 clock_seconds integer not null check(clock_seconds between 0 and 3600),
 kind text not null check(kind in ('shot_2','shot_3','free_throw','rebound','assist','steal','block','turnover','foul','substitution','timeout','note')),
 side text not null check(side in ('home','away')),
 note text not null default '' check(length(note)<=300),
 created_at timestamptz not null default now()
);
create index on koki_sport.basket_plays(match_id,created_at);
alter table koki_sport.basket_rules enable row level security;
alter table koki_sport.basket_games enable row level security;
alter table koki_sport.basket_stats enable row level security;
alter table koki_sport.basket_plays enable row level security;
revoke all on koki_sport.basket_rules,koki_sport.basket_games,koki_sport.basket_stats,koki_sport.basket_plays from public,anon,authenticated;

-- Strict integer parsing for score sheets. Missing counters are zero.
create function koki_sport.basket_int(j jsonb,k text,lim integer default 999)
returns integer language plpgsql immutable set search_path='' as $$
declare v text:=j->>k;
begin
 if v is null then return 0; end if;
 if v !~ '^[0-9]{1,9}$' or v::integer>lim then raise exception 'Valeur invalide : %',k; end if;
 return v::integer;
end $$;
create function koki_sport.basket_points(j jsonb)
returns integer language sql immutable set search_path='' as $$
 select 2*koki_sport.basket_int(j,'made2',99)+3*koki_sport.basket_int(j,'made3',99)+koki_sport.basket_int(j,'ft',99)
$$;
-- Ranking uses completed games only. Head-to-head mini-league for tied teams,
-- followed by overall point difference and points scored.
create function koki_sport.basket_standings(cid uuid)
returns jsonb language sql stable set search_path='' as $$
 with rules as (
  select coalesce((select win_points from koki_sport.basket_rules where competition_id=cid),2) w,
         coalesce((select loss_points from koki_sport.basket_rules where competition_id=cid),1) l,
         coalesce((select forfeit_points from koki_sport.basket_rules where competition_id=cid),0) f
 ), games as (
  select m.home_team_id h,m.away_team_id a,m.score_home sh,m.score_away sa,g.forfeit
  from koki_sport.matches m left join koki_sport.basket_games g on g.match_id=m.id
  where m.competition_id=cid and m.statut='Terminé' and m.score_home is not null
 ), sides as (
  select h team,a opponent,sh scored,sa conceded,forfeit='home' forfeited from games
  union all select a,h,sa,sh,forfeit='away' from games
 ), results as (
  select s.*,case when forfeited then f when scored>conceded then w else l end pts
  from sides s cross join rules
 ), totals as (
  select t.id,t.nom,t.is_self, count(r.team)::int played,
    count(*) filter(where r.scored>r.conceded)::int wins,
    count(*) filter(where r.scored<r.conceded)::int losses,
    coalesce(sum(r.scored),0)::int scored,coalesce(sum(r.conceded),0)::int conceded,
    coalesce(sum(r.pts),0)::int pts
  from koki_sport.competition_teams t left join results r on r.team=t.id
  where t.competition_id=cid group by t.id,t.nom,t.is_self
 ), mini as (
  select t.id,coalesce(sum(r.pts),0) pts,coalesce(sum(r.scored-r.conceded),0) diff,coalesce(sum(r.scored),0) scored
  from totals t left join results r on r.team=t.id and exists(select 1 from totals o where o.id=r.opponent and o.pts=t.pts)
  group by t.id
 )
 select coalesce(jsonb_agg(jsonb_build_object('equipe',t.nom,'moi',t.is_self,'joues',t.played,
  'gagnes',t.wins,'nuls',0,'perdus',t.losses,'bp',t.scored,'bc',t.conceded,'diff',t.scored-t.conceded,'points',t.pts)
  order by t.pts desc,mi.pts desc,mi.diff desc,mi.scored desc,(t.scored-t.conceded) desc,t.scored desc,t.nom,t.id),'[]'::jsonb)
 from totals t join mini mi on mi.id=t.id
$$;

create function public.koki_basket(command text,input jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
 m koki_sport.matches; c koki_sport.clubs; co koki_sport.competitions; p koki_sport.players;
 g koki_sport.basket_games; st koki_sport.basket_stats; rules koki_sport.basket_rules;
 mid uuid; pid uuid; cid uuid; club uuid; v jsonb; per jsonb; arr jsonb; total_h integer:=0; total_a integer:=0;
 idx integer:=0; hp integer; ap integer; cp integer; secs integer; side text; kind text; rev integer; k text;
 result jsonb; rid uuid; cnt integer;
begin
 if input is null or jsonb_typeof(input)<>'object' or octet_length(input::text)>65536 then raise exception 'Requête invalide'; end if;
 -- Public read returns only team-level data of active basketball academies.
 if command in ('public','live') then
  perform koki_sport.keys(input,'{club_id}');
  club:=koki_sport.u(input,'club_id');
  select * into c from koki_sport.clubs where id=club and statut='Actif' and discipline='Basket-ball';
  if c.id is null then return '{}'::jsonb; end if;
  return jsonb_build_object('leaders',case when command='public' then coalesce((
   select jsonb_agg(jsonb_build_object('nom',z.nom,'matchs',z.matchs,'points',z.points,'rebonds',z.rebonds,'passes',z.passes) order by z.points desc,z.nom)
   from (select koki_sport.public_name(s.player_id) nom,count(*)::int matchs,sum(koki_sport.basket_points(s.stats))::int points,
     sum(koki_sport.basket_int(s.stats,'off_reb')+koki_sport.basket_int(s.stats,'def_reb'))::int rebonds,
     sum(koki_sport.basket_int(s.stats,'assists'))::int passes
    from koki_sport.basket_stats s join koki_sport.matches mt on mt.id=s.match_id
    join koki_sport.player_consents pc on pc.player_id=s.player_id and pc.statut='actif' and pc.stats and pc.nom_public<>'aucun'
    where mt.club_id=club and mt.statut='Terminé' and koki_sport.public_name(s.player_id) is not null
    group by s.player_id order by points desc limit 10) z),'[]'::jsonb) else '[]'::jsonb end,
   'games',coalesce((select jsonb_agg(jsonb_build_object('match_id',m2.id,'periods',g2.periods,
   'current_period',g2.current_period,'clock_seconds',g2.clock_seconds,'possession',g2.possession,'forfeit',g2.forfeit,'score_home',m2.score_home,'score_away',m2.score_away,'statut',m2.statut) order by m2.date_match desc)
   from koki_sport.basket_games g2 join koki_sport.matches m2 on m2.id=g2.match_id where m2.club_id=club and m2.statut<>'Annulé'),'[]'::jsonb),'standings',case when command='public' then coalesce((select jsonb_object_agg(c2.id::text,koki_sport.basket_standings(c2.id)) from koki_sport.competitions c2 where c2.club_id=club and c2.statut<>'archivée'),'{}'::jsonb) else '{}'::jsonb end);
 end if;
 perform koki_sport.actor();
 if command='season' then
  perform koki_sport.keys(input,'{club_id,categorie_id}');
  club:=koki_sport.u(input,'club_id'); cid:=koki_sport.u(input,'categorie_id');
  if not exists(select 1 from koki_sport.clubs where id=club and discipline='Basket-ball') or
     not exists(select 1 from koki_sport.categories where id=cid and club_id=club) then perform koki_sport.deny(); end if;
  perform koki_sport.require(club,'sport',cid);
  return coalesce((select jsonb_agg(row_data order by (row_data->>'points')::int desc) from (
   select jsonb_build_object('player_id',pl.id,'nom',pl.prenom||' '||pl.nom,'matchs',count(*),
    'points',sum(koki_sport.basket_points(s.stats)),
    'rebonds',sum(koki_sport.basket_int(s.stats,'off_reb')+koki_sport.basket_int(s.stats,'def_reb')),
    'passes',sum(koki_sport.basket_int(s.stats,'assists')),'interceptions',sum(koki_sport.basket_int(s.stats,'steals')),
    'contres',sum(koki_sport.basket_int(s.stats,'blocks')),'pertes',sum(koki_sport.basket_int(s.stats,'turnovers')),
    'fautes',sum(koki_sport.basket_int(s.stats,'fouls')),'secondes',sum(koki_sport.basket_int(s.stats,'seconds'))) row_data
   from koki_sport.basket_stats s join koki_sport.players pl on pl.id=s.player_id
   join koki_sport.matches mt on mt.id=s.match_id where mt.club_id=club and mt.categorie_id=cid and mt.statut='Terminé'
   group by pl.id,pl.prenom,pl.nom) q),'[]'::jsonb);
 elsif command in ('rules_get','rules_save','standings') then
  cid:=koki_sport.u(input,'competition_id');
  select * into co from koki_sport.competitions where id=cid for update;
  if co.id is null then perform koki_sport.deny(); end if;
  club:=co.club_id;
 else
  mid:=koki_sport.u(input,'match_id');
  select * into m from koki_sport.matches where id=mid for update;
  if m.id is null then perform koki_sport.deny(); end if;
  club:=m.club_id;
 end if;
 select * into c from koki_sport.clubs where id=club and discipline='Basket-ball';
 if c.id is null then perform koki_sport.deny(); end if;
 perform koki_sport.require(club,case when command in ('rules_get','standings') then 'read' else 'sport' end,
  case when mid is not null then m.categorie_id else co.categorie_id end);
 if command='standings' then
  perform koki_sport.keys(input,'{competition_id}');
  return koki_sport.basket_standings(cid);
 elsif command='rules_get' then
  perform koki_sport.keys(input,'{competition_id}');
  select * into rules from koki_sport.basket_rules where competition_id=cid;
  if rules.competition_id is not null then return to_jsonb(rules); end if;
  return jsonb_build_object('competition_id',cid,'win_points',2,'loss_points',1,'forfeit_points',0,'period_seconds',600,'overtime_seconds',300,'regulation_periods',4,'revision',0);
 elsif command='rules_save' then
  perform koki_sport.keys(input,'{competition_id,revision,win_points,loss_points,forfeit_points,period_seconds,overtime_seconds,regulation_periods}');
  select * into rules from koki_sport.basket_rules where competition_id=cid;
  rev:=koki_sport.basket_int(input,'revision',2147483647);
  if rev<>coalesce(rules.revision,0) then raise exception 'Règles modifiées ailleurs. Rechargez la page.'; end if;
  insert into koki_sport.basket_rules(competition_id,win_points,loss_points,forfeit_points,period_seconds,overtime_seconds,regulation_periods)
   values(cid,koki_sport.basket_int(input,'win_points',10),koki_sport.basket_int(input,'loss_points',10),
    koki_sport.basket_int(input,'forfeit_points',10),koki_sport.basket_int(input,'period_seconds',3600),koki_sport.basket_int(input,'overtime_seconds',1800),koki_sport.basket_int(input,'regulation_periods',8))
   on conflict(competition_id) do update set win_points=excluded.win_points,loss_points=excluded.loss_points,
    forfeit_points=excluded.forfeit_points,period_seconds=excluded.period_seconds,overtime_seconds=excluded.overtime_seconds,regulation_periods=excluded.regulation_periods,revision=basket_rules.revision+1
   returning * into rules;
  return to_jsonb(rules);
 end if;
 if mid is null then perform koki_sport.deny(); end if;
 select * into g from koki_sport.basket_games where match_id=mid;
 if command='get' then
  perform koki_sport.keys(input,'{match_id}');
  return jsonb_build_object('game',case when g.match_id is null then jsonb_build_object('match_id',mid,'periods','[]'::jsonb,'revision',0,'current_period',1,'clock_seconds',0) else to_jsonb(g) end,
   'stats',coalesce((select jsonb_agg(jsonb_build_object('player_id',s.player_id,'stats',s.stats,'revision',s.revision,'points',koki_sport.basket_points(s.stats)))
     from koki_sport.basket_stats s where s.match_id=mid),'[]'::jsonb),
   'plays',coalesce((select jsonb_agg(to_jsonb(b) order by b.created_at,b.id) from koki_sport.basket_plays b where b.match_id=mid),'[]'::jsonb));
 elsif command='game_save' then
  perform koki_sport.keys(input,'{match_id,revision,periods,current_period,clock_seconds,possession,forfeit,statut}');
  rev:=koki_sport.basket_int(input,'revision',2147483647);
  if rev<>coalesce(g.revision,0) then raise exception 'Match modifié ailleurs. Rechargez la page.'; end if;
  arr:=input->'periods';
  if jsonb_typeof(arr) is distinct from 'array' or jsonb_array_length(arr)>12 then raise exception 'Périodes invalides'; end if;
  for per in select value from jsonb_array_elements(arr) loop
   if jsonb_typeof(per)<>'object' then raise exception 'Période invalide'; end if;
   perform koki_sport.keys(per,'{home,away,fouls_home,fouls_away,timeouts_home,timeouts_away}');
   total_h:=total_h+koki_sport.basket_int(per,'home',200); total_a:=total_a+koki_sport.basket_int(per,'away',200);
   perform koki_sport.basket_int(per,'fouls_home',99); perform koki_sport.basket_int(per,'fouls_away',99);
   perform koki_sport.basket_int(per,'timeouts_home',99); perform koki_sport.basket_int(per,'timeouts_away',99); idx:=idx+1;
  end loop;
  side:=nullif(input->>'forfeit','');
  if side is not null and side not in ('home','away') then raise exception 'Forfait invalide'; end if;
  if side is not null then total_h:=case when side='home' then 0 else 20 end; total_a:=case when side='away' then 0 else 20 end; end if;
  if input->>'statut' is null or input->>'statut' not in ('À venir','En direct','Terminé','Reporté','Annulé') then raise exception 'Statut invalide'; end if;
  if input->>'statut'='Terminé' and side is null then
   if idx<coalesce((select regulation_periods from koki_sport.basket_rules where competition_id=m.competition_id),4) then raise exception 'Complétez les périodes réglementaires'; end if;
   if total_h=total_a then raise exception 'Ajoutez une prolongation pour départager les équipes'; end if;
  end if;
  if input->>'statut'='En direct' and idx=0 then raise exception 'Ajoutez une période'; end if;
  cp:=koki_sport.basket_int(input,'current_period',12); secs:=koki_sport.basket_int(input,'clock_seconds',3600);
  if cp<1 or (idx>0 and cp>idx) or (idx=0 and input->>'statut' in ('En direct','Terminé')) then raise exception 'Période invalide'; end if;
  if secs>coalesce((select case when cp<=regulation_periods then period_seconds else overtime_seconds end from koki_sport.basket_rules where competition_id=m.competition_id),case when cp<=4 then 600 else 300 end) then raise exception 'Horloge invalide'; end if;
  insert into koki_sport.basket_games(match_id,periods,current_period,clock_seconds,possession,forfeit)
   values(mid,arr,cp,secs,nullif(input->>'possession',''),side)
   on conflict(match_id) do update set periods=excluded.periods,current_period=excluded.current_period,clock_seconds=excluded.clock_seconds,
    possession=excluded.possession,forfeit=excluded.forfeit,revision=basket_games.revision+1,updated_at=now() returning * into g;
  update koki_sport.matches set score_home=case when input->>'statut' in ('En direct','Terminé') then total_h else null end,
    score_away=case when input->>'statut' in ('En direct','Terminé') then total_a else null end,statut=input->>'statut' where id=mid;
  return to_jsonb(g);
 elsif command='stats_save' then
  perform koki_sport.keys(input,'{match_id,player_id,revision,stats}');
  pid:=koki_sport.u(input,'player_id');
  select * into p from koki_sport.players where id=pid and club_id=club and categorie_id=m.categorie_id;
  if p.id is null then perform koki_sport.deny(); end if;
  v:=input->'stats'; if jsonb_typeof(v) is distinct from 'object' then raise exception 'Statistiques invalides'; end if;
  perform koki_sport.keys(v,'{made2,attempt2,made3,attempt3,ft,ft_attempts,off_reb,def_reb,assists,steals,blocks,turnovers,fouls,seconds,starter,on_court}');
  foreach k in array array['made2','attempt2','made3','attempt3','ft','ft_attempts','off_reb','def_reb','assists','steals','blocks','turnovers','fouls'] loop
   perform koki_sport.basket_int(v,k,99);
  end loop;
  perform koki_sport.basket_int(v,'seconds',7200);
  if koki_sport.basket_int(v,'made2')>koki_sport.basket_int(v,'attempt2') or koki_sport.basket_int(v,'made3')>koki_sport.basket_int(v,'attempt3') or koki_sport.basket_int(v,'ft')>koki_sport.basket_int(v,'ft_attempts') then raise exception 'Tirs réussis supérieurs aux tentatives'; end if;
  if (v ? 'starter' and jsonb_typeof(v->'starter')<>'boolean') or (v ? 'on_court' and jsonb_typeof(v->'on_court')<>'boolean') then raise exception 'Présence invalide'; end if;
  if coalesce((v->>'on_court')::boolean,false) then
   select count(*) into cnt from koki_sport.basket_stats where match_id=mid and player_id<>pid and stats->>'on_court'='true';
   if cnt>=5 then raise exception 'Cinq joueurs sont déjà sur le terrain'; end if;
  end if;
  select * into st from koki_sport.basket_stats where match_id=mid and player_id=pid;
  if koki_sport.basket_int(input,'revision',2147483647)<>coalesce(st.revision,0) then raise exception 'Statistiques modifiées ailleurs. Rechargez la page.'; end if;
  insert into koki_sport.basket_stats(match_id,player_id,stats) values(mid,pid,v)
   on conflict(match_id,player_id) do update set stats=excluded.stats,revision=basket_stats.revision+1 returning * into st;
  return to_jsonb(st)||jsonb_build_object('points',koki_sport.basket_points(st.stats));
 elsif command='play_add' then
  perform koki_sport.keys(input,'{match_id,player_id,period,clock_seconds,kind,side,note}');
  pid:=koki_sport.u(input,'player_id',false);
  if pid is not null and not exists(select 1 from koki_sport.players where id=pid and club_id=club and categorie_id=m.categorie_id) then perform koki_sport.deny(); end if;
  insert into koki_sport.basket_plays(match_id,player_id,period,clock_seconds,kind,side,note)
   values(mid,pid,koki_sport.basket_int(input,'period',12),koki_sport.basket_int(input,'clock_seconds',3600),
    koki_sport.t(input,'kind'),koki_sport.t(input,'side'),koki_sport.t(input,'note')) returning id into rid;
  return jsonb_build_object('id',rid);
 elsif command='play_delete' then
  perform koki_sport.keys(input,'{match_id,id}');
  delete from koki_sport.basket_plays where match_id=mid and id=koki_sport.u(input,'id');
  return jsonb_build_object('ok',true);
 end if;
 raise exception 'Commande inconnue';
end $$;
-- Gestion interne : aucune donnée financière ou de disponibilité dans la vitrine publique.
create table koki_sport.academy_records (
 id uuid primary key default gen_random_uuid(),
 club_id uuid not null references koki_sport.clubs(id) on delete cascade,
 categorie_id uuid references koki_sport.categories(id) on delete cascade,
 player_id uuid references koki_sport.players(id) on delete cascade,
 kind text not null check(kind in ('finance','dues','inventory','availability')),
 data jsonb not null check(jsonb_typeof(data)='object'),
 revision integer not null default 1,
 updated_at timestamptz not null default now()
);
create index on koki_sport.academy_records(club_id,kind,categorie_id);
create unique index on koki_sport.academy_records(club_id,player_id,(data->>'period')) where kind='dues';
alter table koki_sport.academy_records enable row level security;
revoke all on koki_sport.academy_records from public,anon,authenticated;
create function public.koki_academy_ops(command text,input jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare club uuid; cat uuid; player uuid; rid uuid; v_kind text; v jsonb; rec koki_sport.academy_records;
begin
 perform koki_sport.actor();
 if input is null or jsonb_typeof(input)<>'object' or octet_length(input::text)>8192 then raise exception 'Requête invalide'; end if;
 perform koki_sport.keys(input,'{club_id,categorie_id,player_id,id,kind,data,revision}');
 club:=koki_sport.u(input,'club_id'); cat:=koki_sport.u(input,'categorie_id',false);
 player:=koki_sport.u(input,'player_id',false); rid:=koki_sport.u(input,'id',false); v_kind:=input->>'kind';
 if v_kind is null or v_kind not in ('finance','dues','inventory','availability') or not exists(select 1 from koki_sport.clubs where id=club and discipline in ('Football','Basket-ball')) then perform koki_sport.deny(); end if;
 if cat is not null and not exists(select 1 from koki_sport.categories where id=cat and club_id=club) then perform koki_sport.deny(); end if;
 if v_kind='availability' then
  if cat is null then perform koki_sport.deny(); end if;
  perform koki_sport.require(club,'sport',cat);
 else
  if cat is not null or (player is not null and v_kind<>'dues') then raise exception 'Portée invalide'; end if;
  perform koki_sport.require(club,'manage');
 end if;
 if command='list' then
  return coalesce((select jsonb_agg(to_jsonb(r) order by r.updated_at desc) from koki_sport.academy_records r
    where r.club_id=club and r.kind=v_kind and r.categorie_id is not distinct from cat),'[]'::jsonb);
 end if;
 if rid is not null then
  select * into rec from koki_sport.academy_records where id=rid and club_id=club and kind=v_kind and categorie_id is not distinct from cat for update;
  if rec.id is null then perform koki_sport.deny(); end if;
  if koki_sport.basket_int(input,'revision',2147483647)<>rec.revision then raise exception 'Fiche modifiée ailleurs. Rechargez la page.'; end if;
 end if;
 if command='delete' then
  if rid is null then raise exception 'Identifiant manquant'; end if;
  delete from koki_sport.academy_records where id=rid; return jsonb_build_object('ok',true);
 elsif command<>'save' then raise exception 'Commande inconnue'; end if;
 v:=input->'data'; if jsonb_typeof(v) is distinct from 'object' then raise exception 'Fiche invalide'; end if;
 if v_kind='dues' then
  perform koki_sport.keys(v,'{period,amount,paid,date}');
  if player is null or not exists(select 1 from koki_sport.players where id=player and club_id=club) then perform koki_sport.deny(); end if;
  if coalesce(v->>'period','') !~ '^[0-9]{4}-(0[1-9]|1[0-2])$' then raise exception 'Période invalide'; end if;
  if koki_sport.basket_int(v,'paid',999999999)>koki_sport.basket_int(v,'amount',999999999) then raise exception 'Versement supérieur à la cotisation'; end if;
  if koki_sport.basket_int(v,'amount',999999999)=0 then raise exception 'Montant invalide'; end if;
  if exists(select 1 from koki_sport.academy_records r where r.club_id=club and r.kind='dues' and r.player_id=player and r.data->>'period'=v->>'period' and r.id is distinct from rid) then raise exception 'Cotisation déjà créée pour cette période'; end if;
 elsif v_kind='finance' then
  perform koki_sport.keys(v,'{label,type,amount,date,status}');
  if coalesce(v->>'type','') not in ('recette','dépense') or coalesce(v->>'status','') not in ('prévu','payé') then raise exception 'Écriture invalide'; end if;
  perform koki_sport.basket_int(v,'amount',999999999);
 elsif v_kind='inventory' then
  perform koki_sport.keys(v,'{label,quantity,condition,date}');
  perform koki_sport.basket_int(v,'quantity',999999);
  if coalesce(v->>'condition','') not in ('neuf','bon','usé','à réparer','hors service') then raise exception 'État invalide'; end if;
 else
  perform koki_sport.keys(v,'{status,date,fin}');
  if player is null or not exists(select 1 from koki_sport.players where id=player and club_id=club and categorie_id=cat) then perform koki_sport.deny(); end if;
  if coalesce(v->>'status','') not in ('disponible','indisponible','à confirmer') then raise exception 'Disponibilité invalide'; end if;
 end if;
 if v_kind in ('finance','inventory') and (coalesce(length(btrim(v->>'label')),0)=0 or length(v->>'label')>120) then raise exception 'Libellé invalide'; end if;
 if coalesce(v->>'date','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then raise exception 'Date invalide'; end if;
 perform (v->>'date')::date;
 if coalesce(v->>'fin','')<>'' then
  if (v->>'fin')::date < (v->>'date')::date then raise exception 'Date de fin invalide'; end if;
 end if;
 if rid is null then
  insert into koki_sport.academy_records(club_id,categorie_id,player_id,kind,data) values(club,cat,player,v_kind,v) returning * into rec;
 else
  update koki_sport.academy_records set data=v,player_id=player,revision=revision+1,updated_at=now() where id=rid returning * into rec;
 end if;
 return to_jsonb(rec);
end $$;
revoke all on function public.koki_academy_ops(text,jsonb) from public,anon,authenticated;
grant execute on function public.koki_academy_ops(text,jsonb) to authenticated;
revoke all on function koki_sport.basket_int(jsonb,text,integer),koki_sport.basket_points(jsonb),koki_sport.basket_standings(uuid) from public,anon,authenticated;
revoke all on function public.koki_basket(text,jsonb) from public,anon,authenticated;
grant execute on function public.koki_basket(text,jsonb) to anon,authenticated;
commit;

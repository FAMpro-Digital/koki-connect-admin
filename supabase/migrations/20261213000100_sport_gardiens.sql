-- Clubs & Académies : gardiens titulaires par match, arrêts et buts encaissés.
-- À APPLIQUER seulement après relecture et autorisation explicite (production).
-- Principe : un seul gardien titulaire par match ; saisie par le responsable ou l'entraîneur de la catégorie.
-- Le gardien est un joueur de la catégorie du match ; « Gardien » reste un poste libre (pas de rôle spécial).
-- Aucune statistique gardien n'est exposée sur la page publique (données de mineurs) : staff seulement.

create table koki_sport.match_gardiens(
 id uuid primary key default gen_random_uuid(),
 club_id uuid not null,
 match_id uuid not null,
 player_id uuid not null,
 arrets integer not null default 0 check (arrets between 0 and 99),
 buts_encaisses integer not null default 0 check (buts_encaisses between 0 and 99),
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now(),
 unique (match_id),
 foreign key (club_id,match_id) references koki_sport.matches(club_id,id) on delete cascade,
 foreign key (club_id,player_id) references koki_sport.players(club_id,id) on delete cascade
);
create index match_gardiens_player on koki_sport.match_gardiens(player_id);
alter table koki_sport.match_gardiens enable row level security;
revoke all on koki_sport.match_gardiens from public, anon, authenticated;

create function koki_sport.gardiens(command text, input jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare m koki_sport.matches; p koki_sport.players; club uuid; cat uuid; res jsonb;
begin
 if command='gardien_save' then
  perform koki_sport.keys(input,'{match_id,player_id,arrets,buts_encaisses}');
  select * into m from koki_sport.matches where id=koki_sport.u(input,'match_id');
  if m.id is null then perform koki_sport.deny(); end if;
  perform koki_sport.require(m.club_id,'sport',m.categorie_id);
  select * into p from koki_sport.players where id=koki_sport.u(input,'player_id') and club_id=m.club_id and categorie_id=m.categorie_id;
  if p.id is null then raise exception 'Ce joueur n’appartient pas à la catégorie de ce match'; end if;
  insert into koki_sport.match_gardiens(club_id,match_id,player_id,arrets,buts_encaisses,updated_at)
   values(m.club_id,m.id,p.id,koki_sport.i(input,'arrets'),koki_sport.i(input,'buts_encaisses'),now())
  on conflict (match_id) do update set player_id=excluded.player_id,arrets=excluded.arrets,buts_encaisses=excluded.buts_encaisses,updated_at=now();
  return jsonb_build_object('ok',true);

 elsif command='gardien_delete' then
  perform koki_sport.keys(input,'{match_id}');
  select * into m from koki_sport.matches where id=koki_sport.u(input,'match_id');
  if m.id is null then perform koki_sport.deny(); end if;
  perform koki_sport.require(m.club_id,'sport',m.categorie_id);
  delete from koki_sport.match_gardiens where match_id=m.id and club_id=m.club_id;
  return jsonb_build_object('supprime',true);

 elsif command='gardiens_list' then
  perform koki_sport.keys(input,'{club_id,categorie_id}');
  club:=koki_sport.u(input,'club_id'); cat:=koki_sport.u(input,'categorie_id');
  perform koki_sport.require(club,'sport',cat);
  select jsonb_build_object(
   'titulaires',coalesce((select jsonb_agg(jsonb_build_object('match_id',g.match_id,'player_id',g.player_id,'arrets',g.arrets,'buts_encaisses',g.buts_encaisses) order by m2.date_match desc)
      from koki_sport.match_gardiens g join koki_sport.matches m2 on m2.id=g.match_id where g.club_id=club and m2.categorie_id=cat),'[]'),
   'stats',coalesce((select jsonb_agg(jsonb_build_object('player_id',s.player_id,'nom',s.nom,'matchs',s.matchs,'arrets',s.arrets,'buts_encaisses',s.buts,'sans_but_encaisse',s.sans) order by s.arrets desc,s.nom)
      from (select g.player_id,p2.prenom||' '||p2.nom nom,count(*)::int matchs,sum(g.arrets)::int arrets,sum(g.buts_encaisses)::int buts,
              count(*) filter (where g.buts_encaisses=0)::int sans
            from koki_sport.match_gardiens g join koki_sport.players p2 on p2.id=g.player_id join koki_sport.matches m2 on m2.id=g.match_id
            where g.club_id=club and m2.categorie_id=cat group by g.player_id,p2.prenom,p2.nom) s),'[]')) into res;
  return res;
 end if;
 perform koki_sport.deny();
 return null;
end $$;

-- Aiguillage : les commandes gardien passent par koki_sport.gardiens, les autres par koki_sport.handle inchangé.
create function koki_sport.dispatch(command text, input jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
begin
 if command in ('gardien_save','gardien_delete','gardiens_list') then return koki_sport.gardiens(command,input); end if;
 return koki_sport.handle(command,input);
end $$;

revoke all on function koki_sport.gardiens(text,jsonb), koki_sport.dispatch(text,jsonb) from public, anon, authenticated;

-- Même corps que la version en production, seul l'appel à handle devient dispatch (requête idempotente incluse).
create or replace function public.koki_sport(command text, input jsonb default '{}'::jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare a uuid; k uuid; cached koki_sport.request_keys; out jsonb;
begin
 if input ? 'request_id' then
  a:=koki_sport.actor();
  begin k:=(input->>'request_id')::uuid; exception when others then raise exception 'request_id invalide'; end;
  select * into cached from koki_sport.request_keys r where r.actor_id=a and r.request_id=k;
  if cached.actor_id is not null then
   if cached.command<>command then raise exception 'request_id déjà utilisé pour une autre commande'; end if;
   return cached.output;
  end if;
  out:=koki_sport.dispatch(command,input-'request_id');
  insert into koki_sport.request_keys(actor_id,request_id,command,output) values(a,k,command,out);
  delete from koki_sport.request_keys r where r.actor_id=a and r.created_at<now()-interval '2 days';
  return out;
 end if;
 return koki_sport.dispatch(command,input);
end $$;

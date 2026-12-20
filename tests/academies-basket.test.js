import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {PGlite} from '@electric-sql/pglite';

test('basket : migration et parcours isolés',async()=>{
 const db=new PGlite();
 const club='00000000-0000-0000-0000-000000000001',cat='00000000-0000-0000-0000-000000000002',
  comp='00000000-0000-0000-0000-000000000003',home='00000000-0000-0000-0000-000000000004',
  away='00000000-0000-0000-0000-000000000005',match='00000000-0000-0000-0000-000000000006',player='00000000-0000-0000-0000-000000000007';
 try{
 await db.exec(`
 create role anon; create role authenticated; create schema koki_sport;
 create table koki_sport.clubs(id uuid primary key,statut text,discipline text);
 create table koki_sport.categories(id uuid primary key,club_id uuid);
 create table koki_sport.competitions(id uuid primary key,club_id uuid,categorie_id uuid,statut text);
 create table koki_sport.competition_teams(id uuid primary key,competition_id uuid,nom text,is_self boolean);
 create table koki_sport.matches(id uuid primary key,club_id uuid,categorie_id uuid,competition_id uuid,
 home_team_id uuid,away_team_id uuid,score_home integer,score_away integer,statut text,date_match timestamptz);
 create table koki_sport.players(id uuid primary key,club_id uuid,categorie_id uuid,prenom text,nom text);
 create table koki_sport.player_consents(player_id uuid primary key,statut text,stats boolean,nom_public text);
 create function koki_sport.public_name(uuid) returns text language sql as $$ select 'T. Joueur'::text $$;
 create function koki_sport.deny() returns void language plpgsql as $$ begin raise exception 'Accès refusé'; end $$;
 create function koki_sport.actor() returns void language plpgsql as $$ begin
  if current_setting('test.permission',true)='deny' then raise exception 'Accès refusé'; end if; end $$;
 create function koki_sport.require(uuid,text,uuid default null) returns void language plpgsql as $$ begin
  if current_setting('test.permission',true)='deny' then raise exception 'Accès refusé'; end if; end $$;
 create function koki_sport.keys(j jsonb,allowed text[]) returns void language plpgsql as $$ begin
  if exists(select 1 from jsonb_object_keys(j) x where not x=any(allowed)) then raise exception 'Clé invalide'; end if; end $$;
 create function koki_sport.u(j jsonb,k text,required boolean default true) returns uuid language plpgsql as $$
 declare v text:=nullif(j->>k,''); begin if v is null and required then raise exception 'Champ manquant'; end if; return v::uuid; end $$;
 create function koki_sport.t(j jsonb,k text,dflt text default '') returns text language sql as $$ select coalesce(btrim(j->>k),dflt) $$;
 `);
 await db.exec(await readFile(new URL('../supabase/proposals/academies-basket.sql',import.meta.url),'utf8'));
 await db.exec(`
 insert into koki_sport.clubs values('${club}','Actif','Basket-ball');
 insert into koki_sport.categories values('${cat}','${club}');
 insert into koki_sport.competitions values('${comp}','${club}','${cat}','active');
 insert into koki_sport.competition_teams values('${home}','${comp}','Koki',true),('${away}','${comp}','Louga',false);
 insert into koki_sport.matches values('${match}','${club}','${cat}','${comp}','${home}','${away}',null,null,'À venir',now());
 insert into koki_sport.players values('${player}','${club}','${cat}','Test','Joueur');
 `);
 const rpc=async(name,command,input)=>{const r=await db.query('select public.'+name+'($1,$2::jsonb) as data',[command,JSON.stringify(input)]);return r.rows[0].data;};
 const basket=(cmd,data)=>rpc('koki_basket',cmd,data),ops=(cmd,data)=>rpc('koki_academy_ops',cmd,data);
 const periods=[{home:20,away:18},{home:19,away:20},{home:15,away:15},{home:21,away:17}];
 const game={match_id:match,revision:0,periods,current_period:4,clock_seconds:0,possession:'unknown',forfeit:'',statut:'Terminé'};
 await basket('game_save',game);
 await assert.rejects(basket('game_save',game),/modifié/);
 const standings=await basket('standings',{competition_id:comp});
 assert.equal(standings[0].equipe,'Koki');assert.equal(standings[0].points,2);assert.equal(standings[1].points,1);
 const saved=await basket('stats_save',{match_id:match,player_id:player,revision:0,stats:{made2:3,attempt2:4,made3:2,attempt3:3,ft:1,ft_attempts:1,assists:2}});
 assert.equal(saved.points,13);
 await assert.rejects(basket('stats_save',{match_id:match,player_id:player,revision:1,stats:{made2:4,attempt2:1}}),/Tirs/);
 const season=await basket('season',{club_id:club,categorie_id:cat});assert.equal(season[0].points,13);
 const play=await basket('play_add',{match_id:match,player_id:player,period:1,clock_seconds:30,kind:'shot_3',side:'home',note:''});
 assert.equal((await basket('get',{match_id:match})).plays.length,1);
 await basket('play_delete',{match_id:match,id:play.id});
 const pub=await basket('public',{club_id:club});assert.equal(pub.games[0].score_home,75);assert.equal(pub.standings[comp][0].points,2);
 assert.equal(JSON.stringify(pub).includes(player),false);
 assert.equal(pub.leaders.length,0);
 await db.exec(`insert into koki_sport.player_consents values('${player}','actif',true,'initiales')`);
 const visible=await basket('public',{club_id:club});assert.equal(visible.leaders[0].points,13);
 const football='00000000-0000-0000-0000-000000000008',fp='00000000-0000-0000-0000-000000000009';
 await db.exec(`insert into koki_sport.clubs values('${football}','Actif','Football');
 insert into koki_sport.players values('${fp}','${football}',null,'Foot','Joueur')`);
 const dueBase={club_id:football,kind:'dues'};
 const due=await ops('save',{...dueBase,player_id:fp,data:{period:'2026-12',amount:5000,paid:2000,date:'2026-12-31'}});
 assert.equal((await ops('list',dueBase))[0].data.paid,2000);
 await assert.rejects(ops('save',{...dueBase,player_id:fp,data:{period:'2026-12',amount:5000,paid:0,date:'2026-12-31'}}),/déjà créée/);
 await assert.rejects(ops('save',{...dueBase,player_id:fp,data:{period:'2027-01',amount:5000,paid:6000,date:'2027-01-31'}}),/supérieur/);
 await ops('delete',{...dueBase,id:due.id,revision:due.revision});
 const base={club_id:club,kind:'finance'};
 const entry=await ops('save',{...base,data:{label:'Cotisation',type:'recette',amount:5000,date:'2026-12-20',status:'payé'}});
 assert.equal((await ops('list',base)).length,1);
 await ops('delete',{...base,id:entry.id,revision:entry.revision});
 await db.exec("select set_config('test.permission','deny',false)");
 await assert.rejects(basket('get',{match_id:match}),/Accès refusé/);
 await assert.rejects(ops('list',base),/Accès refusé/);
 }finally{await db.close();}
});

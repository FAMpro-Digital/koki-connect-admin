-- Suppression d'une publication en brouillon (et de ses médias rattachés, supprimés en cascade).
-- Préparée, NON APPLIQUÉE : en attente d'autorisation explicite de Mourtada Fam pour la production.
-- Règles : droit « media » du club ; seule une publication en brouillon peut être supprimée (une publication
-- publiée doit d'abord repasser en brouillon) ; révision vérifiée. Renvoie les chemins de stockage à supprimer
-- côté client, comme media_delete.

create function koki_sport.post_supprimer(input jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare po koki_sport.posts; chemins jsonb;
begin
 perform koki_sport.keys(input,'{id,revision}');
 select * into po from koki_sport.posts where id=koki_sport.u(input,'id') for update;
 if po.id is null then perform koki_sport.deny(); end if;
 perform koki_sport.require(po.club_id,'media');
 perform koki_sport.check_revision(po.revision,input);
 if po.statut<>'brouillon' then raise exception 'Repassez d’abord cette publication en brouillon avant de la supprimer'; end if;
 select coalesce(jsonb_agg(m.storage_path) filter (where m.storage_path is not null),'[]'::jsonb) into chemins
  from koki_sport.media m where m.club_id=po.club_id and m.post_id=po.id;
 delete from koki_sport.posts where id=po.id and club_id=po.club_id;
 return jsonb_build_object('id',po.id,'supprime',true,'storage_paths',chemins);
end $$;

revoke all on function koki_sport.post_supprimer(jsonb) from public, anon, authenticated;

-- Répartiteur : même corps que la version actuelle, avec la nouvelle commande post_delete.
create or replace function koki_sport.dispatch(command text, input jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
begin
 if command in ('gardien_save','gardien_delete','gardiens_list') then return koki_sport.gardiens(command,input); end if;
 if command='post_delete' then return koki_sport.post_supprimer(input); end if;
 return koki_sport.handle(command,input);
end $$;

revoke all on function koki_sport.dispatch(text,jsonb) from public, anon, authenticated;

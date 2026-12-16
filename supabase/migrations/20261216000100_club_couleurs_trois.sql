-- Académies : jusqu'à trois couleurs (principale en fond, deux accents).
-- Élargit uniquement la contrainte clubs_couleurs_check ; aucune donnée modifiée.

alter table koki_sport.clubs drop constraint clubs_couleurs_check;

alter table koki_sport.clubs add constraint clubs_couleurs_check check (
  cardinality(couleurs) between 1 and 3
  and array_to_string(couleurs, ',') ~ '^#[0-9a-f]{6}(,#[0-9a-f]{6}){0,2}$'
);

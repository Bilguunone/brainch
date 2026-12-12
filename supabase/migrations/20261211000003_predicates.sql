-- Starter predicate vocabulary (built-in, owner_id null).
-- Rule: agents never invent predicates. New ones are added here or by the user.
-- `note` is the escape hatch for anything without a clean predicate.

insert into public.predicates
  (key, label, subject_kinds, value_type, object_kinds, enum_values, cardinality, stale_after, min_sensitivity)
values
  -- identity & life
  ('lives_in',      'lives in',          '{self,person}',        'entity', '{place}',               null, 'one',  '1 year',   'private'),
  ('from_place',    'is from',           '{self,person}',        'entity', '{place}',               null, 'many', null,       'normal'),
  ('birthday',      'birthday',          '{self,person}',        'date',   null,                    null, 'one',  null,       'private'),
  ('works_at',      'works at',          '{self,person}',        'entity', '{org}',                 null, 'one',  '1 year',   'normal'),
  ('role',          'role / job title',  '{self,person}',        'text',   null,                    null, 'one',  '1 year',   'normal'),
  ('speaks',        'speaks',            '{self,person}',        'text',   null,                    null, 'many', null,       'normal'),
  ('contact',       'contact detail',    '{self,person,org}',    'text',   null,                    null, 'many', '2 years',  'private'),

  -- people & relationships
  ('relationship',  'relationship',      '{self,person}',        'entity', '{person}',              null, 'many', '2 years',  'private'),
  ('relationship_kind', 'kind of relationship', '{person}',      'enum',   null,
     '{friend,partner,family,mentor,collaborator,colleague,acquaintance}',                               'one',  '2 years',  'private'),
  ('trait',         'trait',             '{self,person}',        'text',   null,                    null, 'many', '2 years',  'normal'),

  -- projects
  ('status',        'status',            '{project}',            'enum',   null, '{idea,active,paused,done,dropped}', 'one', '60 days', 'normal'),
  ('goal',          'goal',              '{self,project}',       'text',   null,                    null, 'many', '180 days', 'normal'),
  ('decided',       'decision',          '{self,project}',       'text',   null,                    null, 'many', null,       'normal'),
  ('constraint',    'constraint',        '{self,project}',       'text',   null,                    null, 'many', '180 days', 'normal'),
  ('deadline',      'deadline',          '{project}',            'date',   null,                    null, 'one',  null,       'normal'),
  ('works_on',      'works on',          '{self,person}',        'entity', '{project}',             null, 'many', '90 days',  'normal'),
  ('part_of',       'part of',           '{project,thing,concept}', 'entity', '{project,concept}', null, 'many', null,       'normal'),
  ('uses',          'uses',              '{self,project}',       'entity', '{thing,org,concept}',   null, 'many', '1 year',   'normal'),

  -- taste & self
  ('prefers',       'prefers',           '{self,person}',        'text',   null,                    null, 'many', '1 year',   'normal'),
  ('rejects',       'rejects / anti-taste', '{self,person}',     'text',   null,                    null, 'many', '1 year',   'normal'),
  ('values',        'values',            '{self}',               'text',   null,                    null, 'many', '2 years',  'normal'),
  ('feels_about',   'feels about',       '{self}',               'text',   null,                    null, 'many', '90 days',  'private'),
  ('pattern',       'recurring pattern', '{self,person}',        'text',   null,                    null, 'many', '1 year',   'normal'),
  ('skill',         'skill',             '{self,person}',        'text',   null,                    null, 'many', '2 years',  'normal'),

  -- things & media
  ('owns',          'owns',              '{self,person}',        'entity', '{thing}',               null, 'many', '2 years',  'normal'),
  ('wants',         'wants',             '{self,person}',        'entity', '{thing,place,concept}', null, 'many', '90 days',  'normal'),
  ('listening_to',  'listening to',      '{self}',               'entity', '{thing}',               null, 'many', '30 days',  'normal'),
  ('reading',       'reading',           '{self}',               'entity', '{thing}',               null, 'many', '30 days',  'normal'),

  -- sensitive tiers
  ('health_note',   'health observation','{self,person}',        'text',   null,                    null, 'many', '180 days', 'health'),
  ('money_note',    'money context',     '{self}',               'text',   null,                    null, 'many', '1 year',   'financial'),

  -- escape hatch
  ('note',          'note',              '{*}',                  'text',   null,                    null, 'many', null,       'normal')
on conflict (key) do nothing;

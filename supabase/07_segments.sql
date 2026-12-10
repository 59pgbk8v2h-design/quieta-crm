-- The saved segments that ship with the CRM (definitions, not rows).
insert into segment(name, description, criteria, activation)
select * from (values
  ('Body Oil refill due',
   'Bought Slow Body Oil or the Ritual Kit 45–75 days ago and has not bought it again. A 100 ml bottle lasts about two months.',
   '{"min_days_since_body_oil": 45, "max_days_since_body_oil": 75}'::jsonb,
   'Replenishment reminder (activation menu: known replacement cycle)'),
  ('Quiz prospects to convert',
   'Did the Ritual Quiz, opted in, never bought. The only audience where a first-order incentive is justified.',
   '{"lifecycle": ["prospect"]}'::jsonb,
   'Conversion sequence (activation menu: prospect with consent who never bought)'),
  ('Top 10% by value',
   'Customers in the top value decile. No discount: early access to the next launch instead.',
   '{"min_value_decile": 10}'::jsonb,
   'Early access, protects margin (activation menu: top decile by value)')
) v(name, description, criteria, activation)
where not exists (select 1 from segment);

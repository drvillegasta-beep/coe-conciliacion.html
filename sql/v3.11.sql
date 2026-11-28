-- COE Conciliación · v3.11 · El lector de comprobantes pasa a Supabase (función con-lector, código en supabase/functions/con-lector).
-- Railway (bot) dejó de funcionar al vencer la prueba. Requiere el secreto ANTHROPIC_API_KEY en Supabase → Edge Functions → Secrets.
insert into con_config(clave, valor) values ('lector_url', 'https://ckjkdenwqicdjvodflba.supabase.co/functions/v1/con-lector')
on conflict (clave) do update set valor = excluded.valor;
-- _con_leer usa lector_url y, si está vacío, webhook_url (el bot). Ver migración con_v3_11_lector_supabase.
